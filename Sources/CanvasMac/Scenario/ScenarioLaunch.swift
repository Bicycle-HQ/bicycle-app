#if DEBUG
import Base
import Foundation
import Runtime
import SettingsKit

/// Read with `JSONSerialization`, not `Decodable`, so steps carry any fields their handler reads.
struct ScenarioCase {
    struct Step {
        let index: Int
        let raw: [String: Any]

        var say: String? { raw["say"] as? String }
        var paste: String? { raw["paste"] as? String }
        var dropFile: String? { raw["drop_file"] as? String }
        var experiment: [String: Any]? { raw["experiment"] as? [String: Any] }
        var click: String? { raw["click"] as? String }
        var wait: String? { raw["wait"] as? String }
        var limit: TimeInterval { (raw["limit_s"] as? NSNumber)?.doubleValue ?? 60 }
        var idleSeconds: TimeInterval { (raw["idle_s"] as? NSNumber)?.doubleValue ?? 8 }
        var continueOnTimeout: Bool { (raw["continue_on_timeout"] as? Bool) ?? false }
        /// Said over whatever is playing. Without it, `say` first waits for Canvas to stop speaking.
        var interrupts: Bool { (raw["interrupt"] as? Bool) ?? false }
        var endTalk: Bool { (raw["end_talk"] as? Bool) ?? false }
        /// The person's patience: running out is a pass, not a timeout.
        var paceSeconds: TimeInterval? { (raw["pace_s"] as? NSNumber)?.doubleValue }
        var frame: Int? { (raw["frame"] as? NSNumber)?.intValue }
        var kind: String? { raw["kind"] as? String }

        var verb: String {
            if say != nil { return "say" }
            if paste != nil { return "paste" }
            if dropFile != nil { return "drop_file" }
            if click != nil { return "click" }
            if experiment != nil { return "experiment" }
            if endTalk { return "end_talk" }
            return "wait"
        }
        var hasInput: Bool { verb != "wait" }
    }

    enum Input: String { case text, audio }

    let id: String
    let pack: String
    let input: Input
    let boardFolder: String?
    /// A folder the board runs in as it is, never copied.
    let boardCwd: String?
    /// Earlier conversation the board starts with: `{"summary": String?, "turns": [{"speaker", "text"}]}`.
    let prelude: [String: Any]?
    let steps: [Step]
    let file: URL

    static func load(_ url: URL) throws -> ScenarioCase {
        let data = try Data(contentsOf: url)
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw ScenarioError("\(url.path): not a JSON object")
        }
        guard let id = object["id"] as? String, !id.isEmpty else {
            throw ScenarioError("\(url.path): missing \"id\"")
        }
        guard let rawSteps = object["steps"] as? [[String: Any]], !rawSteps.isEmpty else {
            throw ScenarioError("\(url.path): missing \"steps\"")
        }
        let inputName = (object["input"] as? String) ?? "text"
        guard let input = Input(rawValue: inputName) else {
            throw ScenarioError("\(url.path): input must be \"text\" or \"audio\", not \"\(inputName)\"")
        }
        let steps = rawSteps.enumerated().map { Step(index: $0.offset, raw: $0.element) }
        for step in steps where step.wait == nil && !step.hasInput {
            throw ScenarioError("\(url.path): step \(step.index + 1) neither acts nor waits")
        }
        return ScenarioCase(id: id, pack: (object["pack"] as? String) ?? "",
                            input: input, boardFolder: object["board_folder"] as? String,
                            boardCwd: object["board_cwd"] as? String,
                            prelude: object["prelude"] as? [String: Any],
                            steps: steps, file: url)
    }

    var scenariosRoot: URL {
        var directory = file.deletingLastPathComponent()
        while directory.path != "/" {
            if directory.lastPathComponent == "scenarios",
               directory.deletingLastPathComponent().lastPathComponent == "scripts" {
                return directory
            }
            directory = directory.deletingLastPathComponent()
        }
        return file.deletingLastPathComponent()
    }

    func resolve(_ path: String) -> URL {
        if path.hasPrefix("/") { return URL(fileURLWithPath: path) }
        if path.hasPrefix("~/") { return URL(fileURLWithPath: NSString(string: path).expandingTildeInPath) }
        let underRoot = scenariosRoot.appendingPathComponent(path)
        if FileManager.default.fileExists(atPath: underRoot.path) { return underRoot }
        return file.deletingLastPathComponent().appendingPathComponent(path)
    }
}

struct ScenarioError: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}

