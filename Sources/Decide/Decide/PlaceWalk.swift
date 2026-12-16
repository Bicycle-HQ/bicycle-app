import Foundation
import Base

// Finds what the person asks to see in steps: step 1 picks a place, steps 2 and 3 a block or part inside it. Nothing carries to the next turn.

extension Decide {

    public enum PlaceWalk {

        public static let maxDescriptionBytes = 200

        /// Above this many options, `which_part` offers blocks only, not
        /// their nodes, rows and items.
        public static let maxOneCallOptions = 30

        /// Each whiteboard drawing is a choice too, so `target`, `walk_subject` and
        /// `thing_on_board` can name the drawing meant by "it".
        public static func surfaceOptions(_ board: BoardState) -> [JevAnswers.Option] {
            let drawings = board.places.filter(\.isDrawing)
            return board.places.filter { $0.kind == .island }.flatMap { place -> [JevAnswers.Option] in
                let option = JevAnswers.Option(key: place.key, label: description(of: place, board: board))
                let inside = drawings.filter { $0.address.surface == place.address.surface }
                return [option] + inside.map { JevAnswers.Option(key: $0.key, label: $0.label) }
            }
        }

        /// `nil` for the whiteboard, a drawing, a report or a key the board does not hold.
        public static func islandSurface(key: String, board: BoardState) -> SurfaceID? {
            guard let place = board.place(key: key), place.kind == .island else { return nil }
            let surface = place.address.surface
            guard !board.places.contains(where: { $0.kind == .whiteboardElement && $0.address.surface == surface })
            else { return nil }
            return surface
        }

        /// Structures first, then other blocks, cut at an item boundary to `maxDescriptionBytes`.
        public static func description(of surface: BoardState.Place, board: BoardState) -> String {
            let inside = blocks(under: surface.address, board: board).filter { $0.kind != .control && !$0.isDrawing }
            let ordered = inside.filter { $0.structure != nil } + inside.filter { $0.structure == nil }
            guard !ordered.isEmpty else { return surface.label }
            var text = surface.label + ". Holds: "
            var first = true
            for place in ordered {
                let item = (first ? "" : "; ") + place.label
                if text.utf8.count + item.utf8.count + 1 > maxDescriptionBytes {
                    if first { text += String(place.label.prefix(max(0, maxDescriptionBytes - text.utf8.count - 1))) }
                    break
                }
                text += item
                first = false
            }
            return text + "."
        }

        /// Not blocks inside a table or list.
        public static func blocks(under root: Address, board: BoardState) -> [BoardState.Place] {
            board.places.filter {
                $0.address.surface == root.surface && $0.address.part != nil && $0.parent == nil
                    && ($0.kind == .block || $0.kind == .whiteboardElement)
            }
        }

        public static func parts(of block: Address, board: BoardState) -> [BoardState.Place] {
            (board.parts + board.places).filter { $0.parent == block }
        }

        public static func options(under root: Address, board: BoardState) -> [BoardState.Place] {
            guard let place = board.places.first(where: { $0.address == root }) else { return [] }
            var options = [place]
            for block in blocks(under: root, board: board) {
                options.append(block)
                options += parts(of: block.address, board: board)
            }
            return options
        }

        public static func structures(_ kind: Decide.BoardState.Structure, board: BoardState) -> [Address] {
            board.places.filter { $0.structure == kind }.map(\.address)
        }

        /// At or above this the person named a part and `which_part`'s pick is shown.
        public static let namesPartCut = 0.5

        /// Blocks a person never asks to see.
        static let leftOutCallees: Set<String> = ["CardHeader", "Evidence", "Term", "Separator"]

        static let kindWords: [String: String] = [
            "Flow": "diagram", "Sequence": "diagram", "Table": "table", "ListBlock": "list", "List": "list",
            "Steps": "steps", "Timeline": "timeline", "Image": "image", "ImageBlock": "image",
            "ImageGallery": "images", "Video": "video", "Prose": "text", "TextContent": "text",
            "MarkDownRenderer": "text", "Callout": "callout", "TextCallout": "callout", "CodeBlock": "code",
            "Diff": "diff", "WorldChart": "map", "World": "map", "Stats": "stats", "Stat": "stat",
            "SectionBlock": "sections", "Accordion": "sections", "Tabs": "tabs",
        ]

        static func callee(of place: BoardState.Place) -> String {
            String(place.label.prefix { $0.isLetter || $0.isNumber })
        }

        /// Parts are listed only when the whole list fits in `maxOneCallOptions`; no whole-island option.
        public static func partOptions(under root: Address, board: BoardState) -> [JevAnswers.Option] {
            let shown = blocks(under: root, board: board).filter {
                $0.kind != .control && !leftOutCallees.contains(callee(of: $0))
            }
            var options: [JevAnswers.Option] = []
            var withParts: [JevAnswers.Option] = []
            for block in shown {
                let label = plainLabel(block, board: board)
                let option = JevAnswers.Option(key: block.key, label: label)
                options.append(option)
                withParts.append(option)
                for part in parts(of: block.address, board: board) {
                    let name = part.label.components(separatedBy: ", in ").first ?? part.label
                    withParts.append(JevAnswers.Option(key: part.key, label: "\(name), in \(label)"))
                }
            }
            return withParts.count <= maxOneCallOptions ? withParts : options
        }

