import Base
import CryptoKit
import Foundation
import Runtime
import Synchronization

/// Local debug log: one JSON line per folder per day under `logs/<name>-<hex6>/`; local only, so it may carry board names and paths.
public final class JSONLFileSink: Tracer, Sendable {

    public struct Limits: Sendable {
        public var maxFileBytes: Int
        public var maxAge: TimeInterval
        public var maxTotalBytes: Int
        public var maxTurnBytes: Int

        public init(
            maxFileBytes: Int = 20 * 1024 * 1024,
            maxAge: TimeInterval = 7 * 24 * 3600,
            maxTotalBytes: Int = 200 * 1024 * 1024,
            maxTurnBytes: Int = 5 * 1024 * 1024
        ) {
            self.maxFileBytes = maxFileBytes
            self.maxAge = maxAge
            self.maxTotalBytes = maxTotalBytes
            self.maxTurnBytes = maxTurnBytes
        }
    }

    private struct OpenFile {
        let handle: FileHandle
        let url: URL
        let day: String
        let index: Int
        var bytes: Int
    }

    private struct State {
        var enabled: Bool
        var folder: String?
        var boardId: UUID?
        var boardName: String?
        var turnId: UUID?
        var turnFolder: String?
        var turnBytes = 0
        var turnDropped = 0
        var open: [String: OpenFile] = [:]
    }

    private let logs: URL
    private let sessionId: UUID
    private let now: @Sendable () -> Date
    private let calendar: Calendar
    private let limits: Limits
    private let state: Mutex<State>

    public init(
        root: URL = SupportDirectories.supportDirectory,
        sessionId: UUID = TelemetryIdentity.processSessionId,
        isEnabled: Bool = false,
        now: @escaping @Sendable () -> Date = { Date() },
        timeZone: TimeZone = .current,
        limits: Limits = Limits()
    ) {
        self.logs = Self.logsDirectory(root: root)
        self.sessionId = sessionId
        self.now = now
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        self.calendar = calendar
        self.limits = limits
        self.state = Mutex(State(enabled: isEnabled))
        enforceRetention(protecting: [])
    }

    public var isEnabled: Bool {
        get { state.withLock { $0.enabled } }
        set { state.withLock { $0.enabled = newValue } }
    }

    public func write(_ line: String) {
        var message = line
        while message.hasSuffix("\n") { message.removeLast() }
        write(message, channel: "trace")
    }

    public func write(_ line: String, channel: TraceChannel) {
        var message = Substring(line)
        while message.hasSuffix("\n") { message.removeLast() }
        if message.hasPrefix("[canvas"), let close = message.firstIndex(of: "]") {
            message = message[message.index(after: close)...]
            if message.hasPrefix(" ") { message.removeFirst() }
        }
        write(String(message), channel: channel.rawValue)
    }

    public func write(_ message: String, channel: String) {
        emit(channel: channel, fields: [("msg", .string(message))])
    }

    public func writeTurn(_ sample: TurnSample) {
        var turn: [(String, JSONValue)] = [("end", .string(sample.end.rawValue))]
        let timings: [(String, Int?)] = [
            ("silenceMs", sample.silenceMs), ("stopToFinalMs", sample.stopToFinalMs),
            ("finalToTokenMs", sample.finalToTokenMs), ("tokenToAudioMs", sample.tokenToAudioMs),
            ("stopToAudioMs", sample.stopToAudioMs), ("bargeInStopMs", sample.bargeInStopMs),
        ]
        for case let (key, value?) in timings { turn.append((key, .int(value))) }
        if let id = sample.turnId { turn.append(("turnId", .string(id.uuidString.lowercased()))) }
        if let board = sample.boardId { turn.append(("boardId", .string(board.uuidString.lowercased()))) }
        if let hash = sample.repoHash { turn.append(("repoHash", .string(hash))) }
        emit(channel: "turn", fields: [("msg", .string("voice.turn")), ("turn", .object(turn))])
    }

    /// A new `turnId` pins the turn to `folder`; a changed or cleared one ends the previous turn.
    public func setContext(folder: String?, boardId: UUID?, boardName: String?, turnId: UUID?) {
        state.withLock { state in
            if turnId != state.turnId {
                finishTurn(&state)
                state.turnFolder = folder
                state.turnBytes = 0
                state.turnDropped = 0
            }
            state.folder = folder
            state.boardId = boardId
            state.boardName = boardName
            state.turnId = turnId
        }
    }