/// Read in `Entry.swift` before the app exists: the data folder must be redirected before the journal and settings open.
enum ScenarioLaunch {
    struct Configuration {
        let scenario: ScenarioCase
        let out: URL
        let runID: String
        let dataFolder: URL
        let boardFolder: URL
        let speakers: Bool
    }

    nonisolated(unsafe) private(set) static var current: Configuration?

    /// nil when there is no flag or the run is set up; an exit status when the run cannot start.
    static func configure(arguments: [String]) -> Int32? {
        guard let flag = arguments.firstIndex(of: "--scenario") else { return nil }
        func value(after index: Int) -> String? {
            arguments.indices.contains(index + 1) ? arguments[index + 1] : nil
        }
        guard let casePath = value(after: flag) else {
            FileHandle.standardError.write(Data("scenario: --scenario needs a case file\n".utf8))
            return 2
        }
        let caseURL = URL(fileURLWithPath: NSString(string: casePath).expandingTildeInPath).standardizedFileURL
        do {
            let scenario = try ScenarioCase.load(caseURL)
            let runID = "\(scenario.id)-\(Self.stamp())"
            let outPath = arguments.firstIndex(of: "--out").flatMap { value(after: $0) }
                ?? "scenario-runs/\(runID)"
            let out = URL(fileURLWithPath: NSString(string: outPath).expandingTildeInPath).standardizedFileURL
            let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            let dataFolder = support.appendingPathComponent("Canvas-scenarios", isDirectory: true)
                .appendingPathComponent(runID, isDirectory: true)
            let fileManager = FileManager.default
            try fileManager.createDirectory(at: out, withIntermediateDirectories: true)
            try fileManager.createDirectory(at: dataFolder, withIntermediateDirectories: true)

            // Copied: the run never writes the person's own settings.
            let personal = SupportDirectories.supportDirectory
            for name in ["settings.sqlite", "settings.sqlite-wal", "settings.sqlite-shm", ".env"] {
                let source = personal.appendingPathComponent(name)
                guard fileManager.fileExists(atPath: source.path) else { continue }
                try fileManager.copyItem(at: source, to: dataFolder.appendingPathComponent(name))
            }

            let boardFolder: URL
            if let cwd = scenario.boardCwd {
                boardFolder = scenario.resolve(cwd)
                guard fileManager.fileExists(atPath: boardFolder.path) else {
                    throw ScenarioError("board_cwd \(boardFolder.path) does not exist")
                }
            } else if let fixture = scenario.boardFolder {
                let source = scenario.resolve(fixture)
                guard fileManager.fileExists(atPath: source.path) else {
                    throw ScenarioError("board_folder \(source.path) does not exist")
                }
                boardFolder = dataFolder.appendingPathComponent("board", isDirectory: true)
                    .appendingPathComponent(source.lastPathComponent, isDirectory: true)
                try fileManager.createDirectory(at: boardFolder.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
                try fileManager.copyItem(at: source, to: boardFolder)
            } else {
                boardFolder = dataFolder.appendingPathComponent("workspace", isDirectory: true)
                try fileManager.createDirectory(at: boardFolder, withIntermediateDirectories: true)
            }

            SupportDirectories.supportOverride = dataFolder
            BicycleCloudVoice.catalogueDirectoryOverride = dataFolder
            // Test-only settings as "domain.key=value" pairs, comma-separated.
            if let raw = ProcessInfo.processInfo.environment["CANVAS_SCENARIO_SETTINGS"] {
                for pair in raw.split(separator: ",") {
                    let parts = pair.split(separator: "=", maxSplits: 1).map(String.init)
                    let name = parts.first?.split(separator: ".", maxSplits: 1).map(String.init) ?? []
                    guard parts.count == 2, name.count == 2,
                          let domain = SettingsDomain(rawValue: name[0]) else { continue }
                    try? AppSettings.shared.set(domain, name[1], parts[1])
                }
            }
            // Must be set before `Telemetry.shared` reads it.
            setenv("CANVAS_OTLP_ENDPOINT", "off", 1)
            setenv("CANVAS_MODEL_TRACE_DIR", dataFolder.appendingPathComponent("model-traces").path, 1)
            current = Configuration(scenario: scenario, out: out, runID: runID, dataFolder: dataFolder,
                                    boardFolder: boardFolder, speakers: arguments.contains("--speakers"))
            FileHandle.standardError.write(Data(
                "scenario: case \(scenario.id) input=\(scenario.input.rawValue) data=\(dataFolder.path) out=\(out.path)\n".utf8))
            return nil
        } catch {
            FileHandle.standardError.write(Data("scenario: cannot start: \(error)\n".utf8))
            return 2
        }
    }

    private static func stamp() -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        return formatter.string(from: Date())
    }
}
#endif
