import Base
import Runtime
import Work
import Darwin
import Foundation

/// One notice per board per folder per run; Bicycle's own requests are never announced. Nothing blocks the main actor.
@MainActor
final class PrivacyPromptNotices {
    static let shared = PrivacyPromptNotices()

    private var post: ((UUID?, String) -> Void)?
    private var announced: Set<String> = []
    private let tail = GuardLogTail()
    private let watcher = TCCRequestWatcher()

    func start(post: @escaping (UUID?, String) -> Void) {
        guard self.post == nil else { return }
        self.post = post
        tail.start { [weak self] event in
            Task { @MainActor in self?.guardEvent(event) }
        }
        watcher.onRequest = { [weak self] request in
            Task { @MainActor in self?.tccRequest(request) }
        }
        ChildProcessLedger.onCountChanged = { [watcher] count in watcher.childrenChanged(count) }
    }

    // MARK: The guard's log

    struct GuardEvent: Sendable {
        var agent: String
        var board: UUID?
        var folder: String
        var blocked: Bool
    }

    private func guardEvent(_ event: GuardEvent) {
        let key = "guard|\(event.board?.uuidString ?? event.agent)|\(event.folder)"
        guard announced.insert(key).inserted else { return }
        let who = Self.runName(event.agent)
        let place = event.board == nil ? "A background \(who.lowercased())" : "The \(who) on this board"
        let what = Self.folderWords(event.folder)
        let text: String
        if event.blocked {
            text = "\(place) tried to search \(what). Bicycle stopped that one step so macOS would not ask for "
                + "access, and the run goes on without it. To work there, choose a project folder inside it."
        } else {
            text = "\(place) searched \(what). macOS may ask Bicycle for access. Bicycle itself does not need it, "
                + "so you can choose Don't Allow."
        }
        Trace.line("privacy notice guard agent=\(event.agent) folder=\(event.folder) blocked=\(event.blocked)")
        post?(event.board, text)
    }

    nonisolated static func runName(_ agent: String) -> String {
        switch agent {
        case "look-up": "look-up"
        case "agent run": "agent run"
        case "codex look-up": "Codex look-up"
        case "codex agent run": "Codex agent run"
        case ArchivistAgentCLI.label: "knowledge base reader"
        case "": "agent run"
        default: agent
        }
    }

    nonisolated static func folderWords(_ folder: String) -> String {
        switch folder {
        case "home": "your home folder"
        case "disk": "the whole disk"
        case "iCloud Drive": "your iCloud Drive"
        default: "your \(folder) folder"
        }
    }

    // MARK: macOS's privacy log

    private func tccRequest(_ request: TCCRequestWatcher.Request) {
        let key = "tcc|\(request.label ?? "")|\(request.service)"
        guard announced.insert(key).inserted else { return }
        let thing = Self.serviceWords(request.service)
        let during = Self.taskWords(request.label)
        let text = "macOS is asking Bicycle for \(thing) because \(Self.programWords(request.binary)) "
            + "touched it during \(during). Bicycle itself does not need it, so you can choose Don't Allow."
        Trace.line("privacy notice tcc service=\(request.service) label=\(request.label ?? "none") "
                   + "binary=\((request.binary as NSString).lastPathComponent)")
        post?(nil, text)
    }

    nonisolated static func serviceWords(_ service: String) -> String {
        switch service {
        case "kTCCServiceSystemPolicyDesktopFolder": "your Desktop folder"
        case "kTCCServiceSystemPolicyDocumentsFolder": "your Documents folder"
        case "kTCCServiceSystemPolicyDownloadsFolder": "your Downloads folder"
        case "kTCCServiceSystemPolicyRemovableVolumes": "removable drives"
        case "kTCCServiceSystemPolicyNetworkVolumes": "network drives"
        case "kTCCServiceFileProviderDomain", "kTCCServiceFileProviderPresence": "iCloud Drive"
        case "kTCCServiceMediaLibrary": "Apple Music and your media library"
        case "kTCCServicePhotos", "kTCCServicePhotosAdd": "your Photos library"
        case "kTCCServiceAddressBook": "your contacts"
        case "kTCCServiceCalendar": "your calendars"
        case "kTCCServiceReminders": "your reminders"
        case "kTCCServiceSystemPolicyAllFiles": "all your files"
        default: service.replacingOccurrences(of: "kTCCService", with: "")
        }
    }

