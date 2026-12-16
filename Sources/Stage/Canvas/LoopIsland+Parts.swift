import Foundation
import Base

// One Loop frame's parts, read as the page reads them (mirror of `figureIndex` and `litSets` in openui-island Loop.js).

extension LoopIsland {

    public struct FrameParts: Sendable, Equatable {
        public struct Node: Sendable, Equatable {
            public var id: String
            public var label: String
        }

        public struct Edge: Sendable, Equatable {
            public var from: String
            public var to: String
            public var label: String
            public var pair: String { from + ">" + to }
        }

        public var frame: Int
        public var frameCount: Int
        public var caption: String
        public var readout: String
        public var carries: String?
        public var litNodes: [String]
        public var litEdges: [String]
        public var nodes: [Node]
        public var edges: [Edge]

        /// Split at `·`, each trimmed; the name is the text before the first `:`.
        public var readoutParts: [(name: String, text: String)] {
            readout.split(separator: "·").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }.map { part in
                    let name = part.split(separator: ":", maxSplits: 1).first
                        .map { $0.trimmingCharacters(in: .whitespaces) } ?? part
                    return (name.isEmpty ? part : name, part)
                }
        }
    }

    public static func loopFrameCounts(in document: String) -> [Int] {
        var lines: [String: String] = [:]
        var loops: [[String]] = []
        for raw in document.split(separator: "\n") {
            let line = String(raw)
            guard let statement = OpenUILang.statementID(of: line), lines[statement] == nil else { continue }
            lines[statement] = line
            if let args = callArguments(line, callee: "Loop"), args.count >= 3 { loops.append(args) }
        }
        return loops.map { resolvedIDs($0[2], lines: lines).count }
    }

    /// `frame` is 0-based. `nil` when the statement is not a Loop or the frame is not written.
    public static func frameParts(ofLoop id: String, frame: Int, in document: String) -> FrameParts? {
        var lines: [String: String] = [:]
        for raw in document.split(separator: "\n") {
            let line = String(raw)
            if let statement = OpenUILang.statementID(of: line), lines[statement] == nil { lines[statement] = line }
        }
        guard let loop = lines[id], let loopArgs = callArguments(loop, callee: "Loop"), loopArgs.count >= 3 else {
            return nil
        }
        let frameIDs = resolvedIDs(loopArgs[2], lines: lines)
        guard frameIDs.indices.contains(frame), let frameLine = lines[frameIDs[frame]],
              let frameArgs = callArguments(frameLine, callee: "Frame"), !frameArgs.isEmpty else { return nil }

        var nodes: [FrameParts.Node] = []
        var edges: [FrameParts.Edge] = []
        var nodeOfStatement: [String: String] = [:]
        for figureID in resolvedIDs(loopArgs[1], lines: lines) {
            guard let line = lines[figureID] else { continue }
            if let args = callArguments(line, callee: "Flow"), !args.isEmpty {
                for nodeID in resolvedIDs(args[0], lines: lines) {
                    guard let nodeLine = lines[nodeID], let nodeArgs = callArguments(nodeLine, callee: "FlowNode"),
                          let first = nodeArgs.first, let node = stringLiteral(first) else { continue }
                    let label = nodeArgs.count > 1 ? stringLiteral(nodeArgs[1]) ?? node : node
                    nodeOfStatement[nodeID] = node
                    nodes.append(.init(id: node, label: label))
                }
                if args.count > 1 {
                    for edgeID in resolvedIDs(args[1], lines: lines) {
                        guard let edgeLine = lines[edgeID], let edgeArgs = callArguments(edgeLine, callee: "FlowEdge"),
                              edgeArgs.count >= 2, let from = stringLiteral(edgeArgs[0]),
                              let to = stringLiteral(edgeArgs[1]) else { continue }
                        let label = edgeArgs.count > 2 ? stringLiteral(edgeArgs[2]) ?? "" : ""
                        edges.append(.init(from: from, to: to, label: label))
                    }
                }
            } else if let args = callArguments(line, callee: "Sequence"), !args.isEmpty {
                for participant in literalItems(args[0]) { nodes.append(.init(id: participant, label: participant)) }
                if args.count > 1 {
                    for messageID in resolvedIDs(args[1], lines: lines) {
                        guard let messageLine = lines[messageID],
                              let messageArgs = callArguments(messageLine, callee: "SequenceMessage"),
                              messageArgs.count >= 2, let from = stringLiteral(messageArgs[0]),
                              let to = stringLiteral(messageArgs[1]) else { continue }
                        let label = messageArgs.count > 2 ? stringLiteral(messageArgs[2]) ?? "" : ""
                        edges.append(.init(from: from, to: to, label: label))
                    }
                }
            }
        }
        func items(_ index: Int) -> [String] {
            guard frameArgs.count > index else { return [] }
            return listItems(frameArgs[index]).compactMap { item in
                if let text = stringLiteral(item) { return text }
                return nodeOfStatement[item] ?? (isIdentifier(item) ? item : nil)
            }
        }
        let litEdges = items(2).map { raw -> String in
            // The cue table keys arrows by pair, so the `#n` position is dropped.
            var pair = raw
            if let hash = pair.lastIndex(of: "#"), Int(pair[pair.index(after: hash)...]) != nil {
                pair = String(pair[..<hash])
            }
            let ends = pair.split(separator: ">", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
            return ends.count == 2 ? ends[0] + ">" + ends[1] : pair
        }
        return FrameParts(
            frame: frame, frameCount: frameIDs.count,
            caption: stringLiteral(frameArgs[0])?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "",
            readout: frameArgs.count > 3 ? stringLiteral(frameArgs[3]) ?? "" : "",
            carries: frameArgs.count > 4 ? stringLiteral(frameArgs[4]).flatMap { $0.isEmpty ? nil : $0 } : nil,
            litNodes: items(1), litEdges: litEdges, nodes: nodes, edges: edges)
    }

    static func listItems(_ argument: String) -> [String] {
        let trimmed = argument.trimmingCharacters(in: .whitespaces)
        guard trimmed.hasPrefix("["), trimmed.hasSuffix("]") else { return [] }
        return callArguments("x = L(" + trimmed.dropFirst().dropLast() + ")", callee: "L")?
            .filter { !$0.isEmpty } ?? []
    }

    static func literalItems(_ argument: String) -> [String] {
        listItems(argument).compactMap(stringLiteral)
    }
}

