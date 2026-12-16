import Base
import Runtime
import Foundation
import SwiftUI

/// A saved key is not a reachable host; the status line says both.
@MainActor
@Observable
final class FastModeProbe {
    /// Nil until the first answer. Unchecked is not unreachable.
    private(set) var reachable: Bool?
    /// Nil (unanswered or unsaid) means it sees images, the default.
    private(set) var voiceImages: Bool?

    @ObservationIgnored private var probing = false

    func probeIfNeeded() async {
        guard !probing, reachable == nil else { return }
        probing = true
        defer { probing = false }

        // Any HTTP answer means reachable; only a transport failure is not. Short timeout: someone is looking at the pane.
        let probe = await BicycleVoiceCapabilities.probe(baseURL: FastMode.baseURL, timeout: 3)
        reachable = probe.reachable
        voiceImages = probe.voiceImages
    }
}

/// Not shown for a lane with its own endpoint: neither position would change what it does.
struct LaneSpeedControl: View {
    let lane: ModelLane
    @Binding var speed: SpeedMode
    let resolution: LaneResolution
    let status: FastModeStatus
    let allowance: FastModeAllowance
    let onChange: () -> Void

    var body: some View {
        if resolution.offersFastMode {
            VStack(alignment: .leading, spacing: Space.md) {
                Text("Speed")
                    .font(Typography.body)
                    .foregroundStyle(.secondary)

                Picker("Speed", selection: $speed) {
                    ForEach(SpeedMode.allCases, id: \.self) { mode in
                        Text(mode.displayName).tag(mode)
                    }
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .onChange(of: speed) { _, _ in onChange() }

                Consequence(speed.consequence(for: lane))

                if speed == .fast {
                    AllowanceMeter(allowance: allowance)
                    Consequence(status.summary)
                } else {
                    // Replaced rather than emptied: a bar at zero would read as used up.
                    Consequence("Bicycle charges nothing for this and sets no daily limit.")
                    Consequence("Bicycle on the web always uses Bicycle Cloud, so the same question "
                                + "can get a different answer there.")
                }

                if resolution.fellBackFromFastMode {
                    Label(fallbackLine, systemImage: "arrow.uturn.down")
                        .font(Typography.label)
                        .foregroundStyle(Palette.warning)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    /// Said, not swallowed: a lane silently spending another account is the failure a silent fallback creates.
    private var fallbackLine: String {
        switch resolution.source {
        case .hostedRoute:
            return "Bicycle Cloud is not available, so this lane is running on your own "
                + "subscription instead."
        case .unavailable:
            return "Bicycle Cloud is not available and there is no account to fall back to, "
                + "so this lane cannot run."
        default:
            return ""
        }
    }
}

/// Leads with what it buys: tokens alone mean nothing to most people.
struct AllowanceMeter: View {
    let allowance: FastModeAllowance

    var body: some View {
        VStack(alignment: .leading, spacing: Space.xs) {
            HStack(alignment: .firstTextBaseline) {
                Text(allowance.headline)
                    .font(Typography.body)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: Space.lg)
                Text(allowance.tokenFigure)
                    .font(Typography.labelSmall)
                    .monospaced()
                    .foregroundStyle(.secondary)
            }
            ProgressView(value: allowance.fractionUsed)
                .tint(allowance.remaining > 0 ? Color.accentColor : Palette.warning)
        }
    }
}
