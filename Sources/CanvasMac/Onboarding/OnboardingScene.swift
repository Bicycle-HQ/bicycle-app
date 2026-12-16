import SwiftUI

struct OnboardingScene: View {
    @Bindable var flow: OnboardingFlow
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var phase = SkyPhase.at(hour: SkyPhase.currentHour())
    @State private var hour = SkyPhase.currentHour()
    /// Trails `flow.index` while riding.
    @State private var travelIndex = 0
    @State private var riding = false
    @State private var facingBack = false
    @State private var showsBubble = false
    @State private var rideGeneration = 0

    private static let rideDuration = 1.5
    private static let turnDuration = 0.3
    private static let rideCurve = Animation.timingCurve(0.45, 0.05, 0.3, 1, duration: rideDuration)
    private static let riderSize = CGSize(width: 104, height: 86)

    var body: some View {
        GeometryReader { geometry in
            let size = geometry.size
            let palette = phase.palette
            let landscape = Self.landscape(for: size)
            ZStack(alignment: .topLeading) {
                LinearGradient(colors: [palette.skyTop, palette.skyBottom], startPoint: .top, endPoint: .bottom)
                RideSky(size: size, palette: palette, hour: hour, phase: phase, animate: !reduceMotion)
                layers(landscape, palette: palette, size: size)
                rider(size: size, palette: palette)
                OnboardingCard(flow: flow, size: size)
                    .environment(\.cardPalette, palette.darkCard ? .dark : .light)
            }
            .frame(width: size.width, height: size.height)
            .clipped()
            .animation(.easeInOut(duration: 1.2), value: phase)
        }
        .onAppear {
            travelIndex = flow.index
            flow.start()
        }
        .onChange(of: flow.index) { old, new in ride(from: old, to: new) }
        .task {
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(60))
                hour = SkyPhase.currentHour()
                phase = SkyPhase.at(hour: hour)
            }
        }
    }

    // MARK: - The layers

    /// Built once per window size; the seed makes it the same every launch.
    @MainActor private static var cache: (CGSize, Landscape)?

    private static func landscape(for size: CGSize) -> Landscape {
        if let cache, cache.0 == size { return cache.1 }
        let built = Landscape(size: size, stops: OnboardingFlow.Step.allCases.count)
        cache = (size, built)
        return built
    }

    private func travel(_ size: CGSize) -> CGFloat {
        let pelicanX = (size.width * 0.18).rounded()
        return pelicanX + Self.riderSize.width + 40 - Landscape.signX(travelIndex)
    }

    private func layers(_ landscape: Landscape, palette: RidePalette, size: CGSize) -> some View {
        let t = travel(size)
        return ZStack(alignment: .topLeading) {
            layer(landscape, index: 0, size: size) { context in landscape.drawMountains(&context, palette) }
                .offset(x: t * Landscape.factors[0])
            layer(landscape, index: 1, size: size) { context in landscape.drawFarHills(&context, palette) }
                .offset(x: t * Landscape.factors[1])
            layer(landscape, index: 2, size: size) { context in landscape.drawMeadow(&context, palette) }
                .offset(x: t * Landscape.factors[2])
            ZStack(alignment: .topLeading) {
                layer(landscape, index: 3, size: size) { context in landscape.drawRoad(&context, palette) }
                signs(size: size)
            }
            .offset(x: t)
        }
        .frame(width: size.width, height: size.height, alignment: .topLeading)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Onboarding progress")
    }

    private func layer(_ landscape: Landscape, index: Int, size: CGSize,
                       draw: @escaping (inout GraphicsContext) -> Void) -> some View {
        Canvas { context, _ in draw(&context) }
            .frame(width: landscape.widths[index], height: size.height)
            .accessibilityHidden(true)
    }

    // MARK: - Road signs

    private func signs(size: CGSize) -> some View {
        let steps = flow.steps
        return ForEach(Array(steps.enumerated()), id: \.offset) { j, step in
            RoadSign(name: step.signName, position: j - flow.index)
                .fixedSize()
                .alignmentGuide(.leading) { $0.width / 2 - Landscape.signX(j) }
                .alignmentGuide(.top) { $0.height - (size.height - 58) }
        }
    }

    // MARK: - The rider

    private func rider(size: CGSize, palette: RidePalette) -> some View {
        let x = (size.width * 0.18).rounded()
        return ZStack(alignment: .topLeading) {
            PelicanRider(riding: riding, facingBack: facingBack, lamp: palette.night, reduceMotion: reduceMotion)
                .frame(width: Self.riderSize.width, height: Self.riderSize.height)
            Text("ding ding!")
                .font(RideFont.sans(12, .semibold))
                .foregroundStyle(Color(hex: 0x141b2d))
                .padding(.horizontal, 8)
                .padding(.vertical, 2)
                .background(.white, in: RoundedRectangle(cornerRadius: 10))
                .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Color.rgba(20, 27, 45, 0.15), lineWidth: 1))
                .fixedSize()
                .offset(x: Self.riderSize.width * 0.62, y: showsBubble ? -26 : -22)
                .opacity(showsBubble ? 1 : 0)
                .animation(.easeOut(duration: 0.25), value: showsBubble)
                .accessibilityHidden(!showsBubble)
        }
        .offset(x: x, y: size.height - 14 - Self.riderSize.height)
    }

    // MARK: - Riding

    private func ride(from old: Int, to new: Int) {
        guard old != new else { return }
        rideGeneration += 1
        let generation = rideGeneration
        showsBubble = false
        let arrivesAtEnd = flow.current == .board
        if reduceMotion {
            travelIndex = new
            facingBack = false
            if arrivesAtEnd { flashBubble(generation) }
            return
        }
        let back = new < old
        let turns = facingBack != back
        riding = true
        if turns {
            withAnimation(.easeInOut(duration: Self.turnDuration)) { facingBack = back }
        }
        let delay = turns ? Self.turnDuration : 0
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
            guard generation == rideGeneration else { return }
            withAnimation(Self.rideCurve) { travelIndex = new }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + delay + Self.rideDuration) {
            guard generation == rideGeneration else { return }
            riding = false
            if back { withAnimation(.easeInOut(duration: Self.turnDuration)) { facingBack = false } }
            if arrivesAtEnd { flashBubble(generation) }
        }
    }

    private func flashBubble(_ generation: Int) {
        showsBubble = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.8) {
            guard generation == rideGeneration else { return }
            showsBubble = false
        }
    }
}