    public func close() {
        state.withLock { state in
            finishTurn(&state)
            state.turnId = nil
            for file in state.open.values { try? file.handle.close() }
            state.open = [:]
        }
    }

    // MARK: Writing

    private func emit(channel: String, fields extra: [(String, JSONValue)]) {
        state.withLock { state in
            guard state.enabled else { return }
            let date = now()
            let folder = state.turnId != nil ? state.turnFolder : state.folder
            var fields: [(String, JSONValue)] = [("ts", Self.timestamp(date)), ("channel", .string(channel))]
            fields += extra
            if let turn = state.turnId { fields.append(("turnId", .string(turn.uuidString.lowercased()))) }
            if let board = state.boardId { fields.append(("boardId", .string(board.uuidString.lowercased()))) }
            if let name = state.boardName { fields.append(("boardName", .string(name))) }
            if let folder { fields.append(("repo", .string(folder))) }
            fields.append(("sessionId", .string(sessionId.uuidString.lowercased())))
            // Places any line against store changes even when timestamps are out of order.
            let stateSeq = BicycleState.lastSeq
            if stateSeq > 0 { fields.append(("stateSeq", .int(Int(stateSeq)))) }
            let data = Data((JSONValue.object(fields).serialized + "\n").utf8)
            if state.turnId != nil {
                guard state.turnDropped == 0, state.turnBytes + data.count <= limits.maxTurnBytes else {
                    state.turnDropped += 1
                    return
                }
                state.turnBytes += data.count
            }
            append(data, folder: folder, date: date, state: &state)
        }
    }

    private func finishTurn(_ state: inout State) {
        guard let turn = state.turnId, state.turnDropped > 0, state.enabled else { return }
        let date = now()
        let marker = JSONValue.object([
            ("ts", Self.timestamp(date)),
            ("dropped", .int(state.turnDropped)),
            ("turnId", .string(turn.uuidString.lowercased())),
            ("sessionId", .string(sessionId.uuidString.lowercased())),
        ])
        append(Data((marker.serialized + "\n").utf8), folder: state.turnFolder, date: date, state: &state)
        state.turnDropped = 0
    }

    private func append(_ data: Data, folder: String?, date: Date, state: inout State) {
        let name = folder.map(Self.directoryName) ?? "_app"
        let directory = logs.appendingPathComponent(name, isDirectory: true)
        let day = dayString(date)
        var rotated = false
        do {
            var file = state.open[name]
            if let current = file, current.day != day {
                try? current.handle.close()
                file = nil
                rotated = true
            }
            if let current = file, current.bytes > 0, current.bytes + data.count > limits.maxFileBytes {
                try? current.handle.close()
                file = try open(directory, folder: folder, day: day, index: current.index + 1)
                rotated = true
            }
            if file == nil {
                var opened = try open(directory, folder: folder, day: day, index: latestIndex(directory, day: day))
                if opened.bytes > 0, opened.bytes + data.count > limits.maxFileBytes {
                    try? opened.handle.close()
                    opened = try open(directory, folder: folder, day: day, index: opened.index + 1)
                    rotated = true
                }
                file = opened
            }
            guard var current = file else { return }
            try current.handle.write(contentsOf: data)
            current.bytes += data.count
            state.open[name] = current
        } catch {
            state.open[name] = nil
        }
        if rotated {
            enforceRetention(protecting: Set(state.open.values.map { $0.url.resolvingSymlinksInPath().path }))
        }
    }

