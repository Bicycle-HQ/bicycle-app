import SwiftUI

struct PelicanRider: View {
    var riding: Bool
    var facingBack: Bool
    var lamp: Double
    var reduceMotion: Bool

    static let viewBox = CGSize(width: 120, height: 100)

    var body: some View {
        Group {
            if riding && !reduceMotion {
                TimelineView(.animation) { timeline in
                    drawing(at: timeline.date.timeIntervalSinceReferenceDate)
                }
            } else {
                drawing(at: nil)
            }
        }
        .scaleEffect(x: facingBack ? -1 : 1, y: 1, anchor: UnitPoint(x: 0.5, y: 0.5))
        .accessibilityElement()
        .accessibilityLabel("A pelican riding a bicycle")
    }

    private func drawing(at time: TimeInterval?) -> some View {
        let spin = time.map { Angle.degrees(($0.truncatingRemainder(dividingBy: 0.4) / 0.4) * 360) } ?? .zero
        let bob: CGFloat = time.map { t in
            let phase = t.truncatingRemainder(dividingBy: 0.56) / 0.28
            let leg = phase <= 1 ? phase : 2 - phase
            return -1.5 * CGFloat((1 - cos(leg * .pi)) / 2)
        } ?? 0
        return Canvas { context, size in
            let scale = min(size.width / Self.viewBox.width, size.height / Self.viewBox.height)
            context.translateBy(x: (size.width - Self.viewBox.width * scale) / 2,
                                y: (size.height - Self.viewBox.height * scale) / 2)
            context.scaleBy(x: scale, y: scale)
            Self.draw(in: &context, spin: spin, bob: bob, lamp: lamp)
        }
    }

    private static let ink = Color(hex: 0x141b2d)
    private static let frame = Color(hex: 0x2450d6)
    private static let amber = Color(hex: 0xf2a33a)

