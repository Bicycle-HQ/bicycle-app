#if canImport(Compression)
import Compression
#endif
#if canImport(Darwin)
import Darwin
#elseif canImport(WASILibc)
import WASILibc
#endif
import Foundation

/// Reads commit history straight from a repo's object store, no subprocess, loose and packed (`git
/// clone` leaves history packed).
public enum GitObjectReader {

    // MARK: - Public value types

    public enum ObjectType: String, Sendable, Equatable {
        case commit
        case tree
        case blob
        case tag
    }

    public struct CommitRecord: Sendable, Equatable {
        public let sha: String
        public let subject: String
        public let body: String
    }

    /// Why a `walk` stopped short of `limit`; a genuinely short history returns a nil shortfall.
    public enum Shortfall: Sendable, Equatable {
        case objectMissing(sha: String)
        case packIndexUnsupported(path: String)
        case inflateFailed(sha: String)
    }

    public struct WalkResult: Sendable, Equatable {
        public let commits: [CommitRecord]
        public let shortfall: Shortfall?
    }

    /// As `git cat-file` shows it: header stripped, deltas applied.
    public struct RawObject: Sendable, Equatable {
        public let type: ObjectType
        public let data: Data
    }

    /// `object`/`commit`/`objectType` collapse these to `nil`: an unverifiable source becomes `inferred`, never a crash.
    private enum ObjectLookupError: Error {
        case notFound
        case inflateFailed
        case packIndexUnsupported(path: String)
    }

    // MARK: - commondir resolution

    /// A linked worktree's `.git` is a file (`gitdir:`) whose admin dir names the common dir in
    /// `commondir`. Both paths may be relative to the file that names them.
    public static func commonDir(forRepoAt repoPath: URL) -> URL? {
        let gitEntry = repoPath.appendingPathComponent(".git")
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: gitEntry.path, isDirectory: &isDirectory) else {
            return nil
        }
        if isDirectory.boolValue {
            return gitEntry
        }

        guard let gitFileContents = try? String(contentsOf: gitEntry, encoding: .utf8) else { return nil }
        guard let gitdirLine = gitFileContents
            .split(separator: "\n", omittingEmptySubsequences: true)
            .first(where: { $0.hasPrefix("gitdir:") })
        else {
            return nil
        }
        // `.whitespacesAndNewlines`: a CRLF pointer file leaves a CR, which `.whitespaces` does not strip.
        let adminPath = gitdirLine.dropFirst("gitdir:".count)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !adminPath.isEmpty else { return nil }
        let adminDir = resolvePossiblyRelative(adminPath, base: repoPath)

