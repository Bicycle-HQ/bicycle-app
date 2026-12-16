import AppKit
import Base
import Foundation
import Runtime
import Work

// The island's Done, Built, Merged, Pushed and Hand-run come from git and build products read off the main actor, never from the agent's words.
// Git is read again every `backInterval` so a merge or push made by hand shows up. "Seen working" is the person's own yes and makes Done true.

extension AgentRunBoardFeed {
    /// The work is back, read from the run record.
    func isBack(_ board: UUID) -> Bool {
        guard let session = AgentRunStore.shared.session(board: board) else { return false }
        return session.isDone(AgentRunStore.shared.work(of: session))
    }

    static var backInterval: TimeInterval { AppModel.gitCacheAge }
    static let backWatchLimit: TimeInterval = 60 * 60

    /// One read per board at a time; one asked for mid-read runs once more after. Nothing is read while a check runs.
    func refreshBack(_ board: UUID) {
        guard isBack(board), let session = AgentRunStore.shared.session(board: board),
              let folder = session.workFolder, session.back?.adversary?.status != .running else { return }
        guard backReading.insert(board).inserted else {
            backPending.insert(board)
            return
        }
        let start = session.gitStart ?? AgentRunGitStart(head: session.startHead)
        let exclude = Set(session.back?.adversary?.changedFiles ?? [])
        let known = session.back?.facts
        let id = session.id
        Task { @MainActor [weak self] in
            var facts = await Task.detached(priority: .utility) {
                var facts = AppModel.agentRunGitFacts(folder: folder, start: start, exclude: exclude)
                facts.pullRequest = AppModel.agentRunPullRequest(facts, known: known)
                return facts
            }.value
            guard let self else { return }
            self.backReading.remove(board)
            defer { if self.backPending.remove(board) != nil { self.refreshBack(board) } }
            facts.launchedAt = AppModel.launchedAfterBuild(facts)
            var changed = false
            var undone = false
            guard self.isBack(board) else { return }
            let updated = AgentRunStore.shared.update(board: board, only: id) { run in
                guard run.back?.adversary?.status != .running else { return }
                var back = run.back ?? AgentRunBack(facts: facts)
                let same = back.facts.productBuiltAt == facts.productBuiltAt && back.facts.product == facts.product
                    && back.facts.head == facts.head && back.facts.newestChange == facts.newestChange
                if facts.launchedAt == nil, same {
                    facts.launchedAt = back.facts.launchedAt
                }
                // A change after the person's yes takes the yes back.
                if back.seenWorking, facts.head != back.seenHead
                    || (facts.newestChange ?? .distantPast) > (back.seenChange ?? .distantPast) {
                    back.seenWorking = false
                    back.approved.remove("seen")
                    undone = true
                }
                var compare = back.facts
                compare.readAt = facts.readAt
                changed = run.back == nil || compare != facts || undone
                back.facts = facts
                back.report = run.lastReport
                run.back = back
            }
            guard let updated else { return }
            if changed {
                let chips = updated.back?.chips.map { "\($0.name)=\($0.yes.map { $0 ? "yes" : "no" } ?? "unknown")" } ?? []
                AppModel.trace("agent run back: git read board=\(board.uuidString.prefix(8)) branch=\(facts.branch)"
                               + " files=\(facts.changedFiles.count) commits=\(facts.commitsSinceStart.map(String.init) ?? "?")"
                               + " base=\(facts.base) product=\(facts.product) elsewhere=\(!facts.elsewhere.isEmpty)"
                               + " pr=\(facts.pullRequest?.shortName ?? "none")"
                               + (undone ? " seen=reset" : "") + " " + chips.joined(separator: " "))
                self.app?.renderAgentRunIsland(boardID: board)
            }
        }
    }

    func startBackChecks(_ board: UUID) {
        guard backTicking.insert(board).inserted else { return }
        let started = Date()
        Task { @MainActor [weak self] in
            while true {
                try? await Task.sleep(for: .seconds(Self.backInterval))
                guard let self, self.backTicking.contains(board) else { return }
                guard Date().timeIntervalSince(started) < Self.backWatchLimit,
                      self.isBack(board) else {
                    self.backTicking.remove(board)
                    return
                }
                self.refreshBack(board)
            }
        }
    }

