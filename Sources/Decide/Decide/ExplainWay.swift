import Foundation
import Base

// `which_action` decides whether a turn shows a picture; this selection decides only which kind. Bicycle
// picks: the higher U leads, and an equal U goes to the way that walks on the island.

extension Decide {

    /// The U of every way, the chosen main way, its supports and its place.
    struct ExplainWaySelection {
        /// Every scored way's U, in `ExplainWay.scored` order.
        let scores: [(way: ExplainWay, u: Double)]
        /// `nil` when every main U is 0: today's drawing.
        let explanation: Explanation?
        /// `on_data_structure` when it forced the state walk, else `nil`.
        var forcedBy: Double? = nil
        /// Every main way by the U that chose the main way, highest first; ties keep `tieOrder`.
        var ranked: [(way: ExplainWay, u: Double)] = []
        /// `nil` when Jev sent no `named_picture` probabilities.
        var named: (kind: String, p: Double, cut: Double, used: Bool)? = nil
        var picture: PictureRanking? = nil

        var mainU: Double {
            max(scores.filter { ExplainWay.mains.contains($0.way) }.map(\.u).max() ?? 0, forcedBy ?? 0)
        }

        var runnerUp: (way: ExplainWay, u: Double)? {
            let mains = scores.filter { ExplainWay.mains.contains($0.way) && $0.way != explanation?.main }
            return mains.max { $0.u < $1.u }
        }

        /// `[canvas] explain way U=state_walk:0.90,… main=… supports=… place=… runner_up=…`.
        var traceLine: String {
            let forced = forcedBy.map { "[canvas] explain way forced state_walk on_data_structure=\(String(format: "%.2f", $0)) " } ?? ""
            let u = scores.map { "\($0.way.rawValue):\(String(format: "%.2f", $0.u))" }.joined(separator: ",")
            guard let explanation else { return forced + "[canvas] explain way U=\(u) main=none supports=none place=none" + namedLine }
            let supports = explanation.supports.isEmpty ? "none" : explanation.supports.map(\.rawValue).joined(separator: ",")
            let second = runnerUp.map { "\($0.way.rawValue):\(String(format: "%.2f", $0.u))" } ?? "none"
            return forced + "[canvas] explain way U=\(u) main=\(explanation.main.rawValue) supports=\(supports)"
                + " place=\(explanation.place.rawValue) runner_up=\(second)" + namedLine
        }

        /// ` named_picture=flowchart:0.98 cut=0.70 used=yes`, or
        /// ` named_picture=none` when Jev sent no probabilities for it.
        var namedLine: String {
            guard let named else { return " named_picture=none" }
            return " named_picture=\(named.kind):\(String(format: "%.2f", named.p))"
                + " cut=\(String(format: "%.2f", named.cut)) used=\(named.used ? "yes" : "no")"
        }
    }

    /// The analogy is its own support at this `explanation_need` (of 4) with `newcomer` at
    /// `Explanation.valueCut`.
    static let analogyExplanationNeed = 3.0

    /// Anything the person may mark up goes on the whiteboard.
    static let whiteboardWays: Set<ExplainWay> = [.stateWalk, .stateMachine]
    /// The exchange ways and every way whose home is the island.
    static let islandWays: Set<ExplainWay> = Set([ExplainWay.sequence, .swimlane, .structure]
        + ExplainWay.mains.filter { $0.home == .island })
    /// The main ways in tie order: an equal U goes to a way that walks on the island.
    static let tieOrder: [ExplainWay] = ExplainWay.mains.filter { islandWays.contains($0) }
        + ExplainWay.mains.filter { !islandWays.contains($0) }

    /// Island ways on the island, whiteboard ways on the whiteboard, the rest where the selection
    /// put it.
    static func wayPlace(_ explanation: Explanation) -> Explanation.Place {
        if islandWays.contains(explanation.main) { return .island }
        if whiteboardWays.contains(explanation.main) { return .whiteboard }
        return explanation.place
    }

