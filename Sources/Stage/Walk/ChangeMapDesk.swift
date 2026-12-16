import Base
import Foundation

// A built PR change map is one island placed without authoring, and the view moves to it. A walk is
// only on request.

@MainActor
public final class ChangeMapDesk {
    private let builder: any ChangeMapBuilding
    private let registry: CanvasCoordinatorRegistry

    public var boardFolder: (@MainActor (UUID) -> String?)?
    public var walkPlayer: (@MainActor (UUID) -> WalkPlayer?)?
    public var say: (@Sendable (String) async -> Void)?
    /// The voice phrases the pack's map status for the person.
    public var announce: (@MainActor (UUID, String) -> Void)?
    public var ledgerStarted: (@MainActor (UUID, String, String) -> Void)?
    public var ledgerFinished: (@MainActor (String) -> Void)?
    public var openCode: (@MainActor (UUID, String, Int, String) async -> Bool)?

    /// In memory: a map island restored after relaunch has no map until rebuilt.
    private var maps: [String: ChangeMap] = [:]
    /// So one turn's revisions build once.
    private var building: Set<String> = []

    /// A map computed on paste is kept until asked for. `edges` is true once stage B filled the
    /// calls.
    private struct Prepared {
        var pr: PullRequestRef
        var map: ChangeMap?
        var edges = false
        var island: String?
        var card: String?
        var wanted: (walk: Bool, narrator: (any ChangeMapNarrating)?)?
    }
    private var prepared: [String: Prepared] = [:]

    private static func key(_ pr: PullRequestRef, _ boardID: UUID) -> String {
        boardID.uuidString + " " + "\(pr.domain)/\(pr.owner)/\(pr.repo)#\(pr.number)".lowercased()
    }

    /// Wide enough for a few columns of cards.
    static let islandSize = BoardSize(width: 1200, height: 780)

    public init(builder: any ChangeMapBuilding, registry: CanvasCoordinatorRegistry) {
        self.builder = builder
        self.registry = registry
    }

    public func run(_ action: Decide.ChangeMapAction, boardID: UUID, narrator: (any ChangeMapNarrating)?) -> Bool {
        switch action {
        case let .build(pr, walk):
            return build(pr, walk: walk, boardID: boardID, narrator: narrator)
        case let .walk(island):
            guard let map = maps[island] else {
                // The voice reports it from the skill's map status (`not_run`).
                Trace.line("change map walk refused island=\(island) reason=no map")
                return false
            }
            Task { await self.walk(map, island: island, boardID: boardID, narrator: narrator) }
            return true
        case let .openFile(card):
            guard let map = maps[card.surface], let found = map.cards.first(where: { $0.id == card.part }) else {
                Trace.line("change map open file refused card=\(card.traceName) reason=no card")
                return false
            }
            let path = URL(fileURLWithPath: map.worktree).appendingPathComponent(found.path).path
            Task {
                let opened = await self.openCode?(boardID, path, found.line, map.worktree) ?? false
                Trace.line("change map open file card=\(card.traceName) path=\(found.path) line=\(found.line) "
                           + "opened=\(opened)")
            }
            return true
        }
    }

    // MARK: - On paste

    /// The PR's head moved (a newer supplied read): drop what was kept and run stage A again. Nothing is placed.
    public func prepareAgain(_ pr: PullRequestRef, boardID: UUID, card: String?) {
        prepared[Self.key(pr, boardID)] = nil
        prepareOnPaste(pr, boardID: boardID, card: card)
    }

    /// Stage A builds cards from the host diff now; stage B (git and call graph, low priority) follows if the code is on disk. Nothing is placed.
    public func prepareOnPaste(_ pr: PullRequestRef, boardID: UUID, card: String?) {
        let key = Self.key(pr, boardID)
        if prepared[key] != nil {
            Trace.line("change-map: on-paste reused pr=\(pr.shortName)")
            if let card, prepared[key]?.card == nil { prepared[key]?.card = card }
            return
        }
        prepared[key] = Prepared(pr: pr, card: card)
        let builder = self.builder
        let cwd = boardFolder?(boardID)
        let started = ContinuousClock.now
        Task {
            if case let .success(map) = await builder.quickMap(for: pr) {
                Trace.line("change-map: on-paste stage=A cards=\(map.cards.count) ms=\(Self.ms(since: started))")
                PullRequestMaterialStore.shared.setMap(diff: map.diff, cards: map.cards, pr: pr, board: boardID)
                PullRequestMaterialStore.shared.setMapStage(.quick, pr: pr, board: boardID)
                if self.prepared[key]?.map == nil { self.prepared[key]?.map = map }
                if let wanted = self.prepared[key]?.wanted {
                    self.prepared[key]?.wanted = nil
                    self.show(key: key, walk: wanted.walk, boardID: boardID, narrator: wanted.narrator)
                }
            } else {
                Trace.line("change-map: on-paste stage=A none pr=\(pr.shortName) ms=\(Self.ms(since: started))")
            }
            guard await builder.hasLocalCode(for: pr, cwd: cwd) else {
                Trace.line("change-map: on-paste stage=B skipped pr=\(pr.shortName) reason=code not on disk")
                return
            }
            let graphStarted = ContinuousClock.now
            let result = await Task(priority: .utility) { await builder.buildMap(for: pr, cwd: cwd) }.value
            guard case let .success(full) = result else {
                Trace.line("change-map: on-paste stage=B failed pr=\(pr.shortName) ms=\(Self.ms(since: graphStarted))")
                return
            }
            let edges = full.document.split(separator: "\n").filter { $0.contains("= ChangeEdge(") }.count
            Trace.line("change-map: on-paste stage=B edges=\(edges) ms=\(Self.ms(since: graphStarted))")
            PullRequestMaterialStore.shared.setDiff(full.diff, pr: pr, board: boardID)
            PullRequestMaterialStore.shared.setMapStage(.full, pr: pr, board: boardID)
            self.prepared[key]?.map = full
            self.prepared[key]?.edges = true
            if let island = self.prepared[key]?.island { self.fillIn(full, island: island, boardID: boardID) }
            if let wanted = self.prepared[key]?.wanted {
                self.prepared[key]?.wanted = nil
                self.show(key: key, walk: wanted.walk, boardID: boardID, narrator: wanted.narrator)
            }
        }
    }