        guard let commondirContents = try? String(
            contentsOf: adminDir.appendingPathComponent("commondir"), encoding: .utf8
        ) else {
            return nil
        }
        let commondirPath = commondirContents.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !commondirPath.isEmpty else { return nil }
        return resolvePossiblyRelative(commondirPath, base: adminDir).standardizedFileURL
    }

    private static func resolvePossiblyRelative(_ path: String, base: URL) -> URL {
        if path.hasPrefix("/") {
            return URL(fileURLWithPath: path).standardizedFileURL
        }
        return base.appendingPathComponent(path).standardizedFileURL
    }

    // MARK: - HEAD resolution

    /// Falls back to `packed-refs`, where `git gc` leaves branch refs.
    public static func headCommit(commonDir: URL) -> String? {
        guard let headContents = try? String(
            contentsOf: commonDir.appendingPathComponent("HEAD"), encoding: .utf8
        ) else {
            return nil
        }
        let trimmed = headContents.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("ref:") {
            let refPath = trimmed.dropFirst("ref:".count).trimmingCharacters(in: .whitespaces)
            return resolveRef(refPath, commonDir: commonDir, depth: 0)
        }
        return isFullHexSHA(trimmed) ? trimmed : nil
    }

    private static func resolveRef(_ refPath: String, commonDir: URL, depth: Int) -> String? {
        guard depth < 10, !refPath.isEmpty else { return nil }

        if let looseContents = try? String(
            contentsOf: commonDir.appendingPathComponent(refPath), encoding: .utf8
        ) {
            let trimmed = looseContents.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.hasPrefix("ref:") {
                let next = trimmed.dropFirst("ref:".count).trimmingCharacters(in: .whitespaces)
                return resolveRef(next, commonDir: commonDir, depth: depth + 1)
            }
            return isFullHexSHA(trimmed) ? trimmed : nil
        }

        return packedRefSHA(forRefPath: refPath, commonDir: commonDir)
    }

    /// Streams `packed-refs` with POSIX `read` and byte matching, so memory stays at one chunk plus
    /// `maxUnterminatedPackedRefsLineLength`. Stops at the first match.
    private static func packedRefSHA(forRefPath refPath: String, commonDir: URL) -> String? {
        let path = commonDir.appendingPathComponent("packed-refs").path
        let fd = open(path, O_RDONLY)
        guard fd >= 0 else { return nil }
        defer { close(fd) }

        let targetRefBytes = Array(refPath.utf8)
        let chunkSize = 64 * 1024
        var readBuffer = [UInt8](repeating: 0, count: chunkSize)
        var carry: [UInt8] = []
        // While true, bytes of the current overlong line are not carried (see `maxUnterminatedPackedRefsLineLength`).
        var currentLineOverlong = false

        while true {
            let bytesRead = readBuffer.withUnsafeMutableBytes { rawBuffer -> Int in
                read(fd, rawBuffer.baseAddress, chunkSize)
            }
            guard bytesRead > 0 else { break }

            var lineStart = 0
            var i = 0
            while i < bytesRead {
                if readBuffer[i] == 0x0A {
                    if !currentLineOverlong {
                        carry.append(contentsOf: readBuffer[lineStart..<i])
                        if let sha = matchedPackedRefSHA(
                            bytes: carry, range: carry.startIndex..<carry.endIndex, targetRefBytes: targetRefBytes
                        ) {
                            return sha
                        }
                    }
                    carry.removeAll(keepingCapacity: true)
                    currentLineOverlong = false
                    lineStart = i + 1
                }
                i += 1
            }
            if lineStart < bytesRead {
                if !currentLineOverlong {
                    carry.append(contentsOf: readBuffer[lineStart..<bytesRead])
                    if carry.count > maxUnterminatedPackedRefsLineLength {
                        // Over the cap, the line cannot equal `refPath`; drop it until its newline.
                        currentLineOverlong = true
                        carry.removeAll(keepingCapacity: true)
                    }
                }
            }
        }

        // A final line with no newline (truncated or hand-edited file).
        if !currentLineOverlong, !carry.isEmpty,
           let sha = matchedPackedRefSHA(bytes: carry, range: carry.startIndex..<carry.endIndex, targetRefBytes: targetRefBytes) {
            return sha
        }
        return nil
    }

    /// Bytes of one unterminated line carried across reads; bounds a pathological line. Real lines
    /// are 40–200 bytes.
    private static let maxUnterminatedPackedRefsLineLength = 4096

    /// Matches in bytes; strips a trailing CR so CRLF files still match.
    private static func matchedPackedRefSHA(
        bytes: [UInt8], range: Range<Int>, targetRefBytes: [UInt8]
    ) -> String? {
        guard range.lowerBound < range.upperBound else { return nil }
        var range = range
        if bytes[range.upperBound - 1] == 0x0D {
            range = range.lowerBound..<(range.upperBound - 1)
        }
        guard range.lowerBound < range.upperBound else { return nil }
        let first = bytes[range.lowerBound]
        if first == UInt8(ascii: "#") || first == UInt8(ascii: "^") { return nil }
        guard let spaceIndex = bytes[range].firstIndex(of: UInt8(ascii: " ")) else { return nil }
        let refRange = (spaceIndex + 1)..<range.upperBound
        guard refRange.count == targetRefBytes.count, bytes[refRange].elementsEqual(targetRefBytes) else {
            return nil
        }
        let shaRange = range.lowerBound..<spaceIndex
        guard let sha = String(bytes: bytes[shaRange], encoding: .utf8) else { return nil }
        return isFullHexSHA(sha) ? sha : nil
    }

    private static func isFullHexSHA(_ s: String) -> Bool {
        s.count == 40 && s.allSatisfy(\.isHexDigit)
    }

    // MARK: - Object lookup (public surface)

    /// Loose store first, then packs in filename order. Only full 40-hex shas; abbreviations are rejected by `SourceResolver`.
    public static func object(sha: String, commonDir: URL) -> RawObject? {
        try? resolveObject(sha: sha, commonDir: commonDir)
    }

    /// Lets `SourceResolver` refuse a blob or tree sha as a commit citation.
    public static func objectType(sha: String, commonDir: URL) -> ObjectType? {
        object(sha: sha, commonDir: commonDir)?.type
    }

    public static func commit(sha: String, commonDir: URL) -> CommitRecord? {
        guard let raw = object(sha: sha, commonDir: commonDir), raw.type == .commit else { return nil }
        guard let parsed = try? parseCommitBody(raw.data) else { return nil }
        return CommitRecord(sha: sha, subject: parsed.subject, body: parsed.body)
    }

    /// Stops at the first unreadable sha and reports it in `shortfall`, so a short list is never silently ambiguous.
    public static func walk(from startSHA: String, commonDir: URL, limit: Int) -> WalkResult {
        guard limit > 0 else { return WalkResult(commits: [], shortfall: nil) }

        var commits: [CommitRecord] = []
        var shortfall: Shortfall?
        var current: String? = startSHA

        while let sha = current, commits.count < limit {
            do {
                let raw = try resolveObject(sha: sha, commonDir: commonDir)
                guard raw.type == .commit else {
                    shortfall = .objectMissing(sha: sha)
                    break
                }
                let parsed = try parseCommitBody(raw.data)
                commits.append(CommitRecord(sha: sha, subject: parsed.subject, body: parsed.body))
                current = parsed.parents.first
            } catch ObjectLookupError.notFound {
                shortfall = .objectMissing(sha: sha)
                break
            } catch ObjectLookupError.packIndexUnsupported(let path) {
                shortfall = .packIndexUnsupported(path: path)
                break
            } catch {
                shortfall = .inflateFailed(sha: sha)
                break
            }
        }

        return WalkResult(commits: commits, shortfall: shortfall)
    }

    // MARK: - Object lookup (internal core)

    /// A loose object that fails to inflate is not masked by the packed store. Starts a fresh depth budget and cycle guards.
    private static func resolveObject(sha: String, commonDir: URL) throws -> RawObject {
        // Not seeded with `sha`: the overload below inserts it, and seeding would fail the first lookup.
        var visitedSHAs = Set<String>()
        return try resolveObject(sha: sha, commonDir: commonDir, depth: 0, visitedSHAs: &visitedSHAs)
    }

    /// Used only for a `REF_DELTA` base, sharing the caller's depth budget and visited shas.
    /// Offsets are only valid within one pack file.
    private static func resolveObject(
        sha: String,
        commonDir: URL,
        depth: Int,
        visitedSHAs: inout Set<String>
    ) throws -> RawObject {
        guard depth < 50 else { throw ObjectLookupError.inflateFailed }
        let key = sha.lowercased()
        guard !visitedSHAs.contains(key) else { throw ObjectLookupError.inflateFailed }
        visitedSHAs.insert(key)

        do {
            // Loose objects are never delta-encoded.
            return try readLooseObject(sha: sha, commonDir: commonDir)
        } catch ObjectLookupError.notFound {
        }
        return try packedObject(sha: sha, commonDir: commonDir, depth: depth, visitedSHAs: &visitedSHAs)
    }

    private static func loosePath(sha: String, commonDir: URL) -> URL? {
        guard sha.count == 40 else { return nil }
        let dir = String(sha.prefix(2))
        let rest = String(sha.dropFirst(2))
        return commonDir.appendingPathComponent("objects/\(dir)/\(rest)")
    }

    private static func readLooseObject(sha: String, commonDir: URL) throws -> RawObject {
        guard let path = loosePath(sha: sha, commonDir: commonDir),
              FileManager.default.fileExists(atPath: path.path) else {
            throw ObjectLookupError.notFound
        }
        // Mapped, not copied: inflation only touches bytes up to the stream's end, and loose blobs can be large.
        guard let raw = try? Data(contentsOf: path, options: .mappedIfSafe) else {
            throw ObjectLookupError.notFound
        }
        let inflated = try zlibInflate(raw)
        return try parseLooseObject(inflated)
    }

    /// The header is inside the compressed stream, so the output size is not known ahead of time.
    private static func parseLooseObject(_ data: Data) throws -> RawObject {
        guard let nul = data.firstIndex(of: 0) else { throw ObjectLookupError.inflateFailed }
        guard let header = String(data: data[data.startIndex..<nul], encoding: .ascii) else {
            throw ObjectLookupError.inflateFailed
        }
        let parts = header.split(separator: " ")
        guard parts.count == 2, let type = ObjectType(rawValue: String(parts[0])) else {
            throw ObjectLookupError.inflateFailed
        }
        let content = data[data.index(after: nul)...]
        return RawObject(type: type, data: Data(content))
    }

    /// `gpgsig` continuation lines start with a space and must not be read as the header-ending blank line.
    private static func parseCommitBody(
        _ data: Data
    ) throws -> (parents: [String], subject: String, body: String) {
        guard let text = String(data: data, encoding: .utf8) else { throw ObjectLookupError.inflateFailed }
        let lines = text.components(separatedBy: "\n")

        var parents: [String] = []
        var i = 0
        while i < lines.count {
            let line = lines[i]
            if line.isEmpty {
                i += 1
                break
            }
            if line.hasPrefix(" ") {
                i += 1
                continue
            }
            if line.hasPrefix("parent ") {
                parents.append(String(line.dropFirst("parent ".count)))
            }
            i += 1
        }

        let message = lines[min(i, lines.count)...].joined(separator: "\n")
        let split = message.split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: false)
        let subject = split.first.map(String.init)?.trimmingCharacters(in: .newlines) ?? ""
        var body = split.count > 1 ? String(split[1]) : ""
        if body.hasPrefix("\n") { body.removeFirst() }
        if body.hasSuffix("\n") { body.removeLast() }

        return (parents, subject, body)
    }

    // MARK: - Packed object store

    /// Filename order is deterministic. An unparsable idx does not abort the search, but is reported if nothing is found.
    static func packedObject(sha: String, commonDir: URL) throws -> RawObject {
        var visitedSHAs = Set<String>([sha.lowercased()])
        return try packedObject(sha: sha, commonDir: commonDir, depth: 0, visitedSHAs: &visitedSHAs)
    }

    /// Shares the caller's depth budget and visited shas; starts a fresh `visitedOffsets` per pack.
    private static func packedObject(
        sha: String,
        commonDir: URL,
        depth: Int,
        visitedSHAs: inout Set<String>
    ) throws -> RawObject {
        let packDir = commonDir.appendingPathComponent("objects/pack")
        guard let entries = try? FileManager.default.contentsOfDirectory(
            at: packDir, includingPropertiesForKeys: nil
        ) else {
            throw ObjectLookupError.notFound
        }
        let idxFiles = entries
            .filter { $0.pathExtension == "idx" }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }

        var unsupportedPath: String?
        for idxURL in idxFiles {
            let index: PackIndex
            do {
                index = try PackIndex.load(url: idxURL)
            } catch ObjectLookupError.packIndexUnsupported {
                unsupportedPath = idxURL.path
                continue
            }
            guard let offset = index.offset(forSHA: sha) else { continue }

            let packURL = idxURL.deletingPathExtension().appendingPathExtension("pack")
            // Mapped, not copied: packs can be gigabytes and only a few entries are read.
            guard let packData = try? Data(contentsOf: packURL, options: .mappedIfSafe) else {
                // An unreadable .pack is reported as unsupported, not as a missing object.
                unsupportedPath = packURL.path
                continue
            }
            var visitedOffsets = Set<UInt64>()
            return try readPackedObject(
                packData: packData, offset: offset, commonDir: commonDir,
                depth: depth, visitedOffsets: &visitedOffsets, visitedSHAs: &visitedSHAs
            )
        }

        if let unsupportedPath {
            throw ObjectLookupError.packIndexUnsupported(path: unsupportedPath)
        }
        throw ObjectLookupError.notFound
    }

    struct PackIndex {
        let fanout: [UInt32]
        let shas: [Data]
        let offsets: [UInt32]
        let largeOffsets: [UInt64]

        static func load(url: URL) throws -> PackIndex {
            // Mapped, not copied, for repos with millions of objects.
            guard let raw = try? Data(contentsOf: url, options: .mappedIfSafe) else {
                throw ObjectLookupError.notFound
            }
            guard raw.count >= 8 + 256 * 4 else {
                throw ObjectLookupError.packIndexUnsupported(path: url.path)
            }
            guard raw.prefix(4) == Data([0xff, 0x74, 0x4f, 0x63]) else {
                // A v1 idx has no magic; reported as unsupported, not misparsed.
                throw ObjectLookupError.packIndexUnsupported(path: url.path)
            }
            guard try readUInt32BE(raw, at: 4, path: url.path) == 2 else {
                throw ObjectLookupError.packIndexUnsupported(path: url.path)
            }

            var fanout: [UInt32] = []
            fanout.reserveCapacity(256)
            var cursor = 8
            for _ in 0..<256 {
                fanout.append(try readUInt32BE(raw, at: cursor, path: url.path))
                cursor += 4
            }

            // A non-monotonic fanout would crash the binary search; checked before any entry is trusted.
            guard fanout.indices.dropFirst().allSatisfy({ fanout[$0 - 1] <= fanout[$0] }) else {
                throw ObjectLookupError.packIndexUnsupported(path: url.path)
            }

            let count = Int(fanout[255])
            guard raw.count >= cursor + count * (20 + 4 + 4) else {
                throw ObjectLookupError.packIndexUnsupported(path: url.path)
            }

            var shas: [Data] = []
            shas.reserveCapacity(count)
            for _ in 0..<count {
                shas.append(raw.subdata(in: cursor..<(cursor + 20)))
                cursor += 20
            }

            cursor += count * 4 // CRC32 table, skipped

            var offsets: [UInt32] = []
            offsets.reserveCapacity(count)
            for _ in 0..<count {
                offsets.append(try readUInt32BE(raw, at: cursor, path: url.path))
                cursor += 4
            }

            let largeCount = offsets.filter { $0 & 0x8000_0000 != 0 }.count
            var largeOffsets: [UInt64] = []
            largeOffsets.reserveCapacity(largeCount)
            for _ in 0..<largeCount {
                guard cursor + 8 <= raw.count else {
                    throw ObjectLookupError.packIndexUnsupported(path: url.path)
                }
                largeOffsets.append(try readUInt64BE(raw, at: cursor, path: url.path))
                cursor += 8
            }

            return PackIndex(fanout: fanout, shas: shas, offsets: offsets, largeOffsets: largeOffsets)
        }

        /// Follows the large-offset table when the 4-byte value's high bit is set.
        func offset(forSHA shaHex: String) -> UInt64? {
            guard let target = Data(hexEncoded: shaHex), target.count == 20 else { return nil }
            let firstByte = Int(target[target.startIndex])
            let lo0 = firstByte == 0 ? 0 : Int(fanout[firstByte - 1])
            let hi0 = Int(fanout[firstByte])
            guard lo0 < hi0 else { return nil }

            var lo = lo0
            var hi = hi0
            while lo < hi {
                let mid = (lo + hi) / 2
                switch compareBytes(shas[mid], target) {
                case 0:
                    let raw = offsets[mid]
                    if raw & 0x8000_0000 != 0 {
                        let largeIndex = Int(raw & 0x7fff_ffff)
                        guard largeIndex < largeOffsets.count else { return nil }
                        return largeOffsets[largeIndex]
                    }
                    return UInt64(raw)
                case let c where c < 0:
                    lo = mid + 1
                default:
                    hi = mid
                }
            }
            return nil
        }
    }

    /// One depth budget (50) across both delta kinds. `visitedOffsets` and `visitedSHAs` make
    /// malformed cycles fail instead of hang.
    private static func readPackedObject(
        packData: Data,
        offset: UInt64,
        commonDir: URL,
        depth: Int,
        visitedOffsets: inout Set<UInt64>,
        visitedSHAs: inout Set<String>
    ) throws -> RawObject {
        guard depth < 50 else { throw ObjectLookupError.inflateFailed }
        guard !visitedOffsets.contains(offset) else { throw ObjectLookupError.inflateFailed }
        visitedOffsets.insert(offset)

        guard offset < UInt64(packData.count) else { throw ObjectLookupError.notFound }
        var cursor = packData.startIndex + Int(offset)
        guard cursor < packData.endIndex else { throw ObjectLookupError.notFound }

        var byte = packData[cursor]
        cursor += 1
        let typeBits = (byte >> 4) & 0x7
        var size = UInt64(byte & 0x0f)
        var shift: UInt64 = 4
        while byte & 0x80 != 0 {
            guard cursor < packData.endIndex else { throw ObjectLookupError.inflateFailed }
            byte = packData[cursor]
            cursor += 1
            size |= UInt64(byte & 0x7f) << shift
            shift += 7
        }
        _ = size

        switch typeBits {
        case 1, 2, 3, 4:
            guard let type = ObjectType(packTypeBits: typeBits) else { throw ObjectLookupError.inflateFailed }
            let compressed = packData[cursor...]
            let inflated = try zlibInflate(compressed)
            return RawObject(type: type, data: inflated)

        case 6: // OFS_DELTA: base is `negativeOffset` bytes back in this pack.
            // A truncated pack can end right after the size header.
            guard cursor < packData.endIndex else { throw ObjectLookupError.inflateFailed }
            var c = packData[cursor]
            cursor += 1
            var negativeOffset = UInt64(c & 0x7f)
            while c & 0x80 != 0 {
                guard cursor < packData.endIndex else { throw ObjectLookupError.inflateFailed }
                c = packData[cursor]
                cursor += 1
                negativeOffset += 1
                negativeOffset = (negativeOffset << 7) | UInt64(c & 0x7f)
            }
            guard negativeOffset <= offset else { throw ObjectLookupError.inflateFailed }
            let baseOffset = offset - negativeOffset

            let compressed = packData[cursor...]
            let deltaData = try zlibInflate(compressed)
            let base = try readPackedObject(
                packData: packData, offset: baseOffset, commonDir: commonDir,
                depth: depth + 1, visitedOffsets: &visitedOffsets, visitedSHAs: &visitedSHAs
            )
            let result = try applyDelta(base: base.data, delta: deltaData)
            return RawObject(type: base.type, data: result)

        case 7: // REF_DELTA: base named by a 20-byte sha, in either store.
            guard cursor + 20 <= packData.endIndex else { throw ObjectLookupError.inflateFailed }
            let baseSHAData = packData.subdata(in: cursor..<(cursor + 20))
            cursor += 20
            let baseSHA = baseSHAData.hexEncodedString()

            let compressed = packData[cursor...]
            let deltaData = try zlibInflate(compressed)
            let base = try resolveObject(
                sha: baseSHA, commonDir: commonDir,
                depth: depth + 1, visitedSHAs: &visitedSHAs
            )
            let result = try applyDelta(base: base.data, delta: deltaData)
            return RawObject(type: base.type, data: result)

        default:
            throw ObjectLookupError.inflateFailed
        }
    }

    /// Rejects a corrupt delta's `result_size` before `Int(...)` (traps past `Int.max`) or a huge `reserveCapacity`.
    static let maxDeltaResultSize: UInt64 = 512 * 1024 * 1024

    /// `base` and `delta` are already inflated.
    static func applyDelta(base: Data, delta: Data) throws -> Data {
        var idx = delta.startIndex

        func readVarint() throws -> UInt64 {
            var result: UInt64 = 0
            var shift: UInt64 = 0
            while true {
                guard idx < delta.endIndex else { throw ObjectLookupError.inflateFailed }
                let b = delta[idx]
                idx += 1
                result |= UInt64(b & 0x7f) << shift
                if b & 0x80 == 0 { break }
                shift += 7
            }
            return result
        }

        _ = try readVarint() // base_size; checked via base.count at copy time.
        let resultSize = try readVarint()
        guard resultSize <= Self.maxDeltaResultSize else { throw ObjectLookupError.inflateFailed }
        let boundedResultSize = Int(resultSize)

        let baseBytes = [UInt8](base)
        var output = [UInt8]()
        output.reserveCapacity(boundedResultSize)

        // Checked before every append, so a delta with a small declared size cannot grow `output` through excess opcodes.
        func reserveOutputGrowth(by additional: Int) throws {
            let (projected, overflowed) = output.count.addingReportingOverflow(additional)
            guard !overflowed, projected <= boundedResultSize else {
                throw ObjectLookupError.inflateFailed
            }
        }

        while idx < delta.endIndex {
            let opcode = delta[idx]
            idx += 1

            if opcode & 0x80 != 0 {
                var offset = 0
                var size = 0
                func nextByte() throws -> Int {
                    guard idx < delta.endIndex else { throw ObjectLookupError.inflateFailed }
                    let v = Int(delta[idx])
                    idx += 1
                    return v
                }
                if opcode & 0x01 != 0 { offset |= try nextByte() }
                if opcode & 0x02 != 0 { offset |= try nextByte() << 8 }
                if opcode & 0x04 != 0 { offset |= try nextByte() << 16 }
                if opcode & 0x08 != 0 { offset |= try nextByte() << 24 }
                if opcode & 0x10 != 0 { size |= try nextByte() }
                if opcode & 0x20 != 0 { size |= try nextByte() << 8 }
                if opcode & 0x40 != 0 { size |= try nextByte() << 16 }
                if size == 0 { size = 0x10000 }
                let (copyEnd, copyOverflowed) = offset.addingReportingOverflow(size)
                guard !copyOverflowed, offset >= 0, size >= 0, copyEnd <= baseBytes.count else {
                    throw ObjectLookupError.inflateFailed
                }
                try reserveOutputGrowth(by: size)
                output.append(contentsOf: baseBytes[offset..<copyEnd])
            } else if opcode != 0 {
                let size = Int(opcode & 0x7f)
                guard idx + size <= delta.endIndex else { throw ObjectLookupError.inflateFailed }
                try reserveOutputGrowth(by: size)
                output.append(contentsOf: delta[idx..<(idx + size)])
                idx += size
            } else {
                // Opcode 0 is reserved.
                throw ObjectLookupError.inflateFailed
            }
        }

        guard output.count == boundedResultSize else { throw ObjectLookupError.inflateFailed }
        return Data(output)
    }

    // MARK: - zlib inflate

    /// `COMPRESSION_ZLIB` is raw DEFLATE, so the 2-byte zlib header is skipped; DEFLATE
    /// self-terminates. Output starts at 64 KiB and doubles up to 8 MiB.
    private static func zlibInflate(_ compressed: Data) throws -> Data {
        guard compressed.count > 2 else { throw ObjectLookupError.inflateFailed }
        #if !canImport(Compression)
        // No `Compression` off Apple platforms; the web reads no object stores.
        throw ObjectLookupError.inflateFailed
        #else
        let body = compressed.dropFirst(2)

        var capacity = 64 * 1024
        let ceiling = 8 * 1024 * 1024

        while true {
            var output = [UInt8](repeating: 0, count: capacity)
            let decoded: Int = output.withUnsafeMutableBufferPointer { outBuffer -> Int in
                body.withUnsafeBytes { (inRaw: UnsafeRawBufferPointer) -> Int in
                    guard let outBase = outBuffer.baseAddress,
                          let inBase = inRaw.bindMemory(to: UInt8.self).baseAddress else {
                        return 0
                    }
                    return compression_decode_buffer(
                        outBase, capacity,
                        inBase, inRaw.count,
                        nil, COMPRESSION_ZLIB
                    )
                }
            }

            if decoded <= 0 { throw ObjectLookupError.inflateFailed }
            if decoded < capacity {
                return Data(output[0..<decoded])
            }
            guard capacity < ceiling else { throw ObjectLookupError.inflateFailed }
            capacity *= 2
        }
        #endif
    }

    // MARK: - Small byte-order helpers

    private static func readUInt32BE(_ data: Data, at offset: Int, path: String) throws -> UInt32 {
        guard offset + 4 <= data.count else { throw ObjectLookupError.packIndexUnsupported(path: path) }
        let b0 = UInt32(data[data.startIndex + offset])
        let b1 = UInt32(data[data.startIndex + offset + 1])
        let b2 = UInt32(data[data.startIndex + offset + 2])
        let b3 = UInt32(data[data.startIndex + offset + 3])
        return (b0 << 24) | (b1 << 16) | (b2 << 8) | b3
    }

    private static func readUInt64BE(_ data: Data, at offset: Int, path: String) throws -> UInt64 {
        guard offset + 8 <= data.count else { throw ObjectLookupError.packIndexUnsupported(path: path) }
        var value: UInt64 = 0
        for i in 0..<8 {
            value = (value << 8) | UInt64(data[data.startIndex + offset + i])
        }
        return value
    }

    private static func compareBytes(_ a: Data, _ b: Data) -> Int {
        var ai = a.startIndex
        var bi = b.startIndex
        while ai < a.endIndex && bi < b.endIndex {
            if a[ai] != b[bi] { return a[ai] < b[bi] ? -1 : 1 }
            ai = a.index(after: ai)
            bi = b.index(after: bi)
        }
        if ai < a.endIndex { return 1 }
        if bi < b.endIndex { return -1 }
        return 0
    }
}

private extension GitObjectReader.ObjectType {
    /// Types 1–4; 5 is reserved, 6/7 are deltas handled by the caller.
    init?(packTypeBits: UInt8) {
        switch packTypeBits {
        case 1: self = .commit
        case 2: self = .tree
        case 3: self = .blob
        case 4: self = .tag
        default: return nil
        }
    }
}

private extension Data {
    init?(hexEncoded hex: String) {
        guard hex.count % 2 == 0 else { return nil }
        var bytes = [UInt8]()
        bytes.reserveCapacity(hex.count / 2)
        var index = hex.startIndex
        while index < hex.endIndex {
            let next = hex.index(index, offsetBy: 2)
            guard let byte = UInt8(hex[index..<next], radix: 16) else { return nil }
            bytes.append(byte)
            index = next
        }
        self = Data(bytes)
    }

    func hexEncodedString() -> String {
        map { String(format: "%02x", $0) }.joined()
    }
}
