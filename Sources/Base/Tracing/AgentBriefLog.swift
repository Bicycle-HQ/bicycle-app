import Synchronization

/// With dev mode on, every brief an agent run receives is traced in full; off, only counts.
public enum AgentBriefLog {
    private static let on = Mutex(false)

    public static var full: Bool {
        get { on.withLock { $0 } }
        set { on.withLock { $0 = newValue } }
    }

    /// A header line, then the text between begin and end markers.
    public static func lines(run: String, task: String, kind: String, text: String) -> String {
        "agent brief run=\(run) task=\(task) kind=\(kind)\n"
            + "----- agent brief begin -----\n" + text + "\n----- agent brief end -----"
    }
}