extension CueTable {
    /// Keys are synthetic (`n1`, `e1`, `r1`, `c`): node ids and names may hold spaces or clash with tool tag names.
    public static func loopFrame(island: SurfaceID, statement: String, parts: LoopIsland.FrameParts,
                                 lifetime: FrameMark.Lifetime) -> CueTable {
        func address(_ kind: FrameMarkPart.Kind, _ id: String) -> Address {
            Address(surface: island, part: FrameMarkPart(statement: statement, frame: parts.frame, lifetime: lifetime,
                                                         kind: kind, id: id).part)
        }
        var rows: [Row] = []
        let lit = Set(parts.litNodes)
        let litPairs = Set(parts.litEdges)
        let nodes = parts.nodes.filter { lit.contains($0.id) } + parts.nodes.filter { !lit.contains($0.id) }
        for (index, node) in nodes.enumerated() {
            let name = node.label == node.id ? node.id : node.label
            rows.append(Row(key: "n\(index + 1)", address: address(.node, node.id),
                            label: "node \"\(cut(name))\"" + (lit.contains(node.id) ? " (lit this frame)" : "")))
        }
        func name(_ id: String) -> String { parts.nodes.first { $0.id == id }?.label ?? id }
        let edges = parts.edges.filter { litPairs.contains($0.pair) } + parts.edges.filter { !litPairs.contains($0.pair) }
        var seenPairs = Set<String>()
        var edgeRows: [Row] = []
        for edge in edges where seenPairs.insert(edge.pair).inserted {
            let text = name(edge.from) + " → " + name(edge.to) + (edge.label.isEmpty ? "" : ": " + edge.label)
            edgeRows.append(Row(key: "e\(edgeRows.count + 1)", address: address(.edge, edge.pair),
                                label: "arrow \"\(cut(text))\"" + (litPairs.contains(edge.pair) ? " (lit this frame)" : "")))
        }
        var tail: [Row] = []
        for (index, part) in parts.readoutParts.enumerated() {
            tail.append(Row(key: "r\(index + 1)", address: address(.readout, part.name),
                            label: "readout \"\(cut(part.text))\""))
        }
        if let carries = parts.carries {
            tail.append(Row(key: "c", address: address(.carries, ""), label: "in flight \"\(cut(carries))\""))
        }
        // The readout and chip keep their rows when a large figure fills the cap.
        let room = max(0, maxRows - tail.count)
        let litNodeCount = nodes.filter { lit.contains($0.id) }.count
        let litEdgeCount = edgeRows.filter { $0.label.hasSuffix("(lit this frame)") }.count
        let figure = Array((rows.prefix(litNodeCount) + edgeRows.prefix(litEdgeCount)
                            + rows.dropFirst(litNodeCount) + edgeRows.dropFirst(litEdgeCount)).prefix(room))
        return CueTable(rows: Array((figure + tail).prefix(maxRows)), surface: .frame)
    }
}