    private func open(_ directory: URL, folder: String?, day: String, index: Int) throws -> OpenFile {
        let fm = FileManager.default
        try fm.createDirectory(at: logs, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try fm.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        if let folder {
            let marker = directory.appendingPathComponent("folder.txt")
            if !fm.fileExists(atPath: marker.path) {
                fm.createFile(atPath: marker.path, contents: Data(folder.utf8), attributes: [.posixPermissions: 0o600])
            }
        }
        let url = directory.appendingPathComponent(Self.fileName(day: day, index: index))
        if !fm.fileExists(atPath: url.path) {
            guard fm.createFile(atPath: url.path, contents: nil, attributes: [.posixPermissions: 0o600]) else {
                throw CocoaError(.fileWriteUnknown)
            }
        }
        let handle = try FileHandle(forWritingTo: url)
        let size = try handle.seekToEnd()
        return OpenFile(handle: handle, url: url, day: day, index: index, bytes: Int(size))
    }

    private func latestIndex(_ directory: URL, day: String) -> Int {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        let prefix = "saral-\(day)."
        return names.compactMap { name -> Int? in
            guard name.hasPrefix(prefix), name.hasSuffix(".jsonl") else { return nil }
            let middle = name.dropFirst(prefix.count).dropLast(".jsonl".count)
            return middle.isEmpty ? 0 : Int(middle)
        }.max() ?? 0
    }

    // MARK: Retention

    private func enforceRetention(protecting open: Set<String>) {
        let fm = FileManager.default
        let keys: [URLResourceKey] = [.contentModificationDateKey, .fileSizeKey, .isDirectoryKey]
        guard let directories = try? fm.contentsOfDirectory(at: logs, includingPropertiesForKeys: keys) else { return }
        struct LogFile { let url: URL; let modified: Date; let size: Int }
        var files: [LogFile] = []
        for directory in directories where (try? directory.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true {
            let entries = (try? fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: keys)) ?? []
            for entry in entries where entry.pathExtension == "jsonl" {
                let values = try? entry.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])
                files.append(LogFile(url: entry, modified: values?.contentModificationDate ?? .distantPast,
                                     size: values?.fileSize ?? 0))
            }
        }
        let isOpen = { (file: LogFile) in open.contains(file.url.resolvingSymlinksInPath().path) }
        let cutoff = now().addingTimeInterval(-limits.maxAge)
        var kept: [LogFile] = []
        for file in files {
            if file.modified < cutoff, !isOpen(file) {
                try? fm.removeItem(at: file.url)
            } else {
                kept.append(file)
            }
        }
        var total = kept.reduce(0) { $0 + $1.size }
        let oldestFirst = kept.sorted { ($0.modified, $0.url.path) < ($1.modified, $1.url.path) }
        for file in oldestFirst where total > limits.maxTotalBytes && !isOpen(file) {
            try? fm.removeItem(at: file.url)
            total -= file.size
        }
        let openDirectories = Set(open.map { URL(fileURLWithPath: $0).deletingLastPathComponent().resolvingSymlinksInPath().path })
        for directory in directories where (try? directory.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true {
            guard !openDirectories.contains(directory.resolvingSymlinksInPath().path) else { continue }
            let remaining = (try? fm.contentsOfDirectory(atPath: directory.path)) ?? []
            if !remaining.contains(where: { $0.hasSuffix(".jsonl") }) {
                try? fm.removeItem(at: directory)
            }
        }
    }

    // MARK: Names

    static func directoryName(_ folder: String) -> String {
        let last = (folder as NSString).lastPathComponent
        var name = String(last.unicodeScalars.map { scalar -> Character in
            let allowed = ("a"..."z").contains(scalar) || ("A"..."Z").contains(scalar)
                || ("0"..."9").contains(scalar) || scalar == "-" || scalar == "_" || scalar == "."
            return allowed ? Character(scalar) : "_"
        }.prefix(64))
        if name.hasPrefix(".") { name = "_" + name.dropFirst() }
        if name.isEmpty || last == "/" { name = "folder" }
        return name + "-" + TelemetryIdentity.sha256Hex(folder).prefix(6)
    }

    public static func logsDirectory(root: URL = SupportDirectories.supportDirectory) -> URL {
        root.appendingPathComponent("logs", isDirectory: true)
    }

    /// Only this board's folder, not every board's; `nil` gives `_app`.
    public static func logFilesPattern(folder: String?,
                                       root: URL = SupportDirectories.supportDirectory) -> String {
        logsDirectory(root: root).appendingPathComponent(folder.map(directoryName) ?? "_app", isDirectory: true)
            .appendingPathComponent("saral-*.jsonl").path
    }

    static func fileName(day: String, index: Int) -> String {
        index == 0 ? "saral-\(day).jsonl" : "saral-\(day).\(index).jsonl"
    }

    private func dayString(_ date: Date) -> String {
        let parts = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0)
    }

    private static func timestamp(_ date: Date) -> JSONValue {
        .string(Date.ISO8601FormatStyle(includingFractionalSeconds: true).format(date))
    }
}
