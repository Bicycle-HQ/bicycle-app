import SwiftUI

/// Palettes are the mockup's `PHASES`, colour for colour.
enum SkyPhase: String, CaseIterable {
    case dawn, day, golden, dusk, night

    /// Night before 5 and from 20.
    static func at(hour h: Double) -> SkyPhase {
        if h < 5 { return .night }
        if h < 7.5 { return .dawn }
        if h < 16.5 { return .day }
        if h < 18.5 { return .golden }
        if h < 20 { return .dusk }
        return .night
    }

    static func currentHour(_ date: Date = Date()) -> Double {
        let parts = Calendar.current.dateComponents([.hour, .minute], from: date)
        return Double(parts.hour ?? 12) + Double(parts.minute ?? 0) / 60
    }

    var palette: RidePalette {
        switch self {
        case .dawn:
            RidePalette(skyTop: 0x8fa6d8, skyBottom: 0xf7c6a8, sun: 0xffd39a, sunGlow: .rgba(255, 180, 120, 0.5),
                       cloud: 0xfff0ea, cloudOpacity: 0.9, mountain: 0xb6b2cb, snow: 0xefe9f2,
                       farHill: 0xa7b894, meadow: 0x8eab78, farTree: 0x7d9a6c, tree: 0x5f8a4e,
                       trunk: 0x6b5440, verge: 0x79a05e, road: 0x454b5c, night: 0, darkCard: false)
        case .day:
            RidePalette(skyTop: 0x5f9fe2, skyBottom: 0xd4eaf8, sun: 0xfff4c8, sunGlow: .rgba(255, 240, 170, 0.6),
                       cloud: 0xffffff, cloudOpacity: 0.95, mountain: 0xa3b9d3, snow: 0xf4f8fc,
                       farHill: 0xa6c887, meadow: 0x88bb66, farTree: 0x6f9f55, tree: 0x4c8a3b,
                       trunk: 0x6b5440, verge: 0x6aa04a, road: 0x3f4555, night: 0, darkCard: false)
        case .golden:
            RidePalette(skyTop: 0xe49a58, skyBottom: 0xfbe1aa, sun: 0xffbe55, sunGlow: .rgba(255, 170, 60, 0.6),
                       cloud: 0xffe3c2, cloudOpacity: 0.85, mountain: 0xc4a28a, snow: 0xf6e3cf,
                       farHill: 0xc4bd78, meadow: 0xa8ad5e, farTree: 0x8f944c, tree: 0x6e7a36,
                       trunk: 0x5e4632, verge: 0x8f9a48, road: 0x4a4550, night: 0, darkCard: false)
        case .dusk:
            RidePalette(skyTop: 0x363a74, skyBottom: 0xe8896a, sun: 0xff8a5c, sunGlow: .rgba(255, 120, 80, 0.5),
                       cloud: 0xc88aa0, cloudOpacity: 0.7, mountain: 0x6a5b85, snow: 0xa99bbb,
                       farHill: 0x5d6d69, meadow: 0x4b5e57, farTree: 0x3f524b, tree: 0x2f4239,
                       trunk: 0x3a2f2a, verge: 0x3d5045, road: 0x2b2d3a, night: 0.4, darkCard: true)
        case .night:
            RidePalette(skyTop: 0x090f2b, skyBottom: 0x25305c, sun: nil, sunGlow: .clear,
                       cloud: 0x3a4470, cloudOpacity: 0.55, mountain: 0x1d2546, snow: 0x3a4570,
                       farHill: 0x1f2f46, meadow: 0x1a283d, farTree: 0x15223a, tree: 0x101b2e,
                       trunk: 0x0d1524, verge: 0x15233a, road: 0x151a28, night: 1, darkCard: true)
        }
    }
}

