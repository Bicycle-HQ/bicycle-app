import SwiftUI

/// Built once from a fixed seed so it is the same on every launch; colours come from the sky's palette.
struct Landscape {
    /// Parallax per layer: mountains, far hills, meadow, road.
    static let factors: [CGFloat] = [0.1, 0.28, 0.58, 1]
    static let start: CGFloat = 600
    static let spacing: CGFloat = 300

    struct Tree {
        var x: CGFloat
        var y: CGFloat
        var scale: CGFloat
        var poplar: Bool
    }

    struct Flower {
        var center: CGPoint
        var radius: CGFloat
        var color: Color
    }

    struct Blade {
        var x: CGFloat
        var up: CGFloat
        var down: CGFloat
    }

    let size: CGSize
    let widths: [CGFloat]
    let mountains: [CGPoint]
    let snowCaps: [CGPoint]
    let farHills: [CGPoint]
    let farTrees: [Tree]
    let meadow: [CGPoint]
    let meadowTrees: [Tree]
    let flowers: [Flower]
    let grass: [Blade]

    /// Built long enough for all `stops` signs and never rebuilt.
    init(size: CGSize, stops: Int) {
        self.size = size
        let w = size.width, h = size.height
        let width = ceil(Self.start + CGFloat(stops) * Self.spacing + w + 200)
        var r = SeededRandom(seed: 7)

        var peaks: [CGPoint] = []
        var x: CGFloat = 0
        while x <= width * Self.factors[0] + w {
            peaks.append(CGPoint(x: x, y: (h * 0.42 + r.next() * h * 0.14).rounded()))
            x += 70 + r.next() * 90
        }
        let mountainWidth = x
        mountains = peaks
        snowCaps = peaks.filter { $0.y < h * 0.47 }

        let w1 = ceil(width * Self.factors[1] + w)
        let hills = Self.hill(width: w1, base: h * 0.62, amplitude: 22, frequency: 0.006, seed: 1.3)
        farHills = hills
        var trees1: [Tree] = []
        x = 40
        while x < w1 {
            let scale = 0.5 + r.next() * 0.2
            trees1.append(Tree(x: x, y: Self.y(on: hills, at: x) + 6, scale: scale, poplar: r.next() < 0.3))
            x += 60 + r.next() * 140
        }
        farTrees = trees1

        let w2 = ceil(width * Self.factors[2] + w)
        let field = Self.hill(width: w2, base: h * 0.74, amplitude: 14, frequency: 0.011, seed: 4.1)
        meadow = field
        var trees2: [Tree] = []
        x = 80
        while x < w2 {
            let scale = 0.85 + r.next() * 0.35
            trees2.append(Tree(x: x, y: Self.y(on: field, at: x) + 10, scale: scale, poplar: r.next() < 0.3))
            x += 170 + r.next() * 260
        }
        meadowTrees = trees2
        let colors = [Color(hex: 0xf2a33a), Color(hex: 0xffffff), Color(hex: 0xe88aa0), Color(hex: 0xf6d64a)]
        var blooms: [Flower] = []
        for k in 0..<Int(w2 / 14) {
            let fx = r.next() * w2
            let ground = Self.y(on: field, at: fx)
            let fy = ground + 8 + r.next() * (h - 110 - ground)
            let radius = 1.4 + r.next() * 1.6
            if fy < h - 100 {
                blooms.append(Flower(center: CGPoint(x: fx.rounded(), y: fy.rounded()), radius: radius,
                                     color: colors[k % 4]))
            }
        }
        flowers = blooms

        var blades: [Blade] = []
        for _ in 0..<Int(width / 9) {
            let gx = r.next() * width
            let up = (4 + r.next() * 6).rounded()
            let down = (4 + r.next() * 6).rounded()
            blades.append(Blade(x: gx.rounded(), up: up, down: down))
        }
        grass = blades
        widths = [mountainWidth, w1, w2, width]
    }

    static func hill(width: CGFloat, base: CGFloat, amplitude: CGFloat, frequency: CGFloat,
                     seed: CGFloat) -> [CGPoint] {
        stride(from: CGFloat(0), through: width, by: 20).map { x in
            CGPoint(x: x, y: base - amplitude * (sin(x * frequency + seed) * 0.6
                                                 + sin(x * frequency * 2.3 + seed * 2) * 0.4))
        }
    }

    static func y(on samples: [CGPoint], at x: CGFloat) -> CGFloat {
        samples[min(samples.count - 1, max(0, Int((x / 20).rounded())))].y
    }

    static func signX(_ index: Int) -> CGFloat { start + CGFloat(index) * spacing }

    // MARK: - Drawing