    func approveNext(boardID: UUID, islandID: String, item: String) {
        guard let app, let session = AgentRunStore.shared.session(board: boardID), session.islandID == islandID,
              isBack(boardID), let back = session.back,
              let next = AgentRunBack.next(session, back: back).first(where: { $0.id == item && !$0.approved }) else {
            AppModel.trace("agent run back: approve ignored item=\(item) island=\(islandID)")
            return
        }
        if item == "adversary" {
            startAdversary(boardID: boardID, number: 1)
            return
        }
        if item == "seen" {
            AgentRunStore.shared.update(board: boardID, only: session.id) { run in
                run.back?.seenWorking = true
                run.back?.seenHead = back.facts.head
                run.back?.seenChange = back.facts.newestChange
                run.back?.approved.insert(item)
            }
            AppModel.trace("agent run back: seen working board=\(boardID.uuidString.prefix(8))")
            app.renderAgentRunIsland(boardID: boardID)
            return
        }
        guard let taskID = session.workTaskID else { return }
        let f = back.facts
        var message = "The person approves one next step: \(next.text) Do only this step. Do not edit any file for it."
        if !f.elsewhere.isEmpty {
            message += " The work is in \(f.worktree)" + (f.branch.isEmpty ? "." : ", on the branch \(f.branch).")
        }
        if item == "commit" {
            message += " Stage exactly these paths and no others: `\(AgentRunBack.stageCommand(f.uncommittedFiles))`,"
                + " then commit only them. Leave every other change in the folder as it is."
        }
        message += " Then stop and say in one sentence what you did."
        let resumed = app.manager.lookups.continueTask(taskID, with: message)
        AppModel.trace("agent run back: approve item=\(item) board=\(boardID.uuidString.prefix(8))"
                       + " run=\(resumed.map { String($0.id.uuidString.prefix(8)) } ?? "none")")
        guard resumed != nil else {
            app.voice.announceMilestone(boardID: boardID, context: "Agent run: the person approved \"\(next.text)\","
                                        + " but the work could not take it now. Say so in one short line.")
            return
        }
        AgentRunStore.shared.update(board: boardID, only: session.id) { $0.back?.approved.insert(item) }
        app.renderAgentRunIsland(boardID: boardID)
    }
}

// MARK: - geui#207 the adversarial check

extension AgentRunBoardFeed {

    /// An `.author` run, so it mints no working island and says nothing. Never started unasked.
    /// The folder's state is read first, so anything the check itself changes is caught.
    func startAdversary(boardID: UUID, number: Int) {
        guard let app, let session = AgentRunStore.shared.session(board: boardID), let back = session.back else { return }
        guard number > 1 || (back.adversary == nil && AgentRunBack.offersAdversary(session, back: back)) else {
            AppModel.trace("agent run check: not offered board=\(boardID.uuidString.prefix(8))")
            return
        }
        guard isBack(boardID) else {
            if number > 1 {
                AgentRunStore.shared.update(board: boardID, only: session.id) { $0.back?.adversary?.status = .waiting }
                app.renderAgentRunIsland(boardID: boardID)
            }
            return
        }
        guard let folder = back.facts.worktree.isEmpty ? session.workFolder : back.facts.worktree else { return }
        let count = back.adversary?.count ?? AgentRunBack.adversaryCount(session, back: back)
        AgentRunStore.shared.update(board: boardID, only: session.id) { agentRun in
            var check = agentRun.back?.adversary ?? AgentRunBack.Adversary(count: count)
            check.current = number
            check.status = .running
            check.folder = folder
            agentRun.back?.adversary = check
            agentRun.back?.approved.insert("adversary")
        }
        app.renderAgentRunIsland(boardID: boardID)
        let sessionID = session.id
        Task { @MainActor [weak self] in
            let before = await Task.detached(priority: .utility) { AppModel.agentRunTreeState(folder: folder) }.value
            self?.launchAdversary(boardID: boardID, sessionID: sessionID, number: number, before: before)
        }
    }

