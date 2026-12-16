import AppKit
import Metal
import MetalKit
import SwiftUI

// Half backing resolution at 30 fps; one still frame under Reduce Motion.
// The shader is compiled at runtime because `swift build` does not compile `.metal` files.

/// Falls back to a plain gradient with no Metal device or when the shader does not compile.
struct SkyView: View {
    var body: some View {
        if SkyRenderer.isAvailable {
            SkyMetalView()
        } else {
            SkyGradientFallback()
        }
    }
}

private struct SkyGradientFallback: View {
    var body: some View {
        TimelineView(.periodic(from: .now, by: 60)) { context in
            let palette = SkyPalette.current(at: context.date)
            LinearGradient(
                stops: [
                    .init(color: Color(sky: palette.zenith), location: 0),
                    .init(color: Color(sky: palette.middle), location: 0.5),
                    .init(color: Color(sky: palette.horizon), location: 1),
                ],
                startPoint: .top, endPoint: .bottom
            )
        }
    }
}

private struct SkyMetalView: NSViewRepresentable {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeNSView(context: Context) -> SkyMTKView {
        let view = SkyMTKView(frame: .zero, device: SkyRenderer.shared?.device)
        view.renderer = SkyRenderer.shared
        view.apply(reduceMotion: reduceMotion)
        return view
    }

    func updateNSView(_ nsView: SkyMTKView, context: Context) {
        nsView.apply(reduceMotion: reduceMotion)
    }

    static func dismantleNSView(_ nsView: SkyMTKView, coordinator: ()) {
        nsView.stop()
    }
}

final class SkyMTKView: MTKView {
    var renderer: SkyRenderer?
    private var stillTimer: Timer?
    private var stillPaletteHour: Int = -1

    override init(frame frameRect: CGRect, device: MTLDevice?) {
        super.init(frame: frameRect, device: device)
        colorPixelFormat = .bgra8Unorm
        framebufferOnly = true
        autoResizeDrawable = false
        preferredFramesPerSecond = 30
        layerContentsPlacement = .scaleAxesIndependently
        if let metalLayer = layer as? CAMetalLayer {
            metalLayer.colorspace = CGColorSpace(name: CGColorSpace.sRGB)
            metalLayer.isOpaque = true
        }
        delegate = self
    }

    required init(coder: NSCoder) {
        fatalError("init(coder:) is not used")
    }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        updateDrawableSize()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        updateDrawableSize()
    }

    private func updateDrawableSize() {
        let scale = min(window?.backingScaleFactor ?? 2, 2) * 0.5
        let size = CGSize(width: max(1, (bounds.width * scale).rounded()),
                          height: max(1, (bounds.height * scale).rounded()))
        if drawableSize != size {
            drawableSize = size
            if isPaused { needsDisplay = true }
        }
    }

    func apply(reduceMotion: Bool) {
        renderer?.stillTime = reduceMotion
        if reduceMotion {
            isPaused = true
            enableSetNeedsDisplay = true
            needsDisplay = true
            // A still sky still follows the clock: redraw once a minute.
            if stillTimer == nil {
                stillTimer = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in
                    MainActor.assumeIsolated { self?.needsDisplay = true }
                }
            }
        } else {
            stillTimer?.invalidate()
            stillTimer = nil
            enableSetNeedsDisplay = false
            isPaused = false
        }
    }

    func stop() {
        stillTimer?.invalidate()
        stillTimer = nil
        isPaused = true
    }
}

extension SkyMTKView: MTKViewDelegate {
    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {}

    func draw(in view: MTKView) {
        renderer?.draw(in: view)
    }
}

@MainActor
final class SkyRenderer {
    static let shared: SkyRenderer? = SkyRenderer()
    static var isAvailable: Bool { shared != nil }

    let device: MTLDevice
    private let queue: MTLCommandQueue
    private let pipeline: MTLRenderPipelineState
    private let start = CACurrentMediaTime()
    var stillTime = false
    private var palette = SkyPalette.current()
    private var paletteStamp = CACurrentMediaTime()

    private init?() {
        guard let device = MTLCreateSystemDefaultDevice(),
              let queue = device.makeCommandQueue()
        else { return nil }
        do {
            let library = try device.makeLibrary(source: Self.shaderSource, options: nil)
            let descriptor = MTLRenderPipelineDescriptor()
            descriptor.vertexFunction = library.makeFunction(name: "skyVertex")
            descriptor.fragmentFunction = library.makeFunction(name: "skyFragment")
            descriptor.colorAttachments[0].pixelFormat = .bgra8Unorm
            pipeline = try device.makeRenderPipelineState(descriptor: descriptor)
        } catch {
            return nil
        }
        self.device = device
        self.queue = queue
    }

    /// Mirrors the shader's `SkyUniforms`: 80 bytes in both languages.
    private struct Uniforms {
        var zenith: SIMD4<Float>
        var middle: SIMD4<Float>
        var horizon: SIMD4<Float>
        var cloud: SIMD4<Float>
        var resolution: SIMD2<Float>
        var time: Float
        var cloudAmount: Float
    }

