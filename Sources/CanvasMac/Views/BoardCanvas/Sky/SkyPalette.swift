import Foundation
import SwiftUI

// Keyframes from the approved mockup, blended in Oklab with a smoothstep so the gradient avoids a muddy sRGB midpoint.

struct SkyPalette: Equatable {
    var zenith: SIMD3<Float>
    var middle: SIMD3<Float>
    var horizon: SIMD3<Float>
    var glow: SIMD3<Float>
    var cloud: SIMD3<Float>
    var cloudAmount: Float

    /// The mockup's rule: middle-band luminance above 0.16 is day. Glass, ink and island pages switch on this.
    var isDay: Bool { Self.luminance(middle) > 0.16 }

    var colorScheme: ColorScheme { isDay ? .light : .dark }

    // MARK: - Keyframes

    private struct Keyframe {
        let hour: Double
        let zenith: String, middle: String, horizon: String, glow: String, cloud: String
        let cloudAmount: Float
    }

    /// Hour 24 repeats hour 0 so the day wraps.
    private static let keyframes: [Keyframe] = [
        Keyframe(hour: 0, zenith: "#080c1a", middle: "#161d36", horizon: "#323a58", glow: "#4c5276", cloud: "#262d48", cloudAmount: 0.45),
        Keyframe(hour: 4.8, zenith: "#0f1528", middle: "#2b3254", horizon: "#6c6a86", glow: "#a58f9e", cloud: "#3e4362", cloudAmount: 0.50),
        Keyframe(hour: 6.4, zenith: "#25304e", middle: "#6474a0", horizon: "#d9b2a3", glow: "#f6c296", cloud: "#b8aec0", cloudAmount: 0.55),
        Keyframe(hour: 8.5, zenith: "#2a4266", middle: "#6a8fbd", horizon: "#c4d7ea", glow: "#f6f1e8", cloud: "#e8eef6", cloudAmount: 0.70),
        Keyframe(hour: 13, zenith: "#1f3f6b", middle: "#5682b8", horizon: "#b4cde6", glow: "#ffffff", cloud: "#f2f6fb", cloudAmount: 0.62),
        Keyframe(hour: 16.5, zenith: "#263c60", middle: "#6681ad", horizon: "#c6c4d4", glow: "#f6dcc0", cloud: "#e6dfe6", cloudAmount: 0.60),
        Keyframe(hour: 18.4, zenith: "#1f2840", middle: "#5d6690", horizon: "#c79a86", glow: "#ec9058", cloud: "#b79aa6", cloudAmount: 0.55),
        Keyframe(hour: 19.6, zenith: "#151c31", middle: "#3e4568", horizon: "#86778d", glow: "#a86f78", cloud: "#5a5674", cloudAmount: 0.50),
        Keyframe(hour: 21, zenith: "#0c1124", middle: "#232b4a", horizon: "#4b5272", glow: "#5c6086", cloud: "#2c3352", cloudAmount: 0.45),
        Keyframe(hour: 24, zenith: "#080c1a", middle: "#161d36", horizon: "#323a58", glow: "#4c5276", cloud: "#262d48", cloudAmount: 0.45),
    ]

    static func at(hour: Double) -> SkyPalette {
        let hour = min(max(hour, 0), 24)
        var index = 0
        while index < keyframes.count - 2 && hour >= keyframes[index + 1].hour { index += 1 }
        let a = keyframes[index], b = keyframes[index + 1]
        var t = (hour - a.hour) / (b.hour - a.hour)
        t = t * t * (3 - 2 * t)
        let ft = Float(t)
        func mix(_ x: String, _ y: String) -> SIMD3<Float> {
            let la = oklab(hex(x)), lb = oklab(hex(y))
            return srgb(fromOklab: la + (lb - la) * ft)
        }
        return SkyPalette(
            zenith: mix(a.zenith, b.zenith),
            middle: mix(a.middle, b.middle),
            horizon: mix(a.horizon, b.horizon),
            glow: mix(a.glow, b.glow),
            cloud: mix(a.cloud, b.cloud),
            cloudAmount: a.cloudAmount + (b.cloudAmount - a.cloudAmount) * ft
        )
    }

    static func hour(at date: Date = .now) -> Double {
        let parts = Calendar.current.dateComponents([.hour, .minute, .second], from: date)
        return Double(parts.hour ?? 0) + Double(parts.minute ?? 0) / 60 + Double(parts.second ?? 0) / 3600
    }

    static func current(at date: Date = .now) -> SkyPalette { at(hour: hour(at: date)) }

    // MARK: - Colour maths (the mockup's, verbatim)

    private static func hex(_ string: String) -> SIMD3<Float> {
        let digits = string.dropFirst()
        let value = UInt32(digits, radix: 16) ?? 0
        return SIMD3(Float((value >> 16) & 0xff), Float((value >> 8) & 0xff), Float(value & 0xff)) / 255
    }

    private static func toLinear(_ c: Float) -> Float {
        c <= 0.04045 ? c / 12.92 : powf((c + 0.055) / 1.055, 2.4)
    }

    private static func toSRGB(_ c: Float) -> Float {
        c <= 0.0031308 ? 12.92 * c : 1.055 * powf(c, 1 / 2.4) - 0.055
    }

    private static func oklab(_ rgb: SIMD3<Float>) -> SIMD3<Float> {
        let r = toLinear(rgb.x), g = toLinear(rgb.y), b = toLinear(rgb.z)
        let l = cbrtf(0.4122214708 * r + 0.5363325363 * g + 0.0514459929 * b)
        let m = cbrtf(0.2119034982 * r + 0.6806995451 * g + 0.1073969566 * b)
        let s = cbrtf(0.0883024619 * r + 0.2817188376 * g + 0.6299787005 * b)
        return SIMD3(
            0.2104542553 * l + 0.7936177850 * m - 0.0040720468 * s,
            1.9779984951 * l - 2.4285922050 * m + 0.4505937099 * s,
            0.0259040371 * l + 0.7827717662 * m - 0.8086757660 * s
        )
    }

    private static func srgb(fromOklab lab: SIMD3<Float>) -> SIMD3<Float> {
        let l = powf(lab.x + 0.3963377774 * lab.y + 0.2158037573 * lab.z, 3)
        let m = powf(lab.x - 0.1055613458 * lab.y - 0.0638541728 * lab.z, 3)
        let s = powf(lab.x - 0.0894841775 * lab.y - 1.2914855480 * lab.z, 3)
        let linear = SIMD3<Float>(
            4.0767416621 * l - 3.3077115913 * m + 0.2309699292 * s,
            -1.2684380046 * l + 2.6097574011 * m - 0.3413193965 * s,
            -0.0041960863 * l - 0.7034186147 * m + 1.7076147010 * s
        )
        return SIMD3(
            min(1, max(0, toSRGB(linear.x))),
            min(1, max(0, toSRGB(linear.y))),
            min(1, max(0, toSRGB(linear.z)))
        )
    }

    private static func luminance(_ c: SIMD3<Float>) -> Float {
        0.2126 * toLinear(c.x) + 0.7152 * toLinear(c.y) + 0.0722 * toLinear(c.z)
    }
}

extension Color {
    init(sky rgb: SIMD3<Float>) {
        self.init(.sRGB, red: Double(rgb.x), green: Double(rgb.y), blue: Double(rgb.z))
    }
}
