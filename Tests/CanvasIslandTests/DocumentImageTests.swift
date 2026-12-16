import CoreGraphics
import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers
@testable import Base
@testable import Stage

private final class StillClock: DeltaCoalescerClock, @unchecked Sendable {
    func now() async -> TimeInterval { 0 }
    func scheduleFlush(deadline: TimeInterval, action: @escaping @Sendable () async -> Void) async {}
}

@MainActor
private func makeBoard(events: [JournalEvent] = [],
                       appendEvent: @escaping (JournalEvent) -> Void = { _ in },
                       sendToPage: @escaping IslandHostRegistry.SendToPage = { _, _ in })
    -> (BoardCanvasCoordinator, CanvasCoordinatorRegistry, UUID) {
    let boardID = UUID()
    let coordinator = BoardCanvasCoordinator(boardID: boardID, sessionID: "sess-img", events: events,
                                             appendEvent: appendEvent, narrationSink: { _ in },
                                             sendToPage: sendToPage, clock: StillClock())
    let registry = CanvasCoordinatorRegistry()
    registry.register(coordinator, for: boardID)
    return (coordinator, registry, boardID)
}

/// What the coordinator sent to document pages, in order.
@MainActor
private final class PageLog {
    var sent: [IslandOutbound] = []

    var applied: [(block: EditableBlock, insertAfter: String?, asset: DocumentAsset?)] {
        sent.compactMap { message in
            if case .applyBlock(_, let block, let insertAfter, _, _, let asset) = message {
                return (block, insertAfter, asset)
            }
            return nil
        }
    }

    var loads: [DocumentLoad] {
        sent.compactMap { message in
            if case .loadDocument(let load) = message { return load }
            return nil
        }
    }
}