    private func launchAdversary(boardID: UUID, sessionID: UUID, number: Int,
                                 before: (head: String, dirty: [String: String])) {
        guard let app, let session = AgentRunStore.shared.session(board: boardID), session.id == sessionID,
              let back = session.back, let check = back.adversary, check.status == .running,
              check.current == number else { return }
        // A check that does not start leaves the run waiting for the next one, or stopped.
        func notStarted(_ reason: String) {
            AgentRunStore.shared.update(board: boardID, only: sessionID) { agentRun in
                if number > 1 {
                    agentRun.back?.adversary?.current = number - 1
                    agentRun.back?.adversary?.status = .waiting
                } else {
                    agentRun.back?.adversary?.status = .stopped
                }
            }
            app.renderAgentRunIsland(boardID: boardID)
            AppModel.trace("agent run check: \(number) not started board=\(boardID.uuidString.prefix(8)) reason=\(reason)")
        }
        guard isBack(boardID), let board = app.manager.boards.first(where: { $0.id == boardID }) else {
            return notStarted("not back on the board")
        }
        guard let adversary = AgentRunBack.adversaryJob(session, back: back, number: number, earlier: check.proved)
        else { return notStarted("no agent-run pack") }
        var job = BoardJob(boardID: board.id, words: [session.request], islandID: session.islandID,
                           job: adversary.line, howTo: adversary.howTo, title: "Adversarial check \(number)",
                           purpose: .author)
        job.independent = true
        guard let run = app.manager.run(job) else { return notStarted("run not started") }
        AgentRunStore.shared.update(board: boardID, only: sessionID) { agentRun in
            agentRun.back?.adversary?.taskIDs.append(run.taskID)
            agentRun.back?.adversary?.runIDs.append(run.id)
            agentRun.back?.adversary?.beforeHead = before.head
            agentRun.back?.adversary?.before = before.dirty
        }
        AppModel.trace("agent run check: started \(number) of \(check.count) board=\(boardID.uuidString.prefix(8))"
                       + " run=\(run.id.uuidString.prefix(8)) brief=\((adversary.howTo ?? "").count)ch purpose=author")
        app.renderAgentRunIsland(boardID: boardID)
    }

    private func checkBoard(_ run: WorkRun) -> UUID? {
        guard let board = run.scope.boardID,
              let check = AgentRunStore.shared.session(board: board)?.back?.adversary,
              check.taskIDs.contains(run.taskID) else { return nil }
        return board
    }

    /// Returns false for any other run.
    func adversaryEvent(_ event: RunEvent) -> Bool {
        let run: WorkRun
        switch event {
        case let .started(r), let .agent(r, _), let .answered(r, _), let .failed(r, _), let .cancelled(r): run = r
        }
        guard let board = checkBoard(run) else { return false }
        switch event {
        case .started:
            break
        case let .agent(_, streamEvent):
            AgentRunStore.shared.update(board: board) { agentRun in
                guard var check = agentRun.back?.adversary else { return }
                switch streamEvent.kind {
                case let .toolUse(id, name, inputJSON) where name == "Bash" && !id.isEmpty:
                    let input = (try? JSONSerialization.jsonObject(with: Data(inputJSON.utf8))) as? [String: Any]
                    if let command = input?["command"] as? String { check.out[id] = command }
                case let .toolResult(id, text, isError):
                    if let command = check.out.removeValue(forKey: id) {
                        check.ran.append(.init(command: command, output: String(text.prefix(4_000)), failed: isError))
                    }
                default:
                    break
                }
                agentRun.back?.adversary = check
            }
        case let .answered(_, answer):
            finishAdversary(board: board, report: answer.detail.isEmpty ? answer.spoken : answer.detail,
                            failure: nil, stopped: false)
        case let .failed(_, reason):
            finishAdversary(board: board, report: "", failure: reason, stopped: false)
        case .cancelled:
            finishAdversary(board: board, report: "", failure: nil, stopped: true)
        }
        return true
    }

