import Foundation
import Base

// The place layer: where an answer goes, ranked like the action layer. Evidence in order:
// `named_place`, `follows_up`, then the picture's home. A preview island never takes an added
// answer; a walked island wins a collision.

extension Decide {

    /// The action or a fixed layer's rank line, not the place or picture layer's.
    public static func isActionRankLine(_ note: String) -> Bool {
        note.hasPrefix("[canvas rank]") && !note.hasPrefix("[canvas rank] layer=place")
            && !note.hasPrefix("[canvas rank] layer=picture")
    }

    public struct PlaceRanking: Sendable, Equatable {

        /// Where an answer can go.
        public enum Place: Sendable, Hashable {
            case whiteboard
            case newIsland
            /// A follow-up adds a section to it.
            case island(SurfaceID)

            public var key: String {
                switch self {
                case .whiteboard: "whiteboard"
                case .newIsland: JevAnswers.newIslandKey
                case let .island(surface): "island:" + surface
                }
            }

            /// Two islands collide within `islandTieMargin`, a new one included.
            public var isIsland: Bool { self != .whiteboard }

            public var surface: SurfaceID? {
                if case let .island(surface) = self { return surface }
                return nil
            }
        }

        public enum Evidence: String, Sendable, Equatable {
            case namedPlace = "named_place"
            case followsUp = "follows_up"
            /// A selection, or the island whose follow-up question was clicked.
            case pointed
            /// The person wants to sketch it together on the whiteboard
            /// (`collaborate_on_board`).
            case collaborate
            /// The picture's home: the explanation way's place.
            case home
            /// A large answer with nothing else: a new island.
            case size
            /// The picture entry's form shares (`draw`, `island_answer`) in
            /// `which_action` (`byShares`).
            case share = "which_action_share"
            case none
        }

        public enum Outcome: Sendable, Equatable {
            case take(Place)
            /// The top two within the margin: the person is asked which.
            case collision(Place, Place)
            /// Nothing placed it: the answer is spoken.
            case unplaced
        }

        /// What the layer reads. Built by `TurnRules.placeInputs`.
        public struct Inputs: Sendable {
            public var named: [String: Double]?
            public var followsUp: [String: Double]?
            /// The places this board can put an answer on, in order.
            public var eligible: [Place]
            /// `nil` for keys the board does not hold.
            public var places: [String: Place]
            /// The islands that never receive an added answer.
            public var previews: Set<SurfaceID>
            public var walked: SurfaceID?
            /// The fallbacks, in order, when neither answer placed it.
            public var fallbacks: [(Evidence, Place)]

            public init(named: [String: Double]?, followsUp: [String: Double]?, eligible: [Place],
                        places: [String: Place], previews: Set<SurfaceID>, walked: SurfaceID?,
                        fallbacks: [(Evidence, Place)]) {
                self.named = named
                self.followsUp = followsUp
                self.eligible = eligible
                self.places = places
                self.previews = previews
                self.walked = walked
                self.fallbacks = fallbacks
            }
        }

        public let evidence: Evidence
        public let raw: [String: Double]?
        public let eligible: [Place]
        public let rescaled: [(place: Place, value: Double)]
        public let margin: Double
        public let ceiling: Double
        public let floor: Double
        /// An eligibility fact that changed the outcome (`walk_ruling`, `preview_beside`), or `none`.
        public let rule: String
        public let outcome: Outcome

        public static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.evidence == rhs.evidence && lhs.outcome == rhs.outcome && lhs.eligible == rhs.eligible
                && lhs.rescaled.map(\.place) == rhs.rescaled.map(\.place)
                && lhs.rescaled.map(\.value) == rhs.rescaled.map(\.value)
        }

        /// `nil` on a collision or when nothing placed it.
        public var taken: Place? {
            if case let .take(place) = outcome { return place }
            return nil
        }

        public var chosenByPerson: Bool { evidence == .namedPlace || evidence == .pointed }

