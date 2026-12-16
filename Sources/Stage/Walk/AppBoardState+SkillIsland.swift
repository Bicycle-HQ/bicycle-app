import Foundation
import Base

// The board's skill island, drawn or being written, counts as a visual answer, so Decide does not open a second one.

extension AppBoardStateProvider {

    /// What was prepared for the subject and is not shown, as the skill's contract (`ready`) describes it.
    static func addReady(_ state: inout Decide.BoardState, boardID: UUID, objects: [CanvasObject]) {
        guard let material = PullRequestMaterialStore.shared.entry(board: boardID),
              let skill = PresentationSkillRegistry.shared.skill(presenting: material.pr)?.presentation else { return }
        let values = material.pr.promptValues
        func visible(_ id: String?) -> Bool {
            guard let id else { return false }
            return objects.contains { $0.id == id && $0.kind == .island && !$0.hidden }
        }
        var ready: [Decide.BoardState.ReadyItem] = []
        if state.skillIsland == nil, !state.openingGiven, material.openingPending || material.islandMs != nil,
           let label = skill.readyLabel("opening", filling: values) {
            ready.append(.init(kind: .opening, label: label))
        }
        if material.mapStage != .none, !visible(material.mapIsland),
           let label = skill.readyLabel(material.mapStage == .full ? "map" : "quick_map", filling: values) {
            ready.append(.init(kind: .map, label: label))
        }
        if let deep = PresentationSkillRegistry.shared.deepResult(board: boardID)?.islandID, visible(deep),
           state.islandInView != deep, let label = skill.readyLabel("deep_dive", filling: values) {
            ready.append(.init(kind: .deepDive, label: label, surface: deep))
        }
        state.ready = ready
    }