private struct RoadSign: View {
    let name: String
    let position: Int

    var body: some View {
        VStack(spacing: 0) {
            VStack(spacing: 0) {
                Text((position < 0 ? "✓ " : "") + name)
                    .font(RideFont.sans(12, .bold))
                    .tracking(0.24)
                Text(subtitle)
                    .font(RideFont.sans(10, .medium))
                    .opacity(0.85)
            }
            .foregroundStyle(.white)
            .lineLimit(1)
            .padding(.horizontal, 10)
            .padding(.top, 4)
            .padding(.bottom, 3)
            .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(.white, lineWidth: 1.5))
            .padding(3)
            .background(position == 0 ? Color(hex: 0x2450d6) : Color(hex: 0x1f6b45),
                        in: RoundedRectangle(cornerRadius: 7))
            .shadow(color: .black.opacity(0.18), radius: 0, y: 2)
            .opacity(position < 0 ? 0.85 : position > 0 ? 0.92 : 1)
            if position == 0 {
                Text("YOU ARE HERE")
                    .font(RideFont.sans(9, .heavy))
                    .tracking(0.9)
                    .foregroundStyle(Color(hex: 0x141b2d))
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Color(hex: 0xf2a33a), in: RoundedRectangle(cornerRadius: 3))
                    .padding(.top, 3)
            }
            HStack(spacing: 18) {
                post
                post
            }
        }
        .accessibilityElement(children: .combine)
    }

    private var post: some View {
        RoundedRectangle(cornerRadius: 1).fill(Color(hex: 0x8b8f99)).frame(width: 3, height: 30)
    }

    private var subtitle: String {
        if position == 0 { return " " }
        if position < 0 { return "done" }
        let km = Double(position) * 0.5
        return (km == km.rounded() ? String(Int(km)) : String(km)) + " km"
    }
}

private struct RideSky: View {
    let size: CGSize
    let palette: RidePalette
    let hour: Double
    let phase: SkyPhase
    let animate: Bool

    private struct Star { var x, y, delay: Double }
    private struct Cloud { var top, width, duration, delay: Double }

    private static let field: (stars: [Star], clouds: [Cloud]) = {
        var r = SeededRandom(seed: 11)
        let stars = (0..<70).map { _ in
            Star(x: Double(r.next()), y: Double(r.next()), delay: Double(r.next()) * 3)
        }
        let clouds = (0..<6).map { _ in
            Cloud(top: 0.05 + Double(r.next()) * 0.24, width: 60 + Double(r.next()) * 60,
                  duration: 70 + Double(r.next()) * 70, delay: Double(r.next()) * 120)
        }
        return (stars, clouds)
    }()

    var body: some View {
        ZStack(alignment: .topLeading) {
            sun
            moon
            if animate {
                TimelineView(.animation(minimumInterval: 1.0 / 30)) { timeline in
                    canvas(at: timeline.date.timeIntervalSinceReferenceDate)
                }
            } else {
                canvas(at: nil)
            }
        }
        .frame(width: size.width, height: size.height, alignment: .topLeading)
        .accessibilityHidden(true)
    }

    private var sun: some View {
        let t = min(1, max(0, (hour - 6) / 14))
        let left = size.width * (0.55 + t * 0.37)
        let top = phase == .night ? size.height * 1.2 : size.height * (0.06 + (1 - sin(.pi * t)) * 0.36)
        return ZStack {
            Circle()
                .fill(RadialGradient(colors: [palette.sunGlow, palette.sunGlow.opacity(0)],
                                     center: .center, startRadius: 32, endRadius: 110))
                .frame(width: 220, height: 220)
            Circle().fill(palette.sun).frame(width: 64, height: 64)
        }
        .position(x: left + 32, y: top + 32)
    }

