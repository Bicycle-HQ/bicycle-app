import Foundation

/// Holds knowledge base runs until the launch cleanup (`KnowledgeBaseCleanup.runOnce`) ends.
public final class KnowledgeBaseMigrationGate: @unchecked Sendable {
    private let lock = NSLock()
    private var isOpen: Bool
    private var waiting: [@Sendable () -> Void] = []

    public init(open: Bool = false) { isOpen = open }

    public func after(_ body: @escaping @Sendable () -> Void) {
        lock.lock()
        if isOpen {
            lock.unlock()
            body()
            return
        }
        waiting.append(body)
        lock.unlock()
    }

    public func open() {
        lock.lock()
        guard !isOpen else { lock.unlock(); return }
        isOpen = true
        let bodies = waiting
        waiting = []
        lock.unlock()
        for body in bodies { body() }
    }
}
