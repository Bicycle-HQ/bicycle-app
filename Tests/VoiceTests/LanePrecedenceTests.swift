import Foundation
import Testing
@testable import Base
@testable import Runtime

/// "If custom API and endpoint is given, we don't want to use fast model. If fast model API is there, we
/// automatically move to configured model, which is claude or codex."
struct LanePrecedenceTests {

    private static func inputs(
        speed: SpeedMode = .fast,
        custom: Bool = false,
        fastMode: FastModeStatus = .unusable,
        hosted: Bool = true
    ) -> LaneInputs {
        LaneInputs(speed: speed,
                   customEndpointConfigured: custom,
                   fastMode: fastMode,
                   hostedRouteConfigured: hosted)
    }

    // MARK: - Rung 1: a configured custom endpoint wins

    @Test("a configured custom endpoint wins, whatever else is available")
    func customEndpointWins() {
        let resolved = LanePrecedence.resolve(
            Self.inputs(custom: true, fastMode: .usable(remaining: 50_000)))
        #expect(resolved.source == .customEndpoint)
        #expect(resolved.fellBackFromFastMode == false)
    }

    /// "We don't want to use fast model" — not merely "we prefer not to".
    @Test("a lane on its own endpoint is not offered fast mode")
    func customEndpointHidesTheSpeedControl() {
        #expect(LanePrecedence.resolve(Self.inputs(custom: true)).offersFastMode == false)
        #expect(LanePrecedence.resolve(Self.inputs(custom: false)).offersFastMode == true)
    }

    /// Rung 1 is about a lane that is CONFIGURED, which is a host and a key.
    @Test("a half-filled endpoint is not a configured one")
    func halfAnEndpointDoesNotWin() {
        let resolved = LanePrecedence.resolve(
            Self.inputs(custom: false, fastMode: .usable(remaining: 10)))
        #expect(resolved.source == .fastMode)
    }

    // MARK: - Rung 2: fast mode when it is usable

    @Test("fast mode runs when it is usable and no endpoint is configured")
    func fastModeRunsWhenUsable() {
        let resolved = LanePrecedence.resolve(
            Self.inputs(fastMode: .usable(remaining: 50_000)))
        #expect(resolved.source == .fastMode)
        #expect(resolved.fellBackFromFastMode == false)
    }

    /// The other position of the Speed control. Choosing your own subscription is a choice, not a fallback,
    /// so it must not be reported as one.
    @Test("choosing your own subscription is not a fall-through")
    func ownSubscriptionIsNotAFallback() {
        let resolved = LanePrecedence.resolve(
            Self.inputs(speed: .ownSubscription, fastMode: .usable(remaining: 50_000)))
        #expect(resolved.source == .hostedRoute)
        #expect(resolved.fellBackFromFastMode == false)
    }

    // MARK: - Rung 3: the fall-through

