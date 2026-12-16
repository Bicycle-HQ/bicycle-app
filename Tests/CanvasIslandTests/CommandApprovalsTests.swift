import Foundation
import Testing
@testable import Base

/// A list the approvals load from and save to, standing in for UserDefaults.
private final class StoredList: @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [String] = []
    var value: [String] {
        get { lock.withLock { entries } }
        set { lock.withLock { entries = newValue } }
    }
}

@Suite("Command approvals")
struct CommandApprovalsTests {
    private func approvals(_ store: StoredList) -> CommandApprovals {
        CommandApprovals(load: { store.value }, save: { store.value = $0 })
    }

    @Test("a folder and command are unapproved until approved, and only that pair is approved")
    func approvalIsPerFolderAndCommand() {
        let store = StoredList()
        let approvals = approvals(store)
        let key = ServeKey(folder: "/work/site", command: "pnpm dev")
        #expect(!approvals.isApproved(key))
        approvals.approve(key)
        #expect(approvals.isApproved(key))
        #expect(!approvals.isApproved(ServeKey(folder: "/work/site", command: "pnpm storybook")))
        #expect(!approvals.isApproved(ServeKey(folder: "/work/other", command: "pnpm dev")))
    }

    @Test("a new instance loading the saved list keeps the approval")
    func approvalSurvivesReload() {
        let store = StoredList()
        let key = ServeKey(folder: "/work/site", command: "pnpm dev")
        approvals(store).approve(key)
        #expect(store.value == ["/work/site\u{0}pnpm dev"])
        #expect(approvals(store).isApproved(key))
    }
}
