import Foundation

/// Keeps exact header and hunk bytes (CRs, `\ No newline`) to rebuild a single-hunk patch.
struct ParsedFileDiff: Sendable {
    var diff: FileDiff
    var oldPath: String?
    var header: Data
    var rawHunks: [Data]
}

/// Works on bytes so a patch rebuilt from a hunk is byte-exact.
enum UnifiedDiffParser {
    static func parse(_ data: Data) -> [ParsedFileDiff] {
        var files: [ParsedFileDiff] = []
        var current: ParsedFileDiff?
        var hunk: DiffHunkView?
        var hunkRaw = Data()
        var oldNo = 0, newNo = 0, lineID = 0

        func closeHunk() {
            guard let done = hunk, current != nil else { return }
            current!.diff.hunks.append(done)
            current!.rawHunks.append(hunkRaw)
            hunk = nil
            hunkRaw = Data()
        }
        func closeFile() {
            closeHunk()
            if let done = current { files.append(done) }
            current = nil
        }

        for raw in splitLines(data) {
            let text = decode(raw)
            if text.hasPrefix("diff --git ") {
                closeFile()
                let path = gitHeaderPath(text) ?? ""
                current = ParsedFileDiff(diff: FileDiff(path: path, hunks: [], isLarge: false, isBinary: false),
                                         oldPath: nil, header: raw, rawHunks: [])
                lineID = 0
                continue
            }
            guard current != nil else { continue }
            if hunk == nil || text.hasPrefix("@@ ") {
                if text.hasPrefix("@@ "), let h = parseHunkHeader(text) {
                    closeHunk()
                    hunk = DiffHunkView(id: current!.diff.hunks.count, header: text,
                                        oldStart: h.0, oldCount: h.1, newStart: h.2, newCount: h.3, lines: [])
                    hunkRaw = raw
                    oldNo = h.0; newNo = h.2
                    continue
                }
                current!.header.append(raw)
                if text.hasPrefix("rename from ") { current!.oldPath = String(text.dropFirst(12)) }
                if text.hasPrefix("rename to ") { current!.diff.path = String(text.dropFirst(10)) }
                if text.hasPrefix("+++ b/") { current!.diff.path = String(text.dropFirst(6)) }
                if text.hasPrefix("--- a/"), current!.oldPath == nil {
                    let old = String(text.dropFirst(6))
                    if old != current!.diff.path { current!.oldPath = old }
                }
                if text.hasPrefix("Binary files ") || text.hasPrefix("GIT binary patch") {
                    current!.diff.isBinary = true
                }
                continue
            }
            hunkRaw.append(raw)
            let body = String(text.dropFirst()).trimmingCharacters(in: CharacterSet(charactersIn: "\r"))
            var line: DiffLine
            switch text.first {
            case "+":
                line = DiffLine(id: lineID, kind: .added, oldNumber: nil, newNumber: newNo, text: body); newNo += 1
            case "-":
                line = DiffLine(id: lineID, kind: .removed, oldNumber: oldNo, newNumber: nil, text: body); oldNo += 1
            case "\\":
                line = DiffLine(id: lineID, kind: .noNewline, oldNumber: nil, newNumber: nil, text: text)
            default:
                line = DiffLine(id: lineID, kind: .context, oldNumber: oldNo, newNumber: newNo, text: body)
                oldNo += 1; newNo += 1
            }
            lineID += 1
            hunk!.lines.append(line)
        }
        closeFile()
        return files
    }

    static func splitLines(_ data: Data) -> [Data] {
        var out: [Data] = []
        var start = data.startIndex
        for i in data.indices where data[i] == 0x0A {
            out.append(data[start...i])
            start = data.index(after: i)
        }
        if start < data.endIndex { out.append(data[start...]) }
        return out
    }

    private static func decode(_ raw: Data) -> String {
        var s = String(decoding: raw, as: UTF8.self)
        if s.hasSuffix("\n") { s.removeLast() }
        return s
    }

    /// Unquoted paths; quotepath is off.
    private static func gitHeaderPath(_ line: String) -> String? {
        guard let range = line.range(of: " b/", options: .backwards) else { return nil }
        return String(line[range.upperBound...])
    }

    /// A missing count means 1.
    static func parseHunkHeader(_ line: String) -> (Int, Int, Int, Int)? {
        let parts = line.split(separator: " ")
        guard parts.count >= 3, parts[1].hasPrefix("-"), parts[2].hasPrefix("+") else { return nil }
        func pair(_ s: Substring) -> (Int, Int)? {
            let nums = s.dropFirst().split(separator: ",", omittingEmptySubsequences: false)
            guard let start = Int(nums[0]) else { return nil }
            return (start, nums.count > 1 ? Int(nums[1]) ?? 1 : 1)
        }
        guard let old = pair(parts[1]), let new = pair(parts[2]) else { return nil }
        return (old.0, old.1, new.0, new.1)
    }
}
