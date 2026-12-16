import Foundation
import Synchronization

/// The git repository in a board's folder, for the `codebase` packs. Kept in memory only: cheap to re-read.
public struct CodebaseSource: Sendable, Equatable, Codable {
    /// Absolute.
    public var root: String
    public var name: String
    public var branch: String?
    /// Short sha of HEAD.
    public var head: String?
    /// `<root>/.entire` exists: the entire-graph code graph is installed.
    public var hasEntire: Bool

    public init(root: String, branch: String? = nil, head: String? = nil, hasEntire: Bool = false) {
        self.root = root
        self.name = URL(fileURLWithPath: root).lastPathComponent
        self.branch = branch
        self.head = head
        self.hasEntire = hasEntire
    }

    public var briefLine: String {
        var line = "Codebase \(name) at \(root)"
        if let branch { line += ", branch \(branch)" }
        if let head { line += " @ \(head)" }
        return line + ". Code graph: \(hasEntire ? "entire" : "none")."
    }

    public static func subjectKey(root: String) -> String { "codebase:" + root }
    public var subjectKey: String { Self.subjectKey(root: root) }
}

public final class CodebaseSourceStore: Sendable {
    public static let shared = CodebaseSourceStore()
    private let state = Mutex<[UUID: CodebaseSource]>([:])

    public init() {}

    public func codebase(board: UUID) -> CodebaseSource? { state.withLock { $0[board] } }

    /// `nil` for a folder that is not a git repo.
    public func set(_ source: CodebaseSource?, board: UUID) { state.withLock { $0[board] = source } }
}