    func drawMountains(_ context: inout GraphicsContext, _ palette: RidePalette) {
        let h = size.height
        var outline = Path()
        outline.move(to: CGPoint(x: 0, y: h))
        for point in mountains { outline.addLine(to: point) }
        outline.addLine(to: CGPoint(x: widths[0], y: h))
        outline.closeSubpath()
        context.fill(outline, with: .color(palette.mountain))
        context.stroke(outline, with: .color(palette.mountain), style: StrokeStyle(lineWidth: 8, lineJoin: .round))
        for p in snowCaps {
            var cap = Path()
            cap.move(to: CGPoint(x: p.x - 14, y: p.y + 12))
            cap.addLine(to: p)
            cap.addLine(to: CGPoint(x: p.x + 14, y: p.y + 12))
            cap.addLine(to: CGPoint(x: p.x + 5, y: p.y + 9))
            cap.addLine(to: CGPoint(x: p.x, y: p.y + 14))
            cap.addLine(to: CGPoint(x: p.x - 6, y: p.y + 9))
            cap.closeSubpath()
            context.fill(cap, with: .color(palette.snow))
        }
    }

    func drawFarHills(_ context: inout GraphicsContext, _ palette: RidePalette) {
        context.fill(ground(farHills), with: .color(palette.farHill))
        for tree in farTrees { draw(tree, color: palette.farTree, trunk: palette.trunk, in: &context) }
    }

    func drawMeadow(_ context: inout GraphicsContext, _ palette: RidePalette) {
        context.fill(ground(meadow), with: .color(palette.meadow))
        for tree in meadowTrees { draw(tree, color: palette.tree, trunk: palette.trunk, in: &context) }
        for flower in flowers {
            let rect = CGRect(x: flower.center.x - flower.radius, y: flower.center.y - flower.radius,
                              width: flower.radius * 2, height: flower.radius * 2)
            context.fill(Path(ellipseIn: rect), with: .color(flower.color.opacity(0.9)))
        }
    }

    func drawRoad(_ context: inout GraphicsContext, _ palette: RidePalette) {
        let h = size.height, width = widths[3]
        let paint = Color(hex: 0xf4efe6)
        context.fill(Path(CGRect(x: 0, y: h - 112, width: width, height: 112)), with: .color(palette.verge))
        var posts = Path()
        for x in stride(from: CGFloat(10), to: width, by: 46) {
            posts.addRoundedRect(in: CGRect(x: x, y: h - 108, width: 4, height: 22), cornerSize: CGSize(width: 1, height: 1))
        }
        context.fill(posts, with: .color(palette.trunk))
        var rails = Path()
        rails.addRect(CGRect(x: 0, y: h - 102, width: width, height: 3))
        rails.addRect(CGRect(x: 0, y: h - 93, width: width, height: 3))
        context.fill(rails, with: .color(palette.trunk.opacity(0.8)))
        var blades = Path()
        for blade in grass {
            blades.move(to: CGPoint(x: blade.x, y: h - 64))
            blades.addLine(to: CGPoint(x: blade.x + 2, y: h - 64 - blade.up))
            blades.addLine(to: CGPoint(x: blade.x + 4, y: h - 64 - blade.up + blade.down))
        }
        context.stroke(blades, with: .color(palette.tree), lineWidth: 1.4)
        context.fill(Path(CGRect(x: 0, y: h - 64, width: width, height: 48)), with: .color(palette.road))
        var edges = Path()
        edges.addRect(CGRect(x: 0, y: h - 62, width: width, height: 2))
        edges.addRect(CGRect(x: 0, y: h - 20, width: width, height: 2))
        context.fill(edges, with: .color(paint.opacity(0.55)))
        var centre = Path()
        centre.move(to: CGPoint(x: 0, y: h - 40))
        centre.addLine(to: CGPoint(x: width, y: h - 40))
        context.stroke(centre, with: .color(paint.opacity(0.8)), style: StrokeStyle(lineWidth: 2.5, dash: [22, 18]))
        context.fill(Path(CGRect(x: 0, y: h - 16, width: width, height: 16)), with: .color(palette.verge))
    }

    private func ground(_ samples: [CGPoint]) -> Path {
        var path = Path()
        path.move(to: CGPoint(x: 0, y: size.height))
        for point in samples { path.addLine(to: point) }
        path.addLine(to: CGPoint(x: samples.last?.x ?? 0, y: size.height))
        path.closeSubpath()
        return path
    }

    private func draw(_ tree: Tree, color: Color, trunk: Color, in context: inout GraphicsContext) {
        var c = context
        c.translateBy(x: tree.x, y: tree.y)
        c.scaleBy(x: tree.scale, y: tree.scale)
        c.fill(Path(CGRect(x: -2, y: -16, width: 4, height: 17)), with: .color(trunk))
        if tree.poplar {
            c.fill(Path(ellipseIn: CGRect(x: -8, y: -56, width: 16, height: 44)), with: .color(color))
        } else {
            var crown = Path()
            crown.addEllipse(in: CGRect(x: -13, y: -39, width: 26, height: 26))
            crown.addEllipse(in: CGRect(x: -18, y: -28, width: 18, height: 18))
            crown.addEllipse(in: CGRect(x: 0, y: -29, width: 18, height: 18))
            c.fill(crown, with: .color(color))
        }
    }
}

/// Park and Miller's minimal standard generator.
struct SeededRandom {
    private var state: Int

    init(seed: Int) { state = seed }

    mutating func next() -> CGFloat {
        state = (state * 16807) % 2_147_483_647
        return CGFloat(state - 1) / 2_147_483_646
    }
}