    /// Each of the three reasons fast mode can be unusable falls through the same way.
    @Test("every reason fast mode is unusable falls through to the hosted route")
    func everyUnusableReasonFallsThrough() {
        // 3dfea149: Fast Mode needs only a reachable gateway; an unreachable or unchecked host is what makes
        // it unusable, key or allowance aside.
        let reasons: [FastModeStatus] = [
            FastModeStatus(keySaved: true, hostReachable: false, remaining: 50_000),
            FastModeStatus(keySaved: false, hostReachable: false, remaining: 0),
            FastModeStatus(keySaved: true, hostReachable: nil, remaining: 50_000),
        ]
        for status in reasons {
            let resolved = LanePrecedence.resolve(Self.inputs(fastMode: status))
            #expect(resolved.source == .hostedRoute, "did not fall through for \(status)")
            #expect(resolved.fellBackFromFastMode,
                    "fell through silently for \(status) — the person is not told")
        }
    }

    /// The one case where nothing can run.
    @Test("with nothing configured anywhere the lane says so rather than pretending")
    func nothingConfiguredIsReported() {
        let resolved = LanePrecedence.resolve(Self.inputs(hosted: false))
        #expect(resolved.source == .unavailable)
        #expect(resolved.fellBackFromFastMode)
    }

    // MARK: - Usability

    @Test("a saved key alone is not a usable endpoint")
    func savedKeyIsNotReachability() {
        let stub = FastModeStatus(keySaved: true, hostReachable: false, remaining: 50_000)
        #expect(stub.isUsable == false)
        #expect(stub.keySaved)
        #expect(stub.summary.contains("not"), "the summary has to say it is not reachable")
    }

    /// Unchecked is not unreachable.
    @Test("an unchecked host is neither usable nor reported as unreachable")
    func uncheckedIsNotUnreachable() {
        let unchecked = FastModeStatus(keySaved: true, hostReachable: nil, remaining: 50_000)
        #expect(unchecked.isUsable == false)
        #expect(LanePrecedence.resolve(Self.inputs(fastMode: unchecked)).source == .hostedRoute)
    }

    /// 3dfea149: no client-side allowance participates; the gateway decides.
    @Test("a spent client allowance does not make a reachable gateway unusable")
    func spentAllowanceIsStillUsable() {
        #expect(FastModeStatus(keySaved: true, hostReachable: true, remaining: 0).isUsable)
        #expect(FastModeStatus(keySaved: true, hostReachable: false, remaining: 1).isUsable == false)
    }

    // MARK: - The lanes are independent

    /// "Evaluated per lane — the voice lane and the UI lane resolve independently." One lane on its own
    /// endpoint must not decide anything for the other.
    @Test("one lane's endpoint does not decide the other lane's source")
    func lanesResolveIndependently() {
        let voice = LanePrecedence.resolve(
            Self.inputs(custom: true, fastMode: .usable(remaining: 50_000)))
        let card = LanePrecedence.resolve(
            Self.inputs(custom: false, fastMode: .usable(remaining: 100_000)))
        #expect(voice.source == .customEndpoint)
        #expect(card.source == .fastMode)
    }

    // MARK: - The allowance

    /// The meter leads with minutes and cards.
    @Test("the allowance leads with minutes and cards, not with tokens")
    func allowanceLeadsWithWhatItBuys() {
        let voice = FastModeAllowance(lane: .voice, tokensUsed: 0)
        #expect(voice.limit == 50_000)
        #expect(voice.headline.contains("minutes"))
        #expect(voice.tokenFigure.contains("50,000"))

        let card = FastModeAllowance(lane: .card, tokensUsed: 0)
        #expect(card.limit == 100_000)
        #expect(card.headline.contains("cards"))
        #expect(card.tokenFigure.contains("100,000"))
    }

    @Test("a spent allowance reads as spent rather than as a negative")
    func spentAllowanceClamps() {
        let spent = FastModeAllowance(lane: .voice, tokensUsed: 80_000)
        #expect(spent.remaining == 0)
        #expect(spent.fractionUsed == 1)
        #expect(FastModeAllowance(lane: .voice, tokensUsed: 25_000).fractionUsed == 0.5)
    }

    // MARK: - Storage

    @Test("each lane's speed setting round-trips in its own config")
    func speedRoundTrips() {
        let settings = VoiceTuningSettings(
            firstChunkCharacters: 40,
            voiceSpeed: .ownSubscription,
            authoringSpeed: .fast
        )
        #expect(VoiceLLMConfig(rows: VoiceLLMConfig(settings).rows).voiceSpeed
                == .ownSubscription)
        #expect(AuthoringLLMConfig(rows: AuthoringLLMConfig(settings).rows).authoringSpeed
                == .fast)
        #expect(VoiceLLMConfig.fieldNames.contains("voiceSpeed"))
        #expect(AuthoringLLMConfig.fieldNames.contains("authoringSpeed"))
        // The two lanes resolve independently, so neither config may claim the other's key.
        #expect(!VoiceLLMConfig.fieldNames.contains("authoringSpeed"))
        #expect(!AuthoringLLMConfig.fieldNames.contains("voiceSpeed"))
    }

    /// Fast mode is present and selectable on a fresh install, which the fall-through is what makes safe.
    @Test("a fresh install is on fast mode, and falls through today")
    func freshInstallIsOnFastModeAndFallsThrough() {
        let fresh = VoiceTuningSettings(firstChunkCharacters: 40)
        #expect(fresh.voiceSpeed == .fast)
        #expect(fresh.authoringSpeed == .fast)
        let resolved = LanePrecedence.resolve(Self.inputs(fastMode: .unusable))
        #expect(resolved.source == .hostedRoute)
    }
}
