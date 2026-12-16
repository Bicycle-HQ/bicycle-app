import Runtime
import KnowledgeBase
import Base
import Foundation

// MARK: - Harness model lists

public struct HarnessModelListing: Sendable, Equatable {
    public enum Format: Sendable, Equatable {
        case idPerLine
        case providerModelTable
    }

    public enum Run: Sendable, Equatable {
        case notInstalled
        case timedOut
        case exited(status: Int32, output: String)
    }

    public enum Outcome: Sendable, Equatable {
        case models([String])
        case unavailable(String)
    }

    public let harness: HarnessID
    public let displayName: String
    public let executable: String
    public let arguments: [String]
    public let format: Format

    public static let opencode = HarnessModelListing(
        harness: .opencode, displayName: "OpenCode", executable: "opencode", arguments: ["models"],
        format: .idPerLine)
    public static let pi = HarnessModelListing(
        harness: .pi, displayName: "Pi", executable: "pi", arguments: ["--list-models"],
        format: .providerModelTable)

    public static func forHarness(_ harness: HarnessID) -> HarnessModelListing? {
        [opencode, pi].first { $0.harness == harness }
    }

    public var commandLine: String { ([executable] + arguments).joined(separator: " ") }

    /// Skips anything not shaped like an id, so an error message parses to nothing.
    public func parse(_ output: String) -> [String] {
        var seen = Set<String>()
        var ids: [String] = []
        var inTable = false
        for rawLine in Self.strippingEscapes(output).split(whereSeparator: \.isNewline) {
            let columns = rawLine.split(whereSeparator: \.isWhitespace).map(String.init)
            let id: String?
            switch format {
            case .idPerLine:
                id = columns.count == 1 ? columns[0] : nil
            case .providerModelTable:
                if columns.count >= 2, columns[0].lowercased() == "provider", columns[1].lowercased() == "model" {
                    inTable = true
                    continue
                }
                id = inTable && columns.count >= 2 ? "\(columns[0])/\(columns[1])" : nil
            }
            guard let id, Self.looksLikeModelID(id), seen.insert(id).inserted else { continue }
            ids.append(id)
        }
        return ids
    }

    public func interpret(_ run: Run) -> Outcome {
        let prefix = "Couldn't list \(displayName) models: "
        switch run {
        case .notInstalled:
            return .unavailable(prefix + "\(executable) isn't installed.")
        case .timedOut:
            return .unavailable(prefix + "\(executable) didn't answer in time.")
        case let .exited(status, output):
            guard status == 0 else {
                return .unavailable(prefix + "\(commandLine) exited with status \(status).")
            }
            let ids = parse(output)
            return ids.isEmpty ? .unavailable(prefix + "\(commandLine) listed none.") : .models(ids)
        }
    }

    private static func looksLikeModelID(_ candidate: String) -> Bool {
        let parts = candidate.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count >= 2, parts.allSatisfy({ !$0.isEmpty }) else { return false }
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_./:@+"))
        return candidate.unicodeScalars.allSatisfy(allowed.contains)
    }

    static func strippingEscapes(_ text: String) -> String {
        text.replacingOccurrences(of: "\u{1B}\\[[0-9;?]*[A-Za-z]", with: "", options: .regularExpression)
    }
}