/// `night` is how strongly the moon, stars and bike lamp show.
struct RidePalette: Equatable {
    var skyTop: Color
    var skyBottom: Color
    var sun: Color
    var sunGlow: Color
    var cloud: Color
    var cloudOpacity: Double
    var mountain: Color
    var snow: Color
    var farHill: Color
    var meadow: Color
    var farTree: Color
    var tree: Color
    var trunk: Color
    var verge: Color
    var road: Color
    var night: Double
    var darkCard: Bool

    init(skyTop: UInt32, skyBottom: UInt32, sun: UInt32?, sunGlow: Color, cloud: UInt32, cloudOpacity: Double,
         mountain: UInt32, snow: UInt32, farHill: UInt32, meadow: UInt32, farTree: UInt32, tree: UInt32,
         trunk: UInt32, verge: UInt32, road: UInt32, night: Double, darkCard: Bool) {
        self.skyTop = Color(hex: skyTop)
        self.skyBottom = Color(hex: skyBottom)
        self.sun = sun.map { Color(hex: $0) } ?? .clear
        self.sunGlow = sunGlow
        self.cloud = Color(hex: cloud)
        self.cloudOpacity = cloudOpacity
        self.mountain = Color(hex: mountain)
        self.snow = Color(hex: snow)
        self.farHill = Color(hex: farHill)
        self.meadow = Color(hex: meadow)
        self.farTree = Color(hex: farTree)
        self.tree = Color(hex: tree)
        self.trunk = Color(hex: trunk)
        self.verge = Color(hex: verge)
        self.road = Color(hex: road)
        self.night = night
        self.darkCard = darkCard
    }
}

/// Taken from the sky, not the system theme.
struct CardPalette {
    var card: Color
    var edge: Color
    var ink: Color
    var body: Color
    var muted: Color
    var line: Color
    var row: Color
    var paper: Color
    var blue: Color
    var blueSoft: Color
    var onBlue: Color
    var green: Color
    var greenSoft: Color
    var amberSoft: Color
    var amberInk: Color
    var isDark: Bool

    static let light = CardPalette(
        card: .rgba(255, 253, 248, 0.86), edge: .rgba(255, 255, 255, 0.7), ink: Color(hex: 0x141b2d),
        body: Color(hex: 0x3b4356), muted: Color(hex: 0x5b6376), line: .rgba(20, 27, 45, 0.12),
        row: .rgba(255, 255, 255, 0.7), paper: .rgba(247, 245, 240, 0.9), blue: Color(hex: 0x2450d6),
        blueSoft: Color(hex: 0xe6ecfb), onBlue: .white, green: Color(hex: 0x1d7a46), greenSoft: Color(hex: 0xe3f2e9),
        amberSoft: Color(hex: 0xfbecd3), amberInk: Color(hex: 0x8a5410), isDark: false)

    static let dark = CardPalette(
        card: .rgba(14, 20, 40, 0.74), edge: .rgba(255, 255, 255, 0.14), ink: Color(hex: 0xf2f4fa),
        body: Color(hex: 0xcfd5e4), muted: Color(hex: 0x9ea8c0), line: .rgba(255, 255, 255, 0.12),
        row: .rgba(255, 255, 255, 0.06), paper: .rgba(255, 255, 255, 0.06), blue: Color(hex: 0x8aa6ff),
        blueSoft: .rgba(138, 166, 255, 0.18), onBlue: Color(hex: 0x0d1530), green: Color(hex: 0x8fe0a8),
        greenSoft: .rgba(127, 214, 160, 0.16), amberSoft: .rgba(242, 163, 58, 0.18), amberInk: Color(hex: 0xf5cf8e),
        isDark: true)
}

extension Color {
    init(hex: UInt32, opacity: Double = 1) {
        self.init(.sRGB,
                  red: Double((hex >> 16) & 0xff) / 255,
                  green: Double((hex >> 8) & 0xff) / 255,
                  blue: Double(hex & 0xff) / 255,
                  opacity: opacity)
    }

    static func rgba(_ r: Double, _ g: Double, _ b: Double, _ a: Double) -> Color {
        Color(.sRGB, red: r / 255, green: g / 255, blue: b / 255, opacity: a)
    }
}
