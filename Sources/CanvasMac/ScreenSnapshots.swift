import AppKit
import Base
import Foundation
import SwiftUI
import Whiteboard

/// When the project is Bicycle itself, draws a compiled-in screen off-screen with sample state so a run copies its layout from the PNG.
@MainActor
enum ScreenSnapshots {
    static let covered = ["NewBoardSheet", "NewProjectFolderSheet"]

    static func sample(_ view: String, model: AppModel?) -> AnyView? {
        let folder = NSHomeDirectory() + "/Projects/my-app"
        switch view {
        case "NewBoardSheet":
            let sheet = NewBoardSheet(folder: folder)
            return model.map { AnyView(sheet.environment($0)) } ?? AnyView(sheet)
        case "NewProjectFolderSheet":
            return AnyView(NewProjectFolderSheet(initialParent: NSHomeDirectory()) { _ in })
        default:
            return nil
        }
    }

    static func key(_ view: String) -> String? {
        let name = view.split(whereSeparator: { !$0.isLetter && !$0.isNumber && $0 != "_" })
            .map(String.init).first { covered.contains($0) }
        return name
    }

    static func isBicycle(folder: String) -> Bool {
        let root = URL(fileURLWithPath: folder)
        let package = (try? String(contentsOf: root.appendingPathComponent("Package.swift"), encoding: .utf8)) ?? ""
        return package.contains("\"CanvasMac\"")
            && FileManager.default.fileExists(atPath: root.appendingPathComponent("Sources/CanvasMac/Views/BoardViews.swift").path)
    }

    static func png(_ view: String, model: AppModel?, appearance: NSAppearance?) async -> Data? {
        guard let key = key(view), let content = sample(key, model: model) else { return nil }
        let host = NSHostingView(rootView: content
            .environment(\.controlActiveState, .key)
            .background(Color(nsColor: .windowBackgroundColor)))
        let size = host.fittingSize
        guard size.width > 10, size.height > 10 else { return nil }
        host.frame = CGRect(origin: .zero, size: size)
        let window = KeyLookingWindow(contentRect: CGRect(x: -30000, y: -30000, width: size.width, height: size.height),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = appearance
        window.alphaValue = 0
        window.ignoresMouseEvents = true
        window.contentView = host
        window.orderFrontRegardless()
        // One SwiftUI layout pass before the capture.
        try? await Task.sleep(for: .milliseconds(250))
        host.layoutSubtreeIfNeeded()
        host.display()
        defer { window.orderOut(nil); window.close() }
        guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { return nil }
        host.cacheDisplay(in: host.bounds, to: rep)
        return rep.representation(using: .png, properties: [:])
    }

    /// `screen-render <out-dir>` (debug): for checking the off-screen path by hand.
    static func runCheck(arguments: [String]) async -> Int32 {
        guard let out = arguments.first else {
            FileHandle.standardError.write(Data("screen-render: needs an output folder\n".utf8))
            return 2
        }
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.prohibited)
        try? FileManager.default.createDirectory(atPath: out, withIntermediateDirectories: true)
        var status: Int32 = 0
        for view in covered {
            let path = (out as NSString).appendingPathComponent(view + ".png")
            if let data = await png(view, model: nil, appearance: NSApp.effectiveAppearance),
               (try? data.write(to: URL(fileURLWithPath: path))) != nil {
                let size = NSBitmapImageRep(data: data).map { "\($0.pixelsWide)x\($0.pixelsHigh)" } ?? "?"
                print("screen-render \(view) ok path=\(path) pixels=\(size) bytes=\(data.count)")
            } else {
                print("screen-render \(view) failed")
                status = 1
            }
        }
        status = max(status, sketchCheck(out: out))
        return status
    }