    /// A missing answer counts as 0. `explanationNeed` is 0 to 4.
    static func selectExplainWay(_ answers: JevAnswers?, namedWhiteboard: Bool, explanationNeed: Double? = nil,
                                 wantsPicture: Bool = true, t: Thresholds) -> ExplainWaySelection {
        let things = answers?.actsOnThings ?? 0
        let state = answers?.stateChanges ?? 0
        let actors = answers?.actorsExchange ?? 0
        let implement = answers?.implement ?? 0
        let dataStructure = answers?.onDataStructure ?? 0
        func u(_ way: ExplainWay) -> Double {
            switch way {
            case .stateWalk: things * state
            // A decision is kept off a state walk by its data structure, not by `acts_on_things`.
            case .flowchart: (answers?.branches ?? 0) * (1 - dataStructure)
            case .sequence: actors
            // One literal question.
            case .pipeline: answers?.fixedStages ?? 0
            case .causeChain: answers?.causalChain ?? 0
            case .timeline: answers?.timeOrder ?? 0
            case .structure: (answers?.structureOnly ?? 0) * (1 - state)
            case .swimlane: answers?.handsOff ?? 0
            case .stateMachine: (answers?.namedStates ?? 0) * (1 - dataStructure)
            // One literal question each (J1).
            case .schema: answers?.tablesAndRelations ?? 0
            case .dataFlow: answers?.dataPath ?? 0
            case .saidVsBuilt: answers?.planVersusBuilt ?? 0
            // Without `measured_numbers` the chart's U is 0.
            case .chart: answers?.measuredNumbers ?? 0
            case .comparison: answers?.compares ?? 0
            case .code: implement * things
            case .analogy: 0
            }
        }
        let scores = ExplainWay.scored.map { (way: $0, u: u($0)) }
        // `on_data_structure` at 0.5 is a floor under the state walk's U, not an override.
        let structureWalk = dataStructure >= 0.5 && (answers?.structureOnly ?? 0) < 0.5
            && (answers?.namedStates ?? 0) < 0.5
        func leadU(_ way: ExplainWay) -> Double {
            way == .stateWalk && structureWalk ? max(u(way), dataStructure) : u(way)
        }
        // Highest U among the main ways; ties go to the earlier way in `tieOrder`.
        var main: (way: ExplainWay, u: Double)?
        for way in tieOrder {
            let value = leadU(way)
            if value > (main?.u ?? 0) { main = (way, value) }
        }
        // A named kind at its cut leads only when some main way scored; a chart still needs measured numbers.
        let namedAnswer = answers?.namedPicture
        let picture = PictureRanking.rank(
            named: answers?.probabilities[JevAnswers.Key.namedPicture.rawValue],
            mains: tieOrder.map { (way: $0, u: leadU($0)) },
            measuredNumbers: answers?.measuredNumbers ?? 0, wantsPicture: wantsPicture, t: t)
        let namedWay = picture.evidence == .namedPicture
            ? picture.taken.flatMap(ExplainWay.init(rawValue:)).flatMap { ExplainWay.mains.contains($0) ? $0 : nil }
            : nil
        if let namedWay, main != nil { main = (namedWay, leadU(namedWay)) }
        let named = namedAnswer.map { (kind: $0.kind.rawValue, p: $0.p, cut: t.namedPictureCut,
                                       used: namedWay != nil && main != nil) }
        // The structure walk is forced (the example writer may not decline it) when it won with `on_data_structure` under it.
        let forced = structureWalk && main?.way == .stateWalk
        guard let main else {
            return ExplainWaySelection(scores: scores, explanation: nil, named: named, picture: picture)
        }
        let room = max(0, t.explainWayMaxPieces - 1)
        var ranked = [ExplainWay.comparison, .code]
            .map { (way: $0, u: u($0)) }
            .filter { $0.u >= t.explainWayCostLine }
            .sorted { $0.u > $1.u }
            .map(\.way)
        // The analogy has no U: it follows the scored supports.
        let newcomer = answers?.newcomer ?? 0
        if (explanationNeed ?? 0) >= analogyExplanationNeed, newcomer >= Explanation.valueCut {
            ranked.append(.analogy)
        }
        let supports = ranked.prefix(room)
        // The way's home unless the person named the whiteboard; a way with no home is placed by `you_can_change_it`.
        let byChange: Explanation.Place = (answers?.youCanChangeIt ?? 0) >= t.explainWayPlaceCut ? .whiteboard : .island
        let place: Explanation.Place = namedWhiteboard ? .whiteboard : (main.way.home ?? byChange)
        var explanation = Explanation(main: main.way, supports: Array(supports), place: place,
                                      newcomer: newcomer, implement: implement,
                                      compares: answers?.compares ?? 0, exactValues: answers?.exactValues ?? 0,
                                      forced: forced)
        // The best-ranked way that needs no example is kept for when the example writer declines.
        let rankedMains = tieOrder.enumerated()
            .map { (index: $0.offset, way: $0.element, u: leadU($0.element)) }
            .sorted { $0.u != $1.u ? $0.u > $1.u : $0.index < $1.index }
            .map { (way: $0.way, u: $0.u) }
        if let best = rankedMains.first(where: { $0.way != main.way && $0.u > 0 && !$0.way.needsExample(onIsland: true) }) {
            explanation.fallback = Explanation.Fallback(way: best.way, u: best.u, cut: t.explainWayFallbackCut)
        }
        return ExplainWaySelection(scores: scores, explanation: explanation, forcedBy: forced ? dataStructure : nil,
                                   ranked: rankedMains, named: named, picture: picture)
    }
}

// For `CanvasMac picture-check`: the chosen way, scored against a labelled question set.
extension Decide {
    public struct ExplainWayChoice: Sendable {
        /// The main way's raw value, `nil` when every main U is 0.
        public let main: String?
        public let mainU: Double
        public let forced: Bool
        /// Every main way's U, highest first.
        public let mains: [(way: String, u: Double)]
    }

