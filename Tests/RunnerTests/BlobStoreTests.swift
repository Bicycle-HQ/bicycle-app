import Foundation
import Testing
@testable import Base
// FileBlobStore is RuntimeCore's. Not `Runtime`: PortableTests (BicycleCore, also run on wasm) has none.
@testable import RuntimeCore
@testable import KnowledgeBase

/// `BlobStore` (Base), the Mac's `FileBlobStore` (RuntimeCore), and the working-memory backend over it
/// (KnowledgeBase).
struct BlobStoreTests {

    private static func tempRoot(_ label: String) -> URL {
        URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("blobstore-\(label)-\(UUID().uuidString)", isDirectory: true)
    }

    @Test("keys are relative paths with no empty, . or .. component")
    func keyValidation() {
        #expect(BlobKey.isValid("boards/a.json"))
        #expect(BlobKey.isValid("a"))
        for bad in ["", "/a", "a//b", "a/", "../a", "a/./b", "a\\b"] {
            #expect(!BlobKey.isValid(bad), "\(bad)")
        }
    }

    @Test("FileBlobStore writes, reads, lists by prefix and deletes; a missing key reads nil")
    func fileStoreRoundTrip() async throws {
        let root = Self.tempRoot("file")
        let store = FileBlobStore(root: root)
        #expect(try await store.read("boards/x.json") == nil)
        try await store.write(Data("one".utf8), key: "boards/x.json")
        try await store.write(Data("two".utf8), key: "boards/y.json")
        try await store.write(Data("three".utf8), key: "other.json")
        #expect(try await store.read("boards/x.json") == Data("one".utf8))
        #expect(FileManager.default.fileExists(atPath: root.appendingPathComponent("boards/x.json").path))
        #expect(try await store.list(prefix: "boards/") == ["boards/x.json", "boards/y.json"])
        #expect(try await store.list(prefix: "") == ["boards/x.json", "boards/y.json", "other.json"])
        try await store.write(Data("uno".utf8), key: "boards/x.json")
        #expect(try await store.read("boards/x.json") == Data("uno".utf8))
        try await store.delete("boards/x.json")
        try await store.delete("boards/x.json")
        #expect(try await store.read("boards/x.json") == nil)
        await #expect(throws: BlobStoreError.invalidKey("../escape")) {
            try await store.write(Data(), key: "../escape")
        }
    }

    private static func memory(_ boardID: UUID, version: Int, disk: String) -> WorkingMemory {
        WorkingMemory(boardID: boardID, repoPath: nil, version: version, disk: disk, cache: [],
                      updatedAt: Date(timeIntervalSince1970: 1_700_000_000), producedByJob: nil,
                      transcriptOffsets: [:])
    }

    @Test("BlobWorkingMemoryStore checks versions like the file backend and survives a reopen")
    func blobWorkingMemoryStore() async throws {
        let blobs = MemoryBlobStore()
        let facts = FactStore(directory: Self.tempRoot("facts"))
        let boardID = UUID()
        let store = try await BlobWorkingMemoryStore.open(blobs: blobs, sessionFacts: facts)
        #expect(try store.load(boardID: boardID) == nil)
        let saved = try store.save(Self.memory(boardID, version: 0, disk: "first"), expectedVersion: 0)
        #expect(saved.version == 1)
        #expect(throws: WorkingMemoryStoreError.staleVersion(boardID: boardID, expected: 0, found: 1)) {
            try store.save(Self.memory(boardID, version: 0, disk: "late"), expectedVersion: 0)
        }
        try store.updateDisk(boardID: boardID, text: "second", expectedVersion: 1)
        await store.flush()

        let reopened = try await BlobWorkingMemoryStore.open(blobs: blobs, sessionFacts: facts)
        let loaded = try #require(try reopened.load(boardID: boardID))
        #expect(loaded.version == 2)
        #expect(loaded.disk == "second")

        try reopened.deleteMemory(boardID: boardID)
        await reopened.flush()
        #expect(try await blobs.list(prefix: BlobWorkingMemoryStore.keyPrefix).isEmpty)
    }
}