extension Decide.BoardState.PausedWalk {
    public static func loop(island: SurfaceID, statement: String, frame: Int, ended: Bool, resumes: Bool,
                            document: String) -> Self? {
        guard let parts = LoopIsland.frameParts(ofLoop: statement, frame: frame, in: document) else { return nil }
        let lifetime: FrameMark.Lifetime = !ended && resumes ? .untilResume : .untilNextReply
        let table = CueTable.loopFrame(island: island, statement: statement, parts: parts, lifetime: lifetime)
        var lines: [String] = []
        lines.append(ended
            ? "The walk on the island has ended. Its last frame, \(frame + 1) of \(parts.frameCount), is on screen."
            : "The walk on the island is paused on frame \(frame + 1) of \(parts.frameCount).")
        if !parts.caption.isEmpty { lines.append("Caption: \(parts.caption)") }
        if !parts.readout.isEmpty { lines.append("Readout: \(parts.readout)") }
        if let carries = parts.carries { lines.append("In flight: \(carries)") }
        let litNames = parts.litNodes.map { id in parts.nodes.first { $0.id == id }?.label ?? id }
        if !litNames.isEmpty { lines.append("Lit: " + litNames.joined(separator: ", ")) }
        // A "why" whose reason shows in a later frame needs that frame's words.
        let later = ((frame + 1)..<max(frame + 1, parts.frameCount)).compactMap { index -> String? in
            guard let next = LoopIsland.frameParts(ofLoop: statement, frame: index, in: document) else { return nil }
            let words = [next.caption, next.readout.isEmpty ? "" : "readout: " + next.readout]
                .filter { !$0.isEmpty }.joined(separator: " · ")
            return words.isEmpty ? nil : "Frame \(index + 1): \(words)"
        }
        if !later.isEmpty { lines.append("Frames still to come:\n" + later.joined(separator: "\n")) }
        lines.append("Answer the question from the state at this frame, in one or two sentences. Point at the parts"
                     + " you talk about with the markers below.")
        lines.append(Self.whyRule)
        // A paused walk never goes on by itself; Bicycle's question about it ends the reply.
        lines.append(ended
            ? "The walk does not go on by itself."
            : "The walk stays paused after your answer. Do not ask about it in your own words.")
        return Self(surface: .island, island: island, statement: statement, frame: frame,
                    frameCount: parts.frameCount, ended: ended, resumes: !ended && resumes, cues: table,
                    promptBlock: lines.joined(separator: "\n"))
    }
}