    public static func explainWayChoice(_ answers: JevAnswers, t: Thresholds = .shipped) -> ExplainWayChoice {
        let selection = selectExplainWay(answers, namedWhiteboard: false, t: t)
        let mains = selection.scores.filter { ExplainWay.mains.contains($0.way) }
            .map { (way: $0.way.rawValue, u: $0.u) }.sorted { $0.u > $1.u }
        return ExplainWayChoice(main: selection.explanation?.main.rawValue, mainU: selection.mainU,
                                forced: selection.forcedBy != nil, mains: mains)
    }
}

// The picture layer: `named_picture` rescaled over eligible kinds wins at `namedPictureCut`; else
// the highest way score, read unrescaled.
extension Decide {

    public struct PictureRanking: Sendable, Equatable {
        public enum Evidence: String, Sendable, Equatable {
            case namedPicture = "named_picture"
            case wayScores = "way_scores"
            case none
        }

        public enum Outcome: Sendable, Equatable {
            case take(String)
            case unplaced
        }

        public let evidence: Evidence
        public let raw: [String: Double]?
        public let eligible: [String]
        public let rescaled: [(key: String, value: Double)]
        public let floor: Double
        public let outcome: Outcome

        public static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.evidence == rhs.evidence && lhs.outcome == rhs.outcome && lhs.eligible == rhs.eligible
                && lhs.rescaled.map(\.key) == rhs.rescaled.map(\.key)
                && lhs.rescaled.map(\.value) == rhs.rescaled.map(\.value)
        }

        /// The kind taken: an `ExplainWay` raw value or `table`.
        public var taken: String? {
            if case let .take(kind) = outcome { return kind }
            return nil
        }

        public var takenShare: Double { rescaled.first { $0.key == taken }?.value ?? 0 }

        public static let tableKey = JevAnswers.NamedPicture.table.rawValue
        static let noneKey = JevAnswers.NamedPicture.none.rawValue

        static func rank(named: [String: Double]?, mains: [(way: ExplainWay, u: Double)], measuredNumbers: Double,
                         wantsPicture: Bool, t: Thresholds) -> PictureRanking {
            // A named kind needs no main-way score; a chart still needs measured numbers.
            var eligible: [String] = []
            for main in mains where main.way != .chart || measuredNumbers >= Explanation.valueCut {
                eligible.append(main.way.rawValue)
            }
            eligible += [tableKey, JevAnswers.NamedPicture.map.rawValue,
                         JevAnswers.NamedPicture.otherPicture.rawValue, noneKey]
            func made(_ evidence: Evidence, _ rescaled: [(key: String, value: Double)], _ outcome: Outcome,
                      floor: Double) -> PictureRanking {
                PictureRanking(evidence: evidence, raw: named, eligible: eligible, rescaled: rescaled, floor: floor,
                               outcome: outcome)
            }
            if let named, !named.isEmpty {
                var mass: [String: Double] = [:]
                for (key, value) in named { mass[eligible.contains(key) ? key : noneKey, default: 0] += value }
                let total = mass.values.reduce(0, +)
                if total > 0 {
                    let rescaled = eligible.compactMap { key in mass[key].map { (key: key, value: $0 / total) } }
                        .enumerated().sorted { a, b in
                            a.element.value == b.element.value ? a.offset < b.offset : a.element.value > b.element.value
                        }.map(\.element)
                    if let top = rescaled.first, top.key != noneKey, top.value >= t.namedPictureCut {
                        return made(.namedPicture, rescaled, .take(top.key), floor: t.namedPictureCut)
                    }
                }
            }
            let scored = mains.filter { eligible.contains($0.way.rawValue) && $0.u > 0 }
                .enumerated().sorted { a, b in
                    a.element.u == b.element.u ? a.offset < b.offset : a.element.u > b.element.u
                }.map { (key: $0.element.way.rawValue, value: $0.element.u) }
            guard wantsPicture, let top = scored.first else {
                return made(.none, scored, .unplaced, floor: t.namedPictureCut)
            }
            return made(.wayScores, scored, .take(top.key), floor: 0)
        }

        /// `[canvas rank] layer=picture evidence=… named_picture=… eligible=…
        /// rescaled=… floor=… outcome=…`. On the way
        /// scores, `rescaled` lists the U values as read.
        public func traceLine(group: String) -> String {
            func f(_ value: Double) -> String { String(format: "%.2f", value) }
            let rawPart = raw.map { values in
                values.sorted { $0.value == $1.value ? $0.key < $1.key : $0.value > $1.value }
                    .filter { $0.value >= 0.005 }.map { "\($0.key)=\(f($0.value))" }.joined(separator: ",")
            } ?? "unanswered"
            let rescaledPart = rescaled.isEmpty ? "none" : rescaled.map { "\($0.key)=\(f($0.value))" }
                .joined(separator: ",")
            let outcomePart: String = switch outcome {
            case let .take(kind): "take:" + kind
            case .unplaced: "unplaced"
            }
            return "[canvas rank] layer=picture group=\(group) evidence=\(evidence.rawValue)"
                + " named_picture=\(rawPart.isEmpty ? "none" : rawPart) eligible=\(eligible.joined(separator: ","))"
                + " \(evidence == .wayScores ? "u" : "rescaled")=\(rescaledPart)"
                + " floor=\(f(floor)) outcome=\(outcomePart)"
        }
    }
}
