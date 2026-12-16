import Foundation
import Testing
@testable import Base

// VOI-87 N1 — the island catalog. The registry that says which island types
// exist, where each one lands by default, whether it is drawn by SwiftUI or
// by an embedded web page, and which ones a fresh board is born with.
//
// Everything here is data, so every test here is about data: no coordinator,
// no journal, no views. The catalog's whole job is to be the ONE place those
// three layers agree with each other.

@Suite("NativeIslandCatalog")
struct NativeIslandCatalogTests {

    // MARK: - The known types

    @Test("the known types resolve to themselves")
    func knownTypesResolve() {
        #expect(NativeIslandCatalog.entry(for: "excalidraw") == NativeIslandCatalog.excalidraw)
        #expect(NativeIslandCatalog.entry(for: "activity") == NativeIslandCatalog.activity)
        #expect(NativeIslandCatalog.entry(for: "talk") == NativeIslandCatalog.talk)
        #expect(NativeIslandCatalog.entry(for: "debug") == NativeIslandCatalog.debug)
        #expect(NativeIslandCatalog.entry(for: "openui") == NativeIslandCatalog.openui)
        #expect(NativeIslandCatalog.entry(for: "preview") == NativeIslandCatalog.preview)
        #expect(NativeIslandCatalog.entry(for: "image") == NativeIslandCatalog.image)
        #expect(NativeIslandCatalog.entries.map(\.type) == ["excalidraw", "activity", "talk", "debug", "openui", "document", "webview", "preview", "image", "pasted-text", "github"])
    }

    @Test("only the sketch island is a web surface; the three new ones are native")
    func surfacesSplitWebFromNative() {
        #expect(NativeIslandCatalog.excalidraw.surface == .web)
        #expect(NativeIslandCatalog.activity.surface == .native)
        #expect(NativeIslandCatalog.talk.surface == .native)
        #expect(NativeIslandCatalog.debug.surface == .native)
        #expect(NativeIslandCatalog.preview.surface == .native)
        #expect(NativeIslandCatalog.image.surface == .native)
    }

    @Test("every entry has a stable, unique object id and a human title")
    func idsAreUniqueAndTitled() {
        let ids = NativeIslandCatalog.entries.map(\.objectID)
        #expect(Set(ids).count == ids.count)
        // The sketch island's id is the one boards on disk already carry —
        // renaming it would make every existing board mint a SECOND sketch.
        #expect(NativeIslandCatalog.excalidraw.objectID == "island-main")
        #expect(NativeIslandCatalog.entries.allSatisfy { !$0.title.isEmpty })
    }

    @Test("every web entry carries a descriptor, every native entry none")
    func descriptors() {
        for entry in NativeIslandCatalog.entries {
            #expect((entry.surface == .web) == (entry.web != nil), "\(entry.type)")
        }
        #expect(NativeIslandCatalog.excalidraw.web?.bundleName == "ExcalidrawIsland")
        #expect(NativeIslandCatalog.excalidraw.web?.persistence == .scene)
        #expect(NativeIslandCatalog.openui.web?.bundleName == "OpenUIIsland")
        #expect(NativeIslandCatalog.openui.web?.persistence == .document)
        #expect(NativeIslandCatalog.openui.mintedByDefault == false)
        #expect(NativeIslandCatalog.entry(for: "openui") == NativeIslandCatalog.openui)
    }

    // MARK: - Frames

    @Test("no two default frames overlap, so a fresh board never opens with a stack")
    func defaultFramesDoNotOverlap() {
        let entries = NativeIslandCatalog.entries
        for (i, a) in entries.enumerated() {
            for b in entries[(i + 1)...] {
                #expect(!a.defaultFrame.intersects(b.defaultFrame),
                        "\(a.type) and \(b.type) open on top of each other: \(a.defaultFrame) vs \(b.defaultFrame)")
            }
        }
    }

    @Test("the sketch island keeps the frame boards already opened with")
    func sketchFrameIsUnchanged() {
        #expect(NativeIslandCatalog.excalidraw.defaultFrame == BoardRect(x: 40, y: 40, width: 720, height: 480))
    }

    @Test("talk is the small one; activity and debug sit between it and the sketch")
    func sizesMatchTheOwnersDirection() {
        // "Talk button also can be in canvas as a SMALL island."
        #expect(NativeIslandCatalog.talk.defaultFrame.size == BoardSize(width: 180, height: 72))
        #expect(NativeIslandCatalog.activity.defaultFrame.size == BoardSize(width: 300, height: 220))
        #expect(NativeIslandCatalog.debug.defaultFrame.size == BoardSize(width: 360, height: 160))

        // Talk's minimum is tiny — it is a button, not a pane.
        #expect(NativeIslandCatalog.talk.minSize.width < NativeIslandCatalog.excalidraw.minSize.width)
        #expect(NativeIslandCatalog.talk.minSize.height < NativeIslandCatalog.excalidraw.minSize.height)
        #expect(NativeIslandCatalog.excalidraw.minSize == BoardSize(width: 240, height: 160))
    }

    @Test("every default frame is at least its own declared minimum")
    func defaultsRespectTheirOwnMinimums() {
        for entry in NativeIslandCatalog.entries {
            #expect(entry.defaultFrame.width >= entry.minSize.width, "\(entry.type) opens narrower than it can be resized to")
            #expect(entry.defaultFrame.height >= entry.minSize.height, "\(entry.type) opens shorter than it can be resized to")
        }
    }

    @Test("every entry is resizable — including talk, which is merely small")
    func everythingResizes() {
        #expect(NativeIslandCatalog.entries.allSatisfy { $0.resizable })
    }

    // MARK: - Minting policy

    @Test("a fresh board is born with sketch and activity only — never debug, never talk")
    func defaultMintedIsEverythingButDebugAndTalk() {
        // Talk retired: the floating mic button on the canvas replaces it,
        // so a fresh board no longer mints one. The entry itself is still
        // known (see `knownTypesResolve` above) — only minting stopped.
        #expect(NativeIslandCatalog.defaultMinted.map(\.type) == ["excalidraw", "activity"])
        #expect(NativeIslandCatalog.debug.mintedByDefault == false)
        #expect(NativeIslandCatalog.talk.mintedByDefault == false)
    }

    // MARK: - The fallback

    @Test("an unknown type falls back to a labeled native entry instead of crashing")
    func unknownTypeFallsBack() {
        let entry = NativeIslandCatalog.entry(for: "wormhole")
        // The raw type is preserved: whatever renders this can still say what
        // it was asked for, and a later build that knows the type reconciles.
        #expect(entry.type == "wormhole")
        #expect(entry.isFallback)
        #expect(entry.surface == .native)
        #expect(entry.mintedByDefault == false)
        #expect(!entry.title.isEmpty)
        #expect(entry.defaultFrame.width > 0 && entry.defaultFrame.height > 0)
        // Every known entry is emphatically NOT a fallback.
        #expect(NativeIslandCatalog.entries.allSatisfy { !$0.isFallback })
    }

    @Test("an empty type string is still a fallback, not a nil and not a trap")
    func emptyTypeFallsBack() {
        let entry = NativeIslandCatalog.entry(for: "")
        #expect(entry.isFallback)
        #expect(!entry.title.isEmpty)
    }
}
