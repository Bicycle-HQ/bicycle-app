// Draws the background of the Bicycle dmg window: a light dot grid, an arrow
// from where Bicycle.app sits to where Applications sits, and one line saying
// what to do. scripts/make-dmg.sh positions the two icons to match.
//
// Usage: swift scripts/make-dmg-background.swift
//
// Writes Resources/dmg/background.png (660×440), background@2x.png
// (1320×880) and background.tiff, the two combined so Finder picks the sharp
// one on a Retina display. Run from anywhere; paths are from the repo root.
// The output is checked in, so a release does not need to run this.

import AppKit

/// The dmg window content size in points, shared with make-dmg.sh. Everything sits in the top 400;
/// macOS 26+ takes the bottom 40 for a tab bar.
let width: CGFloat = 660
let height: CGFloat = 440
/// Icon centres, in points from the top left, as make-dmg.sh places them.
let appCenter = CGPoint(x: 165, y: 190)
let applicationsCenter = CGPoint(x: 495, y: 190)

/// The landing page's light palette (web/saral-landing).
func color(_ hex: UInt32, _ alpha: CGFloat = 1) -> NSColor {
    NSColor(srgbRed: CGFloat((hex >> 16) & 0xff) / 255, green: CGFloat((hex >> 8) & 0xff) / 255,
            blue: CGFloat(hex & 0xff) / 255, alpha: alpha)
}
let ground = color(0xf5f5f5)
let dot = color(0xc2c2c2)
let ink = color(0x1a1a1a)
let muted = color(0x7a7a7a)

func render(scale: CGFloat) -> Data {
    let rep = NSBitmapImageRep(
        bitmapDataPlanes: nil, pixelsWide: Int(width * scale), pixelsHigh: Int(height * scale),
        bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
        colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    rep.size = NSSize(width: width, height: height)
    NSGraphicsContext.saveGraphicsState()
    let context = NSGraphicsContext(bitmapImageRep: rep)!
    NSGraphicsContext.current = context
    // Top-left origin, like Finder's icon positions.
    let cg = context.cgContext
    cg.translateBy(x: 0, y: height)
    cg.scaleBy(x: 1, y: -1)

    ground.setFill()
    NSRect(x: 0, y: 0, width: width, height: height).fill()

    // The dot grid, kept clear of the icons and the line of text.
    dot.withAlphaComponent(0.55).setFill()
    let pitch: CGFloat = 20
    var y = pitch / 2
    while y < height {
        var x = pitch / 2
        while x < width {
            let nearIcon = [appCenter, applicationsCenter].contains { hypot($0.x - x, $0.y + 14 - y) < 100 }
            let nearText = abs(y - 330) < 22 && abs(x - width / 2) < 170
            if !nearIcon && !nearText {
                NSBezierPath(ovalIn: NSRect(x: x - 1, y: y - 1, width: 2, height: 2)).fill()
            }
            x += pitch
        }
        y += pitch
    }

    // The arrow: a shaft between the two icons and an open chevron head.
    let startX = appCenter.x + 92
    let endX = applicationsCenter.x - 92
    let arrowY = appCenter.y
    let arrow = NSBezierPath()
    arrow.lineWidth = 3
    arrow.lineCapStyle = .round
    arrow.lineJoinStyle = .round
    arrow.move(to: CGPoint(x: startX, y: arrowY))
    arrow.line(to: CGPoint(x: endX, y: arrowY))
    arrow.move(to: CGPoint(x: endX - 14, y: arrowY - 14))
    arrow.line(to: CGPoint(x: endX, y: arrowY))
    arrow.line(to: CGPoint(x: endX - 14, y: arrowY + 14))
    muted.setStroke()
    arrow.stroke()

    // The line under the icons. Drawn in a flipped context, so through a
    // flipped NSGraphicsContext for the text to come out upright.
    let flipped = NSGraphicsContext(cgContext: cg, flipped: true)
    NSGraphicsContext.current = flipped
    let paragraph = NSMutableParagraphStyle()
    paragraph.alignment = .center
    let text = NSAttributedString(string: "Drag Bicycle to Applications", attributes: [
        .font: NSFont.systemFont(ofSize: 15, weight: .medium),
        .foregroundColor: ink.withAlphaComponent(0.8),
        .paragraphStyle: paragraph,
    ])
    text.draw(in: NSRect(x: 0, y: 320, width: width, height: 24))

    NSGraphicsContext.restoreGraphicsState()
    return rep.representation(using: .png, properties: [:])!
}

let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
let out = root.appendingPathComponent("Resources/dmg")
try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
let one = out.appendingPathComponent("background.png")
let two = out.appendingPathComponent("background@2x.png")
try render(scale: 1).write(to: one)
try render(scale: 2).write(to: two)

// Finder shows a multi-resolution TIFF at the display's scale.
let tiffutil = Process()
tiffutil.executableURL = URL(fileURLWithPath: "/usr/bin/tiffutil")
tiffutil.arguments = ["-cathidpicheck", one.path, two.path, "-out", out.appendingPathComponent("background.tiff").path]
try tiffutil.run()
tiffutil.waitUntilExit()
guard tiffutil.terminationStatus == 0 else { fatalError("tiffutil failed") }
print("wrote \(out.path)/background.png, background@2x.png, background.tiff")