    private var moon: some View {
        ZStack(alignment: .topLeading) {
            Circle().fill(Color(hex: 0xf3eedc)).frame(width: 46, height: 46)
                .shadow(color: Color(hex: 0xf3eedc).opacity(0.25), radius: 20)
            Circle().fill(palette.skyTop).frame(width: 40, height: 40).offset(x: 12, y: -4)
        }
        .frame(width: 46, height: 46, alignment: .topLeading)
        .position(x: size.width * 0.88 - 23, y: size.height * 0.09 + 23)
        .opacity(palette.night)
    }

    private func canvas(at time: TimeInterval?) -> some View {
        let field = Self.field
        let night = palette.night
        let cloudColor = palette.cloud
        let cloudOpacity = palette.cloudOpacity
        return Canvas { context, size in
            if night > 0 {
                for star in field.stars {
                    let twinkle: Double = time.map { t in
                        let phase = (t + star.delay).truncatingRemainder(dividingBy: 6) / 3
                        let leg = phase <= 1 ? phase : 2 - phase
                        return 0.3 + 0.7 * (1 - cos(leg * .pi)) / 2
                    } ?? 0.8
                    let rect = CGRect(x: star.x * size.width, y: star.y * size.height * 0.6, width: 2, height: 2)
                    context.fill(Path(ellipseIn: rect), with: .color(.white.opacity(night * twinkle)))
                }
            }
            for cloud in field.clouds {
                let progress = time.map { ($0 + cloud.delay).truncatingRemainder(dividingBy: cloud.duration) / cloud.duration }
                    ?? (cloud.delay / 120)
                let x = -160 + progress * 1360
                let y = cloud.top * size.height
                var puff = Path()
                puff.addRoundedRect(in: CGRect(x: x, y: y, width: cloud.width, height: 22),
                                    cornerSize: CGSize(width: 11, height: 11))
                puff.addEllipse(in: CGRect(x: x + 14, y: y - 16, width: 34, height: 34))
                puff.addEllipse(in: CGRect(x: x + 40, y: y - 10, width: 26, height: 26))
                context.fill(puff, with: .color(cloudColor.opacity(cloudOpacity)))
            }
        }
    }
}

private struct OnboardingCard: View {
    @Bindable var flow: OnboardingFlow
    let size: CGSize
    @Environment(\.cardPalette) private var palette

    var body: some View {
        VStack(spacing: 0) {
            ViewThatFits(in: .vertical) {
                content
                ScrollView { content }.scrollBounceBehavior(.basedOnSize)
            }
            Rectangle().fill(palette.line).frame(height: 1)
            footer
        }
        .frame(width: placement.width)
        .background {
            ZStack {
                RoundedRectangle(cornerRadius: 18, style: .continuous).fill(.ultraThinMaterial)
                RoundedRectangle(cornerRadius: 18, style: .continuous).fill(palette.card)
            }
        }
        .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous).strokeBorder(palette.edge, lineWidth: 1))
        .shadow(color: Color.rgba(10, 15, 35, 0.18), radius: 25, y: 20)
        .foregroundStyle(palette.body)
        .environment(\.colorScheme, palette.isDark ? .dark : .light)
        // Limits the card without stretching it; keeps its bottom 182 pt above the window bottom, clear of the road.
        .frame(maxHeight: max(0, size.height - 182 - placement.y), alignment: .top)
        .offset(x: placement.x, y: placement.y)
    }

    private var placement: (x: CGFloat, y: CGFloat, width: CGFloat) {
        guard size.width > 1100 else { return (40, 28, min(640, size.width - 80)) }
        let width = min(720, size.width - 80)
        return (((size.width - width) / 2).rounded(), max(28, (size.height * 0.1).rounded()), width)
    }

    private var content: some View {
        OnboardingStepBody(flow: flow)
            .id(flow.current)
            .transition(.asymmetric(insertion: .opacity.combined(with: .offset(y: 6)), removal: .identity))
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 32)
            .padding(.top, 28)
            .padding(.bottom, 8)
            .animation(.easeOut(duration: 0.4), value: flow.current)
    }

    private var footer: some View {
        HStack(spacing: 10) {
            Button("Back") { flow.back() }
                .buttonStyle(RideButtonStyle(kind: .ghost))
                .opacity(flow.index == 0 ? 0 : 1)
                .disabled(flow.index == 0)
            Spacer()
            Text("Stop \(flow.index + 1) of \(flow.steps.count)")
                .font(RideFont.sans(12).monospacedDigit())
                .foregroundStyle(palette.muted)
            Spacer()
            HStack(spacing: 8) {
                Button(flow.primaryTitle) { flow.next() }
                    .buttonStyle(RideButtonStyle(kind: .primary))
                    .keyboardShortcut(.defaultAction)
                    .disabled(!flow.canContinue)
            }
        }
        .padding(.horizontal, 32)
        .padding(.top, 14)
        .padding(.bottom, 18)
    }
}