    nonisolated static func programWords(_ binary: String) -> String {
        let name = (binary as NSString).lastPathComponent
        switch name {
        case "claude": return "claude"
        case "codex": return "codex"
        case "": return "a program it started"
        default: return "\(name), which one of its agents or connected apps started,"
        }
    }

    nonisolated static func taskWords(_ label: String?) -> String {
        switch label {
        case ProcessRunner.lookupLabel?: "a look-up or agent run"
        case ConnectedApps.checkLabel?: "the Connected apps check"
        case "agent-cli"?: "an agent check in Settings"
        case ArchivistAgentCLI.label?: "the knowledge base reader"
        case "canvas-video"?: "the video worker"
        case "composio"?: "the Composio check"
        case let other?: "a background task (\(other))"
        case nil: "a background task"
        }
    }
}

private final class GuardLogTail: @unchecked Sendable {
    private let queue = DispatchQueue(label: "privacy-guard-log", qos: .utility)
    private var offset: UInt64 = 0
    private var timer: DispatchSourceTimer?

    func start(_ handle: @escaping @Sendable (PrivacyPromptNotices.GuardEvent) -> Void) {
        queue.async { [self] in
            let url = PrivacyGuard.logURL
            offset = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? UInt64) ?? 0
            let timer = DispatchSource.makeTimerSource(queue: queue)
            timer.schedule(deadline: .now() + 2, repeating: 2, leeway: .seconds(1))
            timer.setEventHandler { [weak self] in self?.read(url, handle) }
            timer.resume()
            self.timer = timer
        }
    }

    private func read(_ url: URL, _ handle: (PrivacyPromptNotices.GuardEvent) -> Void) {
        guard let size = try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? UInt64 else { return }
        if size < offset { offset = 0 }
        guard size > offset, let file = try? FileHandle(forReadingFrom: url) else { return }
        defer { try? file.close() }
        try? file.seek(toOffset: offset)
        let data = (try? file.readToEnd()) ?? Data()
        // Only whole lines; a line still being written is read next time.
        guard let last = data.lastIndex(of: 0x0A) else { return }
        offset += UInt64(data.distance(from: data.startIndex, to: last) + 1)
        for line in data[data.startIndex...last].split(separator: 0x0A) {
            guard let object = try? JSONSerialization.jsonObject(with: Data(line)) as? [String: Any] else { continue }
            handle(.init(agent: object["agent"] as? String ?? "",
                         board: (object["board"] as? String).flatMap(UUID.init(uuidString:)),
                         folder: object["folder"] as? String ?? "",
                         blocked: object["blocked"] as? Bool ?? true))
        }
    }
}

/// Run only while Bicycle has a child process. Best effort: not retried after a failure this run.
final class TCCRequestWatcher: @unchecked Sendable {
    struct Request: Sendable {
        var service: String
        var label: String?
        var binary: String
    }

    var onRequest: (@Sendable (Request) -> Void)?

    private let queue = DispatchQueue(label: "tcc-request-watcher", qos: .utility)
    private var process: Process?
    private var stopWork: DispatchWorkItem?
    private var disabled = false
    private var contexts: [String: (service: String, preflight: Bool)] = [:]

    static let ownServices: Set<String> = [
        "kTCCServiceMicrophone", "kTCCServiceScreenCapture", "kTCCServiceListenEvent",
        "kTCCServicePostEvent", "kTCCServiceAccessibility", "kTCCServiceCamera",
        "kTCCServiceSpeechRecognition", "kTCCServiceAppleEvents",
    ]

