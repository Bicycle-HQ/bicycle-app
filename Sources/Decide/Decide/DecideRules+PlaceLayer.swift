import Foundation
import Base

// The place layer's rules: the ranking is pure (`Decide.PlaceRanking`); the board supplies eligible
// places and fallbacks.

extension Decide.TurnRules {

    // MARK: Eligibility facts

    /// Islands that never receive an added answer: previews, a skill's PR card, a change map, and a
    /// non-visual place while the turn wants a visual answer.
    var previewIslands: Set<SurfaceID> {
        var previews = Set(board.previewProjects.keys).union(board.servedIslands.map(\.surface))
        if let card = board.skillIsland?.preview { previews.insert(card) }
        let wantsVisual = visualDefaultReason != nil
        for place in board.places where place.kind == .island {
            let surface = place.address.surface
            if surface.hasPrefix("preview-") || Decide.ChangeMapAction.isChangeMap(surface) { previews.insert(surface) }
            // A follow-up on the island in view stays on it.
            if wantsVisual, surface != board.islandInView, !isWhiteboard(place.address),
               !isVisualAnswer(place.address) { previews.insert(surface) }
        }
        return previews
    }

    /// Ruling 6: a question during a walk is answered on the same picture.
    var walkedIsland: SurfaceID? {
        guard let paused = board.pausedWalk, paused.surface == .island, !paused.ended else { return nil }
        return paused.island
    }

    func placeOption(_ key: String) -> Decide.PlaceRanking.Place? {
        if let surface = Decide.PlaceWalk.islandSurface(key: key, board: board) { return .island(surface) }
        if let half = board.report(optionKey: key) {
            let points = half.about == .changes ? half.entry.changes : half.entry.findings
            let surface = points.compactMap { $0.shown ?? $0.address }.map(\.surface).first
            if let surface, board.places.contains(where: { $0.kind == .island && $0.address.surface == surface }),
               !isWhiteboard(Address(surface: surface)) { return .island(surface) }
            return nil
        }
        guard let place = board.place(key: key) else { return nil }
        if place.kind == .whiteboardElement || isWhiteboard(place.address) { return .whiteboard }
        return nil
    }

    /// `home` overrides the way's home.
    func placeInputs(home: Decide.PlaceRanking.Place? = nil) -> Decide.PlaceRanking.Inputs {
        typealias Place = Decide.PlaceRanking.Place
        // A drawing goes on the whiteboard, an island answer on an island.
        let allowsWhiteboard = answerForm != "island_answer"
        let allowsIsland = answerForm != "draw"
        let previews = previewIslands
        var eligible: [Place] = []
        if allowsWhiteboard, channels.best(for: [.spatial]) != nil { eligible.append(.whiteboard) }
        if allowsIsland, channels.best(for: [.exact]) != nil {
            eligible.append(.newIsland)
            for place in board.places where place.kind == .island {
                guard let surface = Decide.PlaceWalk.islandSurface(key: place.key, board: board),
                      !previews.contains(surface), !eligible.contains(.island(surface)) else { continue }
                eligible.append(.island(surface))
            }
        }
        let named = answers?.probabilities[JevAnswers.Key.namedPlace.rawValue]
            ?? answers?.namedPlace.map { [$0.value.rawValue: $0.confidence] }
        let follows = answers?.probabilities[JevAnswers.Key.followsUp.rawValue]
            ?? answers?.followsUp.map { [$0.value: $0.confidence] }
        var places: [String: Place] = [:]
        for key in Set((named ?? [:]).keys).union((follows ?? [:]).keys) {
            if let place = placeOption(key) { places[key] = place }
        }
        // Fallbacks, in order: a click keeps what it clicked; a selection or a clicked follow-up's island is what the person pointed at.
        var fallbacks: [(Decide.PlaceRanking.Evidence, Place)] = []
        if let selection = turn.anchors.first {
            if isWhiteboard(selection) {
                fallbacks.append((.pointed, .whiteboard))
            } else if let surface = Decide.PlaceWalk.islandSurface(key: selection.optionKey, board: board)
                        ?? board.places.first(where: { $0.kind == .island && $0.address.surface == selection.surface })
                            .map(\.address.surface) {
                fallbacks.append((.pointed, previews.contains(surface) ? .newIsland : .island(surface)))
            }
        } else if let origin, !previews.contains(origin),
                  board.places.contains(where: { $0.kind == .island && $0.address.surface == origin }) {
            fallbacks.append((.pointed, .island(origin)))
        }
        if let collaborate = answers?.collaborateOnBoard, collaborate >= t.collaborateOnBoard {
            fallbacks.append((.collaborate, .whiteboard))
        }
        if let home {
            fallbacks.append((.home, home))
        } else if choice(answers?.answerShape) == .process || passesExplainGate {
            // No way chosen: the process is drawn, as `process()` did.
            let way = explainSelection().explanation
            fallbacks.append((.home, way.map { Decide.wayPlace($0) == .island ? Place.newIsland : Place.whiteboard } ?? Place.whiteboard))
        }
        if answers?.answerSize.map(t.isLargeAnswer) == true { fallbacks.append((.size, .newIsland)) }
        return Decide.PlaceRanking.Inputs(named: named, followsUp: follows, eligible: eligible, places: places,
                                          previews: previews, walked: walkedIsland, fallbacks: fallbacks)
    }

