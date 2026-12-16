import Foundation

/// Folder+command pairs the person allowed for served previews. Every pair is asked once, package.json scripts included.
public final class CommandApprovals: @unchecked Sendable {
    private let lock = Lock()
    private let save: @Sendable ([String]) -> Void
    private var entries: [String]

    public init(load: @escaping @Sendable () -> [String], save: @escaping @Sendable ([String]) -> Void) {
        self.entries = load()
        self.save = save
    }

    public func isApproved(_ key: ServeKey) -> Bool {
        lock.withLock { entries.contains(Self.entry(key)) }
    }

    public func approve(_ key: ServeKey) {
        let saved: [String]? = lock.withLock {
            let entry = Self.entry(key)
            guard !entries.contains(entry) else { return nil }
            entries.append(entry)
            return entries
        }
        if let saved { save(saved) }
    }

    /// A NUL cannot appear in a path, so it separates folder and command without ambiguity.
    private static func entry(_ key: ServeKey) -> String { key.folder + "\u{0}" + key.command }
}