    func childrenChanged(_ count: Int) {
        queue.async { [self] in
            if count > 0 {
                stopWork?.cancel(); stopWork = nil
                startIfNeeded()
            } else if process != nil, stopWork == nil {
                // A request can land just after the child that caused it exits.
                let work = DispatchWorkItem { [weak self] in self?.stop() }
                stopWork = work
                queue.asyncAfter(deadline: .now() + 5, execute: work)
            }
        }
    }

    private func startIfNeeded() {
        guard process == nil, !disabled else { return }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/log")
        process.arguments = ["stream", "--style", "ndjson", "--predicate",
                             #"subsystem == "com.apple.TCC" AND eventMessage CONTAINS "AUTHREQ""#]
        let output = Pipe()
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        process.terminationHandler = { [weak self] ended in
            self?.queue.async {
                guard let self, self.process === ended else { return }
                self.process = nil
                if ended.terminationReason == .exit {
                    self.disabled = true
                    Trace.line("privacy watcher: log stream exited with status \(ended.terminationStatus); off for this run")
                }
            }
        }
        do { try process.run() } catch {
            disabled = true
            Trace.line("privacy watcher: log stream did not start (\(error.localizedDescription)); off for this run")
            return
        }
        self.process = process
        let reader = output.fileHandleForReading
        DispatchQueue.global(qos: .utility).async { [weak self] in
            var buffer = Data()
            while true {
                let chunk = reader.availableData
                if chunk.isEmpty { break }
                buffer.append(chunk)
                while let newline = buffer.firstIndex(of: 0x0A) {
                    let line = buffer[buffer.startIndex..<newline]
                    buffer.removeSubrange(buffer.startIndex...newline)
                    let text = String(decoding: line, as: UTF8.self)
                    self?.queue.async { self?.handle(text) }
                }
            }
        }
    }

    private func stop() {
        stopWork = nil
        process?.terminate()
        process = nil
        contexts.removeAll()
    }

    private func handle(_ line: String) {
        guard let object = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
              let message = object["eventMessage"] as? String,
              let msgID = Self.capture(#"msgID=([^,\s]+)"#, in: message) else { return }
        if message.hasPrefix("AUTHREQ_CTX") {
            guard let service = Self.capture(#"service=(kTCCService\w+)"#, in: message) else { return }
            let preflight = Self.capture(#"preflight=(\w+)"#, in: message) == "yes"
            contexts[msgID] = (service, preflight)
            if contexts.count > 200 { contexts.removeAll() }
            return
        }
        guard message.hasPrefix("AUTHREQ_ATTRIBUTION"), let context = contexts.removeValue(forKey: msgID),
              !context.preflight, !Self.ownServices.contains(context.service) else { return }
        let me = getpid()
        let accessing = Self.capture(#"accessing=\{TCCDProcess: [^}]*?pid=(\d+)"#, in: message).flatMap { Int32($0) }
        let responsible = Self.capture(#"responsible=\{TCCDProcess: [^}]*?pid=(\d+)"#, in: message).flatMap { Int32($0) }
        guard let pid = accessing ?? responsible, pid != me else { return }
        let labels = ChildProcessLedger.liveLabels()
        var label: String?
        var current = pid
        var ours = responsible == me
        for _ in 0..<32 {
            if label == nil, let found = labels[current] { label = found }
            if current == me { ours = true; break }
            guard let parent = ChildProcessLedger.parent(of: current), parent > 1, parent != current else { break }
            current = parent
        }
        guard ours else { return }
        let binary = Self.capture(#"accessing=\{TCCDProcess: [^}]*?binary_path=([^,}]+)"#, in: message)
            ?? ChildProcessLedger.executablePath(of: pid) ?? ""
        onRequest?(Request(service: context.service, label: label, binary: binary))
    }

    private static func capture(_ pattern: String, in text: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              match.numberOfRanges > 1, let range = Range(match.range(at: 1), in: text) else { return nil }
        return String(text[range]).trimmingCharacters(in: .whitespaces)
    }
}