    var placeRanking: Decide.PlaceRanking { Decide.PlaceRanking.rank(placeInputs(), t: t) }

    /// An island that already answers the request gets no copy: the voice answers from it and the
    /// view moves there.
    var sameAnswerIsland: (island: SurfaceID?, line: String) {
        let cut = t.sameAnswerCut
        guard let shares = answers?.probabilities[JevAnswers.Key.sameAnswer.rawValue], !shares.isEmpty else {
            return (nil, "[canvas rank] layer=same_answer same_answer=unanswered cut=\(cut) outcome=place")
        }
        let listed = shares.sorted { $0.value > $1.value }.map { "\($0.key)=\(Self.p($0.value))" }
            .joined(separator: ",")
        let previews = previewIslands
        let top = shares.compactMap { key, share -> (surface: SurfaceID, share: Double)? in
            guard let surface = Decide.PlaceWalk.islandSurface(key: key, board: board),
                  !previews.contains(surface) else { return nil }
            return (surface, share)
        }.max { $0.share < $1.share }
        let same = top.flatMap { $0.share >= cut ? $0.surface : nil }
        return (same, "[canvas rank] layer=same_answer same_answer=\(listed) cut=\(cut)"
                    + " outcome=\(same.map { "show:" + $0 } ?? "place")")
    }

    var followedDrawing: Address? {
        guard let key = answers?.followsUp?.value, let place = board.place(key: key),
              place.kind == .whiteboardElement else { return nil }
        return place.address
    }

    // MARK: Building the place

    /// `unplaced` hands back to `otherwise` (the spoken default).
    func placedAnswer(_ ranking: Decide.PlaceRanking, otherwise: () -> Decide.TurnPlan) -> Decide.TurnPlan {
        let line = ranking.traceLine(group: answerForm ?? "answer")
        var made: Decide.TurnPlan
        switch ranking.outcome {
        case .unplaced:
            made = otherwise()
        case let .collision(top, second):
            made = placeAsk(top, second)
        case let .take(place):
            made = built(place, by: ranking.evidence)
            // Only a new island the person did not choose, not queued for a deep run, with no walk playing.
            if place == .newIsland, !ranking.chosenByPerson, made.queuesForDeepRun == nil, walkedIsland == nil,
               board.pausedWalk == nil, made.placement == .newIsland {
                let same = sameAnswerIsland
                if let surface = same.island {
                    let address = Address(surface: surface)
                    made = plan(.answer, pieces: [voice(about: address)], budget: .full, actions: [.show(address)])
                    made.answeredOn = address
                }
                made.planNotes.append(same.line)
            }
        }
        made.placeLine = line
        return made
    }