    func draw(in view: MTKView) {
        let now = CACurrentMediaTime()
        if now - paletteStamp > 1 || stillTime {
            palette = SkyPalette.current()
            paletteStamp = now
        }
        guard let pass = view.currentRenderPassDescriptor,
              let drawable = view.currentDrawable,
              let buffer = queue.makeCommandBuffer(),
              let encoder = buffer.makeRenderCommandEncoder(descriptor: pass)
        else { return }
        let size = view.drawableSize
        var uniforms = Uniforms(
            zenith: SIMD4(palette.zenith, 1),
            middle: SIMD4(palette.middle, 1),
            horizon: SIMD4(palette.horizon, 1),
            cloud: SIMD4(palette.cloud, 1),
            resolution: SIMD2(Float(size.width), Float(size.height)),
            time: stillTime ? 0 : Float(now - start) + 120,
            cloudAmount: palette.cloudAmount
        )
        encoder.setRenderPipelineState(pipeline)
        encoder.setFragmentBytes(&uniforms, length: MemoryLayout<Uniforms>.stride, index: 0)
        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        encoder.endEncoding()
        buffer.present(drawable)
        buffer.commit()
    }

    /// Metal's pixel origin is top-left, so `fc` flips y; `ss` replaces `smoothstep`, undefined in Metal when edge0 > edge1.
    private static let shaderSource = """
    #include <metal_stdlib>
    using namespace metal;

    struct SkyUniforms {
        float4 zen; float4 mid; float4 hor; float4 cloudC;
        float2 res; float t; float ca;
    };

    struct VOut { float4 pos [[position]]; };

    vertex VOut skyVertex(uint vid [[vertex_id]]) {
        float2 p[3] = { float2(-1, -1), float2(3, -1), float2(-1, 3) };
        VOut o; o.pos = float4(p[vid], 0, 1); return o;
    }

    static float ss(float e0, float e1, float x) {
        float t = clamp((x - e0) / (e1 - e0), 0.0, 1.0);
        return t * t * (3.0 - 2.0 * t);
    }
    static float hash2(float2 p) {
        p = fract(p * float2(123.34, 456.21)); p += dot(p, p + 45.32); return fract(p.x * p.y);
    }
    static float noise2(float2 p) {
        float2 i = floor(p), f = fract(p); float2 u = f * f * (3.0 - 2.0 * f);
        return mix(mix(hash2(i), hash2(i + float2(1, 0)), u.x),
                   mix(hash2(i + float2(0, 1)), hash2(i + float2(1, 1)), u.x), u.y);
    }
    static float fbm(float2 p) {
        float a = 0.5, s = 0.0; float2x2 r = float2x2(float2(0.8, -0.6), float2(0.6, 0.8));
        for (int i = 0; i < 6; i++) { s += a * noise2(p); p = r * p * 2.02 + 17.1; a *= 0.5; }
        return s;
    }
    static float shash(float2 p) { return fract(precise::sin(dot(p, float2(12.9898, 78.233))) * 43758.5453); }
    static float3 skyGrad(float y, constant SkyUniforms &u) {
        float3 c = mix(u.hor.rgb, u.mid.rgb, ss(0.0, 0.55, y));
        return mix(c, u.zen.rgb, ss(0.40, 1.0, y));
    }

    fragment float4 skyFragment(VOut in [[stage_in]], constant SkyUniforms &u [[buffer(0)]]) {
        float2 fc = float2(in.pos.x, u.res.y - in.pos.y);
        float2 uv = fc / u.res;
        float asp = u.res.x / u.res.y;
        float3 col = skyGrad(uv.y, u);
        float2 cp = uv * float2(asp * 3.0, 3.0) + float2(u.t * 0.05, 0.0);
        float m = ss(0.45, 0.8, fbm(cp)) * u.ca;
        col = mix(col, u.cloudC.rgb, m * 0.55);
        float dark = ss(0.24, 0.18, dot(u.mid.rgb, float3(0.299, 0.587, 0.114)));
        float2 sp = fc / u.res.y * 200.0; float2 sg = floor(sp);
        float sh = shash(sg);
        float2 off = float2(shash(sg + 11.3), shash(sg + 29.7)) * 0.5 + 0.25;
        float dd = length(fract(sp) - off);
        float star = step(0.988, sh) * ss(0.30, 0.05, dd)
                   * (0.55 + 0.45 * sin(u.t * 0.8 + shash(sg + 3.1) * 6.2831)) * ss(0.08, 0.45, uv.y);
        float big = step(0.9985, sh) * ss(0.42, 0.0, dd);
        col += (star * 0.55 + big * 0.35) * dark * (1.0 - m);
        col += (hash2(fc * 1.37) - 0.5) / 255.0 * 1.5;
        return float4(col, 1.0);
    }
    """
}