    static func draw(in context: inout GraphicsContext, spin: Angle, bob: CGFloat, lamp: Double) {
        if lamp > 0 {
            var beam = Path()
            beam.move(to: CGPoint(x: 100, y: 50))
            beam.addLine(to: CGPoint(x: 170, y: 34))
            beam.addLine(to: CGPoint(x: 170, y: 78))
            beam.closeSubpath()
            context.fill(beam, with: .color(Color(hex: 0xffe8a8).opacity(0.5 * lamp)))
        }
        wheel(at: CGPoint(x: 28, y: 80), spin: spin, in: &context)
        wheel(at: CGPoint(x: 92, y: 80), spin: spin, in: &context)

        var bike = Path()
        bike.move(to: CGPoint(x: 28, y: 80)); bike.addLine(to: CGPoint(x: 50, y: 80))
        bike.addLine(to: CGPoint(x: 44, y: 60)); bike.closeSubpath()
        bike.move(to: CGPoint(x: 44, y: 60)); bike.addLine(to: CGPoint(x: 80, y: 60)); bike.addLine(to: CGPoint(x: 50, y: 80))
        bike.move(to: CGPoint(x: 80, y: 60)); bike.addLine(to: CGPoint(x: 92, y: 80))
        bike.move(to: CGPoint(x: 80, y: 60)); bike.addLine(to: CGPoint(x: 78, y: 50)); bike.addLine(to: CGPoint(x: 86, y: 48))
        bike.move(to: CGPoint(x: 40, y: 56)); bike.addLine(to: CGPoint(x: 50, y: 56))
        context.stroke(bike, with: .color(frame), style: StrokeStyle(lineWidth: 3.2, lineCap: .round, lineJoin: .round))
        context.fill(circle(98, 50, 3), with: .color(amber))
        context.fill(circle(50, 80, 3), with: .color(amber))

        var body = context
        body.translateBy(x: 0, y: bob)
        let thin = StrokeStyle(lineWidth: 2, lineJoin: .round)
        var tail = Path()
        tail.move(to: CGPoint(x: 24, y: 44)); tail.addLine(to: CGPoint(x: 12, y: 38))
        tail.addLine(to: CGPoint(x: 16, y: 48)); tail.closeSubpath()
        body.fill(tail, with: .color(.white))
        body.stroke(tail, with: .color(ink), style: thin)
        let torso = Path(ellipseIn: CGRect(x: 22, y: 30, width: 44, height: 28))
        body.fill(torso, with: .color(.white))
        body.stroke(torso, with: .color(ink), lineWidth: 2)
        var neck = Path()
        neck.move(to: CGPoint(x: 58, y: 36))
        neck.addCurve(to: CGPoint(x: 70, y: 12), control1: CGPoint(x: 64, y: 26), control2: CGPoint(x: 64, y: 16))
        body.stroke(neck, with: .color(ink), style: StrokeStyle(lineWidth: 9, lineCap: .round))
        body.stroke(neck, with: .color(.white), style: StrokeStyle(lineWidth: 5.5, lineCap: .round))
        let head = circle(72, 12, 8)
        body.fill(head, with: .color(.white))
        body.stroke(head, with: .color(ink), lineWidth: 2)
        body.fill(circle(74, 10, 1.6), with: .color(ink))
        var beak = Path()
        beak.move(to: CGPoint(x: 78, y: 10)); beak.addLine(to: CGPoint(x: 114, y: 18))
        beak.addLine(to: CGPoint(x: 80, y: 16)); beak.closeSubpath()
        body.fill(beak, with: .color(amber))
        body.stroke(beak, with: .color(ink), style: StrokeStyle(lineWidth: 1.6, lineJoin: .round))
        var pouch = Path()
        pouch.move(to: CGPoint(x: 80, y: 16))
        pouch.addQuadCurve(to: CGPoint(x: 112, y: 19), control: CGPoint(x: 96, y: 32))
        body.fill(pouch, with: .color(Color(hex: 0xf6c27a)))
        body.stroke(pouch, with: .color(ink), lineWidth: 1.6)
        body.stroke(quad(64, 7, 72, -1, 80, 6), with: .color(frame), style: StrokeStyle(lineWidth: 4, lineCap: .round))
        body.stroke(quad(54, 14, 46, 18, 40, 14), with: .color(amber), style: StrokeStyle(lineWidth: 3, lineCap: .round))
        body.stroke(quad(40, 40, 60, 38, 82, 50), with: .color(ink), style: StrokeStyle(lineWidth: 3, lineCap: .round))
        var leg = Path()
        leg.move(to: CGPoint(x: 46, y: 56)); leg.addLine(to: CGPoint(x: 52, y: 68)); leg.addLine(to: CGPoint(x: 50, y: 80))
        body.stroke(leg, with: .color(amber), style: StrokeStyle(lineWidth: 2.6, lineCap: .round, lineJoin: .round))
    }

    private static func wheel(at center: CGPoint, spin: Angle, in context: inout GraphicsContext) {
        var c = context
        c.translateBy(x: center.x, y: center.y)
        c.rotate(by: spin)
        c.stroke(Path(ellipseIn: CGRect(x: -16, y: -16, width: 32, height: 32)), with: .color(ink), lineWidth: 3)
        var spokes = Path()
        spokes.move(to: CGPoint(x: 0, y: -16)); spokes.addLine(to: CGPoint(x: 0, y: 16))
        spokes.move(to: CGPoint(x: -16, y: 0)); spokes.addLine(to: CGPoint(x: 16, y: 0))
        spokes.move(to: CGPoint(x: -11, y: -11)); spokes.addLine(to: CGPoint(x: 11, y: 11))
        spokes.move(to: CGPoint(x: 11, y: -11)); spokes.addLine(to: CGPoint(x: -11, y: 11))
        c.stroke(spokes, with: .color(ink.opacity(0.5)), lineWidth: 1)
    }

    private static func circle(_ x: CGFloat, _ y: CGFloat, _ r: CGFloat) -> Path {
        Path(ellipseIn: CGRect(x: x - r, y: y - r, width: r * 2, height: r * 2))
    }

    private static func quad(_ x0: CGFloat, _ y0: CGFloat, _ cx: CGFloat, _ cy: CGFloat,
                             _ x1: CGFloat, _ y1: CGFloat) -> Path {
        var path = Path()
        path.move(to: CGPoint(x: x0, y: y0))
        path.addQuadCurve(to: CGPoint(x: x1, y: y1), control: CGPoint(x: cx, y: cy))
        return path
    }
}