    func built(_ place: Decide.PlaceRanking.Place, by evidence: Decide.PlaceRanking.Evidence) -> Decide.TurnPlan {
        switch place {
        case .whiteboard:
            switch evidence {
            case .pointed: return whiteboard(target: turn.anchors.first)
            case .collaborate: return whiteboard(target: nil, together: true)
            case .home: return process(budget: passesExplainGate && choice(answers?.answerShape) != .process
                                       ? .gistAndNudge : nil)
            case .followsUp:
                // A follow-up on a drawing is drawn beside it or changes it when the action layer
                // chose a drawing; else the voice answers and the view moves there.
                guard let drawing = followedDrawing else { return whiteboard(target: nil) }
                if answerForm == "draw" { return whiteboard(target: drawing) }
                return plan(.answer, pieces: [voice(about: drawing)], budget: .full, actions: [.show(drawing)])
            default:
                // A named whiteboard with nothing on it to point at runs the way selection, at the
                // gist.
                let onBoard = target.flatMap { isWhiteboard($0) ? $0 : nil }
                if onBoard == nil {
                    let selection = explainSelection(namedWhiteboard: true)
                    if selection.explanation != nil { return explained(selection, budget: .gistAndNudge) }
                }
                return whiteboard(target: onBoard)
            }
        case .newIsland:
            if evidence == .home {
                return process(budget: passesExplainGate && choice(answers?.answerShape) != .process
                               ? .gistAndNudge : nil)
            }
            return island(amend: nil)
        case let .island(surface):
            let address = Address(surface: surface)
            // A named island reads like a follow-up too, so `answer_size` decides spoken vs section.
            let size = followUpSize
            let selected = evidence == .pointed ? turn.anchors.first.flatMap { $0.surface == surface ? $0 : nil } : nil
            let long = evidence == .pointed || answerForm == "island_answer" || size.long
            let part = selected ?? followUpPart(on: surface)
            var made: Decide.TurnPlan
            if long {
                made = island(amend: selected ?? address)
            } else {
                // A short follow-up is spoken and the view moves to its part; never a new island.
                made = plan(.answer, pieces: [voice(about: part)], budget: .full, actions: [.show(part)])
            }
            // Answer now, fill later: while the subject's deep run works, a section answer is also
            // queued for it.
            if long, let held = board.skillIsland, held.surface == surface, held.deepRunOpen,
               let run = held.deepRun {
                made.queuesForDeepRun = turn.text
                made.queuedForRun = run
                made.authorSkill = made.authorSkill ?? PresentationSkill.normalisedID(held.skill)
                made.planNotes.append("[canvas island-plan] follow-up answered now and queued for the deep run"
                                      + " island=\(surface)")
            }
            made.planNotes.append("[canvas island-plan] follow-up island=\(surface) by=\(evidence.rawValue)"
                                  + " \(size.read) outcome=\(long ? "section" : "spoken") part=\(part.optionKey)")
            return made
        }
    }

    /// P(`answer_size` ≥ `answerSizeIslandFrom`) at `choiceConfidenceFloor` is long (a section),
    /// else spoken.
    var followUpSize: (long: Bool, read: String) {
        let levels = answers?.probabilities[JevAnswers.Key.answerSize.rawValue] ?? [:]
        let from = Int(t.answerSizeIslandFrom.rounded(.up))
        if !levels.isEmpty {
            // Levels are keyed from 0; `answerSizeIslandFrom` counts from 1.
            let p = levels.filter { (Int($0.key) ?? -1) + 1 >= from }.values.reduce(0, +)
            return (p >= t.choiceConfidenceFloor, "answer_size p_long=\(Self.p(p)) level_from=\(from)"
                        + " cut=\(t.choiceConfidenceFloor)")
        }
        let large = answers?.answerSize.map(t.isLargeAnswer) ?? false
        return (large, "answer_size mean=\(Self.p(answers?.answerSize?.level)) level_from=\(from) levels=none")
    }

    /// The part of `surface` a follow-up is about: the block Jev's `target`
    /// or `thing_on_board` names there, else the island.
    func followUpPart(on surface: SurfaceID) -> Address {
        for named in [jevTarget, thingOnBoard] {
            if let named, named.surface == surface, named.part != nil { return named }
        }
        return Address(surface: surface)
    }

    /// Whether `surface` is a listed island an answer can be written into.
    func takesAnswer(_ surface: SurfaceID) -> Bool {
        board.places.contains { $0.kind == .island && $0.address.surface == surface && $0.takesAnswer }
    }

    /// Surface vs surface asks "draw it, or an island?"; two islands that take an answer ask "which island?".
    func placeAsk(_ top: Decide.PlaceRanking.Place, _ second: Decide.PlaceRanking.Place) -> Decide.TurnPlan {
        guard top.isIsland, second.isIsland else { return askToChoose("draw", "island_answer") }
        let open = [top, second].map { $0.surface ?? JevAnswers.newIslandKey }.filter { $0 == JevAnswers.newIslandKey || takesAnswer($0) }
        guard open.count == 2 else {
            return island(amend: open.first.map { Address(surface: $0) })
        }
        return askWhichIsland(open[0], open[1], request: heardWords, again: false, forAnswer: true)
    }
}
