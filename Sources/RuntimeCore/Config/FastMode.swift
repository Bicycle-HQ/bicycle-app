import Foundation
import Base

public enum FastMode {
    /// Bicycle maps this label to its backend model, so changing that model needs no release.
    public static let modelID = "saral-fast"
    public static let baseURL: String = BicycleGateway.baseURL
    public static let systemOneURL = baseURL + "/v1/systemone"

    /// No client credential: provider credentials and fallback policy belong to Bicycle.
    public static var credential: VoiceCredential {
        VoiceCredential(kind: .bicycleFastMode, token: "", baseURL: baseURL)
    }

    /// Presentation helpers for old settings data; Bicycle enforces no client-side allowance.
    public static func dailyTokenAllowance(for lane: ModelLane) -> Int {
        switch lane {
        case .voice: return 50_000
        case .card: return 100_000
        }
    }

    public static func allowanceDescription(for lane: ModelLane) -> String {
        switch lane {
        case .voice: return "10 to 20 minutes of talking"
        case .card: return "roughly 20 to 40 explanation cards"
        }
    }
}

/// Distinguishes "key saved" from "host reachable", so a stub endpoint reads as unavailable.
public struct FastModeStatus: Sendable, Equatable {
    public let keySaved: Bool
    /// Nil until checked; unchecked is not unreachable.
    public let hostReachable: Bool?
    public let remaining: Int

    public init(keySaved: Bool, hostReachable: Bool?, remaining: Int) {
        self.keySaved = keySaved
        self.hostReachable = hostReachable
        self.remaining = remaining
    }

    public var isUsable: Bool { hostReachable == true }

    public static let unusable = FastModeStatus(
        keySaved: false, hostReachable: nil, remaining: 0)

    public static func usable(remaining: Int = .max) -> FastModeStatus {
        FastModeStatus(keySaved: true, hostReachable: true, remaining: remaining)
    }

    public var summary: String {
        let key = keySaved ? "Key saved." : "No key saved."
        let host: String
        switch hostReachable {
        case .some(true): host = "Host reachable."
        case .some(false): host = "Host is not reachable."
        case .none: host = "Host not checked yet."
        }
        let allowance = remaining > 0
            ? "Allowance left for today."
            : "Today's allowance is spent."
        return "\(key) \(host) \(allowance)"
    }
}

public struct FastModeAllowance: Sendable, Equatable, Codable {
    public let lane: ModelLane
    public let tokensUsed: Int

    public init(lane: ModelLane, tokensUsed: Int) {
        self.lane = lane
        self.tokensUsed = Swift.max(0, tokensUsed)
    }

    public var limit: Int { FastMode.dailyTokenAllowance(for: lane) }

    /// Clamped at zero.
    public var remaining: Int { Swift.max(0, limit - tokensUsed) }

    public var fractionUsed: Double {
        guard limit > 0 else { return 1 }
        return Swift.min(1, Double(tokensUsed) / Double(limit))
    }

    public var headline: String {
        guard remaining > 0 else {
            return "Today's fast mode is used up — this lane is on your own account."
        }
        return "About \(FastMode.allowanceDescription(for: lane)) left today."
    }

    public var tokenFigure: String {
        "\(Self.grouped(tokensUsed)) / \(Self.grouped(limit)) tokens"
    }

    private static func grouped(_ value: Int) -> String {
        let formatter = NumberFormatter()
        formatter.numberStyle = .decimal
        // `en_US_POSIX` turns grouping off by default, so set both.
        formatter.usesGroupingSeparator = true
        formatter.groupingSize = 3
        formatter.groupingSeparator = ","
        formatter.locale = Locale(identifier: "en_US_POSIX")
        return formatter.string(from: NSNumber(value: value)) ?? String(value)
    }
}

// MARK: - The ladder

/// Plain inputs rather than `VoiceTuningSettings`, so one pure ladder serves both lanes.
public struct LaneInputs: Sendable, Equatable {
    public let speed: SpeedMode
    /// A host and a key.
    public let customEndpointConfigured: Bool
    public let fastMode: FastModeStatus
    public let hostedRouteConfigured: Bool

    public init(speed: SpeedMode,
                customEndpointConfigured: Bool,
                fastMode: FastModeStatus,
                hostedRouteConfigured: Bool) {
        self.speed = speed
        self.customEndpointConfigured = customEndpointConfigured
        self.fastMode = fastMode
        self.hostedRouteConfigured = hostedRouteConfigured
    }
}

public enum LaneSource: String, Sendable, Equatable {
    case customEndpoint
    case fastMode
    case hostedRoute
    case unavailable

    public var displayName: String {
        switch self {
        case .customEndpoint: return "your own endpoint"
        case .fastMode: return "fast mode"
        case .hostedRoute: return "your own subscription"
        case .unavailable: return "nothing"
        }
    }
}

/// Surfaced, so a lane never silently spends a different account than the control says.
public struct LaneResolution: Sendable, Equatable {
    public let source: LaneSource
    public let fellBackFromFastMode: Bool
    public let offersFastMode: Bool

    public init(source: LaneSource, fellBackFromFastMode: Bool, offersFastMode: Bool) {
        self.source = source
        self.fellBackFromFastMode = fellBackFromFastMode
        self.offersFastMode = offersFastMode
    }
}

/// Custom endpoint wins, then usable fast mode, then the configured hosted route.
public enum LanePrecedence {
    public static func resolve(_ inputs: LaneInputs) -> LaneResolution {
        // A lane on its own endpoint is not shown the control at all.
        if inputs.customEndpointConfigured {
            return LaneResolution(source: .customEndpoint,
                                  fellBackFromFastMode: false,
                                  offersFastMode: false)
        }

        // Choosing your own subscription is a choice, not a fallback.
        if inputs.speed == .ownSubscription {
            return LaneResolution(source: inputs.hostedRouteConfigured
                                    ? .hostedRoute : .unavailable,
                                  fellBackFromFastMode: false,
                                  offersFastMode: true)
        }

        if inputs.fastMode.isUsable {
            return LaneResolution(source: .fastMode,
                                  fellBackFromFastMode: false,
                                  offersFastMode: true)
        }

        // No key, an unreachable host and a spent allowance all land here.
        return LaneResolution(source: inputs.hostedRouteConfigured
                                ? .hostedRoute : .unavailable,
                              fellBackFromFastMode: true,
                              offersFastMode: true)
    }
}
