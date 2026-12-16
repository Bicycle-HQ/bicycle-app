import Foundation

public enum ServeLaunch: Sendable, Equatable {
    case argv(executable: URL, arguments: [String])
    /// Run as `$SHELL -lc <command>`, falling back to /bin/zsh.
    case shell(String)
    case staticRoot(URL)
}

public protocol ServedUnit: AnyObject, Sendable {
    var isAlive: Bool { get }
    func stop()
}