        /// "diagram: One turn, end to end", "table: Voice loop, Board",
        /// "text: Canvas is a macOS voice workspace".
        static func plainLabel(_ place: BoardState.Place, board: BoardState) -> String {
            if let structure = place.structure {
                let label = place.label
                let kind: String
                if label.contains("steps list") { kind = "steps" }
                else if label.contains("timeline") { kind = "timeline" }
                else { kind = structure.rawValue }
                var title = ""
                if let open = label.firstIndex(of: "'"), let close = label.lastIndex(of: "'"), open < close {
                    title = String(label[label.index(after: open)..<close])
                } else {
                    let nouns = ["flow diagram", "sequence diagram", "steps list", "timeline", "table", "list"]
                    var rest = label.hasPrefix("the ") ? String(label.dropFirst(4)) : label
                    if let noun = nouns.first(where: { rest.hasSuffix($0) }) { rest = String(rest.dropLast(noun.count)) }
                    title = rest.trimmingCharacters(in: .whitespaces)
                }
                if title.isEmpty {
                    // No title: what its rows or items say.
                    let names = parts(of: place.address, board: board).compactMap { part -> String? in
                        guard let open = part.label.firstIndex(of: "'"),
                              let close = part.label[part.label.index(after: open)...].firstIndex(of: "'")
                        else { return nil }
                        return String(part.label[part.label.index(after: open)..<close])
                    }
                    var seen = Set<String>()
                    title = names.filter { seen.insert($0).inserted }.prefix(4).joined(separator: ", ")
                }
                return title.isEmpty ? kind : "\(kind): \(title)"
            }
            let name = callee(of: place)
            let kind = kindWords[name] ?? (name.hasSuffix("Chart") ? "chart" : name.lowercased())
            var content = ""
            if let open = place.label.firstIndex(of: "\"") {
                let after = place.label[place.label.index(after: open)...]
                content = String(after.prefix { $0 != "\"" })
            } else {
                content = String(place.label.dropFirst(name.count)).trimmingCharacters(in: .whitespaces)
            }
            return content.isEmpty ? kind : "\(kind): \(content)"
        }

        public static func oneOfAKind(_ kind: Decide.BoardState.Structure, in root: Address,
                                      board: BoardState) -> Address? {
            let own = structures(kind, board: board).filter { $0.surface == root.surface }
            return own.count == 1 ? own[0] : nil
        }

        /// `nil` keeps the whole island.
        public static func namedPart(_ answers: JevAnswers?, under root: Address, board: BoardState) -> Address? {
            guard let answers, let names = answers.namesPart, names >= namesPartCut,
                  let key = answers.whichPart?.value else { return nil }
            if let layer = undrawnLayers(under: root, board: board).first(where: { BoardState.sameKey($0.optionKey, key) }) {
                return layer
            }
            let found = (board.places + board.parts).first { BoardState.sameKey($0.key, key) }
            guard let found, found.address.surface == root.surface, found.address != root else { return nil }
            return found.address
        }

        /// A turn naming an undrawn layer adds it instead of replaying the walk already on the island.
        public static func undrawnLayerOptions(under root: Address, board: BoardState) -> [JevAnswers.Option] {
            guard let held = board.skillIsland,
                  let presentation = PresentationSkillRegistry.shared.skill(held.skill)?.presentation else { return [] }
            return undrawnLayers(under: root, board: board).compactMap { layer in
                guard let section = layer.part, let offer = presentation.offers.first(where: { $0.section == section })
                else { return nil }
                return JevAnswers.Option(key: layer.optionKey, label: "\(presentation.sectionLabels[section] ?? section)"
                                         + " (not on the island yet): \(offer.says)")
            }
        }

        static func undrawnLayers(under root: Address, board: BoardState) -> [Address] {
            guard let held = board.skillIsland, held.surface == root.surface, root.part == nil,
                  let presentation = PresentationSkillRegistry.shared.skill(held.skill)?.presentation else { return [] }
            return presentation.layers.compactMap { id in
                guard let section = presentation.offers.first(where: { $0.id == id })?.section,
                      held.anchors.contains(section), !held.drawn.contains(section) else { return nil }
                return Address(surface: held.surface, part: section)
            }
        }

        /// On the same island a weak final pick never replaces a strong pause pick; strong against strong, the final wins (it heard more).
        public static func settle(pause: TurnPlan, final: TurnPlan) -> TurnPlan {
            guard case let .show(kept) = pause.intent, case let .show(shown) = final.intent,
                  kept.surface == shown.surface, kept != shown,
                  let pausePick = pause.showPick, let finalPick = final.showPick,
                  pausePick.strength == .strong, finalPick.strength == .weak else { return final }
            var settled = refine(final, from: shown, to: kept)
            settled.pick = ShowPick(.strong, "kept from the pause plan: \(pausePick.reason)")
            return settled
        }

        public static func refine(_ plan: TurnPlan, from: Address, to: Address) -> TurnPlan {
            var refined = plan
            if refined.intent == .show(from) { refined.intent = .show(to) }
            refined.actions = plan.actions.map { $0 == .show(from) ? .show(to) : $0 }
            refined.pieces = plan.pieces.map { piece in
                var piece = piece
                if piece.target == from { piece.target = to }
                return piece
            }
            return refined
        }
    }
}
