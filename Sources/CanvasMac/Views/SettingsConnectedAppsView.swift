import Base
import Runtime
import KnowledgeBase
import Work
import Foundation
import SwiftUI

/// Opening reads only config files; "Check status" starts every connected server (which can trigger macOS file prompts), so it runs only on press.
struct ConnectedAppsSettingsView: View {
    @State private var apps = ConnectedApps.shared

    var body: some View {
        SettingsPageScroll(page: .connectedApps) {
            SettingsSection(title: "Status") {
                Consequence("Checking starts each connected app. An app that reads your files may make macOS ask Bicycle for access.")
                Button("Check status") { apps.checkStatus() }
                    .disabled(!apps.running.isEmpty || !apps.hasLooked)
            }
            ForEach(HarnessRegistry.builtIn.ids, id: \.self) { id in
                harnessSection(id)
            }
        }
        .onAppear { apps.loadNames() }
    }

    @ViewBuilder
    private func harnessSection(_ id: HarnessID) -> some View {
        SettingsSection(title: HarnessRegistry.builtIn.displayName(for: id)) {
            if apps.missing.contains(id) {
                Consequence("Not installed on this Mac.")
            } else {
                checkLine(id)
                let report = apps.reports[id]
                let entries = report?.entries ?? apps.fileEntries[id] ?? []
                if entries.isEmpty && !apps.running.contains(id) && apps.hasLooked {
                    Text("No servers")
                        .font(Typography.label)
                        .foregroundStyle(.secondary)
                }
                ForEach(entries, id: \.name) { entry in
                    ServerRow(entry: entry)
                    if ComposioToolkits.isComposio(serverName: entry.name,
                                                   composioURLNames: apps.composioURLNames) {
                        ComposioAppsLine(apps: apps)
                    }
                }
                if let failure = apps.failures[id] {
                    Text(failure + (report == nil ? " Showing the servers in its config files."
                                                  : " Showing the last result."))
                        .font(Typography.label)
                        .foregroundStyle(Palette.warning)
                }
                if ConnectedAppsListing.probe(for: id) == .none {
                    Consequence("Read from its config files. This agent does not report tools.")
                } else if !(report?.reportsTools ?? Self.reportsTools(id)) {
                    Consequence("This agent does not report tools.")
                }
            }
        }
        .id("connectedApps.\(id.rawValue)")
    }

