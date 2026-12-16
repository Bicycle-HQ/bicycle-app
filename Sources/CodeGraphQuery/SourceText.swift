import Foundation

/// Lines are decoded only on demand: `brief` counts every file's lines but reads few.
final class SourceText {
    let bytes: [UInt8]
    let bounds: [Range<Int>]

    init(bytes: [UInt8]) {
        self.bytes = bytes
        self.bounds = bytes.withUnsafeBufferPointer(Self.lineBounds)
    }

    static func read(_ path: String) -> SourceText? {
        guard !Py.isdir(path), let data = FileManager.default.contents(atPath: path) else { return nil }
        return SourceText(bytes: [UInt8](data))
    }

    var count: Int { bounds.count }

    subscript(_ index: Int) -> String {
        bytes.withUnsafeBufferPointer {
            String(decoding: UnsafeBufferPointer(rebasing: $0[bounds[index]]), as: UTF8.self)
        }
    }

    /// Exact for a needle without line breaks or U+FFFD.
    func contains(_ needle: String) -> Bool {
        let pin = Array(needle.utf8)
        guard !pin.isEmpty else { return true }
        guard bytes.count >= pin.count else { return false }
        return bytes.withUnsafeBytes { hay in
            pin.withUnsafeBytes { memmem(hay.baseAddress, hay.count, $0.baseAddress, $0.count) != nil }
        }
    }

    static func lineBounds(_ bytes: UnsafeBufferPointer<UInt8>) -> [Range<Int>] {
        var lines: [Range<Int>] = []
        let n = bytes.count
        guard let base = bytes.baseAddress, n > 0 else { return lines }
        // Fast path (matters in a debug build): only \n present.
        let rare = [0x0B, 0x0C, 0x0D, 0x1C, 0x1D, 0x1E].contains { memchr(base, Int32($0), n) != nil }
            || [[0xC2, 0x85], [0xE2, 0x80, 0xA8], [0xE2, 0x80, 0xA9]].contains { (seq: [UInt8]) in
                seq.withUnsafeBytes { memmem(base, n, $0.baseAddress, $0.count) != nil }
            }
        if !rare {
            var start = 0
            while start < n, let hit = memchr(base + start, 0x0A, n - start) {
                let end = base.distance(to: hit.assumingMemoryBound(to: UInt8.self))
                lines.append(start..<end)
                start = end + 1
            }
            if start < n { lines.append(start..<n) }
            return lines
        }
        var start = 0
        var i = 0
        while i < n {
            let b = bytes[i]
            var width = 0
            if b < 0x20 {
                switch b {
                case 0x0A, 0x0B, 0x0C, 0x1C, 0x1D, 0x1E: width = 1
                case 0x0D: width = i + 1 < n && bytes[i + 1] == 0x0A ? 2 : 1
                default: break
                }
            } else if b == 0xC2 {
                if i + 1 < n && bytes[i + 1] == 0x85 { width = 2 }
            } else if b == 0xE2 {
                if i + 2 < n && bytes[i + 1] == 0x80 && (bytes[i + 2] == 0xA8 || bytes[i + 2] == 0xA9) { width = 3 }
            }
            if width == 0 {
                i += 1
                continue
            }
            lines.append(start..<i)
            i += width
            start = i
        }
        if start < n { lines.append(start..<n) }
        return lines
    }

    static func lineBounds(utf16 units: UnsafeBufferPointer<unichar>) -> [NSRange] {
        var lines: [NSRange] = []
        let n = units.count
        var start = 0
        var i = 0
        while i < n {
            let u = units[i]
            var width = 0
            switch u {
            case 0x0A, 0x0B, 0x0C, 0x1C, 0x1D, 0x1E, 0x85, 0x2028, 0x2029: width = 1
            case 0x0D: width = i + 1 < n && units[i + 1] == 0x0A ? 2 : 1
            default: break
            }
            if width == 0 {
                i += 1
                continue
            }
            lines.append(NSRange(location: start, length: i - start))
            i += width
            start = i
        }
        if start < n { lines.append(NSRange(location: start, length: n - start)) }
        return lines
    }
}
