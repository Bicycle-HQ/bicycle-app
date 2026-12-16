import Compression
import Darwin
import Foundation
import Testing

@testable import KnowledgeBase

/// `GitObjectReader` shipped with zero tests despite hand-parsing binary packfile data — idx-v2 fanout,
/// OFS_DELTA/REF_DELTA reconstruction — where a malformed byte is a TRAP (an out-of-bounds subscript, an
/// unrepresentable `Int` conversion) or an unbounded allocation, not merely a wrong answer. Every crash-path
/// fixture here was run in isolation against the pre-hardening source and DID crash the test process; see the
/// fix commit's description for exactly what was observed for each.
struct GitObjectReaderTests {

    // MARK: - Byte-building helpers

    private static func be32(_ value: UInt32) -> Data {
        var be = value.bigEndian
        return withUnsafeBytes(of: &be) { Data($0) }
    }

    /// Standard base-128, LSB-first, continuation-bit-0x80 varint — the same encoding `applyDelta`'s
    /// `readVarint` decodes for `base_size` and `result_size`.
    private static func encodeVarint(_ value: UInt64) -> [UInt8] {
        var v = value
        var bytes: [UInt8] = []
        while true {
            var b = UInt8(v & 0x7f)
            v >>= 7
            if v != 0 { b |= 0x80 }
            bytes.append(b)
            if v == 0 { break }
        }
        return bytes
    }

    private static func hex(_ data: Data) -> String {
        data.map { String(format: "%02x", $0) }.joined()
    }

    /// This process's peak resident set size so far (`getrusage`'s `ru_maxrss`, in bytes on Darwin), used
    /// only by the round-2 packfile-size test below to observe — rather than assume — whether reading a pack
    /// actually pages its bytes into memory. `ru_maxrss` is a high-water mark that only ever grows, so it
    /// never needs a companion "did it just get freed" check the way a live RSS reading would: a
    /// `before`/`after` pair around one call captures exactly the new peak that call reached, even if the
    /// memory was released again immediately after.
    private static func residentMemoryBytes() -> UInt64 {
        var usage = rusage()
        let result = getrusage(RUSAGE_SELF, &usage)
        return result == 0 ? UInt64(usage.ru_maxrss) : 0
    }

    /// A real zlib stream (2-byte header GitObjectReader's own `zlibInflate` skips, then raw DEFLATE
    /// `compression_encode_buffer` produces) for `payload` — needed wherever a fixture must survive inflation
    /// to reach the code being tested (e.g. a delta cycle is only detected AFTER the entry's own bytes
    /// inflate successfully).
    private static func deflateForPack(_ payload: [UInt8]) -> Data {
        var output = [UInt8](repeating: 0, count: max(256, payload.count * 2 + 256))
        let compressedSize = payload.withUnsafeBufferPointer { inBuf -> Int in
            output.withUnsafeMutableBufferPointer { outBuf -> Int in
                guard let outBase = outBuf.baseAddress, let inBase = inBuf.baseAddress else { return 0 }
                return compression_encode_buffer(outBase, outBuf.count, inBase, inBuf.count, nil, COMPRESSION_ZLIB)
            }
        }
        return Data([0x78, 0x9c]) + Data(output.prefix(compressedSize))
    }

    /// A well-formed v2 `.idx` mapping exactly one sha to `offset`, with a correctly monotonic fanout table
    /// computed from that single sha's first byte — used by every fixture below that needs the idx layer to
    /// be valid so the test isolates one specific pack-body bug.
    private static func writeSingleEntryIdx(sha: Data, offset: UInt32, to url: URL) throws {
        let firstByte = Int(sha[sha.startIndex])
        var fanout = [UInt32](repeating: 0, count: 256)
        for i in firstByte..<256 { fanout[i] = 1 }

        var data = Data([0xff, 0x74, 0x4f, 0x63])
        data += be32(2)
        for f in fanout { data += be32(f) }
        data += sha                            // sha table (1 entry)
        data += Data(repeating: 0, count: 4)    // crc32 table — never read
        data += be32(offset)                    // offset table (1 entry, non-large)
        try data.write(to: url)
    }

