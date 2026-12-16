import Foundation
import Testing

@testable import Runtime

/// Every lookup returned nil, and the only message said "missing from Models/smart-turn-v3.2-cpu.onnx" —
/// true, and useless, because the file's name was never the question.
@Suite("ModelFileLookup")
struct ModelFileLookupTests {
    private func scratch() throws -> URL {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appending(path: "model-lookup-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    @Test("a readable file in the first directory that has one is found")
    func findsTheFirstReadableFile() throws {
        let root = try scratch()
        defer { try? FileManager.default.removeItem(at: root) }
        let empty = root.appending(path: "Resources/Models")
        let models = root.appending(path: "Models")
        try FileManager.default.createDirectory(at: empty, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: models, withIntermediateDirectories: true)
        try Data("onnx".utf8).write(to: models.appending(path: "m.onnx"))

        let outcome = ModelFileLookup.locate(fileName: "m.onnx", in: [empty, models])

        guard case let .found(url) = outcome else {
            Issue.record("expected .found, got \(outcome)")
            return
        }
        #expect(url.path == models.appending(path: "m.onnx").path)
    }

    @Test("a miss names every directory it looked in, with why")
    func aMissNamesEachPlaceAndReason() throws {
        let root = try scratch()
        defer { try? FileManager.default.removeItem(at: root) }
        let absent = root.appending(path: "Resources/Models")
        let emptyDir = root.appending(path: "Models")
        try FileManager.default.createDirectory(at: emptyDir, withIntermediateDirectories: true)

        let outcome = ModelFileLookup.locate(fileName: "m.onnx", in: [absent, emptyDir])

        guard case let .missing(misses) = outcome else {
            Issue.record("expected .missing, got \(outcome)")
            return
        }
        #expect(misses.count == 2)
        #expect(misses[0].path == absent.appending(path: "m.onnx").path)
        #expect(misses[0].reason == "no such directory")
        #expect(misses[1].path == emptyDir.appending(path: "m.onnx").path)
        #expect(misses[1].reason == "no such file")
    }

    @Test("a directory that is a symbolic link to itself is reported as one")
    func aSelfReferencingSymlinkIsNamed() throws {
        let root = try scratch()
        defer { try? FileManager.default.removeItem(at: root) }
        let loop = root.appending(path: "Models")
        try FileManager.default.createSymbolicLink(atPath: loop.path, withDestinationPath: loop.path)

        let outcome = ModelFileLookup.locate(fileName: "m.onnx", in: [loop])

        guard case let .missing(misses) = outcome, misses.count == 1 else {
            Issue.record("expected one miss, got \(outcome)")
            return
        }
        #expect(misses[0].path == loop.appending(path: "m.onnx").path)
        #expect(misses[0].reason == "Models is a symbolic link to \(loop.path), which does not resolve")
    }
}