    /// Findings are kept only when a command it really ran shows them; anything it changed in the folder is left out of the run's changes.
    private func finishAdversary(board: UUID, report: String, failure: String?, stopped: Bool) {
        var snapshot: (folder: String, head: String, dirty: [String: String])?
        AgentRunStore.shared.update(board: board) { agentRun in
            guard var check = agentRun.back?.adversary, check.status == .running else { return }
            for found in AgentRunBack.findings(in: report) {
                let proved = AgentRunBack.proves(check.ran, command: found.command, output: found.output)
                check.findings.append(.init(what: found.what, command: found.command, output: found.output, proved: proved))
            }
            agentRun.back?.adversary = check
            snapshot = (check.folder, check.beforeHead, check.before)
        }
        guard let snapshot else { return }
        Task { @MainActor [weak self] in
            let after = await Task.detached(priority: .utility) { AppModel.agentRunTreeState(folder: snapshot.folder) }.value
            self?.endAdversary(board: board, before: snapshot, after: after, failure: failure, stopped: stopped)
        }
    }

    private func endAdversary(board: UUID, before: (folder: String, head: String, dirty: [String: String]),
                              after: (head: String, dirty: [String: String]), failure: String?, stopped: Bool) {
        let touched = AgentRunGitStart.differing(before.dirty, after.dirty)
        let moved = !before.head.isEmpty && !after.head.isEmpty && before.head != after.head
        var next: Int?
        var ended: AgentRunBack.Adversary?
        let back = isBack(board)
        AgentRunStore.shared.update(board: board) { agentRun in
            guard var check = agentRun.back?.adversary, check.status == .running else { return }
            check.changedFiles = Array(Set(check.changedFiles).union(touched)).sorted()
            check.movedHead = check.movedHead || moved
            if stopped {
                check.status = .stopped
                check.failure = "It was stopped."
            } else if let failure {
                check.status = .failed
                check.failure = failure
            } else if check.current < check.count {
                if back {
                    next = check.current + 1
                } else {
                    check.status = .waiting
                }
            } else {
                check.status = .finished
            }
            agentRun.back?.adversary = check
            if next == nil, check.status != .waiting { ended = check }
        }
        if !touched.isEmpty || moved {
            AppModel.trace("agent run check: changed the folder board=\(board.uuidString.prefix(8))"
                           + " files=\(touched.count) head_moved=\(moved)")
        }
        if let next {
            startAdversary(boardID: board, number: next)
            return
        }
        app?.renderAgentRunIsland(boardID: board)
        guard let ended else { return }
        AppModel.trace("agent run check: ended board=\(board.uuidString.prefix(8)) status=\(ended.status.rawValue)"
                       + " proved=\(ended.proved.count) dropped=\(ended.unproved) commands=\(ended.ran.count)")
        refreshBack(board)
        var line = ended.status == .stopped ? "The check that tried to break the change was stopped. "
            : ended.status == .failed ? "The check that tried to break the change failed before it finished. " : ""
        line += ended.proved.isEmpty
            ? "It found no failure that a run shows."
            : "It found \(ended.proved.count) failure(s) that a run shows: "
                + ended.proved.prefix(3).map(\.what).joined(separator: " ")
        if !ended.changedFiles.isEmpty || ended.movedHead {
            line += " The check itself changed the folder; the island lists what."
        }
        app?.voice.announceMilestone(boardID: board, context: "Agent run: " + line
                                     + " Say so in one or two short lines. Nothing changes unless the person says so.")
    }
}

extension AppModel {

    /// Not the run board's own `.bicycle/` files.
    nonisolated static func keepRunPath(_ path: String) -> Bool { !path.isEmpty && !path.hasPrefix(".bicycle/") }

    /// A capped read ends with "…" instead of a NUL; its cut last field is dropped.
    nonisolated static func nulFields(_ raw: String) -> [String] {
        guard !raw.isEmpty else { return [] }
        var fields = raw.split(separator: "\0", omittingEmptySubsequences: false).map(String.init)
        fields.removeLast()  // the empty field after the last NUL, or the cut one
        return fields.filter { !$0.isEmpty }
    }