    /// An island already on the board is reused and shown.
    private func show(key: String, walk: Bool, boardID: UUID, narrator: (any ChangeMapNarrating)?) {
        guard let entry = prepared[key], let map = entry.map else { return }
        let island: String
        if let placed = entry.island, registry.coordinator(for: boardID)?.document[placed] != nil {
            island = placed
            if !walk { _ = registry.coordinator(for: boardID)?.showRequested(Address(surface: placed)) }
            Trace.line("change map reused island=\(placed) pr=\(entry.pr.shortName)")
        } else {
            let id = Decide.ChangeMapAction.islandPrefix + UUID().uuidString.lowercased()
            guard let placed = place(map, id: id, boardID: boardID, beside: entry.card, movesView: !walk) else {
                return
            }
            prepared[key]?.island = placed
            PullRequestMaterialStore.shared.setMapIsland(placed, pr: entry.pr, board: boardID)
            island = placed
        }
        // A map asked for before stage B is the quick map, filled in on the same island later (`fillIn`).
        Trace.line("change map shown island=\(island) pr=\(entry.pr.shortName) stage=\(entry.edges ? "full" : "quick")"
                   + " walk=\(walk)")
        if walk { Task { await self.walk(map, island: island, boardID: boardID, narrator: narrator) } }
    }

    private func fillIn(_ map: ChangeMap, island: String, boardID: UUID) {
        guard let coordinator = registry.coordinator(for: boardID) else { return }
        _ = coordinator.updateDocument(islandID: island, journal: true, title: map.title) { document in
            document.text = map.document
        }
        maps[island] = map
        Trace.line("change map filled in island=\(island) cards=\(map.cards.count)")
    }

    static func ms(since start: ContinuousClock.Instant) -> Int {
        let elapsed = ContinuousClock.now - start
        return Int(elapsed.components.seconds) * 1000 + Int(elapsed.components.attoseconds / 1_000_000_000_000_000)
    }

    // MARK: - Build

    private func build(_ pr: PullRequestRef, walk: Bool, boardID: UUID,
                       narrator: (any ChangeMapNarrating)?) -> Bool {
        // A map kept from the paste is shown, never rebuilt.
        let kept = Self.key(pr, boardID)
        if let entry = prepared[kept] {
            if entry.map != nil {
                show(key: kept, walk: walk, boardID: boardID, narrator: narrator)
            } else {
                prepared[kept]?.wanted = (walk, narrator)
                Trace.line("change map waits for the paste's stage A pr=\(pr.shortName)")
            }
            return true
        }
        let key = boardID.uuidString + " " + pr.url
        guard !building.contains(key) else { return true }
        building.insert(key)
        let token = Decide.ChangeMapAction.islandPrefix + UUID().uuidString.lowercased()
        let cwd = boardFolder?(boardID)
        ledgerStarted?(boardID, token, "Change map: " + pr.shortName)
        Trace.line("change map build started pr=\(pr.shortName) cwd=\(cwd ?? "none") walk=\(walk)")
        let builder = self.builder
        let started = Date()
        // "Building" is said only for a build still running.
        Task {
            try? await Task.sleep(for: .seconds(1))
            if self.building.contains(key) { self.announceStatus("build", pr: pr, boardID: boardID) }
        }
        Task {
            let result = await builder.buildMap(for: pr, cwd: cwd)
            self.building.remove(key)
            self.ledgerFinished?(token)
            let ms = Int(Date().timeIntervalSince(started) * 1000)
            switch result {
            case let .success(map):
                Trace.line("change map built pr=\(pr.shortName) cards=\(map.cards.count) partial=\(map.partial) ms=\(ms)")
                ProductEvents.capture("change_map_built", [
                    "ok": .bool(true), "host": .string(pr.host.rawValue), "cards": .int(map.cards.count),
                    "changed_cards": .int(map.cards.filter(\.changed).count), "partial": .bool(map.partial),
                    "walk": .bool(walk), "ms": .int(ms),
                ])
                // A map of this change already on the board is updated, not added again.
                let island: String
                if let placed = self.placedMap(pr, boardID: boardID) {
                    self.fillIn(map, island: placed, boardID: boardID)
                    _ = self.registry.coordinator(for: boardID)?.showRequested(Address(surface: placed))
                    island = placed
                } else {
                    guard let placed = self.place(map, id: token, boardID: boardID) else { return }
                    island = placed
                }
                if walk { await self.walk(map, island: island, boardID: boardID, narrator: narrator) }
                else { self.announceStatus(map.partial ? "quick" : "full", pr: pr, boardID: boardID) }
            case let .failure(failure):
                Trace.line("change map failed pr=\(pr.shortName) ms=\(ms) reason=\(failure.reason)")
                ProductEvents.capture("change_map_built", [
                    "ok": .bool(false), "host": .string(pr.host.rawValue), "walk": .bool(walk), "ms": .int(ms),
                ])
                await self.say?(failure.reason)
            }
        }
        return true
    }

