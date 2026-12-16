import Base
import Foundation
import Whiteboard

// The example record compiled into a drawing and a walk with no model call; subject-neutral: items, places, moves.

extension CollaborationPrompt {
    static let storedRecordRule = "The message's `example` is the record of the example already drawn: its items, "
        + "places and steps, with the ids the drawing has. Use only the record's states; never recompute them. Each "
        + "of your steps that finishes one of the record's steps leaves the places exactly as that step's `state` says."

    static let recordStepsRule = "The example's `steps` are the walk: write one step per record step, in order, "
        + "doing exactly its moves, so the places hold what that step's `state` says. Each step's `say` gives its "
        + "moves' clauses."
}

extension CollaborationPlan {
    static let walkTitleID = "walk_title"
    static let walkSetupID = "walk_setup"

    /// The whiteboard is not text-heavy; it shows things and numbers, the voice explains.
    static let boardNoteWords = 6

    static func boardWords(_ text: String, words: Int = boardNoteWords) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let parts = trimmed.split(whereSeparator: \.isWhitespace)
        guard parts.count > words else { return trimmed }
        var out = parts.prefix(words).joined(separator: " ")
        while let last = out.last, ",;:-–—".contains(last) { out.removeLast() }
        return out
    }

    /// The example's opening is the scene the voice says; it is never drawn.
    static func titleAndSetup(title: String, firstStep: String, opening: String?,
                              setupID: () -> String) -> [CollaborationOp] {
        if let opening = opening?.trimmingCharacters(in: .whitespacesAndNewlines), !opening.isEmpty {
            Trace.line("example opening spoken only, not drawn chars=\(opening.count)")
        }
        return [.createNode(id: title, label: stepTitle(firstStep), kind: .note, parent: nil, source: nil)]
    }

    static func stepTitle(_ title: String) -> String {
        let short = boardWords(title)
        if short != title.trimmingCharacters(in: .whitespacesAndNewlines) {
            Trace.line("example step title shortened words=\(title.split(whereSeparator: \.isWhitespace).count)"
                       + " kept=\(boardNoteWords)")
        }
        return short
    }

    static func legendEntry(_ style: String, _ meaning: String) -> String {
        "\(style): " + boardWords(meaning, words: 4)
    }

    /// `nil` when it cannot be compiled: connections, no places or steps, an item in zero or two places at start, or an unreplayable move.
    static func compiled(_ record: ExampleRecord) -> (ops: [CollaborationOp], drafts: [WalkScript.Draft])? {
        if let form = record.primitives {
            let made = compiledPrimitives(record, form: form)
            if made == nil {
                Trace.line("example form=primitives compiled=no reason=the form has no step; no picture")
            }
            return made
        }
        guard record.connections.isEmpty, !record.places.isEmpty, !record.steps.isEmpty,
              record.replayed().problems.isEmpty else { return nil }
        let start = record.startState
        for item in record.items where start.values.filter({ $0.contains(item.id) }).count != 1 { return nil }
        for (_, held) in start where Set(held).count != held.count { return nil }
        var taken = Set(record.items.map(\.id) + record.places.map(\.id))
        func fresh(_ base: String) -> String {
            var id = base
            var number = 2
            while taken.contains(id) { id = base + "_\(number)"; number += 1 }
            taken.insert(id)
            return id
        }
        let title = fresh(walkTitleID)
        var ops = titleAndSetup(title: title, firstStep: record.steps[0].title, opening: record.opening,
                                setupID: { fresh(walkSetupID) })
        var places = record.places
        let loose = places.filter { $0.group == nil && $0.holds.isEmpty }
        if loose.count >= 3, !places.contains(where: { $0.group != nil }) {
            let name = inferredGroupName(loose.map(\.label))
            places = places.map { place in
                var out = place
                if place.group == nil, place.holds.isEmpty { out.group = name }
                return out
            }
        }
        var counts: [String: Int] = [:]
        for place in places { if let group = place.group { counts[group, default: 0] += 1 } }
        var groupIDs: [String: String] = [:]
        for place in places {
            var parent: String?
            if let group = place.group, (counts[group] ?? 0) >= 2 {
                if groupIDs[group] == nil {
                    let id = fresh("group_\(groupIDs.count + 1)")
                    groupIDs[group] = id
                    ops.append(.createNode(id: id, label: group, kind: .container, parent: nil, source: nil))
                }
                parent = groupIDs[group]
            }
            ops.append(.createNode(id: place.id, label: place.label, kind: .container, parent: parent, source: nil))
        }
        func itemLabel(_ item: ExampleRecord.Item) -> String {
            item.label.isEmpty ? (item.value ?? item.id) : item.label
        }
        for place in places {
            for id in place.holds {
                guard let item = record.items.first(where: { $0.id == id }) else { return nil }
                ops.append(.createNode(id: item.id, label: itemLabel(item), kind: .action, parent: place.id, source: nil))
            }
        }
        let styles = Array(Set(record.steps.flatMap { $0.marks.map(\.style) })).sorted()
        if !styles.isEmpty {
            let text = styles.map { style in legendEntry(style, record.legend[style] ?? defaultLegend(style)) }
            ops.append(.createNode(id: fresh("legend"), label: shortened(text.joined(separator: " · "), limit: 120),
                                   kind: .note, parent: nil, source: nil))
        }
        // A record that gives step values shows them even when it names no readout.
        let readout = record.readout?.isEmpty == false || record.steps.contains { !$0.values.isEmpty }
        let drafts = record.steps.enumerated().map { index, step -> WalkScript.Draft in
            var stepOps: [CollaborationOp] = [.update(id: title, label: stepTitle(step.title))]
            for (key, label) in step.labels.sorted(by: { $0.key < $1.key }) {
                if let id = record.places.first(where: { $0.id == key || $0.label == key })?.id ?? groupIDs[key] {
                    stepOps.append(.update(id: id, label: label))
                }
            }
            var clauses: [String] = []
            for move in step.moves {
                stepOps.append(.move(id: move.item, to: move.before.map { .before($0) } ?? .into(move.to)))
                if readout, let value = step.values[move.item], let item = record.items.first(where: { $0.id == move.item }) {
                    stepOps.append(.update(id: move.item, label: ExampleForm.labelled(itemLabel(item), value)))
                }
                let words = move.clause ?? "\(record.label(move.item)) goes to \(record.label(move.to))"
                clauses.append(cued(words, item: move.item, label: record.label(move.item), first: clauses.isEmpty))
            }
            for mark in step.marks {
                stepOps.append(.restyle(id: mark.item, style: WalkStyle(rawValue: mark.style) ?? .current))
                if readout, !step.moves.contains(where: { $0.item == mark.item }), let value = step.values[mark.item],
                   let item = record.items.first(where: { $0.id == mark.item }) {
                    stepOps.append(.update(id: mark.item, label: ExampleForm.labelled(itemLabel(item), value)))
                }
            }
            // A value on an item the step neither moves nor marks is drawn too.
            if readout {
                let handled = Set(step.moves.map(\.item) + step.marks.map(\.item))
                for (key, value) in step.values.sorted(by: { $0.key < $1.key }) where !handled.contains(key) {
                    guard let item = record.items.first(where: { $0.id == key }) else { continue }
                    stepOps.append(.update(id: key, label: ExampleForm.labelled(itemLabel(item), value)))
                }
            }
            var narration = step.title.trimmingCharacters(in: .whitespacesAndNewlines)
            if !narration.isEmpty, !".!?".contains(narration.last!) { narration += "." }
            // Short clauses read as one list of cued beats: "321, then 452, then 173."
            let short = clauses.allSatisfy { WalkScript.cuedIDs($0).count <= 1 && spokenWords($0) <= 3 }
            if !clauses.isEmpty { narration += " " + clauses.joined(separator: short ? ", " : "; ") + "." }
            return WalkScript.Draft(narration: narration, ops: stepOps)
        }
        return (ops, drafts)
    }

    /// Drawing ops with no model call; a node with edges never moves; a thing entering a holder later starts free.
    /// Every move is seen as it is said: a moved thing the Statement does not name gets its own cued clause. Nil only when the form has no step.
    static func compiledPrimitives(_ record: ExampleRecord, form: ExampleForm)
        -> (ops: [CollaborationOp], drafts: [WalkScript.Draft])? {
        guard !form.steps.isEmpty else { return nil }
        let states = form.snapshots
        let start = states[0]
        var taken = Set(form.things.map(\.id) + form.holders.map(\.id) + form.tables.map(\.id) + form.plots.map(\.id)
                        + form.plots.flatMap { $0.points.map(\.id) })
        func fresh(_ base: String) -> String {
            // A table drawn as a block must never read as the code layer.
            var stem = base.replacingOccurrences(of: CollaborationPrompt.codeLineIDPrefix, with: "c_")
            if stem.isEmpty { stem = "part" }
            var id = stem
            var number = 2
            while taken.contains(id) { id = stem + "_\(number)"; number += 1 }
            taken.insert(id)
            return id
        }
        let holderIDs = Set(form.holders.map(\.id))
        let nodes = Set(states.flatMap { $0.links.flatMap { [$0.from, $0.to] } })
        let heldEver = Set(states.flatMap { $0.holders.values.joined() })
        let pointIDs = Set(form.plots.flatMap { $0.points.map(\.id) })
        // An item shows its value once ("4", not "4 · 4").
        func shown(_ id: String, in snapshot: ExampleForm.Snapshot) -> String {
            ExampleForm.labelled(boardWords(form.label(id)), form.displayReadout(id, in: snapshot))
        }
        var tokens: [String: String] = [:]
        func token(_ item: String) -> String {
            if let id = tokens[item] { return id }
            let id = fresh("t_" + item)
            tokens[item] = id
            return id
        }
        var onBoard = Set<String>()
        func member(_ thing: String) -> String { nodes.contains(thing) ? (tokens[thing] ?? thing) : thing }

        let title = fresh(walkTitleID)
        var ops = titleAndSetup(title: title, firstStep: form.steps[0].title, opening: form.opening,
                                setupID: { fresh(walkSetupID) })

        // Three or more empty holders sharing a label word stay in one row in one box.
        let emptyAtStart = form.holders.filter { (start.holders[$0.id] ?? []).isEmpty }
        var groupID: String?
        if emptyAtStart.count >= 3 {
            let name = inferredGroupName(emptyAtStart.map(\.label))
            if name != "Places" {
                let id = fresh("group_1")
                groupID = id
                ops.append(.createNode(id: id, label: name, kind: .container, parent: nil, source: nil))
            }
        }
        for holder in form.holders {
            let parent = (start.holders[holder.id] ?? []).isEmpty ? groupID : nil
            ops.append(.createNode(id: holder.id, label: shown(holder.id, in: start), kind: .container, parent: parent,
                                   source: nil))
        }
        for thing in form.things where nodes.contains(thing.id) {
            ops.append(.createNode(id: thing.id, label: shown(thing.id, in: start), kind: .action, parent: nil,
                                   source: nil))
        }
        for link in start.links {
            ops.append(.connect(from: link.from, to: link.to, condition: link.label))
        }
        for holder in form.holders {
            for id in start.holders[holder.id] ?? [] {
                if nodes.contains(id) {
                    ops.append(.addToken(id: token(id), for: id, into: holder.id, label: nil))
                } else {
                    ops.append(.createNode(id: id, label: shown(id, in: start), kind: .action, parent: holder.id,
                                           source: nil))
                    onBoard.insert(id)
                }
            }
        }

        // The opening shows the input; a thing entering a holder later is drawn free.
        let heldAtStart = Set(start.holders.values.joined())
        var drawnFree: [String] = []
        for thing in form.things where heldEver.contains(thing.id) && !heldAtStart.contains(thing.id)
            && !nodes.contains(thing.id) && !pointIDs.contains(thing.id) {
            ops.append(.createNode(id: thing.id, label: shown(thing.id, in: start), kind: .action, parent: nil,
                                   source: nil))
            onBoard.insert(thing.id)
            drawnFree.append(thing.id)
        }
        if !drawnFree.isEmpty {
            Trace.line("example free things drawn at the opening count=\(drawnFree.count) "
                       + "ids=\(drawnFree.joined(separator: ","))")
        }

        // A free thing is drawn only when some step changes it; one no step changes is said, not drawn.
        var leftOff: [String] = []
        for thing in form.things where !nodes.contains(thing.id) && !heldEver.contains(thing.id)
            && !pointIDs.contains(thing.id) {
            guard form.changes(thing.id) else { leftOff.append(thing.id); continue }
            ops.append(.createNode(id: thing.id, label: shown(thing.id, in: start), kind: .note,
                                   parent: nil, source: nil))
            onBoard.insert(thing.id)
        }
        if !leftOff.isEmpty {
            Trace.line("example free things left off the board count=\(leftOff.count) ids=\(leftOff.joined(separator: ","))")
        }

        // Every snapshot counts toward the table size, so changing a cell never shifts neighbouring columns.
        struct Block {
            var id: String
            var label: String
            var rows: (ExampleForm.Snapshot) -> [(key: String, cells: [String])]
            var header: [String]
            var widths: [Int] = []
            var rowLines: [Int] = []
            func table(_ snapshot: ExampleForm.Snapshot) -> CanvasTable {
                CanvasTable(columns: header, rows: rows(snapshot).map(\.cells),
                            columnCharacters: widths, rowLines: rowLines)
            }
            func lineID(_ key: String, in snapshot: ExampleForm.Snapshot) -> String? {
                rows(snapshot).firstIndex { $0.key == key }.map { "\(id)_\($0 + 2)" }
            }
        }
        var blocks: [Block] = form.tables.map { table in
            Block(id: fresh("tbl_" + table.id), label: table.label, rows: { snapshot in
                (snapshot.tables[table.id]?.rows ?? []).map { ($0.id, $0.cells) }
            }, header: table.columns)
        }
        for index in blocks.indices {
            let count = blocks[index].header.count
            var widths = blocks[index].header.map { max(6, min(24, $0.count)) }
            for state in states {
                for row in blocks[index].rows(state) {
                    for (column, cell) in row.cells.enumerated() where column < count {
                        widths[column] = max(widths[column], min(24, cell.count))
                    }
                }
            }
            let rowCount = states.map { blocks[index].rows($0).count }.max() ?? 0
            var rowLines = Array(repeating: 1, count: rowCount + 1)
            for state in states {
                let rows = [blocks[index].header] + blocks[index].rows(state).map(\.cells)
                for (row, cells) in rows.enumerated() {
                    for (column, cell) in cells.enumerated() where column < count {
                        let lines = CanvasTable.wrapped(cell, characters: widths[column]).components(separatedBy: "\n").count
                        rowLines[row] = max(rowLines[row], lines)
                    }
                }
            }
            blocks[index].widths = widths
            blocks[index].rowLines = rowLines
            ops.append(.table(id: blocks[index].id, title: blocks[index].label,
                              table: blocks[index].table(start), nextTo: title))
        }
        func rowLine(_ id: String, in snapshot: ExampleForm.Snapshot) -> String? {
            if let index = form.tables.firstIndex(where: { $0.id == id }) { return blocks[index].id }
            let parts = id.split(separator: ":", maxSplits: 1).map(String.init)
            let key = parts.first ?? id
            for block in blocks {
                guard let line = block.lineID(key, in: snapshot) else { continue }
                guard parts.count == 2 else { return line }
                if let column = block.header.firstIndex(where: { $0.caseInsensitiveCompare(parts[1]) == .orderedSame }) {
                    return "\(line)_c\(column + 1)"
                }
                if let column = Int(parts[1]), column >= 1, column <= block.header.count { return "\(line)_c\(column)" }
                return line
            }
            return nil
        }

        // Mathematical geometry stays one plot, rather than a graph of sample nodes.
        let plotWidth = 420.0, plotHeight = 280.0, margin = 56.0
        var origins: [String: String] = [:]
        var scales: [String: (x: (Double) -> Double, y: (Double) -> Double)] = [:]
        for plot in form.plots {
            let seen = plot.curve + states.flatMap { state in plot.points.compactMap { state.points[$0.id]?.at } }
            var xs = seen.map(\.x), ys = seen.map(\.y)
            if xs.isEmpty { xs = [0, 1] }
            if ys.isEmpty { ys = [0, 1] }
            var (xMin, xMax) = (xs.min()!, xs.max()!)
            var (yMin, yMax) = (ys.min()!, ys.max()!)
            if xMax - xMin < 1e-9 { xMin -= 1; xMax += 1 }
            if yMax - yMin < 1e-9 { yMin -= 1; yMax += 1 }
            let sx = { (x: Double) in margin + (x - xMin) / (xMax - xMin) * plotWidth }
            let sy = { (y: Double) in margin + plotHeight - (y - yMin) / (yMax - yMin) * plotHeight }
            scales[plot.id] = (sx, sy)
            origins[plot.id] = plot.id
            var paths: [[[Double]]] = [
                [[margin, margin], [margin, margin + plotHeight], [margin + plotWidth, margin + plotHeight]],
            ]
            let curve = plot.curve.sorted { $0.x < $1.x }
            if curve.count >= 2 { paths.append(curve.map { [sx($0.x), sy($0.y)] }) }
            let captions: [CanvasObject.Geometry.Caption] = [
                .init(plot.x, x: margin + plotWidth / 2 - 20, y: margin + plotHeight + 26),
                .init(plot.y, x: 8, y: 26),
                .init(ExampleForm.format(xMin), x: margin - 8, y: margin + plotHeight + 5),
                .init(ExampleForm.format(xMax), x: margin + plotWidth - 14, y: margin + plotHeight + 5),
                .init(ExampleForm.format(yMax), x: 8, y: margin - 8),
                .init(ExampleForm.format(yMin), x: 8, y: margin + plotHeight - 12),
            ]
            ops.append(.geometry(id: plot.id, label: plot.label,
                                 geometry: .init(width: plotWidth + 2 * margin, height: plotHeight + 2 * margin,
                                                 paths: paths, captions: captions)))
            for marker in plot.points {
                guard let now = start.points[marker.id] else { continue }
                ops.append(.geometry(id: marker.id, label: pointLabel(now, plot: plot),
                                     geometry: .init(width: 240, height: 50, dot: true)))
                ops.append(.move(id: marker.id, to: .offset(from: plot.id, dx: sx(now.at.x) - 10, dy: sy(now.at.y) - 25)))
            }
        }
        func plotOf(_ point: String) -> ExampleForm.Plot? { form.plots.first { $0.points.contains { $0.id == point } } }

        let styles = Array(Set(form.steps.flatMap { step in
            step.ops.compactMap { op -> String? in if case let .mark(_, style) = op { return style } else { return nil } }
        })).sorted()
        if !styles.isEmpty {
            let text = styles.map { legendEntry($0, defaultLegend($0)) }
            ops.append(.createNode(id: fresh("legend"), label: shortened(text.joined(separator: " · "), limit: 120),
                                   kind: .note, parent: nil, source: nil))
        }

        func drawnID(_ id: String, in snapshot: ExampleForm.Snapshot) -> String? {
            if nodes.contains(id) || holderIDs.contains(id) || onBoard.contains(id) || pointIDs.contains(id) || origins[id] != nil { return id }
            return rowLine(id, in: snapshot)
        }

        var drafts: [WalkScript.Draft] = []
        var lit: [String] = []
        for index in form.steps.indices {
            let step = form.steps[index]
            let before = states[index], after = states[index + 1]
            var stepOps: [CollaborationOp] = [.update(id: title, label: stepTitle(step.title))]
            var moved: [(id: String, label: String, to: String)] = []
            var cues: [(id: String, label: String)] = []
            var changed = Set<String>()
            var current = before
            let expanded = form.expandedOps(ofStep: index, before: before)
            for (position, op) in expanded.enumerated() {
                switch op {
                case let .put(thing, into, place):
                    var anchor: String?
                    switch place {
                    case .back: anchor = nil
                    case .front: anchor = current.holders[into]?.first { $0 != thing }
                    case let .before(other): anchor = other
                    }
                    let target: CollaborationOp.MoveTarget = anchor.map { .before(member($0)) } ?? .into(into)
                    if nodes.contains(thing) {
                        if tokens[thing] == nil {
                            stepOps.append(.addToken(id: token(thing), for: thing, into: into, label: nil))
                            if anchor != nil { stepOps.append(.move(id: token(thing), to: target)) }
                        } else {
                            stepOps.append(.move(id: token(thing), to: target))
                        }
                    } else if !onBoard.contains(thing) {
                        // No parent until its explicit put, so a new item cannot jump ahead of items moved in this frame.
                        stepOps.append(.createNode(id: thing, label: shown(thing, in: after), kind: .action, parent: nil,
                                                   source: nil))
                        onBoard.insert(thing)
                        stepOps.append(.move(id: thing, to: target))
                    } else {
                        stepOps.append(.move(id: thing, to: target))
                    }
                    moved.append((thing, form.label(thing), form.label(into)))
                case let .take(thing):
                    // A thing taken and put again in one step travels; deleting it here would re-create it in place.
                    let putAgain = expanded[(position + 1)...].contains { later in
                        if case let .put(again, _, _) = later { return again == thing }
                        return false
                    }
                    if putAgain {
                        // Kept on the board; the put below moves it.
                    } else if nodes.contains(thing), let id = tokens[thing] {
                        stepOps.append(.delete(id: id))
                        tokens[thing] = nil
                    } else if onBoard.contains(thing) {
                        stepOps.append(.delete(id: thing))
                        onBoard.remove(thing)
                    }
                    cues.append((thing, form.label(thing)))
                case let .mark(thing, style):
                    if let id = drawnID(thing, in: after) {
                        stepOps.append(.restyle(id: id, style: WalkStyle(rawValue: style) ?? .current))
                        cues.append((id, form.label(thing)))
                    }
                case let .set(thing, _, _):
                    changed.insert(thing)
                case let .link(link):
                    if let existing = current.link(link.from, link.to) {
                        if let label = link.label, label != existing.label {
                            stepOps.append(.delete(id: DrawPlanner.edgeID(from: existing.from, to: existing.to)))
                            stepOps.append(.connect(from: existing.from, to: existing.to, condition: label))
                        }
                    } else {
                        stepOps.append(.connect(from: link.from, to: link.to, condition: link.label))
                    }
                    cues.append((link.to, form.label(link.to)))
                case let .unlink(from, to):
                    if let existing = current.link(from, to) {
                        stepOps.append(.delete(id: DrawPlanner.edgeID(from: existing.from, to: existing.to)))
                    }
                case let .point(id, _, _):
                    changed.insert(id)
                case .cell, .addRow, .collect:
                    break
                }
                current = form.applying(op, to: current).snapshot
            }
            for thing in changed.sorted() {
                if let plot = plotOf(thing), let origin = origins[plot.id], let scale = scales[plot.id],
                   let now = after.points[thing] {
                    stepOps.append(.move(id: thing, to: .offset(from: origin, dx: scale.x(now.at.x) - 10, dy: scale.y(now.at.y) - 25)))
                    stepOps.append(.update(id: thing, label: pointLabel(now, plot: plot)))
                    cues.append((thing, now.label))
                } else if nodes.contains(thing) || holderIDs.contains(thing) || onBoard.contains(thing) {
                    stepOps.append(.update(id: thing, label: shown(thing, in: after)))
                    cues.append((thing, form.label(thing)))
                }
            }
            // Row and cell ids survive each snapshot, so the walk can focus either.
            var nowLit: [String] = []
            for block in blocks {
                let old = block.table(before), new = block.table(after)
                if new != old {
                    stepOps.append(.table(id: block.id, title: block.label, table: new, nextTo: title))
                    for row in new.rows.indices where row >= old.rows.count || old.rows[row] != new.rows[row] {
                        for column in new.columns.indices {
                            let was = row < old.rows.count && column < old.rows[row].count ? old.rows[row][column] : ""
                            let now = column < new.rows[row].count ? new.rows[row][column] : ""
                            if was != now { nowLit.append("\(block.id)_\(row + 2)_c\(column + 1)") }
                        }
                    }
                }
            }
            for id in step.focus { if let line = rowLine(id, in: after), !nowLit.contains(line) { nowLit.append(line) } }
            for id in lit where !nowLit.contains(id) { stepOps.append(.restyle(id: id, style: .normal)) }
            for id in nowLit { stepOps.append(.restyle(id: id, style: .current)) }
            lit = nowLit
            for id in step.focus {
                if let drawn = drawnID(id, in: after), drawn != rowLine(id, in: after) {
                    cues.append((drawn, form.label(id)))
                }
            }
            // Net out a transient move before a removal rather than move a deleted id.
            let deleted = Set(stepOps.compactMap { op -> String? in
                if case let .delete(id) = op { return id }; return nil
            })
            stepOps.removeAll { op in
                switch op {
                case let .move(id, _), let .update(id, _), let .restyle(id, _), let .annotate(id, _):
                    return deleted.contains(id)
                default: return false
                }
            }
            moved.removeAll { deleted.contains($0.id) }
            cues.removeAll { deleted.contains($0.id) }
            let narration = formNarration(step.say, title: step.title, moved: moved, cues: cues)
            drafts.append(WalkScript.Draft(narration: narration, ops: stepOps))
        }
        Trace.line("example form=primitives compiled parts=\(form.partsSummary) steps=\(drafts.count) "
                   + "tokens=\(tokens.count) tables=\(blocks.count)")
        return (ops, drafts)
    }

    static func pointLabel(_ marker: ExampleForm.Plot.Marker, plot: ExampleForm.Plot) -> String {
        "\(marker.label) (\(ExampleForm.format(marker.at.x)), \(ExampleForm.format(marker.at.y)))"
            + (marker.note.map { " · " + $0 } ?? "")
    }

    /// A moved thing the Statement does not name gets a cued "<thing> goes to <holder>" clause at the end.
    static func formNarration(_ say: String, title: String, moved: [(id: String, label: String, to: String)],
                              cues: [(id: String, label: String)]) -> String {
        var text = say.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.isEmpty { text = title.trimmingCharacters(in: .whitespacesAndNewlines) }
        var done = Set<String>()
        var unnamed: [(id: String, label: String, to: String)] = []
        for move in moved where done.insert(move.id).inserted {
            if let at = uncuedWord(move.label, in: text) {
                text.insert(contentsOf: "⟨hl:\(move.id)⟩ ", at: at)
            } else {
                unnamed.append(move)
            }
        }
        for cue in cues where done.insert(cue.id).inserted {
            if let at = uncuedWord(cue.label, in: text) { text.insert(contentsOf: "⟨hl:\(cue.id)⟩ ", at: at) }
        }
        if !unnamed.isEmpty {
            while let last = text.last, ".;!?".contains(last) { text.removeLast() }
            text += (text.isEmpty ? "" : "; ") + unnamed.map { "⟨hl:\($0.id)⟩ \($0.label) goes to \($0.to)" }
                .joined(separator: ", ")
        }
        if let last = text.last, !".!?".contains(last) { text += "." }
        return text
    }

    static func uncuedWord(_ word: String, in text: String) -> String.Index? {
        guard !word.isEmpty else { return nil }
        var search = text.startIndex..<text.endIndex
        while let found = text.range(of: word, range: search) {
            search = found.upperBound..<text.endIndex
            let before = found.lowerBound > text.startIndex ? text[text.index(before: found.lowerBound)] : " "
            let after = found.upperBound < text.endIndex ? text[found.upperBound] : " "
            guard !(before.isLetter || before.isNumber || before == "_"),
                  !(after.isLetter || after.isNumber || after == "_") else { continue }
            let head = text[..<found.lowerBound]
            if let open = head.range(of: "⟨", options: .backwards),
               head.range(of: "⟩", options: .backwards).map({ $0.lowerBound < open.lowerBound }) ?? true {
                continue
            }
            return found.lowerBound
        }
        return nil
    }

    /// The cue goes right before the words naming the item, so it is said once.
    static func cued(_ clause: String, item: String, label: String, first: Bool) -> String {
        var words = clause.trimmingCharacters(in: .whitespacesAndNewlines)
        if first, words.lowercased().hasPrefix("then ") { words = String(words.dropFirst(5)) }
        while let last = words.last, ".;".contains(last) { words.removeLast() }
        let marker = "⟨hl:\(item)⟩"
        if !label.isEmpty, let range = words.range(of: label) {
            let before = range.lowerBound == words.startIndex || !(words[words.index(before: range.lowerBound)].isLetter
                || words[words.index(before: range.lowerBound)].isNumber)
            if before { return String(words[..<range.lowerBound]) + marker + " " + String(words[range.lowerBound...]) }
        }
        // A clause that starts with a connective and names no item: the label goes in front once.
        let lead = words.split(separator: " ").first.map { $0.lowercased() } ?? ""
        if WalkScript.connectives.contains(lead), !label.isEmpty {
            return marker + " " + label + ", " + words
        }
        return marker + " " + words
    }

    static func spokenWords(_ text: String) -> Int {
        CueMarkers.strip(text).split(whereSeparator: \.isWhitespace).count
    }

    static func inferredGroupName(_ labels: [String]) -> String {
        let sets = labels.map { Set($0.lowercased().split(separator: " ").map(String.init).filter { $0.count >= 3 }) }
        guard let first = sets.first else { return "Places" }
        let shared = sets.dropFirst().reduce(first) { $0.intersection($1) }
        guard let word = shared.sorted().first else { return "Places" }
        return word.prefix(1).uppercased() + word.dropFirst() + "s"
    }

    static func defaultLegend(_ style: String) -> String {
        switch style {
        case "current": "being handled now"
        case "queued": "waiting its turn"
        case "visited": "done"
        default: "as before"
        }
    }

    /// One beat per move lights the move's line, so the spoken number is the lit row; rows are `<codeID>_<line>`.
    static func compiledCode(record: ExampleRecord, map: CodeLineMap, codeID: String) -> [WalkScript.Draft] {
        var drafts: [WalkScript.Draft] = []
        var lit: Int?
        func light(_ line: Int, into ops: inout [CollaborationOp]) {
            if let lit, lit != line { ops.append(.restyle(id: "\(codeID)_\(lit)", style: .normal)) }
            if lit != line { ops.append(.restyle(id: "\(codeID)_\(line)", style: .current)) }
            lit = line
        }
        let detailed = codeWalkDetailedSteps(record)
        var summarized = 0
        for (index, step) in record.steps.enumerated() {
            let number = index + 1
            let stepLine = map.map.first { $0.step == number && $0.move == nil }?.line
            var ops: [CollaborationOp] = []
            var said: [String] = []
            if let stepLine { light(stepLine, into: &ops) }
            let titled = step.title.trimmingCharacters(in: .whitespacesAndNewlines)
            said.append(titled + (stepLine.map { ", line \($0)" } ?? "") + ".")
            // The first pass is walked move by move; later steps are one beat each (a full walk ran past 180 s).
            guard index < detailed else {
                summarized += 1
                for move in step.moves {
                    ops.append(.move(id: move.item, to: move.before.map { .before($0) } ?? .into(move.to)))
                }
                if !step.moves.isEmpty {
                    let names = step.moves.map { record.label($0.item) }
                    said.append("The same lines run for " + (names.count > 1
                        ? names.dropLast().joined(separator: ", ") + " and " + names.last! : names[0]) + ".")
                }
                for mark in step.marks {
                    ops.append(.restyle(id: mark.item, style: WalkStyle(rawValue: mark.style) ?? .current))
                }
                drafts.append(WalkScript.Draft(narration: said.joined(separator: " "), ops: ops, line: stepLine,
                                               state: number))
                continue
            }
            for (offset, move) in step.moves.enumerated() {
                let entry = map.map.first { $0.step == number && $0.move == offset + 1 }
                    ?? map.map.first { $0.step == number && $0.move != nil }
                if let line = entry?.line { light(line, into: &ops) }
                ops.append(.move(id: move.item, to: move.before.map { .before($0) } ?? .into(move.to)))
                // `shows` is said only when it is a worked value ("=") about this item.
                let label = record.label(move.item)
                let clause = move.clause ?? "\(label) goes to \(record.label(move.to))"
                var words = [String]()
                if let shows = entry?.shows?.trimmingCharacters(in: .whitespacesAndNewlines), shows.contains("="),
                   !record.items.contains(where: { $0.id != move.item && shows.contains(record.label($0.id)) }) {
                    words.append(shows)
                }
                words.append(cued(clause, item: move.item, label: label, first: true))
                if let line = entry?.line { words.append("line \(line)") }
                var sentence = words.joined(separator: ", ")
                if !sentence.contains("⟨hl:") { sentence = "⟨hl:\(move.item)⟩ " + sentence }
                said.append(sentence + ".")
            }
            for mark in step.marks {
                ops.append(.restyle(id: mark.item, style: WalkStyle(rawValue: mark.style) ?? .current))
            }
            drafts.append(WalkScript.Draft(narration: said.joined(separator: " "), ops: ops, line: stepLine,
                                           state: number))
        }
        Trace.line("code walk length detailed_steps=\(min(detailed, record.steps.count)) summarized_steps=\(summarized)"
                   + " beats=\(drafts.reduce(0) { $0 + WalkScript.cuedIDs($1.narration).count + 1 })")
        return drafts
    }

    /// The first pass ends before a step whose title starts like an earlier one; at most 14 moves, at least one step.
    static func codeWalkDetailedSteps(_ record: ExampleRecord) -> Int {
        var seen = Set<String>()
        var moves = 0
        for (index, step) in record.steps.enumerated() {
            let lead = step.title.lowercased().split(separator: " ").prefix(2).joined(separator: " ")
            if index > 0, !lead.isEmpty, seen.contains(lead) { return index }
            if index > 0, moves + step.moves.count > 14 { return index }
            seen.insert(lead)
            moves += step.moves.count
        }
        return record.steps.count
    }

    /// Mirrors how the planner moves members: into a box goes to its back, before a member takes its slot. A token counts as its item.
    static func placeStates(start: [String: [String]], ops: [CollaborationOp], drafts: [WalkScript.Draft])
        -> [ExampleRecord.State] {
        var holds = start
        var tokenFor: [String: String] = [:]
        func item(_ id: String) -> String {
            if let item = tokenFor[id] { return item }
            if id.hasPrefix("t_") { return String(id.dropFirst(2)) }
            if let range = id.range(of: "_t_") { return id.replacingCharacters(in: range, with: "_") }
            return id
        }
        func box(of id: String) -> String? { holds.first { $0.value.contains(id) }?.key }
        func apply(_ op: CollaborationOp) {
            switch op {
            case let .createNode(id, _, kind, parent, _):
                if kind == .container, holds[id] == nil { holds[id] = [] }
                if let parent, holds[parent] != nil, kind != .note { holds[parent]?.append(id) }
            case let .addToken(id, node, into, _):
                tokenFor[id] = node
                holds[into, default: []].append(id)
            case let .move(id, .into(into)):
                guard box(of: id) != into else { return }
                for key in holds.keys { holds[key]?.removeAll { $0 == id } }
                holds[into, default: []].append(id)
            case let .move(id, .before(member)):
                guard let into = box(of: member), member != id else { return }
                for key in holds.keys { holds[key]?.removeAll { $0 == id } }
                let at = holds[into]?.firstIndex(of: member) ?? holds[into]?.endIndex ?? 0
                holds[into]?.insert(id, at: at)
            case let .move(id, _):
                for key in holds.keys { holds[key]?.removeAll { $0 == id } }
            case let .delete(id):
                holds[id] = nil
                for key in holds.keys { holds[key]?.removeAll { $0 == id } }
            default:
                return
            }
        }
        for op in ordered(normalized(ops), board: CollaborationBoard()) { apply(op) }
        return drafts.map { draft in
            for op in ordered(normalized(draft.ops), board: CollaborationBoard()) { apply(op) }
            return holds.mapValues { $0.map(item) }
        }
    }
}