    /// A `commonDir`-shaped temp directory (`objects/pack/*.{idx,pack}`) holding one idx entry for `sha` at
    /// `offset`, backed by `packBytes`.
    private static func makeCommonDir(label: String, sha: Data, offset: UInt32, packBytes: Data) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("gitobjectreader-tests-\(label)-\(UUID().uuidString)", isDirectory: true)
        let packDir = dir.appendingPathComponent("objects/pack", isDirectory: true)
        try FileManager.default.createDirectory(at: packDir, withIntermediateDirectories: true)
        try writeSingleEntryIdx(sha: sha, offset: offset, to: packDir.appendingPathComponent("pack-fixture.idx"))
        try packBytes.write(to: packDir.appendingPathComponent("pack-fixture.pack"))
        return dir
    }

    /// A `commonDir` whose sole `.pack` is `totalSize` bytes on disk but holds exactly one small, legitimate
    /// (non-delta) object entry at offset 0 — the rest is a hole.
    private static func makeOversizedPackFixture(totalSize: Int, label: String) throws -> (dir: URL, sha: Data) {
        let sha = Data(repeating: 0x42, count: 20)
        let payload: [UInt8] = Array("hello".utf8)
        let header = Data([UInt8((3 << 4) | UInt8(payload.count))]) // type=blob(3), size=5, no continuation
        let entryBytes = header + Self.deflateForPack(payload)

        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("gitobjectreader-tests-\(label)-\(UUID().uuidString)", isDirectory: true)
        let packDir = dir.appendingPathComponent("objects/pack", isDirectory: true)
        try FileManager.default.createDirectory(at: packDir, withIntermediateDirectories: true)
        try Self.writeSingleEntryIdx(sha: sha, offset: 0, to: packDir.appendingPathComponent("pack-fixture.idx"))

        let packURL = packDir.appendingPathComponent("pack-fixture.pack")
        try entryBytes.write(to: packURL)
        let handle = try FileHandle(forWritingTo: packURL)
        try handle.truncate(atOffset: UInt64(totalSize))
        try handle.close()

        return (dir, sha)
    }

    /// A `commonDir` whose sole `.idx` is `totalSize` bytes on disk (a well-formed single-entry v2 idx
    /// followed by a sparse hole — `FileHandle.truncate(atOffset:)` extends it without writing real data,
    /// same trick as `makeOversizedPackFixture` above) alongside a small, ordinary `.pack` holding the one
    /// entry that idx points at.
    private static func makeOversizedIdxFixture(totalSize: Int, label: String) throws -> (dir: URL, sha: Data) {
        let sha = Data(repeating: 0x37, count: 20)
        let payload: [UInt8] = Array("hello".utf8)
        let header = Data([UInt8((3 << 4) | UInt8(payload.count))]) // type=blob(3), size=5, no continuation
        let entryBytes = header + Self.deflateForPack(payload)

        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("gitobjectreader-tests-\(label)-\(UUID().uuidString)", isDirectory: true)
        let packDir = dir.appendingPathComponent("objects/pack", isDirectory: true)
        try FileManager.default.createDirectory(at: packDir, withIntermediateDirectories: true)

        let idxURL = packDir.appendingPathComponent("pack-fixture.idx")
        try Self.writeSingleEntryIdx(sha: sha, offset: 0, to: idxURL)
        let idxHandle = try FileHandle(forWritingTo: idxURL)
        try idxHandle.seekToEnd()
        try idxHandle.truncate(atOffset: UInt64(totalSize))
        try idxHandle.close()

        try entryBytes.write(to: packDir.appendingPathComponent("pack-fixture.pack"))

        return (dir, sha)
    }

    /// A `commonDir` whose sole loose object (`objects/<xx>/<38 hex>`) is `totalSize` bytes on disk: a
    /// well-formed single-object zlib stream ("blob 5\0hello") followed by a sparse hole, same padding trick
    /// as above.
    private static func makeOversizedLooseObjectFixture(totalSize: Int, label: String) throws -> (dir: URL, sha: String) {
        let shaHex = String(repeating: "3f", count: 20) // 40 lowercase-hex characters
        let plaintext = Array("blob 5\u{0}hello".utf8)
        let compressed = Self.deflateForPack(plaintext)

        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("gitobjectreader-tests-\(label)-\(UUID().uuidString)", isDirectory: true)
        let objDir = dir.appendingPathComponent("objects/\(shaHex.prefix(2))", isDirectory: true)
        try FileManager.default.createDirectory(at: objDir, withIntermediateDirectories: true)
        let objURL = objDir.appendingPathComponent(String(shaHex.dropFirst(2)))
        try compressed.write(to: objURL)

        let handle = try FileHandle(forWritingTo: objURL)
        try handle.seekToEnd()
        try handle.truncate(atOffset: UInt64(totalSize))
        try handle.close()

        return (dir, shaHex)
    }

    // MARK: - ROUND 3, FINDING 1 — whole .idx file read before inspection
    // (GitObjectReader.swift:490, `PackIndex.load`)

    /// `Data(contentsOf: url)` (no `.mappedIfSafe`) copies the ENTIRE `.idx` into the process's heap before a
    /// single byte of the fanout table is inspected.
    @Test("a large .idx file is not read whole into memory just to serve one lookup",
          .timeLimit(.minutes(1)))
    func oversizedIdxIsNotFullyMaterializedInMemory() throws {
        let totalSize = 200_000_000 // 200 MB on disk, almost entirely a hole
        let fixture = try Self.makeOversizedIdxFixture(totalSize: totalSize, label: "oversized-idx")
        defer { try? FileManager.default.removeItem(at: fixture.dir) }

        let before = Self.residentMemoryBytes()
        let result = GitObjectReader.object(sha: Self.hex(fixture.sha), commonDir: fixture.dir)
        let after = Self.residentMemoryBytes()

        #expect(result != nil, "the one legitimate entry the fixture's .idx points at must still be readable")
        #expect(result?.type == .blob)
        #expect(result?.data == Data("hello".utf8))

        let delta = after > before ? after - before : 0
        #expect(delta < 20_000_000,
                "looking up one entry via a 200 MB .idx must not fault the whole file into resident memory (delta was \(delta) bytes)")
    }

    // MARK: - ROUND 3, FINDING 2 — whole loose object file read before
    // inspection (GitObjectReader.swift:335, `readLooseObject`)

    /// `Data(contentsOf: path)` (no `.mappedIfSafe`) copies the ENTIRE loose object file into the process's
    /// heap before a single byte is handed to `zlibInflate`.
    @Test("a large loose object file is not read whole into memory just to decode one small object",
          .timeLimit(.minutes(1)))
    func oversizedLooseObjectIsNotFullyMaterializedInMemory() throws {
        let totalSize = 200_000_000 // 200 MB on disk, almost entirely a hole
        let fixture = try Self.makeOversizedLooseObjectFixture(totalSize: totalSize, label: "oversized-loose")
        defer { try? FileManager.default.removeItem(at: fixture.dir) }

        let before = Self.residentMemoryBytes()
        let result = GitObjectReader.object(sha: fixture.sha, commonDir: fixture.dir)
        let after = Self.residentMemoryBytes()

        #expect(result != nil, "the one legitimate loose object in the fixture must still be readable")
        #expect(result?.type == .blob)
        #expect(result?.data == Data("hello".utf8))

        let delta = after > before ? after - before : 0
        #expect(delta < 20_000_000,
                "decoding one small loose object must not fault a 200 MB file whole into resident memory (delta was \(delta) bytes)")
    }

    // MARK: - ROUND 3, FINDING 3 — whole packed-refs file materialized as a
    // String just to locate one ref (GitObjectReader.swift:182, `resolveRef`)

    /// Unlike the packfile/idx/loose-object fixtures above, a `packed-refs` line has to actually be real,
    /// parseable text to reach the code under test — a sparse hole (the trick those fixtures use) would just
    /// fail to decode as UTF-8 or fail to split into ref lines.
    private static func makePackedRefsFixture(lineCount: Int, label: String) throws -> (dir: URL, targetSHA: String) {
        let targetRefPath = "refs/heads/target-branch"
        let targetSHA = String(repeating: "9", count: 40)

        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("gitobjectreader-tests-\(label)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        try Data("ref: \(targetRefPath)\n".utf8).write(to: dir.appendingPathComponent("HEAD"))

        let packedRefsURL = dir.appendingPathComponent("packed-refs")
        FileManager.default.createFile(atPath: packedRefsURL.path, contents: nil)
        let handle = try FileHandle(forWritingTo: packedRefsURL)
        defer { try? handle.close() }

        try handle.write(contentsOf: Data("# pack-refs with: peeled fully-peeled sorted\n".utf8))

        var batch = Data()
        batch.reserveCapacity(600_000)
        for i in 0..<lineCount {
            let hexBody = String(i, radix: 16)
            let sha = String(repeating: "0", count: 40 - hexBody.count) + hexBody
            batch += Data("\(sha) refs/heads/synthetic-branch-\(i)\n".utf8)
            if batch.count >= 500_000 {
                try handle.write(contentsOf: batch)
                batch.removeAll(keepingCapacity: true)
            }
        }
        if !batch.isEmpty {
            try handle.write(contentsOf: batch)
        }
        try handle.write(contentsOf: Data("\(targetSHA) \(targetRefPath)\n".utf8))

        return (dir, targetSHA)
    }

    /// An intermediate fix that streamed the file but still decoded a `String` per line was ALSO observed to
    /// fail this same assertion (delta 68206592 bytes) — the sheer number of small transient per-line
    /// allocations across a million lines was itself enough to push resident memory well past budget.
    @Test("a large packed-refs file is not materialized whole as a String just to resolve one ref",
          .timeLimit(.minutes(2)))
    func packedRefsIsNotFullyMaterializedInMemory() throws {
        let lineCount = 1_000_000 // ~75 MB of real, parseable ref lines
        let fixture = try Self.makePackedRefsFixture(lineCount: lineCount, label: "packed-refs")
        defer { try? FileManager.default.removeItem(at: fixture.dir) }

        let before = Self.residentMemoryBytes()
        let result = GitObjectReader.headCommit(commonDir: fixture.dir)
        let after = Self.residentMemoryBytes()

        #expect(result == fixture.targetSHA, "HEAD must still resolve through packed-refs to the correct sha")

        let delta = after > before ? after - before : 0
        #expect(delta < 20_000_000,
                "resolving one ref via a ~75 MB packed-refs must not fault the whole file into resident memory (delta was \(delta) bytes)")
    }

    // MARK: - FINDING 1 — fanout not validated (GitObjectReader.swift:544, `offset(forSHA:)`)

    /// A malformed idx declaring `fanout[255] == 1` (one sha in the table) but `fanout[254] == 2`
    /// (non-monotonic: the byte-0xfe bucket claims two entries already exist, one more than the table
    /// actually has). Pre-fix, run in isolation: `swift test --filter
    /// malformedFanoutIsRejectedNotTrustedIntoACrash` crashed the test process — `Fatal error: Index out of
    /// range`, raised from `shas[mid]` inside `offset(forSHA:)`, with no Swift error to catch (`object`'s
    /// `try?` cannot intercept a trap).
    @Test("a non-monotonic fanout table is rejected, not trusted into an out-of-bounds crash",
          .timeLimit(.minutes(1)))
    func malformedFanoutIsRejectedNotTrustedIntoACrash() throws {
        var fanout = [UInt32](repeating: 2, count: 256)
        fanout[0] = 0
        fanout[255] = 1 // fanout[254] == 2 > fanout[255] == 1: non-monotonic

        var idxData = Data([0xff, 0x74, 0x4f, 0x63])
        idxData += Self.be32(2)
        for f in fanout { idxData += Self.be32(f) }
        idxData += Data(repeating: 0, count: 20) // one sha entry — content irrelevant, never reached
        idxData += Data(repeating: 0, count: 4)  // crc32 — unread
        idxData += Self.be32(0)                   // one offset entry

        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("gitobjectreader-tests-fanout-\(UUID().uuidString)", isDirectory: true)
        let packDir = dir.appendingPathComponent("objects/pack", isDirectory: true)
        try FileManager.default.createDirectory(at: packDir, withIntermediateDirectories: true)
        try idxData.write(to: packDir.appendingPathComponent("pack-fixture.idx"))
        try Data([0x00]).write(to: packDir.appendingPathComponent("pack-fixture.pack")) // stub, never reached
        defer { try? FileManager.default.removeItem(at: dir) }

        // First byte 0x01 falls in the inflated bucket: fanout[0] == 0, fanout[1] == 2, but the sha table has
        // only 1 entry.
        let targetSHA = "01" + String(repeating: "00", count: 19)

        let result = GitObjectReader.object(sha: targetSHA, commonDir: dir)
        #expect(result == nil, "a non-monotonic fanout must be rejected, never trusted into a binary search over a too-small table")
    }

    /// The same defect, exercised directly at the `PackIndex` layer (the level the fix actually lives at)
    /// rather than through the crash path above — pins down that `load(url:)` itself now refuses the table.
    @Test("PackIndex.load itself refuses a non-monotonic fanout table")
    func packIndexLoadRefusesNonMonotonicFanout() throws {
        var fanout = [UInt32](repeating: 2, count: 256)
        fanout[0] = 0
        fanout[255] = 1

        var idxData = Data([0xff, 0x74, 0x4f, 0x63])
        idxData += Self.be32(2)
        for f in fanout { idxData += Self.be32(f) }
        idxData += Data(repeating: 0, count: 20)
        idxData += Data(repeating: 0, count: 4)
        idxData += Self.be32(0)

        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("gitobjectreader-tests-fanout-direct-\(UUID().uuidString).idx")
        try idxData.write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }

        #expect(throws: (any Error).self) {
            _ = try GitObjectReader.PackIndex.load(url: url)
        }
    }

    // MARK: - FINDING 2 — truncated OFS_DELTA (GitObjectReader.swift:620, `readPackedObject`)

    /// A one-byte pack entry: `0x61` decodes as type bits `110` (OFS_DELTA) with a one-nibble size and no
    /// continuation byte, so the type/size header consumes the entry's only byte and `cursor` lands exactly
    /// on `packData.endIndex`. Pre-fix, run in isolation: `swift test --filter
    /// truncatedOFSDeltaHeaderIsRejectedNotTrustedIntoACrash` crashed the test process — `Fatal error: Index
    /// out of range` subscripting `packData[cursor]` with `cursor == packData.count`.
    @Test("a truncated OFS_DELTA whose size header ends at EOF is rejected, not trusted into an out-of-bounds crash",
          .timeLimit(.minutes(1)))
    func truncatedOFSDeltaHeaderIsRejectedNotTrustedIntoACrash() throws {
        let sha = Data(repeating: 0xab, count: 20)
        let packBytes = Data([0x61]) // OFS_DELTA header, ends exactly at EOF
        let dir = try Self.makeCommonDir(label: "ofs-truncated", sha: sha, offset: 0, packBytes: packBytes)
        defer { try? FileManager.default.removeItem(at: dir) }

        let result = GitObjectReader.object(sha: Self.hex(sha), commonDir: dir)
        #expect(result == nil, "a size header that ends exactly at EOF must fail cleanly, not subscript past the end of the pack")
    }

    // MARK: - FINDING 3 — unbounded delta result_size (GitObjectReader.swift:690, `applyDelta`)

    /// `result_size` beyond `UInt64` → `Int` range (here, `UInt64.max`). Pre-fix, run in isolation: `swift
    /// test --filter unrepresentableResultSizeIsRejectedNotTrustedIntoAnIntConversionTrap` crashed the test
    /// process — `Fatal error: value ... cannot be converted to Int because the result would be greater than
    /// Int.max`, raised directly from `Int(resultSize)` at the `reserveCapacity` call.
    @Test("a delta claiming an unrepresentable result_size is rejected, not trusted into an Int-conversion trap",
          .timeLimit(.minutes(1)))
    func unrepresentableResultSizeIsRejectedNotTrustedIntoAnIntConversionTrap() throws {
        var deltaBytes = Self.encodeVarint(0)       // base_size — irrelevant
        deltaBytes += Self.encodeVarint(UInt64.max) // result_size — unrepresentable as Int
        let delta = Data(deltaBytes)

        #expect(throws: (any Error).self) {
            _ = try GitObjectReader.applyDelta(base: Data(), delta: delta)
        }
    }

    /// `result_size` representable as `Int` but absurd for any object this reader legitimately handles (1
    /// TiB, Codex's own example). So this specific fixture did NOT crash the test process pre-fix (confirmed
    /// by running it in isolation), and — because `applyDelta`'s trailing `output.count == Int(resultSize)`
    /// check throws `inflateFailed` regardless of whether the bound rejected the value early or the size
    /// mismatched at the end — this assertion alone cannot distinguish "rejected safely" from "allowed the
    /// unbounded allocation, then failed anyway." The pre-fix defect was confirmed instead by inspection: the
    /// original source had nothing between `let resultSize = try readVarint` and
    /// `output.reserveCapacity(Int(resultSize))` — no size check of any kind.
    @Test("a delta claiming an enormous but representable result_size (1 TiB) is still rejected")
    func enormousButRepresentableResultSizeIsRejected() throws {
        var deltaBytes = Self.encodeVarint(0)
        deltaBytes += Self.encodeVarint(1 << 40) // 1 TiB
        let delta = Data(deltaBytes)

        #expect(throws: (any Error).self) {
            _ = try GitObjectReader.applyDelta(base: Data(), delta: delta)
        }
    }

    // MARK: - Bonus: cyclic delta chains (already guarded — regression-locked here, not a new fix)

    /// An OFS_DELTA entry whose base offset is itself (`negativeOffset == 0`).
    @Test("a self-referential OFS_DELTA (base offset == its own offset) fails cleanly instead of recursing forever",
          .timeLimit(.minutes(1)))
    func selfReferentialOFSDeltaFailsCleanly() throws {
        let sha = Data(repeating: 0xcd, count: 20)
        var packBytes = Data([0x61])       // OFS_DELTA header
        packBytes += Data([0x00])          // negativeOffset varint == 0 → base offset == this entry's own offset
        packBytes += Self.deflateForPack([0x00]) // must inflate successfully to reach the recursive base lookup
        let dir = try Self.makeCommonDir(label: "ofs-cycle", sha: sha, offset: 0, packBytes: packBytes)
        defer { try? FileManager.default.removeItem(at: dir) }

        let result = GitObjectReader.object(sha: Self.hex(sha), commonDir: dir)
        #expect(result == nil, "an OFS_DELTA pointing at itself must fail, not recurse forever")
    }

    /// A REF_DELTA entry whose 20-byte base sha is its own sha.
    @Test("a self-referential REF_DELTA (base sha == its own sha) fails cleanly instead of recursing forever",
          .timeLimit(.minutes(1)))
    func selfReferentialREFDeltaFailsCleanly() throws {
        let sha = Data(repeating: 0xef, count: 20)
        var packBytes = Data([0x71])       // REF_DELTA header
        packBytes += sha                    // base sha == this entry's own sha
        packBytes += Self.deflateForPack([0x00])
        let dir = try Self.makeCommonDir(label: "ref-cycle", sha: sha, offset: 0, packBytes: packBytes)
        defer { try? FileManager.default.removeItem(at: dir) }

        let result = GitObjectReader.object(sha: Self.hex(sha), commonDir: dir)
        #expect(result == nil, "a REF_DELTA whose base is itself must fail, not recurse forever")
    }

    // MARK: - ROUND 2, FINDING 1 — declared result_size checked only at the
    // end (GitObjectReader.swift:748, `applyDelta`)

    /// `resultSize` is checked once, up front, against `maxDeltaResultSize` — but nothing stops the
    /// copy/insert loop itself from growing `output` arbitrarily far past the DECLARED `resultSize` before
    /// the trailing `output.count == Int(resultSize)` check finally rejects it. That magnitude was calibrated
    /// (via a standalone Array-append benchmark, not this pack format) to take ~250ms on this machine —
    /// safely small (well under a second, well under a gigabyte, freed immediately after), but a large enough
    /// gap from "instant" to make a fixed, non-flaky elapsed-time threshold possible: rejecting AT the second
    /// opcode (as soon as accepting a second 4096-byte copy would push `output.count` to 8192 > 4096) touches
    /// only two copies' worth of memory and completes in microseconds, comfortably under the 50ms bound
    /// below.
    @Test("a delta whose cumulative copies would exceed its declared result_size is rejected the moment that would happen, not after growing far past it",
          .timeLimit(.minutes(1)))
    func deltaCumulativeGrowthIsBoundedBeforeEachAppend() throws {
        let base = Data(repeating: 0xAB, count: 4096)
        var deltaBytes = Self.encodeVarint(4096) // base_size — informational
        deltaBytes += Self.encodeVarint(4096)    // result_size — declared small
        let copyOpcode: [UInt8] = [0xB0, 0x00, 0x10] // copy: offset 0, size 0x1000 (4096), via two size bytes
        let copyCount = 100_000                       // unbounded: 100,000 * 4096 ≈ 409.6 MB of real copying
        deltaBytes.reserveCapacity(deltaBytes.count + copyOpcode.count * copyCount)
        for _ in 0..<copyCount { deltaBytes += copyOpcode }
        let delta = Data(deltaBytes)

        let clock = ContinuousClock()
        let start = clock.now
        #expect(throws: (any Error).self) {
            _ = try GitObjectReader.applyDelta(base: base, delta: delta)
        }
        let elapsed = clock.now - start

        #expect(elapsed < .milliseconds(50),
                "must reject as soon as the declared result_size would be exceeded, not after running every remaining opcode")
    }

    // MARK: - ROUND 2, FINDING 2 — whole packfile read before inspection
    // (GitObjectReader.swift:447, `packedObject`)

    /// `Data(contentsOf: packURL)` (no `.mappedIfSafe`) copies the ENTIRE pack into the process's heap before
    /// a single byte of the requested entry is inspected — a multi-gigabyte pack (ordinary in a real
    /// repository, not an exotic case) is fully materialized into memory even when the reconstructed object
    /// is a few bytes. This fixture is a `.pack` that is 200 MB on disk (a sparse hole past its one small
    /// entry, via `FileHandle.truncate(atOffset:)` — no real data is written for those 200 MB, so building
    /// the fixture costs nothing) and measures this process's actual peak resident memory (via `getrusage`'s
    /// `ru_maxrss`, not an assumption) immediately before and after asking
    /// `GitObjectReader.object(sha:commonDir:)` for the one entry it holds.
    @Test("a large packfile is not read whole into memory just to serve one small entry",
          .timeLimit(.minutes(1)))
    func oversizedPackfileIsNotFullyMaterializedInMemory() throws {
        let totalSize = 200_000_000 // 200 MB on disk, almost entirely a hole
        let fixture = try Self.makeOversizedPackFixture(totalSize: totalSize, label: "oversized-pack")
        defer { try? FileManager.default.removeItem(at: fixture.dir) }

        let before = Self.residentMemoryBytes()
        let result = GitObjectReader.object(sha: Self.hex(fixture.sha), commonDir: fixture.dir)
        let after = Self.residentMemoryBytes()

        #expect(result != nil, "the one legitimate entry in the fixture must still be readable")
        #expect(result?.type == .blob)
        #expect(result?.data == Data("hello".utf8))

        let delta = after > before ? after - before : 0
        #expect(delta < 20_000_000,
                "reading one small entry from a 200 MB pack must not fault the whole file into resident memory (delta was \(delta) bytes)")
    }

    // MARK: - ROUND 4, FINDING 1 — a single overlong line defeats the
    // per-read streaming bound (GitObjectReader.swift:257, `packedRefSHA`)

    /// A `commonDir` whose `packed-refs` holds one absurdly long line — `overlongLineSize` bytes of a
    /// repeated filler character, no interior newline — followed by the real target ref line.
    private static func makeOverlongPackedRefsFixture(
        overlongLineSize: Int, label: String
    ) throws -> (dir: URL, targetSHA: String) {
        let targetRefPath = "refs/heads/target-branch"
        let targetSHA = String(repeating: "9", count: 40)

        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("gitobjectreader-tests-\(label)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        try Data("ref: \(targetRefPath)\n".utf8).write(to: dir.appendingPathComponent("HEAD"))

        let packedRefsURL = dir.appendingPathComponent("packed-refs")
        FileManager.default.createFile(atPath: packedRefsURL.path, contents: nil)
        let handle = try FileHandle(forWritingTo: packedRefsURL)
        defer { try? handle.close() }

        try handle.write(contentsOf: Data("# pack-refs with: peeled fully-peeled sorted\n".utf8))

        let fillerByte: UInt8 = UInt8(ascii: "a")
        var written = 0
        let batchSize = 500_000
        while written < overlongLineSize {
            let thisBatch = min(batchSize, overlongLineSize - written)
            try handle.write(contentsOf: Data(repeating: fillerByte, count: thisBatch))
            written += thisBatch
        }
        try handle.write(contentsOf: Data("\n".utf8)) // terminates the one overlong line

        try handle.write(contentsOf: Data("\(targetSHA) \(targetRefPath)\n".utf8))

        return (dir, targetSHA)
    }

    /// Post-fix, the unterminated-line cap bounds both: memory delta and elapsed time stay negligible
    /// regardless of how long the offending line actually is.
    @Test(
        "a single overlong packed-refs line before the target ref does not make memory (or work) grow with that line's length",
        .timeLimit(.minutes(1))
    )
    func overlongPackedRefsLineIsBoundedNotAccumulated() throws {
        let overlongLineSize = 20_000_000 // 20 MB single line, no interior newline, before the real target ref line
        let fixture = try Self.makeOverlongPackedRefsFixture(overlongLineSize: overlongLineSize, label: "overlong-line")
        defer { try? FileManager.default.removeItem(at: fixture.dir) }

        let before = Self.residentMemoryBytes()
        let clock = ContinuousClock()
        let start = clock.now
        let result = GitObjectReader.headCommit(commonDir: fixture.dir)
        let elapsed = clock.now - start
        let after = Self.residentMemoryBytes()

        #expect(result == fixture.targetSHA, "HEAD must still resolve past the overlong line to the correct ref")

        let delta = after > before ? after - before : 0
        #expect(delta < 20_000_000,
                "a single 20 MB packed-refs line must not be accumulated whole into memory just to skip past it (delta was \(delta) bytes)")
        #expect(elapsed < .seconds(2),
                "scanning past a single overlong line must not cost work proportional to the line's length (elapsed was \(elapsed))")
    }

    // MARK: - ROUND 4, FINDING 2 — CRLF line endings never match
    // (GitObjectReader.swift:284, `matchedPackedRefSHA`)

    /// A `packed-refs` file whose lines end `\r\n` (as produced by e.g. a Windows checkout or a hand-edited file).
    @Test("a packed-refs file with CRLF line endings still resolves the ref")
    func packedRefsCRLFLineEndingsResolve() throws {
        let targetRefPath = "refs/heads/main"
        let targetSHA = String(repeating: "7", count: 40)

        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("gitobjectreader-tests-crlf-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        try Data("ref: \(targetRefPath)\n".utf8).write(to: dir.appendingPathComponent("HEAD"))
        try Data("# pack-refs with: peeled fully-peeled sorted\r\n\(targetSHA) \(targetRefPath)\r\n".utf8)
            .write(to: dir.appendingPathComponent("packed-refs"))

        let result = GitObjectReader.headCommit(commonDir: dir)
        #expect(result == targetSHA, "a CRLF-terminated packed-refs line must still resolve HEAD to its sha")
    }

    // MARK: - Happy path — a real, git-gc'd packfile must still parse correctly

    /// Every fixture above is deliberately malformed; this one is not. A real repository, packed by real `git
    /// gc --aggressive --prune=now`, must still walk correctly through the hardened reader — the fanout check
    /// must not reject a legitimate (duplicate-valued, non-decreasing) table, and the OFS_DELTA/result_size
    /// guards must not reject legitimately-sized entries.
    @Test("a real git-gc'd packfile still parses correctly after the hardening", .timeLimit(.minutes(3)))
    func validGcdPackfileStillParsesCorrectly() throws {
        let readmeSentinel = "GITOBJECTREADER-README-SENTINEL"
        let commitSentinel = "GITOBJECTREADER-COMMIT-BODY-SENTINEL"
        let repo = try Self.makeGitFixtureRepo(
            readmeSentinel: readmeSentinel, commitSentinel: commitSentinel, commitCount: 8
        )
        defer { try? FileManager.default.removeItem(at: repo) }

        try Self.git(["gc", "--aggressive", "--prune=now"], in: repo)

        let packDir = repo.appendingPathComponent(".git/objects/pack")
        let idxFiles = (try? FileManager.default.contentsOfDirectory(at: packDir, includingPropertiesForKeys: nil))?
            .filter { $0.pathExtension == "idx" } ?? []
        #expect(!idxFiles.isEmpty, "git gc --aggressive --prune=now must leave at least one pack .idx — precondition for this test")

        guard let commonDir = GitObjectReader.commonDir(forRepoAt: repo) else {
            Issue.record("could not resolve commonDir for the fixture repo")
            return
        }
        guard let head = GitObjectReader.headCommit(commonDir: commonDir) else {
            Issue.record("could not resolve HEAD for the fixture repo")
            return
        }

        let walked = GitObjectReader.walk(from: head, commonDir: commonDir, limit: 20)
        #expect(walked.shortfall == nil, "a valid packed repo must not report a shortfall: \(String(describing: walked.shortfall))")
        #expect(walked.commits.count == 8)
        #expect(walked.commits.contains { $0.body.contains(commitSentinel) },
                "the commit body sentinel must still come out of a real, packed, delta-encoded history")

        let headCommit = GitObjectReader.commit(sha: head, commonDir: commonDir)
        #expect(headCommit != nil)
        #expect(headCommit?.sha == head)
    }

    /// A `.git` pointer file written with CRLF must still resolve. The `gitdir:` line is taken by splitting
    /// on "\n" alone, so CRLF leaves a trailing CR.
    @Test("a .git pointer file with CRLF line endings still resolves its commondir")
    func crlfGitPointerFileResolves() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("gitobjectreader-tests-pointer-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        // The real shared admin directory a linked worktree points back to.
        let mainGit = root.appendingPathComponent("main.git", isDirectory: true)
        try FileManager.default.createDirectory(at: mainGit, withIntermediateDirectories: true)

        // The worktree's own admin directory, whose `commondir` names the shared one.
        let wtAdmin = root.appendingPathComponent("wt-admin", isDirectory: true)
        try FileManager.default.createDirectory(at: wtAdmin, withIntermediateDirectories: true)
        try Data("../main.git\n".utf8).write(to: wtAdmin.appendingPathComponent("commondir"))

        // The worktree itself: `.git` is a FILE, written with CRLF.
        let worktree = root.appendingPathComponent("wt", isDirectory: true)
        try FileManager.default.createDirectory(at: worktree, withIntermediateDirectories: true)
        try Data("gitdir: \(wtAdmin.path)\r\n".utf8)
            .write(to: worktree.appendingPathComponent(".git"))

        let resolved = GitObjectReader.commonDir(forRepoAt: worktree)
        #expect(
            resolved?.standardizedFileURL == mainGit.standardizedFileURL,
            "a CRLF .git pointer must resolve to the shared admin dir, got \(resolved?.path ?? "nil") -- a trailing CR most likely rode along into the path"
        )
    }

}