    static func sketchCheck(out: String) -> Int32 {
        let reply = """
            {"screen": "New Board sheet", "view": "NewBoardSheet", "file": "Sources/CanvasMac/Views/BoardViews.swift",
             "change": "a Git URL field",
             "reach": {"title": "Sidebar", "parts": [{"id": "r1", "kind": "list", "label": "Boards"},
               {"id": "r2", "kind": "button", "label": "New Board"}], "control": "r2", "action": "Click New Board"},
             "parts": [{"id": "p1", "kind": "title", "label": "New Board"},
               {"id": "p2", "kind": "text", "label": "A fresh board, with its own agent, in a folder."},
               {"id": "p3", "kind": "field", "label": "my-app", "labels": ["Change"]},
               {"id": "p4", "kind": "cards", "label": "Start fresh", "labels": ["Start fresh", "Resume a chat"]},
               {"id": "p5", "kind": "field", "label": "Name", "style": "PillField"},
               {"id": "p6", "kind": "buttons", "label": "Cancel", "labels": ["Cancel", "Create"]}],
             "edits": [{"op": "add", "after": "p3", "part": {"id": "n1", "kind": "field", "label": "Git URL (optional)",
               "note": "Clones the repository into the folder"}},
               {"op": "edit", "target": "p6", "part": {"kind": "buttons", "label": "Cancel",
               "labels": ["Cancel", "Clone and Create"]}}]}
            """
        guard let description = ScreenDescription.parse(reply) else {
            print("sketch-check failed: the sample did not parse")
            return 1
        }
        print("sketch-check parsed screen=\"\(description.spokenName)\" parts=\(description.parts.count)"
              + " edits=\(description.edits.map(\.op.rawValue)) with_change=\(description.withChange.map { $0.part.id + ":" + $0.mark.rawValue })")
        func page(_ parts: [ScreenDescription.Part]) -> String {
            parts.map { "<div data-part=\"\($0.id)\">" + ([$0.label] + $0.labels).joined(separator: " ") + "</div>" }
                .joined()
        }
        let now = page(description.parts), with = page(description.withChange.map(\.part))
        let good = description.mismatches(now: now, withChange: with)
        let bad = description.mismatches(now: page(Array(description.parts.dropLast())), withChange: now)
        print("sketch-check matching pages mismatches=\(good)")
        print("sketch-check wrong pages mismatches=\(bad)")
        let geometry = WireframeSketch.geometry(WireframeSketch.spec(description))
        let fit = min(WireframeSketch.viewport.width / geometry.width, WireframeSketch.viewport.height / geometry.height)
        print("sketch-check sketch size=\(Int(geometry.width))x\(Int(geometry.height)) fit=\(String(format: "%.2f", fit))")
        let path = (out as NSString).appendingPathComponent("sketch.png")
        guard let data = drawn(geometry), (try? data.write(to: URL(fileURLWithPath: path))) != nil else {
            print("sketch-check failed: not drawn")
            return 1
        }
        print("sketch-check drawn path=\(path)")
        return good.isEmpty && !bad.isEmpty ? 0 : 1
    }

    static func drawn(_ geometry: CanvasObject.Geometry) -> Data? {
        let width = Int(geometry.width.rounded(.up)), height = Int(geometry.height.rounded(.up))
        guard width > 0, height > 0,
              let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height, bitsPerSample: 8,
                                         samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                                         bytesPerRow: 0, bitsPerPixel: 0),
              let context = NSGraphicsContext(bitmapImageRep: rep) else { return nil }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = context
        let flip = NSAffineTransform()
        flip.translateX(by: 0, yBy: CGFloat(height))
        flip.scaleX(by: 1, yBy: -1)
        flip.concat()
        NSColor.white.setFill()
        NSRect(x: 0, y: 0, width: width, height: height).fill()
        NSColor.black.setStroke()
        for points in geometry.paths where points.count >= 2 {
            let line = NSBezierPath()
            line.move(to: NSPoint(x: points[0][0], y: points[0][1]))
            for point in points.dropFirst() { line.line(to: NSPoint(x: point[0], y: point[1])) }
            line.lineWidth = 1.5
            line.stroke()
        }
        let attributes: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 18)]
        for caption in geometry.captions {
            let text = NSAttributedString(string: caption.text, attributes: attributes)
            NSGraphicsContext.saveGraphicsState()
            let local = NSAffineTransform()
            local.translateX(by: caption.x, yBy: caption.y + 22)
            local.scaleX(by: 1, yBy: -1)
            local.concat()
            text.draw(at: .zero)
            NSGraphicsContext.restoreGraphicsState()
        }
        NSGraphicsContext.restoreGraphicsState()
        return rep.representation(using: .png, properties: [:])
    }
}

/// Reports key and main so controls draw as active (accent colour, not inactive grey).
private final class KeyLookingWindow: NSWindow {
    override var isKeyWindow: Bool { true }
    override var isMainWindow: Bool { true }
    override var canBecomeKey: Bool { true }
}