        public static func rank(_ inputs: Inputs, t: Thresholds) -> PlaceRanking {
            var usedPreview = false
            func eligible(_ place: Place) -> Place? { inputs.eligible.contains(place) ? place : nil }
            /// A preview island maps to a new island beside it.
            func place(_ key: String) -> Place? {
                if key == JevAnswers.NamedPlace.whiteboard.rawValue { return eligible(.whiteboard) }
                // `island` is the folded choice (no probabilities): a new island.
                if key == JevAnswers.newIslandKey || key == JevAnswers.NamedPlace.island.rawValue {
                    return eligible(.newIsland)
                }
                guard let named = inputs.places[key] else { return nil }
                if let surface = named.surface, inputs.previews.contains(surface) {
                    usedPreview = true
                    return eligible(.newIsland)
                }
                return eligible(named)
            }
            func order(_ shares: [Place: Double]) -> [(place: Place, value: Double)] {
                let total = shares.values.reduce(0, +)
                guard total > 0 else { return [] }
                return inputs.eligible.compactMap { place in shares[place].map { (place: place, value: $0 / total) } }
                    .enumerated().sorted { a, b in
                        a.element.value == b.element.value ? a.offset < b.offset : a.element.value > b.element.value
                    }.map(\.element)
            }
            /// A collision unless the walk ruling breaks it.
            func decided(_ ranked: [(place: Place, value: Double)]) -> (Outcome, Double, String) {
                guard let top = ranked.first else { return (.unplaced, t.placeTieMargin, "none") }
                guard let second = ranked.dropFirst().first else { return (.take(top.place), t.placeTieMargin, "none") }
                let margin = top.place.isIsland && second.place.isIsland ? t.islandTieMargin : t.placeTieMargin
                guard top.value - second.value < margin, top.value < t.placeTieCeiling else {
                    return (.take(top.place), margin, "none")
                }
                if let walked = inputs.walked, top.place.isIsland, second.place.isIsland {
                    if top.place == .island(walked) { return (.take(top.place), margin, "walk_ruling") }
                    if second.place == .island(walked) { return (.take(second.place), margin, "walk_ruling") }
                }
                return (.collision(top.place, second.place), margin, "none")
            }
            func made(_ evidence: Evidence, _ raw: [String: Double]?, _ ranked: [(place: Place, value: Double)],
                      _ outcome: Outcome, margin: Double, floor: Double, rule: String) -> PlaceRanking {
                let rule = rule == "none" && usedPreview ? "preview_beside" : rule
                return PlaceRanking(evidence: evidence, raw: raw, eligible: inputs.eligible, rescaled: ranked,
                                    margin: margin, ceiling: t.placeTieCeiling, floor: floor, rule: rule,
                                    outcome: outcome)
            }
            // 1. A place the person named.
            if let named = inputs.named, !named.isEmpty,
               (named[JevAnswers.NamedPlace.none.rawValue] ?? 0) < t.choiceConfidenceFloor {
                var shares: [Place: Double] = [:]
                for (key, value) in named where key != JevAnswers.NamedPlace.none.rawValue {
                    if let target = place(key) { shares[target, default: 0] += value }
                }
                let ranked = order(shares)
                if !ranked.isEmpty {
                    let (outcome, margin, rule) = decided(ranked)
                    return made(.namedPlace, named, ranked, outcome, margin: margin,
                                floor: t.choiceConfidenceFloor, rule: rule)
                }
            }
            // 2. Pointing (a selection, a clicked follow-up's island) comes before Jev's follow-up reading.
            if let pointed = inputs.fallbacks.first(where: { $0.0 == .pointed }),
               let target = eligible(pointed.1) {
                return made(.pointed, nil, [(place: target, value: 1)], .take(target), margin: t.placeTieMargin,
                            floor: 0, rule: "none")
            }
            // 3. The follow-up place. `new_subject` keeps its share in the rescaling and is no place.
            if let follows = inputs.followsUp, !follows.isEmpty {
                var shares: [Place: Double] = [:]
                var newSubject = 0.0
                for (key, value) in follows {
                    if key == JevAnswers.newSubjectKey { newSubject += value; continue }
                    if let target = place(key) { shares[target, default: 0] += value }
                }
                let total = shares.values.reduce(0, +) + newSubject
                if total > 0 {
                    let ranked = order(shares).map { (place: $0.place, value: $0.value * (total - newSubject) / total) }
                    let rest = newSubject / total
                    // A collision needs both places above `new_subject`.
                    let placesOnly = ranked.filter { $0.value > rest }
                    let (outcome, margin, rule) = decided(placesOnly)
                    switch outcome {
                    case .collision:
                        return made(.followsUp, follows, ranked, outcome, margin: margin, floor: t.followUpFloor,
                                    rule: rule)
                    case let .take(target) where rule == "walk_ruling"
                        || (ranked.first { $0.place == target }?.value ?? 0) >= t.followUpFloor:
                        return made(.followsUp, follows, ranked, outcome, margin: margin, floor: t.followUpFloor,
                                    rule: rule)
                    default: break
                    }
                }
            }
            // 4. The fallbacks: collaborate, the picture's home, size.
            for (evidence, fallback) in inputs.fallbacks where evidence != .pointed {
                if let target = eligible(fallback) {
                    return made(evidence, nil, [(place: target, value: 1)], .take(target), margin: t.placeTieMargin,
                                floor: 0, rule: "none")
                }
            }
            return made(.none, nil, [], .unplaced, margin: t.placeTieMargin, floor: 0, rule: "none")
        }

