import Foundation

/// Reads a JSONL session file by its head and tail, so a long session is never loaded whole.
enum SessionFile {
    typealias Object = [String: Any]

    static func file(under root: URL, endingWith suffix: String) -> URL? {
        guard let walk = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil,
                                                        options: [.skipsHiddenFiles]) else { return nil }
        for case let url as URL in walk where url.lastPathComponent.hasSuffix(suffix) { return url }
        return nil
    }

    static func files(under root: URL, recursive: Bool) -> [(url: URL, modified: Date)] {
        let fm = FileManager.default
        let keys: [URLResourceKey] = [.contentModificationDateKey, .isRegularFileKey]
        var urls: [URL] = []
        if recursive {
            guard let walk = fm.enumerator(at: root, includingPropertiesForKeys: keys,
                                           options: [.skipsHiddenFiles]) else { return [] }
            for case let url as URL in walk where url.pathExtension == "jsonl" { urls.append(url) }
        } else {
            let folders = (try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? []
            for folder in folders {
                let entries = (try? fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: keys)) ?? []
                urls += entries.filter { $0.pathExtension == "jsonl" }
            }
        }
        return urls.compactMap { url in
            guard let values = try? url.resourceValues(forKeys: Set(keys)), values.isRegularFile == true,
                  let modified = values.contentModificationDate else { return nil }
            return (url, modified)
        }
        .sorted { $0.modified > $1.modified }
    }

    static func head(_ url: URL, bytes: Int) -> [Object] {
        lines(url, head: bytes, tail: 0).head
    }

    static func lines(_ url: URL, head: Int, tail: Int) -> (head: [Object], tail: [Object], gap: Bool) {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return ([], [], false) }
        defer { try? handle.close() }
        let size = Int((try? handle.seekToEnd()) ?? 0)
        try? handle.seek(toOffset: 0)
        if size <= head + tail {
            let data = (try? handle.read(upToCount: size)) ?? Data()
            return (parse(data, dropFirst: false, dropLast: false), [], false)
        }
        let start = (try? handle.read(upToCount: head)) ?? Data()
        var end = Data()
        if tail > 0 {
            try? handle.seek(toOffset: UInt64(size - tail))
            end = (try? handle.read(upToCount: tail)) ?? Data()
        }
        return (parse(start, dropFirst: false, dropLast: true),
                parse(end, dropFirst: true, dropLast: false), tail > 0)
    }

    /// A line cut by the read window is dropped.
    private static func parse(_ data: Data, dropFirst: Bool, dropLast: Bool) -> [Object] {
        var pieces = data.split(separator: 0x0A, omittingEmptySubsequences: false)
        if dropFirst, !pieces.isEmpty { pieces.removeFirst() }
        if dropLast, !pieces.isEmpty { pieces.removeLast() }
        return pieces.compactMap { piece in
            guard !piece.isEmpty else { return nil }
            return (try? JSONSerialization.jsonObject(with: Data(piece))) as? Object
        }
    }

    static func text(of content: Any?, types: Set<String> = ["text"]) -> String {
        if let string = content as? String { return string }
        guard let blocks = content as? [Object] else { return "" }
        return blocks.compactMap { block -> String? in
            guard let type = block["type"] as? String, types.contains(type) else { return nil }
            return block["text"] as? String
        }
        .joined(separator: "\n")
    }

    static let transcriptHead = 512 * 1024
    static let transcriptTail = 4 * 1024 * 1024

    static func transcript(_ url: URL, whole: Bool, turn: (Object) -> SessionTranscript.Turn?,
                           files: (Object) -> [String]) -> SessionTranscript {
        let read = whole ? lines(url, head: Int.max / 2, tail: 0) : lines(url, head: transcriptHead, tail: transcriptTail)
        var transcript = SessionTranscript(skipsMiddle: read.gap)
        for line in read.head + read.tail {
            if let turn = turn(line) { transcript.turns.append(turn) }
            for path in files(line) { note(path, in: &transcript.filesTouched) }
        }
        return transcript
    }

    static func note(_ path: String, in files: inout [String]) {
        guard !path.isEmpty, !files.contains(path) else { return }
        files.append(path)
    }
}