    /// A rename or copy is followed by its origin path, which is skipped.
    nonisolated static func porcelainPaths(_ raw: String) -> [String] {
        let fields = nulFields(raw)
        var out: [String] = []
        var index = 0
        while index < fields.count {
            let entry = fields[index]
            index += 1
            guard entry.count > 3 else { continue }
            let code = entry.prefix(2)
            out.append(String(entry.dropFirst(3)))
            if code.contains("R") || code.contains("C") { index += 1 }
        }
        return out
    }

    nonisolated static func fileSignature(_ path: String) -> String {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: path) else { return "gone" }
        let at = (attributes[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        let size = (attributes[.size] as? NSNumber)?.int64Value ?? -1
        return "\(size)@\(at)"
    }

    nonisolated static func dirtyPaths(top: String) -> [String: String] {
        let raw = git(["status", "--porcelain=v1", "-z", "--untracked-files=all"], in: top, cap: 400_000) ?? ""
        var out: [String: String] = [:]
        for path in porcelainPaths(raw) where keepRunPath(path) {
            out[path] = fileSignature((top as NSString).appendingPathComponent(path))
        }
        return out
    }

    /// The open pull request whose head is the pushed branch; nil when there is none or `gh` cannot say. Blocking.
    nonisolated static func agentRunPullRequest(_ facts: AgentRunGitFacts, known: AgentRunGitFacts?) -> PullRequestRef? {
        guard facts.pushed == true, !facts.branch.isEmpty, !facts.worktree.isEmpty else { return nil }
        if let known, known.branch == facts.branch, let pr = known.pullRequest { return pr }
        guard let gh = ShellCurrentStateReader.locate("gh"),
              let output = try? ProcessRunner.run(
                binary: gh, args: ["pr", "view", facts.branch, "--json", "url", "--jq", ".url"],
                idleTimeout: GitHubCLI.timeoutSeconds, readerGrace: 0.2, label: "agent-run-pr",
                currentDirectory: URL(fileURLWithPath: facts.worktree)),
              output.status == 0 else { return nil }
        return PullRequestRef.first(in: String(decoding: output.stdout, as: UTF8.self))
    }

    nonisolated static func gitLine(_ args: [String], in folder: String, cap: Int = 4_096) -> String? {
        git(args, in: folder, cap: cap)?.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Blocking.
    nonisolated static func agentRunTreeState(folder: String) -> (head: String, dirty: [String: String]) {
        guard let top = gitLine(["rev-parse", "--show-toplevel"], in: folder), !top.isEmpty else { return ("", [:]) }
        return (gitLine(["rev-parse", "HEAD"], in: top) ?? "", dirtyPaths(top: top))
    }

    nonisolated static func worktreeList(folder: String) -> [(path: String, head: String, branch: String)] {
        let raw = git(["worktree", "list", "--porcelain"], in: folder, cap: 40_000) ?? ""
        var out: [(path: String, head: String, branch: String)] = []
        var path = "", head = "", branch = ""
        func flush() {
            if !path.isEmpty { out.append((path, head, branch)) }
            path = ""; head = ""; branch = ""
        }
        for line in raw.split(separator: "\n", omittingEmptySubsequences: false) {
            if line.hasPrefix("worktree ") { flush(); path = String(line.dropFirst("worktree ".count)) }
            else if line.hasPrefix("HEAD ") { head = String(line.dropFirst("HEAD ".count)) }
            else if line.hasPrefix("branch ") {
                let ref = String(line.dropFirst("branch ".count))
                branch = ref.hasPrefix("refs/heads/") ? String(ref.dropFirst("refs/heads/".count)) : ref
            }
        }
        flush()
        return out
    }

    nonisolated static func localBranches(folder: String) -> [String: String] {
        let raw = git(["for-each-ref", "refs/heads", "--format=%(objectname) %(refname:short)"], in: folder,
                      cap: 200_000) ?? ""
        var out: [String: String] = [:]
        for line in raw.split(whereSeparator: \.isNewline) {
            guard let space = line.firstIndex(of: " ") else { continue }
            out[String(line[line.index(after: space)...])] = String(line[..<space])
        }
        return out
    }

    /// Blocking.
    nonisolated static func agentRunGitStart(folder: String) -> AgentRunGitStart {
        var start = AgentRunGitStart()
        guard let top = gitLine(["rev-parse", "--show-toplevel"], in: folder), !top.isEmpty else { return start }
        start.head = gitLine(["rev-parse", "HEAD"], in: top) ?? ""
        let branch = gitLine(["rev-parse", "--abbrev-ref", "HEAD"], in: top) ?? ""
        start.branch = branch == "HEAD" ? "" : branch
        start.dirty = dirtyPaths(top: top)
        start.worktrees = Dictionary(worktreeList(folder: top).map { ($0.path, $0.head) }, uniquingKeysWith: { a, _ in a })
        start.branches = localBranches(folder: top)
        return start
    }

    /// When the folder shows nothing new, a new or moved worktree or branch is read instead. Blocking: call off the main actor.
    nonisolated static func agentRunGitFacts(folder: String, start: AgentRunGitStart,
                                             exclude: Set<String> = []) -> AgentRunGitFacts {
        guard let top = gitLine(["rev-parse", "--show-toplevel"], in: folder), !top.isEmpty else {
            var facts = AgentRunGitFacts()
            facts.readAt = Date()
            facts.startHead = start.head
            return facts
        }
        let own = gitFacts(top: top, ref: nil, start: start, startDirty: start.dirty, exclude: exclude)
        let moved = own.head != start.head || own.branch != start.branch || !own.uncommittedFiles.isEmpty
        guard !moved, !start.head.isEmpty, let found = workElsewhere(top: top, start: start) else { return own }
        var other = gitFacts(top: found.folder ?? top, ref: found.folder == nil ? found.branch : nil,
                             start: start, startDirty: [:], exclude: exclude)
        other.elsewhere = found.words
        return other
    }

    /// Prefers one with commits since `start` that descends from it, then the newest commit.
    nonisolated static func workElsewhere(top: String, start: AgentRunGitStart)
        -> (folder: String?, branch: String, words: String)? {
        func resolved(_ path: String) -> String { (path as NSString).resolvingSymlinksInPath }
        let here = resolved(top)
        var candidates: [(folder: String?, branch: String, head: String, new: Bool)] = []
        let worktrees = worktreeList(folder: top)
        if !start.worktrees.isEmpty {
            for tree in worktrees where resolved(tree.path) != here && !tree.head.isEmpty {
                let before = start.worktrees[tree.path]
                guard before != tree.head else { continue }
                candidates.append((tree.path, tree.branch, tree.head, before == nil))
            }
        }
        if !start.branches.isEmpty {
            let checkedOut = Set(worktrees.map(\.branch))
            for (name, sha) in localBranches(folder: top) where !checkedOut.contains(name) && start.branches[name] != sha {
                candidates.append((nil, name, sha, start.branches[name] == nil))
            }
        }
        typealias Scored = (folder: String?, branch: String, rank: (Int, Int, Double))
        let scored: [Scored] = candidates.compactMap { item in
            let commits = gitLine(["rev-list", "--count", "\(start.head)..\(item.head)"], in: top).flatMap { Int($0) } ?? 0
            // A moved branch with nothing new is not this run's work; a new worktree may hold uncommitted work.
            guard commits > 0 || (item.new && item.folder != nil) else { return nil }
            let descends = gitLine(["merge-base", "--is-ancestor", start.head, item.head], in: top) != nil
            let at = gitLine(["log", "-1", "--format=%ct", item.head], in: top).flatMap(Double.init) ?? 0
            return (item.folder, item.branch, (descends && commits > 0 ? 1 : 0, commits > 0 ? 1 : 0, at))
        }
        guard let best = scored.max(by: { $0.rank < $1.rank }) else { return nil }
        let words: String
        if let folder = best.folder {
            words = "The work is in another worktree, \((folder as NSString).lastPathComponent)"
                + (best.branch.isEmpty ? "" : " on \(best.branch)") + ", not in the folder it started in."
        } else {
            words = "The work is on the branch \(best.branch), which is not checked out in the folder it started in."
        }
        return (best.folder, best.branch, words)
    }

    nonisolated static func gitFacts(top: String, ref: String?, start: AgentRunGitStart,
                                     startDirty: [String: String], exclude: Set<String>) -> AgentRunGitFacts {
        var facts = AgentRunGitFacts()
        facts.readAt = Date()
        facts.startHead = start.head
        facts.isRepo = true
        facts.worktree = top
        let rev = ref ?? "HEAD"
        func read(_ args: [String], cap: Int = 4_096) -> String? { gitLine(args, in: top, cap: cap) }
        if let ref {
            facts.branch = ref
        } else {
            let branch = read(["rev-parse", "--abbrev-ref", "HEAD"]) ?? ""
            facts.branch = branch == "HEAD" ? "" : branch
        }
        facts.head = read(["rev-parse", "--verify", "--quiet", rev]) ?? ""
        func kept(_ path: String) -> Bool { keepRunPath(path) && !exclude.contains(path) }

        if ref == nil {
            facts.uncommittedFiles = AgentRunGitStart.changed(dirtyPaths(top: top), since: startDirty).filter(kept)
        }

        var committed: [String] = []
        if !start.head.isEmpty, !facts.head.isEmpty {
            if start.head == facts.head {
                facts.commitsSinceStart = 0
            } else {
                facts.commitsSinceStart = read(["rev-list", "--count", "\(start.head)..\(rev)"]).flatMap { Int($0) }
                committed = nulFields(git(["diff", "--name-only", "-z", start.head, rev], in: top, cap: 400_000) ?? "")
                    .filter(kept)
            }
        }
        var seen = Set<String>()
        facts.changedFiles = (committed + facts.uncommittedFiles).filter { seen.insert($0).inserted }

        var newest: Date?
        if ref == nil {
            for path in facts.changedFiles {
                let full = (top as NSString).appendingPathComponent(path)
                if let at = (try? FileManager.default.attributesOfItem(atPath: full))?[.modificationDate] as? Date,
                   newest.map({ at > $0 }) ?? true {
                    newest = at
                }
            }
        }
        if newest == nil, (facts.commitsSinceStart ?? 0) > 0,
           let stamp = read(["log", "-1", "--format=%ct", rev]).flatMap(Double.init) {
            newest = Date(timeIntervalSince1970: stamp)
        }
        facts.newestChange = newest

        // A new branch merges into the branch the work started on; work on develop, main or master into itself; otherwise the default branch.
        if !start.head.isEmpty, !facts.head.isEmpty {
            func contains(_ base: String) -> Bool { read(["merge-base", "--is-ancestor", rev, base]) != nil }
            if !start.branch.isEmpty, !facts.branch.isEmpty, facts.branch != start.branch {
                facts.base = start.branch
                facts.merged = contains(start.branch)
            } else if ["develop", "main", "master"].contains(facts.branch) {
                facts.base = facts.branch
                facts.merged = true
            } else if let origin = read(["symbolic-ref", "--short", "refs/remotes/origin/HEAD"]), !origin.isEmpty {
                let local = origin.hasPrefix("origin/") ? String(origin.dropFirst("origin/".count)) : origin
                let base = read(["rev-parse", "--verify", "--quiet", "refs/heads/" + local]) != nil ? local : origin
                if base != facts.branch {
                    facts.base = base
                    facts.baseNote = "the repository's default branch"
                    facts.merged = contains(base)
                }
            }
        }

        let upstreamRef = ref.map { $0 + "@{u}" } ?? "@{u}"
        if let upstream = read(["rev-parse", "--abbrev-ref", "--symbolic-full-name", upstreamRef]), !upstream.isEmpty {
            facts.upstream = upstream
            facts.pushed = read(["rev-list", "--count", "\(upstreamRef)..\(rev)"]).flatMap { Int($0) }.map { $0 == 0 }
        } else {
            facts.pushed = false
        }

        if let product = mainBuildProduct(folder: top, changed: facts.changedFiles) {
            facts.product = product.name
            facts.productBuiltAt = product.at
        }
        return facts
    }

    /// Blocking.
    nonisolated static func mainBuildProduct(folder: String, changed: [String]) -> (name: String, at: Date)? {
        let files = FileManager.default
        func contents(_ dir: String) -> [String] { (try? files.contentsOfDirectory(atPath: dir)) ?? [] }
        func modified(_ path: String) -> Date? { (try? files.attributesOfItem(atPath: path))?[.modificationDate] as? Date }
        func isFile(_ path: String) -> Bool {
            var isDirectory: ObjCBool = false
            return files.fileExists(atPath: path, isDirectory: &isDirectory) && !isDirectory.boolValue
        }
        let join = { (a: String, b: String) in (a as NSString).appendingPathComponent(b) }
        func newest(_ items: [(name: String, at: Date)]) -> (name: String, at: Date)? { items.max { $0.at < $1.at } }

        var apps: [(name: String, at: Date)] = []
        let appFolders = [folder, join(folder, "build"), join(folder, "dist"),
                          join(folder, "build/Build/Products/Debug"), join(folder, "build/Build/Products/Release")]
        for dir in appFolders {
            for item in contents(dir) where item.hasSuffix(".app") {
                let bundle = join(dir, item)
                let info = NSDictionary(contentsOfFile: join(bundle, "Contents/Info.plist"))
                let name = info?["CFBundleExecutable"] as? String ?? (item as NSString).deletingPathExtension
                if let at = modified(join(bundle, "Contents/MacOS/" + name)) { apps.append((item, at)) }
            }
        }
        if let app = newest(apps) { return app }

        var executables: [String: Date] = [:]
        let swiftBuild = join(folder, ".build")
        for triple in contents(swiftBuild) where !triple.hasPrefix(".")
            && !["checkouts", "repositories", "artifacts", "debug", "release"].contains(triple) {
            for config in ["debug", "release"] {
                let dir = join(join(swiftBuild, triple), config)
                for item in contents(dir) where !item.contains(".") {
                    let path = join(dir, item)
                    guard isFile(path), files.isExecutableFile(atPath: path), let at = modified(path) else { continue }
                    if executables[item].map({ at > $0 }) ?? true { executables[item] = at }
                }
            }
        }
        if !executables.isEmpty {
            let targets = Set(changed.compactMap { path -> String? in
                let parts = path.split(separator: "/")
                return parts.count > 2 && parts[0] == "Sources" ? String(parts[1]) : nil
            })
            if let hit = newest(executables.filter { targets.contains($0.key) }.map { ($0.key, $0.value) }) { return hit }
            if let manifest = try? String(contentsOfFile: join(folder, "Package.swift"), encoding: .utf8),
               let regex = try? NSRegularExpression(pattern: #"\.executable\(\s*name:\s*"([^"]+)""#) {
                let range = NSRange(manifest.startIndex..., in: manifest)
                for match in regex.matches(in: manifest, range: range) {
                    guard let name = Range(match.range(at: 1), in: manifest).map({ String(manifest[$0]) }) else { continue }
                    if let at = executables[name] { return (name, at) }
                }
            }
            return newest(executables.map { ($0.key, $0.value) })
        }

        let dist = join(folder, "dist")
        let built = contents(dist).filter { !$0.hasPrefix(".") }.compactMap { item -> (name: String, at: Date)? in
            let path = join(dist, item)
            return isFile(path) ? modified(path).map { ("dist", $0) } : nil
        }
        return newest(built)
    }

    static func launchedAfterBuild(_ facts: AgentRunGitFacts) -> Date? {
        guard !facts.worktree.isEmpty else { return nil }
        let prefix = facts.worktree.hasSuffix("/") ? facts.worktree : facts.worktree + "/"
        return NSWorkspace.shared.runningApplications.compactMap { app -> Date? in
            guard let path = app.bundleURL?.path ?? app.executableURL?.path, path.hasPrefix(prefix),
                  let executable = app.executableURL?.path,
                  let builtAt = (try? FileManager.default.attributesOfItem(atPath: executable))?[.modificationDate] as? Date,
                  let launched = app.launchDate, launched >= builtAt else { return nil }
            if let change = facts.newestChange, builtAt < change { return nil }
            return launched
        }.max()
    }
}
