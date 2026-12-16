import Foundation
import Testing
@testable import Base
@testable import Work

// VOI-88: a Codex run publishes no Stop event and writes no transcript
// Canvas can read, so "what did it change?" cannot be answered by reading
// back what the agent said it did. It is answered by looking at the working
// tree before and after — evidence Canvas gathers itself, which is a
// stronger claim than a citation the model chose.

@Suite("WorkTreeSnapshot — what the run actually changed")
struct WorkTreeSnapshotTests {

    private func snapshot(status: String, diffStat: String = "", head: String = "abc123") -> WorkTreeSnapshot {
        WorkTreeSnapshot(status: status, diffStat: diffStat, head: head)
    }

    // MARK: - Differencing

    @Test("a file that appeared during the run is named, with what happened to it")
    func newPathsAreNamed() {
        let before = snapshot(status: "")
        let after = snapshot(status: "?? hello.txt\n M Sources/App/main.swift\n")
        #expect(WorkTreeSnapshot.changes(from: before, to: after) == [
            "Added hello.txt",
            "Modified Sources/App/main.swift",
        ])
    }

    @Test("a file that was already dirty before the run is not claimed as this run's work")
    func preexistingDirtIsNotClaimed() {
        // The board's tree is whatever the person left it as. Reporting their
        // uncommitted edits as the agent's output is the fastest way to make
        // the Changed section untrustworthy.
        let before = snapshot(status: " M Sources/App/main.swift\n")
        let after = snapshot(status: " M Sources/App/main.swift\n?? notes.md\n")
        #expect(WorkTreeSnapshot.changes(from: before, to: after) == ["Added notes.md"])
    }

    @Test("a file whose status changed during the run is this run's work")
    func changedStatusCounts() {
        let before = snapshot(status: "?? draft.swift\n")
        let after = snapshot(status: "A  draft.swift\n")
        #expect(WorkTreeSnapshot.changes(from: before, to: after) == ["Added draft.swift"])
    }

    @Test("a deletion is named as a deletion")
    func deletions() {
        let after = snapshot(status: " D old.txt\nR  a.txt -> b.txt\n")
        #expect(WorkTreeSnapshot.changes(from: snapshot(status: ""), to: after) == [
            "Deleted old.txt",
            "Renamed a.txt -> b.txt",
        ])
    }

    /// A brief can legitimately say "and commit it", which leaves the tree
    /// clean and the porcelain diff empty — the work is real and entirely
    /// invisible to a status comparison. HEAD moving is the only evidence
    /// left, so it is carried.
    @Test("work that ended in a commit is still reported, even though the tree came back clean")
    func commitsAreEvidence() {
        let before = snapshot(status: " M a.swift\n", head: "aaa")
        let after = snapshot(status: "", head: "bbb")
        #expect(WorkTreeSnapshot.changes(from: before, to: after) == ["Committed — HEAD moved from aaa to bbb"])
    }

    @Test("a run that changed nothing says so plainly, never as an empty list")
    func nothingChanged() {
        let same = snapshot(status: " M a.swift\n")
        let changes = WorkTreeSnapshot.changes(from: same, to: same)
        // `Digest.reportsNoChanges` reads the FIRST WORD of each entry, and
        // the extraction contract forbids an empty array — a hand-built
        // digest has to honour both.
        #expect(changes.count == 1)
        #expect(Digest.statesNothing(changes[0]), "an empty Changed section reads as a bug, not as 'nothing'")
    }

    @Test("a very wide change names some files and counts the rest")
    func wideChangesAreCapped() {
        let after = snapshot(status: (1...40).map { "?? f\($0).txt" }.joined(separator: "\n") + "\n")
        let changes = WorkTreeSnapshot.changes(from: snapshot(status: ""), to: after)
        #expect(changes.count == WorkTreeSnapshot.maxNamedChanges + 1)
        #expect(changes.last == "…and 20 more files")
    }

    // MARK: - Verification

    @Test("the verification line is git's own summary, not a sentence anyone wrote")
    func verificationIsGitsOwnWords() {
        let after = snapshot(status: "?? a.txt\n",
                             diffStat: " Sources/App/main.swift | 4 ++--\n 1 file changed, 2 insertions(+), 2 deletions(-)\n")
        let line = WorkTreeSnapshot.verification(from: snapshot(status: ""), to: after)
        #expect(line.contains("1 file changed, 2 insertions(+), 2 deletions(-)"))
    }

    @Test("a clean tree's verification says the tree is unchanged rather than nothing at all")
    func verificationWhenClean() {
        let line = WorkTreeSnapshot.verification(from: snapshot(status: ""), to: snapshot(status: ""))
        #expect(!line.isEmpty)
        #expect(line.lowercased().contains("unchanged"))
    }

    // MARK: - Capture, against a real repository

    @Test("capture reads a real working tree, and sees a file that was not there before")
    func captureAgainstRealGit() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("worktree-snapshot-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        func git(_ args: [String]) throws {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
            process.arguments = args
            process.currentDirectoryURL = dir
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            try process.run()
            process.waitUntilExit()
        }
        try git(["init", "-q"])
        try git(["config", "user.email", "a@b.c"])
        try git(["config", "user.name", "test"])
        try "seed\n".write(to: dir.appendingPathComponent("README.md"), atomically: true, encoding: .utf8)
        try git(["add", "-A"])
        try git(["commit", "-qm", "seed"])

        let before = WorkTreeSnapshot.capture(cwd: dir.path)
        try "hi\n".write(to: dir.appendingPathComponent("hello.txt"), atomically: true, encoding: .utf8)
        let after = WorkTreeSnapshot.capture(cwd: dir.path)

        #expect(!before.head.isEmpty, "a repo with a commit has a HEAD")
        #expect(WorkTreeSnapshot.changes(from: before, to: after) == ["Added hello.txt"])
    }

    @Test("a directory that is not a repository is not a failure — there is simply no evidence")
    func captureOutsideAGitRepo() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("worktree-nogit-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let snapshot = WorkTreeSnapshot.capture(cwd: dir.path)
        #expect(snapshot.status.isEmpty)
        #expect(snapshot.head.isEmpty)
        // And it must still difference cleanly against itself rather than
        // producing a spurious "changed" claim.
        #expect(Digest.statesNothing(WorkTreeSnapshot.changes(from: snapshot, to: snapshot)[0]))
    }
}