    static func addSkillIsland(_ state: inout Decide.BoardState, boardID: UUID, objects: [CanvasObject]) {
        let skills = PresentationSkillRegistry.shared
        let plan = skills.boardContext(boardID)?.plan
        state.documentInPlay = DocumentSourceStore.shared.document(board: boardID)?.ref
        state.source = SourceRecordStore.shared.record(board: boardID)
        state.packWalk = skills.packWalk(board: boardID)
        state.deepRunSubjects = skills.deepRunSubjects(board: boardID)
        state.deepRunsWorking = skills.deepRunsWorking(board: boardID)
        state.walkLookupsWorking = skills.walkLookupsWorking(board: boardID, openTasks: state.openTasks.count)
        state.changeReportSubject = skills.changeReportSubject(board: boardID)
        state.codebaseInPlay = CodebaseSourceStore.shared.codebase(board: boardID)?.subjectKey
        if let subject = skills.subject(board: boardID) {
            let diff = PullRequestMaterialStore.shared.entry(board: boardID)?.diff ?? ""
            state.openingSubject = subject
            state.openingRevision = diff.isEmpty ? "" : PresentationSkillRegistry.DeepSubject.revision(ofDiff: diff)
            state.openingDiff = diff
            state.openingGiven = skills.opening(subject: subject, revision: state.openingRevision, diff: diff) != nil
        }
        state.spokenGist = plan?.spokenGist
        state.hasSpokenGist = state.spokenGist != nil
        state.userScene = plan?.userScene ?? PullRequestMaterialStore.shared.entry(board: boardID)?.plan?.userScene
        state.planHasWalk = !(plan?.walkCaptions.isEmpty ?? true) || !(plan?.afterWalkCaptions.isEmpty ?? true)
        guard let context = skills.boardContext(boardID), let id = context.islandID else { return }
        func subject(for skill: PresentationSkill) -> String? {
            if skill.subjects.contains(PresentationSkill.ideaSubject) {
                return skills.companionSubject(island: id, skill: skill.id, board: boardID)
            }
            if skill.subjects.contains(PresentationSkill.codebaseSubject) {
                return skills.subject(board: boardID).flatMap { $0.hasPrefix("codebase:") ? $0 : nil }
                    ?? state.codebaseInPlay
            }
            return PullRequestMaterialStore.shared.entry(board: boardID)?.pr.shortName
        }
        guard let island = objects.first(where: { $0.id == id && $0.kind == .island && !$0.hidden }) else {
            // A reserved island still being written is held, so a follow-up adds to it instead of minting a second.
            guard skills.isWriting(id) else { return }
            let skill = context.skill
            state.skillIsland = Decide.BoardState.SkillIsland(
                surface: id, skill: skill.id, subject: subject(for: skill),
                preview: nil, anchors: skill.sectionAnchors, drawn: [], writing: true, loop: nil,
                walkCaptions: context.plan?.walkCaptions ?? [], changeSteps: [], sectionOf: [:],
                walkBlocks: [], walkAnchor: skill.walkAnchor, sceneAnchor: skill.sceneAnchor,
                stepsAnchor: skill.presentation.steps, mapAnchor: skill.presentation.map?.section)
            state.visualSurfaces.insert(id)
            Trace.line("skill island on board id=\(id) skill=\(skill.id) reserved=yes writing=true drawn=")
            return
        }
        let text = island.island?.document?.text ?? ""
        let streaming = island.island?.document?.status == .streaming
        let material = PullRequestMaterialStore.shared.entry(board: boardID)
        let preview = material?.cardIsland.flatMap { card in
            objects.contains { $0.id == card && !$0.hidden } ? card : nil
        }
        let lines = statementLines(text)
        let parts = sectionParts(text)
        let skill = context.skill
        let loop = skill.walkAnchor.flatMap { sectionLoop($0, in: text) }
        let changes = skill.presentation.steps.map { steps in
            (parts[steps] ?? []).filter { lines[$0].map(callee(of:)) == "Diff" }
        } ?? []
        let sectionOf = blockSections(text)
        let walkBlocks = Set((Array(sectionOf.keys) + Array(parts.keys)).filter { !blockLoops($0, in: text).isEmpty })
        let held = Decide.BoardState.SkillIsland(
            surface: id, skill: skill.id,
            subject: subject(for: skill),
            preview: preview,
            anchors: skill.sectionAnchors, drawn: skill.sectionAnchors.filter { parts[$0] != nil },
            writing: skills.isWriting(id) || streaming, loop: loop,
            walkCaptions: context.plan?.walkCaptions ?? [], changeSteps: changes, sectionOf: sectionOf,
            walkBlocks: walkBlocks, walkAnchor: skill.walkAnchor, sceneAnchor: skill.sceneAnchor,
            stepsAnchor: skill.presentation.steps, mapAnchor: skill.presentation.map?.section)
        var withDeep = held
        withDeep.deepRunOpen = held.subject.map { skills.deepRunOpen(board: boardID, subject: $0) } ?? false
        withDeep.deepRun = withDeep.deepRunOpen ? held.subject.flatMap { skills.openDeepRun(board: boardID, subject: $0) } : nil
        withDeep.askSections = parts.keys.filter { $0.hasPrefix("ask-") }.sorted()
        withDeep.sections = sectionHeads(text, lines: lines)
        withDeep.jobs = jobTitles(text, label: skill.presentation.jobLabel)
        state.skillIsland = withDeep
        if let record = ExchangeRecordStore.shared.record(island: id) {
            state.islandExample = .init(island: id, record: record)
        }
        // A pending island counts as on the board and as a visual answer.
        state.visualSurfaces.insert(id)
        if !state.places.contains(where: { $0.address == Address(surface: id) }) {
            let label = (island.label ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            state.places.append(.init(key: Address(surface: id).optionKey, address: Address(surface: id),
                                      label: label.isEmpty ? "the \(skill.id) island" : label, kind: .island))
        }
        let title = (island.label ?? "").isEmpty ? "the \(skill.id) island" : (island.label ?? "")
        for anchor in skill.sectionAnchors {
            let key = Decide.BoardState.SkillIsland.sectionKey(id, anchor: anchor)
            guard !state.places.contains(where: { $0.key == key }) else { continue }
            let pending = parts[anchor] == nil ? " (being written)" : ""
            state.places.append(.init(key: key, address: Address(surface: id, part: anchor),
                                      label: "\(sectionLabel(anchor, skill: skill)), section #\(anchor) of \(title)\(pending)",
                                      kind: .block, parent: Address(surface: id)))
        }
        Trace.line("skill island on board id=\(id) skill=\(skill.id) subject=\(held.subject ?? "none")"
                   + " drawn=\(held.drawn.joined(separator: ",")) writing=\(held.writing)"
                   + " loop=\(loop ?? "none") changes=\(changes.count)")
    }

    public static func sectionLoop(_ anchor: String, in text: String) -> String? {
        let parts = sectionParts(text)
        guard let held = parts[anchor] else { return nil }
        let lines = statementLines(text)
        return held.lazy.compactMap { firstLoop(from: $0, lines: lines) }.first
            ?? text.split(separator: "\n").lazy.compactMap { raw -> String? in
                let line = String(raw)
                return callee(of: line) == "Loop" ? OpenUILang.statementID(of: line) : nil
            }.first
    }

    public static func sectionLoops(_ anchor: String, in text: String) -> [String] {
        guard let held = sectionParts(text)[anchor] else { return [] }
        let lines = statementLines(text)
        return held.flatMap { id -> [String] in
            guard let line = lines[id] else { return [] }
            switch callee(of: line) {
            case "Loop": return [id]
            case "Variants", "Stack", "Row", "Column":
                // A Variants' first list is its state names: every list is read.
                return allBracketIDs(line).filter { lines[$0].map(callee(of:)) == "Loop" }
            default: return []
            }
        }
    }

    /// `id` can be a section anchor, `Part`, `Variants` (or Stack/Row/Column), `Loop`, or a `Flow` a Loop draws.
    public static func blockLoops(_ id: String, in text: String) -> [String] {
        if sectionParts(text)[id] != nil { return sectionLoops(id, in: text) }
        let lines = statementLines(text)
        guard let line = lines[id] else { return [] }
        func isLoop(_ statement: String) -> Bool { lines[statement].map(callee(of:)) == "Loop" }
        switch callee(of: line) {
        case "Part":
            return partAnchor(line).map { sectionLoops($0, in: text) } ?? []
        case "Loop":
            return [id]
        case "Variants", "Stack", "Row", "Column":
            return allBracketIDs(line).filter(isLoop)
        case "Flow":
            return text.split(separator: "\n").compactMap { raw -> String? in
                let loop = String(raw)
                guard callee(of: loop) == "Loop", allBracketIDs(loop).contains(id) else { return nil }
                return OpenUILang.statementID(of: loop)
            }
        default:
            return []
        }
    }

    static func partAnchor(_ line: String) -> String? {
        guard callee(of: line) == "Part", let open = line.range(of: "Part(\"") else { return nil }
        let rest = line[open.upperBound...]
        return rest.firstIndex(of: "\"").map { String(rest[..<$0]) }
    }

    /// Maps each statement under a `Part` to its section anchor, so a part Jev names maps to its section.
    public static func blockSections(_ text: String) -> [String: String] {
        let lines = statementLines(text)
        var sections: [String: String] = [:]
        for (id, line) in lines {
            guard let anchor = partAnchor(line) else { continue }
            sections[id] = anchor
            var queue = bracketIDs(String(line[(line.range(of: "Part(\"")?.upperBound ?? line.startIndex)...]))
            var depth = 0
            while !queue.isEmpty, depth < 3 {
                var next: [String] = []
                for held in queue where sections[held] == nil {
                    sections[held] = anchor
                    if let inner = lines[held] { next += allBracketIDs(inner).filter { lines[$0] != nil } }
                }
                queue = next
                depth += 1
            }
        }
        return sections
    }

    static func allBracketIDs(_ text: String) -> [String] {
        var ids: [String] = []
        var rest = Substring(text)
        while let open = rest.firstIndex(of: "["), let close = rest[open...].firstIndex(of: "]") {
            ids += bracketIDs(String(rest[open...close]))
            rest = rest[rest.index(after: close)...]
        }
        return ids
    }

    static func sectionLabel(_ anchor: String, skill: PresentationSkill) -> String {
        skill.presentation.sectionLabels[anchor]
            ?? anchor.replacingOccurrences(of: "-", with: " ").replacingOccurrences(of: "_", with: " ")
    }

    /// Each `Part` with its first quoted text (at most 100 characters), in document order.
    static func sectionHeads(_ text: String, lines: [String: String]) -> [Decide.BoardState.SkillIsland.Section] {
        var out: [Decide.BoardState.SkillIsland.Section] = []
        for raw in text.split(separator: "\n") {
            let line = String(raw)
            guard callee(of: line) == "Part", let open = line.range(of: "Part(\"") else { continue }
            let rest = line[open.upperBound...]
            guard let close = rest.firstIndex(of: "\""), !out.contains(where: { $0.anchor == String(rest[..<close]) })
            else { continue }
            let anchor = String(rest[..<close])
            var head = ""
            for id in bracketIDs(String(rest[close...])) {
                guard let child = lines[id], let quoted = firstQuoted(child) else { continue }
                head = quoted
                break
            }
            out.append(.init(anchor: anchor, line: head.count > 100 ? String(head.prefix(100)) + "…" : head))
        }
        return out
    }

    /// Titles of `ListItem`s whose button is the pack's `job_label`.
    static func jobTitles(_ text: String, label: String?) -> [String] {
        guard let label, !label.isEmpty else { return [] }
        let button = "\"" + label + "\""
        return text.split(separator: "\n").compactMap { raw -> String? in
            let line = String(raw)
            guard callee(of: line) == "ListItem", line.contains(button) else { return nil }
            return firstQuoted(line)
        }
    }

    static func firstQuoted(_ statement: String) -> String? {
        guard let paren = statement.firstIndex(of: "("),
              let open = statement[paren...].firstIndex(of: "\"") else { return nil }
        var out = ""
        var escaped = false
        for character in statement[statement.index(after: open)...] {
            if escaped { out.append(character == "n" ? " " : character); escaped = false; continue }
            if character == "\\" { escaped = true; continue }
            if character == "\"" { break }
            out.append(character)
        }
        let trimmed = out.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    static func sectionParts(_ text: String) -> [String: [String]] {
        var parts: [String: [String]] = [:]
        for raw in text.split(separator: "\n") {
            let line = String(raw)
            guard callee(of: line) == "Part", let open = line.range(of: "Part(\"") else { continue }
            let rest = line[open.upperBound...]
            guard let close = rest.firstIndex(of: "\"") else { continue }
            let anchor = String(rest[..<close])
            parts[anchor] = bracketIDs(String(rest[close...]))
        }
        return parts
    }

    static func bracketIDs(_ text: String) -> [String] {
        guard let open = text.firstIndex(of: "["), let close = text[open...].firstIndex(of: "]") else { return [] }
        return text[text.index(after: open)..<close].split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty && $0.allSatisfy { $0.isLetter || $0.isNumber || $0 == "_" } }
    }

    static func firstLoop(from id: String, lines: [String: String]) -> String? {
        guard let line = lines[id] else { return nil }
        switch callee(of: line) {
        case "Loop": return id
        case "Variants", "Stack", "Row", "Column":
            return allBracketIDs(line).lazy.compactMap { lines[$0].map(callee(of:)) == "Loop" ? $0 : nil }.first
        default: return nil
        }
    }
}
