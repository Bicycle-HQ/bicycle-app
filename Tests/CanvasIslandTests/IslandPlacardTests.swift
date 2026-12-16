import CoreGraphics
import Foundation
import Testing
@testable import Stage

// VOI-153 — semantic zoom. A cold island that has no snapshot used to show
// a placeholder telling the person to zoom back in, which asked them to undo
// the thing they had just deliberately done. It is replaced by a placard
// carrying the island's own name, so a board can be read at 15%.
//
// A text scan over the sources, in the style of `DesignLintTests`: "that
// string appears nowhere" is a property of source text, not of runtime
// behaviour, and `CanvasMac` is an executable target that no test target can
// import, so reading the files is the correct instrument rather than a
// substitute for a better one.

@Suite("Island placard")
struct IslandPlacardTests {

    private static let repoRoot = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()   // CanvasIslandTests
        .deletingLastPathComponent()   // Tests
        .deletingLastPathComponent()   // repo root

    /// Every Swift and JS/JSX source under `Sources` and `Tests`.
    private static func sourceFiles() -> [URL] {
        var files: [URL] = []
        for root in ["Sources", "Tests"] {
            let directory = repoRoot.appendingPathComponent(root, isDirectory: true)
            guard let walker = FileManager.default.enumerator(
                at: directory, includingPropertiesForKeys: nil
            ) else { continue }
            for case let url as URL in walker where ["swift", "js", "jsx"].contains(url.pathExtension) {
                files.append(url)
            }
        }
        return files
    }

    /// Spelled in two halves so this file does not match its own scan.
    private static let retiredPlaceholder = "Zoom in to " + "sketch"

    @Test("the retired zoom-in placeholder string is gone from the sources")
    func placeholderStringIsGone() throws {
        var offenders: [String] = []
        for file in Self.sourceFiles() {
            let source = try String(contentsOf: file, encoding: .utf8)
            guard source.contains(Self.retiredPlaceholder) else { continue }
            offenders.append(file.lastPathComponent)
        }
        #expect(offenders.isEmpty, "still present in: \(offenders.joined(separator: ", "))")
    }

    // MARK: - Title sizing

    @Test("the placard title lands near 22 screen points, capped by the island's own width")
    func titlePointSizeIsScreenReadable() {
        // A 300-unit-wide island at 45% is 135 screen points wide: the
        // width cap, not the 22-point target, is what binds there.
        let narrow = IslandHostModel.placardTitlePointSize(canvasWidth: 300, zoom: 0.45)
        #expect(narrow * 0.45 <= 22.0001)
        #expect(narrow * 0.45 >= 11)

        // A 720-unit island at 50% has room for the full reading size.
        let half = IslandHostModel.placardTitlePointSize(canvasWidth: 720, zoom: 0.5)
        #expect(Int((half * 0.5).rounded()) == 22)
    }

    @Test("the placard title never exceeds a tenth of the island's width and never goes under 11 screen points")
    func titlePointSizeStaysInBounds() {
        let widths: [Double] = [60, 120, 180, 360, 720, 1440]
        let zooms: [Double] = [0.45, 0.5, 0.55, 0.59]
        for width in widths {
            for zoom in zooms {
                let size = IslandHostModel.placardTitlePointSize(canvasWidth: width, zoom: zoom)
                let screenSize = size * zoom
                #expect(screenSize <= 22.0001, "width \(width) zoom \(zoom) -> \(screenSize)")
                #expect(screenSize >= 11 - 0.0001, "width \(width) zoom \(zoom) -> \(screenSize)")
                #expect(
                    screenSize <= max(11, width * zoom / 10) + 0.0001,
                    "width \(width) zoom \(zoom) -> \(screenSize)"
                )
            }
        }
    }

    @Test("a zoom of zero does not produce a nonsense size")
    func titlePointSizeSurvivesZeroZoom() {
        let size = IslandHostModel.placardTitlePointSize(canvasWidth: 720, zoom: 0)
        #expect(size.isFinite && size > 0)
    }

    // MARK: - One placard, two callers

    @Test("the web host and the native island content both draw IslandPlacardView")
    func bothSurfacesUseTheSharedPlacard() throws {
        let mac = Self.repoRoot.appendingPathComponent("Sources/CanvasMac")
        let placard = mac.appendingPathComponent("Views/BoardCanvas/IslandPlacardView.swift")
        #expect(FileManager.default.fileExists(atPath: placard.path),
                "the shared placard view should live at Views/BoardCanvas/IslandPlacardView.swift")

        for caller in ["Islands/IslandWebHost.swift", "Views/BoardCanvas/NativeIslandContent.swift"] {
            let source = try String(contentsOf: mac.appendingPathComponent(caller), encoding: .utf8)
            #expect(source.contains("IslandPlacardView"), "\(caller) should use the shared placard")
        }
    }
}