    private func placedMap(_ pr: PullRequestRef, boardID: UUID) -> String? {
        let name = pr.shortName.lowercased()
        return registry.coordinator(for: boardID)?.document.objects.values.first { object in
            object.kind == .island && Decide.ChangeMapAction.isChangeMap(object.id)
                && (object.label ?? "").lowercased().contains(name)
        }?.id
    }

    private func announceStatus(_ key: String, pr: PullRequestRef, boardID: UUID) {
        let skills = PresentationSkillRegistry.shared
        guard let line = (skills.skill(presenting: pr) ?? skills.skill(forSubject: PresentationSkill.pullRequestSubject))?
            .presentation.map?.status[key] else { return }
        announce?(boardID, line)
    }

    private func place(_ map: ChangeMap, id: String, boardID: UUID, beside: String? = nil,
                       movesView: Bool = true) -> String? {
        guard let coordinator = registry.coordinator(for: boardID) else {
            Trace.line("change map not placed id=\(id) reason=no board")
            return nil
        }
        let result = coordinator.mintIsland(
            id: id, type: "openui", title: map.title,
            document: IslandDocument(text: map.document, revision: 0, status: .complete,
                                     source: .authored(jobID: UUID(), model: "change map")),
            parentIslandID: beside.flatMap { coordinator.document[$0] != nil ? $0 : nil },
            size: Self.islandSize, cause: "change_map")
        guard case .applied = result else {
            Trace.line("change map not placed id=\(id) result=\(result)")
            return nil
        }
        maps[id] = map
        if movesView { _ = coordinator.showRequested(Address(surface: id)) }
        Trace.line("change map placed id=\(id) beside=\(beside ?? "none") moves_view=\(movesView)")
        return id
    }

    // MARK: - Walk

    /// Without notes, changed cards are named and no gist is said.
    private func walk(_ map: ChangeMap, island: String, boardID: UUID, narrator: (any ChangeMapNarrating)?) async {
        guard let player = walkPlayer?(boardID) else { return }
        await player.stop()
        let notes = await narrator?.notes(for: map)
        let root = Address(surface: island)
        _ = registry.coordinator(for: boardID)?.showRequested(root)
        let registry = self.registry
        let steps = map.cards.map { card -> WalkStepPlayback in
            let address = Address(surface: island, part: card.id)
            let narration = card.changed ? notes?.notes[card.id] ?? Self.fallbackNote(card) : ""
            return WalkStepPlayback(address: address, narration: narration, apply: {
                await MainActor.run { registry.coordinator(for: boardID)?.showRequested(address) ?? false }
            })
        }
        guard !steps.isEmpty else { return }
        Trace.line("change map walk island=\(island) cards=\(steps.count) notes=\(notes?.notes.count ?? 0) "
                   + "gist=\(notes?.gist.isEmpty == false)")
        ProductEvents.capture("change_map_walked", [
            "cards": .int(steps.count), "notes": .int(notes?.notes.count ?? 0),
            "gist": .bool(notes?.gist.isEmpty == false), "partial": .bool(map.partial),
        ])
        let walk = Walk(root: root, steps: steps.map(\.address), label: map.title, autoplay: true)
        await player.adopt(walk, steps: steps, reset: { true }, autoplay: true, startOver: false,
                           intro: notes?.gist)
    }

    static func fallbackNote(_ card: ChangeMapCard) -> String {
        "\(ChangeMapNarratorWords.spokenName(card.function)) changed."
    }
}

enum ChangeMapNarratorWords {
    static func spokenName(_ name: String) -> String {
        var words = ""
        var previous: Character?
        for char in name {
            if char == "_" || char == "." {
                words.append(" ")
            } else {
                if char.isUppercase, let previous, previous.isLowercase { words.append(" ") }
                words.append(char)
            }
            previous = char
        }
        return words.split(separator: " ").joined(separator: " ").lowercased()
    }
}