        /// With no person-chosen place, the `draw` and `island_answer` shares decide; close and
        /// under `placeTieCeiling`, Canvas asks. The home breaks only an exact tie.
        public static func byShares(draw: Double?, island: Double?, home: Place, t: Thresholds) -> PlaceRanking {
            var shares: [(place: Place, value: Double)] = []
            if let draw { shares.append((place: .whiteboard, value: draw)) }
            if let island { shares.append((place: .newIsland, value: island)) }
            let eligible = shares.map(\.place)
            let ordered = shares.sorted { $0.value > $1.value }
            func made(_ outcome: Outcome, _ rule: String) -> PlaceRanking {
                PlaceRanking(evidence: .share, raw: nil, eligible: eligible, rescaled: ordered, margin: t.placeTieMargin,
                             ceiling: t.placeTieCeiling, floor: 0, rule: rule, outcome: outcome)
            }
            guard let top = ordered.first else { return made(.take(home), "home") }
            guard let second = ordered.dropFirst().first else { return made(.take(top.place), "none") }
            if top.value - second.value < t.placeTieMargin, top.value < t.placeTieCeiling {
                return made(.collision(top.place, second.place), "none")
            }
            if top.value == second.value { return made(.take(home), "home_breaks_tie") }
            return made(.take(top.place), "none")
        }

        /// `[canvas rank] layer=place evidence=… <question>=… eligible=…
        /// rescaled=… margin=… ceiling=… floor=… rule=… outcome=…`.
        public func traceLine(group: String) -> String {
            func f(_ value: Double) -> String { String(format: "%.2f", value) }
            let rawPart = raw.map { values in
                values.sorted { $0.value == $1.value ? $0.key < $1.key : $0.value > $1.value }
                    .filter { $0.value >= 0.005 }.map { "\($0.key)=\(f($0.value))" }.joined(separator: ",")
            } ?? "unread"
            let question = evidence == .followsUp ? "follows_up" : "named_place"
            let rescaledPart = rescaled.isEmpty ? "none"
                : rescaled.map { "\($0.place.key)=\(f($0.value))" }.joined(separator: ",")
            let outcomePart: String = switch outcome {
            case let .take(place): "take:" + place.key
            case let .collision(top, second): "collision:\(top.key)/\(second.key)->ask_choose"
            case .unplaced: "unplaced"
            }
            return "[canvas rank] layer=place group=\(group) evidence=\(evidence.rawValue)"
                + " \(question)=\(rawPart.isEmpty ? "none" : rawPart)"
                + " eligible=\(eligible.map(\.key).joined(separator: ",")) rescaled=\(rescaledPart)"
                + " margin=\(f(margin)) ceiling=\(f(ceiling)) floor=\(f(floor)) rule=\(rule) outcome=\(outcomePart)"
        }
    }
}