    @ViewBuilder
    private func checkLine(_ id: HarnessID) -> some View {
        if apps.running.contains(id) {
            HStack(spacing: Space.sm) {
                ProgressView().controlSize(.small)
                Text("Checking…")
                    .font(Typography.label)
                    .foregroundStyle(.secondary)
            }
        } else if let checkedAt = apps.reports[id]?.checkedAt {
            TimelineView(.periodic(from: .now, by: 30)) { context in
                Text(Self.checkedLabel(checkedAt, now: context.date))
                    .font(Typography.label)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private static func reportsTools(_ id: HarnessID) -> Bool {
        switch ConnectedAppsListing.probe(for: id) {
        case .claudeInit, .codexAppServer, .cursorListTools: true
        case .listCommand, .none: false
        }
    }

    static func checkedLabel(_ date: Date, now: Date) -> String {
        if now.timeIntervalSince(date) < 60 { return "Checked just now" }
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .full
        return "Checked " + formatter.localizedString(for: date, relativeTo: now)
    }
}

private struct ServerRow: View {
    let entry: ConnectedAppsListing.Entry
    @State private var expanded = false

    var body: some View {
        if let tools = entry.tools, !tools.isEmpty {
            DisclosureGroup(isExpanded: $expanded) {
                Text(tools.joined(separator: "\n"))
                    .font(Typography.label)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.top, Space.xs)
            } label: {
                label
            }
        } else {
            label
        }
    }

    private var label: some View {
        HStack(spacing: Space.sm) {
            Text(entry.name).font(Typography.body)
            if let status = entry.status {
                Text(status.displayWord)
                    .font(Typography.label)
                    .foregroundStyle(status == .failed ? AnyShapeStyle(Palette.warning)
                                                       : AnyShapeStyle(.secondary))
            }
            if let tools = entry.tools {
                Text(tools.count == 1 ? "1 tool" : tools.isEmpty ? "no tools" : "\(tools.count) tools")
                    .font(Typography.label)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }
        }
    }
}

private struct ComposioAppsLine: View {
    let apps: ConnectedApps
    @State private var expanded = false
    private static let limit = 12

    var body: some View {
        content
            .padding(.leading, Space.md)
            .task { await apps.loadComposio() }
    }

    @ViewBuilder
    private var content: some View {
        switch apps.composio {
        case nil:
            Text("Reading Composio apps…")
                .font(Typography.label)
                .foregroundStyle(.secondary)
        case let .toolkits(connected, stale)?:
            let all = connected.map { ($0.displayName, true) } + stale.map { ($0.displayName, false) }
            if all.isEmpty {
                Text("No apps connected in Composio.")
                    .font(Typography.label)
                    .foregroundStyle(.secondary)
            } else {
                let shown = expanded ? all : Array(all.prefix(Self.limit))
                let hidden = all.count - shown.count
                HStack(alignment: .firstTextBaseline, spacing: Space.xs) {
                    Self.list(shown)
                        .font(Typography.label)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                    if hidden > 0 {
                        Button("+\(hidden) more") { expanded = true }
                            .buttonStyle(.link)
                            .font(Typography.label)
                    }
                }
            }
        case let reading?:
            Text(reading.problemLine ?? "")
                .font(Typography.label)
                .foregroundStyle(.secondary)
        }
    }

    private static func list(_ names: [(String, Bool)]) -> Text {
        var text = Text("")
        for (index, (name, connected)) in names.enumerated() {
            let separator = index == names.count - 1 ? "" : ", "
            let piece = connected
                ? Text(name + separator).foregroundStyle(.primary)
                : Text(name + " (reconnect)" + separator).foregroundStyle(.tertiary)
            text = text + piece
        }
        return text
    }
}

@MainActor
@Observable
final class ConnectedApps {
    static let shared = ConnectedApps()

    // MARK: Page state

    private(set) var missing: Set<HarnessID> = []
    private(set) var hasLooked = false
    private(set) var reports: [HarnessID: ConnectedAppsListing.Report] = [:]
    private(set) var fileEntries: [HarnessID: [ConnectedAppsListing.Entry]] = [:]
    /// One in-flight check per harness, however often the page opens.
    private(set) var running: Set<HarnessID> = []
    private(set) var failures: [HarnessID: String] = [:]
    @ObservationIgnored private var looking = false
    private(set) var composioURLNames: Set<String> = []
    /// Read once per launch; a failed read is retried next time a Composio server shows.
    private(set) var composio: ComposioToolkits.Reading?
    @ObservationIgnored private var composioLoading = false

    init() {
        reports = Self.loadCache()
    }

    // MARK: Board state

    private struct BoardKey: Hashable, Sendable {
        let harness: HarnessID
        let cwd: String
    }
    @ObservationIgnored private var boardEntries: [BoardKey: [ConnectedAppsListing.Entry]] = [:]
    @ObservationIgnored private var boardChecks: Set<BoardKey> = []

    /// No CLI runs here: `claude mcp list` starts every server, and local ones make macOS prompt on every launch and board switch.
    func refreshBoard(harness: HarnessID, cwd: String) {
        let key = BoardKey(harness: harness, cwd: Self.folder(cwd))
        guard boardChecks.insert(key).inserted else { return }
        Task {
            let files = await Task.detached(priority: .utility) {
                ConnectedAppsListing.fileEntries(for: harness, cwd: key.cwd)
            }.value
            boardEntries[key] = files
            boardChecks.remove(key)
        }
    }

    /// Never the home folder.
    private nonisolated static func folder(_ cwd: String) -> String {
        cwd.isEmpty ? SupportDirectories.defaultWorkspaceDirectory.path : cwd
    }

    func boardServerNames(harness: HarnessID, cwd: String) -> [String] {
        let key = BoardKey(harness: harness, cwd: Self.folder(cwd))
        if boardEntries[key] == nil {
            // Local config IO only, so immediate Talk includes configured servers; never wait for CLI discovery here.
            boardEntries[key] = ConnectedAppsListing.fileEntries(for: harness, cwd: key.cwd)
        }
        return (boardEntries[key] ?? []).map(\.name)
    }

    nonisolated static let checkLabel = "connected-apps-check"

    /// `claude mcp list` can take about 26 s.
    private nonisolated static let timeout: TimeInterval = 60

    // MARK: Composio

    /// Logs names and counts only, never account ids or aliases.
    func loadComposio() async {
        if case .toolkits? = composio { return }
        guard !composioLoading else { return }
        composioLoading = true
        defer { composioLoading = false }
        let started = Date()
        let reading = await ComposioToolkits.read()
        composio = reading
        let seconds = String(format: "%.1f", Date().timeIntervalSince(started))
        switch reading {
        case let .toolkits(connected, stale):
            AppModel.trace("settings: composio → \(connected.count) apps connected, "
                           + "\(stale.count) need reconnecting in \(seconds) s")
        default:
            AppModel.trace("settings: composio → \(reading.problemLine ?? "") after \(seconds) s")
        }
    }

    // MARK: Checking

    func loadNames() {
        guard !looking else { return }
        looking = true
        Task {
            let home = NSHomeDirectory()
            let folder = Self.checkDirectory().path
            let scan = await withCheckedContinuation { continuation in
                DispatchQueue.global(qos: .utility).async {
                    let registry = HarnessRegistry.builtIn
                    let found: [(HarnessID, String?, [ConnectedAppsListing.Entry])] = registry.ids.map { id in
                        let path = registry.adapter(for: id)?.executablePath()
                        let files = path == nil ? [] : ConnectedAppsListing.fileEntries(for: id, cwd: folder, home: home)
                        return (id, path, files)
                    }
                    continuation.resume(returning: (found, ComposioToolkits.serverNamesWithComposioURL(cwd: folder, home: home)))
                }
            }
            let (found, composioNames) = scan
            composioURLNames = composioNames
            missing = Set(found.filter { $0.1 == nil }.map(\.0))
            for (id, path, files) in found {
                fileEntries[id] = files
                if let path { installedPaths[id] = path }
            }
            hasLooked = true
            looking = false
        }
    }

    @ObservationIgnored private var installedPaths: [HarnessID: String] = [:]

    func checkStatus() {
        let folder = Self.checkDirectory().path
        AppModel.trace("settings: connected apps check pressed, folder=\(folder)")
        for id in HarnessRegistry.builtIn.ids {
            guard let path = installedPaths[id], !running.contains(id),
                  ConnectedAppsListing.probe(for: id) != .none else { continue }
            check(id, path: path, folder: folder)
        }
    }

    /// Never the home folder: a server that lists its folder would read Desktop, Documents and Downloads.
    nonisolated static func checkDirectory() -> URL {
        let url = SupportDirectories.defaultWorkspaceDirectory
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func check(_ id: HarnessID, path: String, folder: String) {
        running.insert(id)
        Task {
            let started = Date()
            let result = await withCheckedContinuation { continuation in
                DispatchQueue.global(qos: .utility).async {
                    continuation.resume(returning: ConnectedAppsProbe.perform(
                        id, executable: path, home: folder, timeout: Self.timeout))
                }
            }
            let seconds = String(format: "%.1f", Date().timeIntervalSince(started))
            switch result {
            case let .success(report):
                reports[id] = report
                failures[id] = nil
                Self.saveCache(reports)
                let tools = report.entries.reduce(0) { $0 + ($1.tools?.count ?? 0) }
                AppModel.trace("settings: connected apps \(id.rawValue) → \(report.entries.count) servers, "
                               + "\(tools) tools in \(seconds) s")
            case let .failure(failure):
                failures[id] = failure.message
                AppModel.trace("settings: connected apps \(id.rawValue) → \(failure.message) after \(seconds) s")
            }
            running.remove(id)
        }
    }

    // MARK: Cache

    private nonisolated static var cacheURL: URL {
        SupportDirectories.supportDirectory.appendingPathComponent("connected-apps.json")
    }

    private static func loadCache() -> [HarnessID: ConnectedAppsListing.Report] {
        guard let data = try? Data(contentsOf: cacheURL) else { return [:] }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let stored = try? decoder.decode([String: ConnectedAppsListing.Report].self, from: data) else {
            return [:]
        }
        var reports: [HarnessID: ConnectedAppsListing.Report] = [:]
        for (key, report) in stored { reports[HarnessID(rawValue: key)] = report }
        return reports
    }

    private static func saveCache(_ reports: [HarnessID: ConnectedAppsListing.Report]) {
        var stored: [String: ConnectedAppsListing.Report] = [:]
        for (id, report) in reports { stored[id.rawValue] = report }
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        guard let data = try? encoder.encode(stored) else { return }
        try? FileManager.default.createDirectory(at: SupportDirectories.supportDirectory,
                                                 withIntermediateDirectories: true)
        try? data.write(to: cacheURL, options: .atomic)
    }
}

/// Blocking: call it off the main thread.
enum ConnectedAppsProbe {
    typealias Failure = ConnectedAppsListing.CheckFailure

    nonisolated static func perform(_ id: HarnessID, executable: String, home: String,
                                    timeout: TimeInterval) -> Result<ConnectedAppsListing.Report, Failure> {
        switch ConnectedAppsListing.probe(for: id) {
        case .claudeInit:
            let found = Box<[ConnectedAppsListing.Entry]>()
            let end = converse(executable: executable, arguments: ConnectedAppsListing.claudeProbeArguments,
                               opening: [], timeout: timeout, currentDirectory: home) { line in
                guard let entries = ConnectedAppsListing.parseClaudeInit(line) else { return .more }
                found.value = entries
                return .stop
            }
            if let entries = found.value { return .success(report(entries, tools: true)) }
            return .failure(failure(end))

        case .codexAppServer:
            let found = Box<[ConnectedAppsListing.Entry]>()
            let failed = Box<String>()
            let conversation = ConnectedAppsListing.CodexStatusConversation()
            let opening = conversation.opening()
            let state = Box<ConnectedAppsListing.CodexStatusConversation>()
            state.value = conversation
            let end = converse(executable: executable,
                               arguments: ConnectedAppsListing.CodexStatusConversation.arguments,
                               opening: opening, timeout: timeout, currentDirectory: home) { line in
                guard var current = state.value else { return .stop }
                let step = current.receive(line)
                state.value = current
                switch step {
                case .wait: return .more
                case let .send(lines): return .send(lines)
                case let .finished(entries):
                    found.value = entries
                    return .stop
                case let .failed(message):
                    failed.value = message
                    return .stop
                }
            }
            if let entries = found.value { return .success(report(entries, tools: true)) }
            if let message = failed.value { return .failure(Failure(message)) }
            return .failure(failure(end))

        case .cursorListTools:
            let run = HarnessModelLists.run(executable: executable, arguments: ConnectedAppsListing.cursorListArguments,
                                            timeout: timeout, currentDirectory: home)
            guard case let .exited(status, output) = run else { return .failure(failure(run)) }
            guard status == 0 else { return .failure(Failure("The check exited with status \(status).")) }
            guard let servers = ConnectedAppsListing.parseCursorMCPList(output) else {
                return .failure(Failure("The check printed nothing Bicycle could read."))
            }
            // Only servers Cursor already loaded: Canvas does not start one the person has not approved.
            let entries = servers.map { server -> ConnectedAppsListing.Entry in
                guard server.status == .connected else { return server }
                let listed = HarnessModelLists.run(
                    executable: executable, arguments: ConnectedAppsListing.cursorListToolsArguments(server.name),
                    timeout: timeout, currentDirectory: home)
                guard case let .exited(0, toolOutput) = listed,
                      let tools = ConnectedAppsListing.parseCursorListTools(toolOutput) else { return server }
                return .init(name: server.name, status: server.status, tools: tools)
            }
            return .success(report(entries, tools: true))

        case let .listCommand(arguments):
            let run = HarnessModelLists.run(executable: executable, arguments: arguments,
                                            timeout: timeout, currentDirectory: home)
            switch ConnectedAppsListing.interpret(id, run: run) {
            case let .success(entries): return .success(report(entries, tools: false))
            case let .failure(failure): return .failure(failure)
            }

        case .none:
            return .failure(Failure("This agent has no command that lists its servers."))
        }
    }

    private nonisolated static func report(_ entries: [ConnectedAppsListing.Entry],
                                           tools: Bool) -> ConnectedAppsListing.Report {
        .init(entries: entries, checkedAt: Date(), reportsTools: tools)
    }

    private nonisolated static func failure(_ end: ConverseEnd) -> Failure {
        switch end {
        case .notInstalled: Failure("The check could not start.")
        case .timedOut: Failure("The check did not finish in time.")
        case .stopped: Failure("The check printed nothing Bicycle could read.")
        case let .exited(status): Failure("The check exited with status \(status) before it reported.")
        }
    }

    private nonisolated static func failure(_ run: HarnessModelListing.Run) -> Failure {
        switch run {
        case .notInstalled: Failure("The check could not start.")
        case .timedOut: Failure("The check did not finish in time.")
        case let .exited(status, _): Failure("The check exited with status \(status).")
        }
    }

    // MARK: - A line-by-line conversation with a CLI

    enum Reply: Sendable {
        case more
        case send([String])
        case stop
    }

    enum ConverseEnd: Sendable, Equatable {
        case notInstalled
        case timedOut
        case stopped
        case exited(Int32)
    }

    final class Box<Value>: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: Value?
        var value: Value? {
            get { lock.withLock { stored } }
            set { lock.withLock { stored = newValue } }
        }
    }

    /// Blocking. Stops the process before returning.
    nonisolated static func converse(executable: String, arguments: [String], opening: [String],
                                     timeout: TimeInterval, currentDirectory: String,
                                     handle: @escaping @Sendable (String) -> Reply) -> ConverseEnd {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.currentDirectoryURL = URL(fileURLWithPath: currentDirectory, isDirectory: true)
        process.environment = HarnessModelLists.environment(for: executable)
        SpawnLog.note(label: "connected-apps-converse", binary: executable, args: arguments,
                      directory: currentDirectory)
        let output = Pipe()
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        let input: Pipe? = opening.isEmpty ? nil : Pipe()
        if let input {
            process.standardInput = input
            // A write after the CLI exits must not raise SIGPIPE, which would end Canvas.
            var noSigPipe: Int32 = 1
            _ = fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, &noSigPipe)
        } else {
            process.standardInput = FileHandle.nullDevice
        }
        let exited = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in exited.signal() }
        do {
            try process.run()
        } catch {
            return .notInstalled
        }
        // On the ledger so the privacy-prompt watcher can name this check.
        let childPID = process.processIdentifier
        ChildProcessLedger.record(pid: childPID, leadsGroup: false, label: ConnectedApps.checkLabel)
        defer { ChildProcessLedger.remove(pid: childPID) }
        let writer = input?.fileHandleForWriting
        @Sendable func write(_ lines: [String]) {
            for line in lines { try? writer?.write(contentsOf: Data((line + "\n").utf8)) }
        }
        write(opening)

        let stopped = Box<Bool>()
        let done = DispatchSemaphore(value: 0)
        let reader = output.fileHandleForReading
        DispatchQueue.global(qos: .utility).async {
            var buffer = Data()
            reading: while true {
                let chunk = reader.availableData
                if chunk.isEmpty { break }
                buffer.append(chunk)
                while let newline = buffer.firstIndex(of: 0x0A) {
                    let line = String(decoding: buffer[buffer.startIndex..<newline], as: UTF8.self)
                    buffer.removeSubrange(buffer.startIndex...newline)
                    switch handle(line) {
                    case .more: break
                    case let .send(lines): write(lines)
                    case .stop:
                        stopped.value = true
                        break reading
                    }
                }
            }
            done.signal()
        }
        let finished = done.wait(timeout: .now() + timeout)
        if process.isRunning { process.terminate() }
        try? writer?.close()
        // A CLI that ignores SIGTERM is not waited on.
        if exited.wait(timeout: .now() + 2) == .timedOut, process.isRunning {
            kill(process.processIdentifier, SIGKILL)
        }
        if finished == .timedOut { return .timedOut }
        if stopped.value == true { return .stopped }
        return .exited(process.isRunning ? -1 : process.terminationStatus)
    }
}