// MARK: - Git fixture helpers
extension GitObjectReaderTests {
    private struct GitFailed: Error, CustomStringConvertible {
        let args: [String]
        let status: Int32
        let stderr: String
        var description: String { "git \(args.joined(separator: " ")) exited \(status): \(stderr)" }
    }

    @discardableResult
    fileprivate static func git(_ args: [String], in directory: URL) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = ["git"] + args
        process.currentDirectoryURL = directory
        var env = ProcessInfo.processInfo.environment
        env["GIT_AUTHOR_NAME"] = "Fixture"
        env["GIT_AUTHOR_EMAIL"] = "fixture@example.com"
        env["GIT_COMMITTER_NAME"] = "Fixture"
        env["GIT_COMMITTER_EMAIL"] = "fixture@example.com"
        process.environment = env
        let outPipe = Pipe()
        let errPipe = Pipe()
        process.standardOutput = outPipe
        process.standardError = errPipe
        try process.run()
        process.waitUntilExit()
        let outData = outPipe.fileHandleForReading.readDataToEndOfFile()
        if process.terminationStatus != 0 {
            let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
            throw GitFailed(args: args, status: process.terminationStatus, stderr: String(decoding: errData, as: UTF8.self))
        }
        return String(decoding: outData, as: UTF8.self)
    }

    /// A real git repository: a README (carrying `readmeSentinel`), then `commitCount` commits total (an
    /// initial commit plus `commitCount - 1` more), one of which — the middle one — carries `commitSentinel`
    /// in its commit body.
    fileprivate static func makeGitFixtureRepo(
        readmeSentinel: String = "no-readme-sentinel-in-this-fixture",
        commitSentinel: String = "no-commit-sentinel-in-this-fixture",
        commitCount: Int = 12
    ) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("gitobjectreader-repo-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Self.git(["init", "-q"], in: dir)
        try Self.git(["config", "user.email", "fixture@example.com"], in: dir)
        try Self.git(["config", "user.name", "Fixture"], in: dir)
        try "# Fixture Repo\n\n\(readmeSentinel)\n".write(to: dir.appendingPathComponent("README.md"), atomically: true, encoding: .utf8)
        try Self.git(["add", "README.md"], in: dir)
        try Self.git(["commit", "-q", "-m", "initial commit"], in: dir)

        let sentinelAtIndex = commitCount / 2
        for i in 1..<commitCount {
            let file = dir.appendingPathComponent("file\(i).txt")
            try "content \(i)\n".write(to: file, atomically: true, encoding: .utf8)
            try Self.git(["add", "."], in: dir)
            let message = i == sentinelAtIndex
                ? "commit \(i)\n\n\(commitSentinel) is described in this commit's body."
                : "commit \(i)"
            try Self.git(["commit", "-q", "-m", message], in: dir)
        }
        return dir
    }
}
