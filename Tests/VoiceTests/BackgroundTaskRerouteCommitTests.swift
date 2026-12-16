import Foundation
import Testing
@testable import Work

@Suite("Background reroute commit policy")
struct BackgroundTaskRerouteCommitTests {
    private let oldID = UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
    private let newID = UUID(uuidString: "00000000-0000-0000-0000-000000000002")!

    @Test("a selected active run must still be active when route choice finishes")
    func staleActiveTarget() {
        let selected = BackgroundTaskRerouteCommit.Run(id: oldID, isTerminal: false)
        #expect(BackgroundTaskRerouteCommit.targetIsCurrent(
            selected: selected, current: selected, latestRunID: oldID))
        #expect(!BackgroundTaskRerouteCommit.targetIsCurrent(
            selected: selected,
            current: .init(id: oldID, isTerminal: true), latestRunID: oldID))
        #expect(!BackgroundTaskRerouteCommit.targetIsCurrent(
            selected: selected, current: nil, latestRunID: oldID))
    }

    @Test("replaying a completed run requires that it is still the latest task")
    func completedLatestChanged() {
        let selected = BackgroundTaskRerouteCommit.Run(id: oldID, isTerminal: true)
        #expect(BackgroundTaskRerouteCommit.targetIsCurrent(
            selected: selected, current: selected, latestRunID: oldID))
        #expect(!BackgroundTaskRerouteCommit.targetIsCurrent(
            selected: selected, current: selected, latestRunID: newID))
    }

    @Test("a deduplicated or missing launch cannot authorize cancellation")
    func duplicateLaunchRefused() {
        let old = BackgroundTaskRerouteCommit.Run(id: oldID, isTerminal: false)
        #expect(BackgroundTaskRerouteCommit.createdRunID(
            selectedRunID: oldID, returnedRunID: oldID, scopedRuns: [old]) == nil)
        #expect(BackgroundTaskRerouteCommit.createdRunID(
            selectedRunID: oldID, returnedRunID: newID, scopedRuns: [old]) == nil)
        #expect(BackgroundTaskRerouteCommit.createdRunID(
            selectedRunID: oldID, returnedRunID: newID,
            scopedRuns: [old, .init(id: newID, isTerminal: true)]) == nil)
    }

    @Test("only a distinct stored active run can replace the selected run")
    func distinctStoredReplacement() {
        let old = BackgroundTaskRerouteCommit.Run(id: oldID, isTerminal: false)
        let new = BackgroundTaskRerouteCommit.Run(id: newID, isTerminal: false)
        #expect(BackgroundTaskRerouteCommit.createdRunID(
            selectedRunID: oldID, returnedRunID: newID, scopedRuns: [old, new]) == newID)
    }
}
