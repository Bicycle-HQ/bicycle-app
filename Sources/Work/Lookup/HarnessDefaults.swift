import Base
import Foundation

/// The model and effort a harness uses when Bicycle passes no flag, read from its own config. Display
/// only.
public enum HarnessDefaults {
    public static func read(_ harness: HarnessID,
                            environment: [String: String] = ProcessInfo.processInfo.environment,
                            home: URL = FileManager.default.homeDirectoryForCurrentUser)
        -> (model: String?, effort: String?) {
        switch harness {
        case .claude:
            let dir = environment["CLAUDE_CONFIG_DIR"].map { URL(fileURLWithPath: $0) }
                ?? home.appendingPathComponent(".claude")
            let settings = (try? Data(contentsOf: dir.appendingPathComponent("settings.json")))
                .flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } ?? [:]
            return (nonEmpty(environment["ANTHROPIC_MODEL"]) ?? nonEmpty(settings["model"] as? String),
                    nonEmpty(environment["CLAUDE_CODE_EFFORT_LEVEL"]) ?? nonEmpty(settings["effortLevel"] as? String))
        case .codex:
            let dir = environment["CODEX_HOME"].map { URL(fileURLWithPath: $0) }
                ?? home.appendingPathComponent(".codex")
            guard let text = try? String(contentsOf: dir.appendingPathComponent("config.toml"), encoding: .utf8)
            else { return (nil, nil) }
            let top = topLevelTOML(text)
            return (top["model"], top["model_reasoning_effort"])
        default:
            return (nil, nil)
        }
    }

    static func topLevelTOML(_ text: String) -> [String: String] {
        var values: [String: String] = [:]
        for raw in text.split(whereSeparator: \.isNewline) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("[") { break }
            guard !line.hasPrefix("#"), let eq = line.firstIndex(of: "=") else { continue }
            let key = line[..<eq].trimmingCharacters(in: .whitespaces)
            var value = line[line.index(after: eq)...].trimmingCharacters(in: .whitespaces)
            guard value.hasPrefix("\""), let close = value.dropFirst().firstIndex(of: "\"") else { continue }
            value = String(value[value.index(after: value.startIndex)..<close])
            if !value.isEmpty { values[key] = value }
        }
        return values
    }

    private static func nonEmpty(_ s: String?) -> String? {
        guard let s, !s.trimmingCharacters(in: .whitespaces).isEmpty else { return nil }
        return s
    }
}