/// Brings up the island's page: a host that has said `ready`.
@MainActor
private func openPage(_ board: BoardCanvasCoordinator, _ id: SurfaceID) {
    board.host(for: id).handle(inbound: .unknown(type: "ready", raw: Data(#"{"type":"ready"}"#.utf8)))
}

@MainActor
@Suite("Image blocks in editable documents")
struct DocumentImageTests {
    @Test("an image is saved under the board and island, and paths are read back from Markdown")
    func save() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let board = UUID()
        let url = try DocumentImageFiles.save(Data([0x89, 0x50, 0x4E, 0x47]), mediaType: "image/png",
                                              islandID: "doc-1", boardID: board, root: root)
        #expect(url.path.hasPrefix(root.appendingPathComponent(board.uuidString).path))
        #expect(url.lastPathComponent.hasPrefix("doc-1-") && url.pathExtension == "png")
        #expect(DocumentImageFiles.imagePaths(in: "Text\n\n![](\(url.path))\n\n![](/tmp/b.jpg)") == [url.path, "/tmp/b.jpg"])
    }

    @Test("the file name is the island id, 8 lowercase hex characters and the media type's extension")
    func fileName() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let url = try DocumentImageFiles.save(Data([0xFF, 0xD8]), mediaType: "image/jpeg",
                                              islandID: "doc-2", boardID: UUID(), root: root)
        let stem = url.deletingPathExtension().lastPathComponent
        let hex = stem.dropFirst("doc-2-".count)
        #expect(hex.count == 8 && hex.allSatisfy { "0123456789abcdef".contains($0) })
        #expect(url.pathExtension == "jpg")
        #expect(try Data(contentsOf: url) == Data([0xFF, 0xD8]))
    }

    @Test("the preview is a JPEG data URL whose long edge is at most 1024 px")
    func previewDownscales() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let url = try DocumentImageFiles.save(try png(width: 2048, height: 1000), mediaType: "image/png",
                                              islandID: "doc-3", boardID: UUID(), root: root)
        let preview = try #require(DocumentImageFiles.previewDataURL(fileAt: url))
        let prefix = "data:image/jpeg;base64,"
        #expect(preview.hasPrefix(prefix))
        let bytes = try #require(Data(base64Encoded: String(preview.dropFirst(prefix.count))))
        let source = try #require(CGImageSourceCreateWithData(bytes as CFData, nil))
        let image = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
        #expect(max(image.width, image.height) == 1024)
        #expect(DocumentImageFiles.previewDataURL(fileAt: root.appendingPathComponent("missing.png")) == nil)
    }

    @Test("a path with a space, as under Application Support, is read back from Markdown")
    func pathWithSpace() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            .appendingPathComponent("Application Support/Canvas/images")
        let url = try DocumentImageFiles.save(Data([0x89, 0x50]), mediaType: "image/png",
                                              islandID: "doc-4", boardID: UUID(), root: root)
        #expect(url.path.contains(" "))
        #expect(DocumentImageFiles.imagePaths(in: "![](\(url.path))") == [url.path])
    }

    @Test("the CommonMark angle form ![](<path>) is read")
    func angleForm() {
        #expect(DocumentImageFiles.imagePaths(in: "![](</tmp/a b/c.png>)\n\n![x]( /tmp/d.png )") == ["/tmp/a b/c.png", "/tmp/d.png"])
    }

    @Test("relative paths and links are not image paths")
    func onlyAbsoluteImages() {
        #expect(DocumentImageFiles.imagePaths(in: "[link](/tmp/a.png) ![](b.png) ![alt](/tmp/c.png)") == ["/tmp/c.png"])
    }

    @Test("a dropped image becomes its own block after the given block")
    func insertsBlock() async throws {
        let (board, _, _) = makeBoard()
        board.imageRootForTests = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let id = board.mintEditable(kind: .brief, title: "T", cause: "test")
        let after = try #require(board.editableDocument(id)).blocks[3].id
        board.handleDocumentInbound(islandID: id, .docImage(afterBlockID: after, filename: "sync-states.png", mediaType: "image/png",
                                                            base64: try png(width: 40, height: 20).base64EncodedString()))
        await board.waitForImageWork()
        let blocks = try #require(board.editableDocument(id)).blocks
        let i = try #require(blocks.firstIndex { $0.id == after })
        #expect(blocks[i + 1].kind == .image)
        #expect(blocks[i + 1].markdown.hasPrefix("![](") && blocks[i + 1].markdown.hasSuffix(".png)"))
    }

    @Test("the image is saved under the board, and applyBlock inserts it after exactly the requested block with its preview")
    func applyBlockAfterRequested() async throws {
        let log = PageLog()
        let (board, _, boardID) = makeBoard(sendToPage: { _, message in log.sent.append(message) })
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        board.imageRootForTests = root
        let id = board.mintEditable(kind: .brief, title: "T", cause: "test")
        openPage(board, id)
        log.sent.removeAll()
        let after = try #require(board.editableDocument(id)).blocks[1].id
        board.handleDocumentInbound(islandID: id, .docImage(afterBlockID: after, filename: "a.png", mediaType: "image/png",
                                                            base64: try png(width: 40, height: 20).base64EncodedString()))
        await board.waitForImageWork()
        let doc = try #require(board.editableDocument(id))
        let image = try #require(doc.blocks.first { $0.kind == .image })
        let path = try #require(DocumentImageFiles.imagePaths(in: image.markdown).first)
        #expect(path.hasPrefix(root.appendingPathComponent(boardID.uuidString).path))
        #expect(FileManager.default.fileExists(atPath: path))
        #expect(doc.version == 2)
        #expect(doc.lastPatch?.by == .localPerson)
        let applied = try #require(log.applied.first { $0.block.id == image.id })
        #expect(applied.insertAfter == after)
        #expect(applied.asset?.path == path)
        #expect(applied.asset?.dataURL.hasPrefix("data:image/jpeg;base64,") == true)
        #expect(log.loads.isEmpty)
    }

    @Test("an afterBlockID Swift does not know appends the image after the last block")
    func unknownAfterAppends() async throws {
        let log = PageLog()
        let (board, _, _) = makeBoard(sendToPage: { _, message in log.sent.append(message) })
        board.imageRootForTests = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let id = board.mintEditable(kind: .brief, title: "T", cause: "test")
        openPage(board, id)
        log.sent.removeAll()
        let last = try #require(board.editableDocument(id)?.blocks.last).id
        board.handleDocumentInbound(islandID: id, .docImage(afterBlockID: "b-unknown1", filename: "a.png", mediaType: "image/png",
                                                            base64: try png(width: 40, height: 20).base64EncodedString()))
        await board.waitForImageWork()
        let blocks = try #require(board.editableDocument(id)).blocks
        #expect(blocks.count == 7)
        #expect(blocks.last?.kind == .image)
        #expect(blocks[5].id == last)
        let image = try #require(blocks.last)
        #expect(log.applied.first { $0.block.id == image.id }?.insertAfter == last)
    }

    @Test("an image dropped into an empty document is answered with a full loadDocument carrying its preview")
    func emptyDocumentReloads() async throws {
        let log = PageLog()
        let (board, _, _) = makeBoard(sendToPage: { _, message in log.sent.append(message) })
        board.imageRootForTests = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let id = board.mintEditable(kind: .note, title: "N", blocks: [], cause: "test")
        openPage(board, id)
        log.sent.removeAll()
        board.handleDocumentInbound(islandID: id, .docImage(afterBlockID: nil, filename: "a.png", mediaType: "image/png",
                                                            base64: try png(width: 10, height: 10).base64EncodedString()))
        await board.waitForImageWork()
        let doc = try #require(board.editableDocument(id))
        #expect(doc.blocks.count == 1 && doc.blocks[0].kind == .image)
        let path = try #require(DocumentImageFiles.imagePaths(in: doc.blocks[0].markdown).first)
        #expect(log.applied.isEmpty)
        let load = try #require(log.loads.last)
        #expect(load.blocks == doc.blocks && load.version == doc.version)
        #expect(load.assets[path]?.hasPrefix("data:image/jpeg;base64,") == true)
    }

    @Test("loadDocument carries a preview for each image path whose file exists, and none for a missing file")
    func loadCarriesAssets() throws {
        let log = PageLog()
        let (board, _, _) = makeBoard(sendToPage: { _, message in log.sent.append(message) })
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let file = try DocumentImageFiles.save(try png(width: 10, height: 10), mediaType: "image/png",
                                               islandID: "doc-x", boardID: UUID(), root: root)
        let missing = root.appendingPathComponent("gone.png").path
        let blocks = [
            EditableBlock(id: EditableBlock.newID(), kind: .paragraph, markdown: "Text"),
            EditableBlock(id: EditableBlock.newID(), kind: .image, markdown: "![](\(file.path))"),
            EditableBlock(id: EditableBlock.newID(), kind: .image, markdown: "![](\(missing))"),
        ]
        let id = board.mintEditable(kind: .note, title: "N", blocks: blocks, cause: "test")
        log.sent.removeAll()
        openPage(board, id)
        let load = try #require(log.loads.last)
        #expect(Set(load.assets.keys) == [file.path])
        #expect(load.assets[file.path]?.hasPrefix("data:image/jpeg;base64,") == true)
    }

    @Test("save writes a 1024 px JPEG preview sidecar beside the image")
    func saveWritesSidecar() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let url = try DocumentImageFiles.save(try png(width: 2048, height: 1000), mediaType: "image/png",
                                              islandID: "doc-s", boardID: UUID(), root: root)
        let sidecar = DocumentImageFiles.previewURL(for: url)
        #expect(sidecar.lastPathComponent == url.deletingPathExtension().lastPathComponent + ".preview.jpg")
        let source = try #require(CGImageSourceCreateWithURL(sidecar as CFURL, nil))
        let image = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
        #expect(max(image.width, image.height) == 1024)
        #expect(DocumentImageFiles.storedPreviewDataURL(for: url)?.hasPrefix("data:image/jpeg;base64,") == true)
    }

    @Test("loadDocument reads the preview from the sidecar: it still appears after the original is deleted")
    func loadUsesSidecar() throws {
        let log = PageLog()
        let (board, _, _) = makeBoard(sendToPage: { _, message in log.sent.append(message) })
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let file = try DocumentImageFiles.save(try png(width: 10, height: 10), mediaType: "image/png",
                                               islandID: "doc-y", boardID: UUID(), root: root)
        try FileManager.default.removeItem(at: file)
        let id = board.mintEditable(kind: .note, title: "N", blocks: [
            EditableBlock(id: EditableBlock.newID(), kind: .image, markdown: "![](\(file.path))"),
        ], cause: "test")
        log.sent.removeAll()
        openPage(board, id)
        let load = try #require(log.loads.last)
        #expect(load.assets[file.path] == DocumentImageFiles.storedPreviewDataURL(for: file))
    }

    @Test("a missing sidecar does not hold up loadDocument: it is made off the main actor and sent in an applyBlock")
    func missingSidecarArrivesLater() async throws {
        let log = PageLog()
        let (board, _, _) = makeBoard(sendToPage: { _, message in log.sent.append(message) })
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let file = try DocumentImageFiles.save(try png(width: 10, height: 10), mediaType: "image/png",
                                               islandID: "doc-z", boardID: UUID(), root: root)
        let sidecar = DocumentImageFiles.previewURL(for: file)
        try FileManager.default.removeItem(at: sidecar)
        let image = EditableBlock(id: EditableBlock.newID(), kind: .image, markdown: "![](\(file.path))")
        let id = board.mintEditable(kind: .note, title: "N", blocks: [image], cause: "test")
        log.sent.removeAll()
        openPage(board, id)
        let load = try #require(log.loads.last)
        #expect(load.assets.isEmpty)
        #expect(log.applied.isEmpty)
        await board.waitForImageWork()
        #expect(FileManager.default.fileExists(atPath: sidecar.path))
        let applied = try #require(log.applied.first { $0.block.id == image.id })
        #expect(applied.block == image && applied.insertAfter == nil)
        #expect(applied.asset?.path == file.path)
        #expect(applied.asset?.dataURL.hasPrefix("data:image/jpeg;base64,") == true)
        // The next load takes the cached preview.
        log.sent.removeAll()
        board.pushLoadDocument(id)
        #expect(log.loads.last?.assets[file.path] == applied.asset?.dataURL)
    }

    @Test("an image whose base64 does not decode changes nothing")
    func badBase64() async throws {
        let (board, _, _) = makeBoard()
        board.imageRootForTests = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let id = board.mintEditable(kind: .brief, title: "T", cause: "test")
        let before = try #require(board.editableDocument(id))
        board.handleDocumentInbound(islandID: id, .docImage(afterBlockID: before.blocks[1].id, filename: "a.png",
                                                            mediaType: "image/png", base64: "%%%"))
        await board.waitForImageWork()
        #expect(board.editableDocument(id) == before)
    }

    private func png(width: Int, height: Int) throws -> Data {
        let context = try #require(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                             space: CGColorSpaceCreateDeviceRGB(),
                                             bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(red: 0.2, green: 0.4, blue: 0.8, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let image = try #require(context.makeImage())
        let data = NSMutableData()
        let destination = try #require(CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, nil)
        #expect(CGImageDestinationFinalize(destination))
        return data as Data
    }
}
