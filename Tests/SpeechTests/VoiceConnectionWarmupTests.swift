import Foundation
import Testing
@testable import Base
@testable import Runtime
@testable import Compose

// These pin which host is warmed at conversation start, and when the keep-alive repeats.
struct VoiceConnectionWarmupTests {

    // MARK: - Which URL

    @Test("the Bicycle Cloud route warms the gateway's health route")
    func bicycleCloudWarmsHealthRoute() throws {
        let credential = VoiceCredential(kind: .bicycleFastMode, token: "", baseURL: "https://geui.getsaral.ai")
        let target = try #require(VoiceConnectionWarmup.target(for: credential))
        #expect(target.url.absoluteString == "https://geui.getsaral.ai/")
        #expect(target.method == "GET")
    }

    @Test("Fast Mode settings warm the same host the Fast Mode credential does")
    func fastModeSettingsFollowCredential() {
        let settings = VoiceTuningSettings(firstChunkCharacters: 40, modelChoice: .claudeHaiku, voiceSpeed: .fast)
        #expect(VoiceConnectionWarmup.target(for: settings) == VoiceConnectionWarmup.target(for: FastMode.credential))
    }

    @Test("a remote custom endpoint warms its origin, port kept, path dropped")
    func remoteCustomEndpointWarmsOrigin() throws {
        let plain = VoiceCredential(kind: .customAPIKey, token: "secret", baseURL: "https://api.inceptionlabs.ai/v1")
        let target = try #require(VoiceConnectionWarmup.target(for: plain))
        #expect(target.url.absoluteString == "https://api.inceptionlabs.ai/")
        #expect(target.method == "HEAD")

        let ported = VoiceCredential(kind: .customAPIKey, token: "secret", baseURL: "https://models.example.com:8443/v1")
        #expect(VoiceConnectionWarmup.target(for: ported)?.url.absoluteString == "https://models.example.com:8443/")
    }

    @Test("custom endpoint settings warm the voice lane's own host")
    func customEndpointSettings() {
        let settings = VoiceTuningSettings(
            firstChunkCharacters: 40, modelChoice: .customEndpoint,
            voiceEndpointModel: "some-model", voiceUsesBicycleDefault: false,
            voiceEndpointBaseURL: "https://api.cerebras.ai/v1")
        #expect(VoiceConnectionWarmup.target(for: settings)?.url.absoluteString == "https://api.cerebras.ai/")
    }

    @Test("hosted routes warm the host the chat request is posted to")
    func hostedRoutes() {
        let claude = VoiceTuningSettings(firstChunkCharacters: 40, modelChoice: .claudeHaiku, voiceSpeed: .ownSubscription)
        #expect(VoiceConnectionWarmup.target(for: claude)?.url.absoluteString == "https://api.anthropic.com/")
        let openAI = VoiceTuningSettings(firstChunkCharacters: 40, modelChoice: .gpt41MiniAPI, voiceSpeed: .ownSubscription)
        #expect(VoiceConnectionWarmup.target(for: openAI)?.url.absoluteString == "https://api.openai.com/")
        let chatGPT = VoiceTuningSettings(firstChunkCharacters: 40, modelChoice: .gpt56LunaChatGPT, voiceSpeed: .ownSubscription)
        #expect(VoiceConnectionWarmup.target(for: chatGPT)?.url.absoluteString == "https://chatgpt.com/")
    }

    @Test("a warm-up target never carries credentials")
    func noCredentialsInTarget() throws {
        let credential = VoiceCredential(kind: .customAPIKey, token: "secret", baseURL: "https://user:pw@api.example.com/v1")
        let target = try #require(VoiceConnectionWarmup.target(for: credential))
        #expect(target.url.user == nil)
        #expect(target.url.password == nil)
        #expect(!target.url.absoluteString.contains("secret"))
    }

    @Test("loopback hosts are never warmed", arguments: [
        VoiceCredential(kind: .bicycleFastMode, token: "", baseURL: "http://127.0.0.1:8000"),
        VoiceCredential(kind: .bicycleFastMode, token: "", baseURL: "http://localhost:8000"),
        VoiceCredential(kind: .customAPIKey, token: "k", baseURL: "https://localhost:1234/v1"),
        VoiceCredential(kind: .customAPIKey, token: "k", baseURL: "https://[::1]:8443/v1"),
        VoiceCredential(kind: .customAPIKey, token: "k", baseURL: "https://127.0.0.2/v1"),
    ])
    func loopbackIsNil(credential: VoiceCredential) {
        #expect(VoiceConnectionWarmup.target(for: credential) == nil)
    }

    @Test("a local or non-HTTP route, or one the turn cannot reach, is never warmed", arguments: [
        // A model served from disk, not over the network.
        VoiceCredential(kind: .customAPIKey, token: "k", baseURL: "file:///Users/me/models/local"),
        // A custom endpoint over plain HTTP is refused by the turn itself.
        VoiceCredential(kind: .customAPIKey, token: "k", baseURL: "http://models.example.com/v1"),
        VoiceCredential(kind: .customAPIKey, token: "k", baseURL: ""),
        VoiceCredential(kind: .customAPIKey, token: "k", baseURL: nil),
    ])
    func unreachableIsNil(credential: VoiceCredential) {
        #expect(VoiceConnectionWarmup.target(for: credential) == nil)
    }

    @Test("a custom endpoint with no base URL is not warmed")
    func emptyCustomSettings() {
        let settings = VoiceTuningSettings(firstChunkCharacters: 40, modelChoice: .customEndpoint, voiceUsesBicycleDefault: false)
        #expect(VoiceConnectionWarmup.target(for: settings) == nil)
    }

    // MARK: - Keep-alive

    @Test("the keep-alive interval is 45 seconds")
    func interval() {
        #expect(VoiceConnectionWarmup.keepAliveInterval == 45)
    }

    @Test("warms at start, then again after 45 s with no turn")
    func firesAfterIdle() async {
        let clock = ManualClock()
        let keepAlive = ConnectionKeepAlive(
            now: { clock.now },
            sleep: { seconds in
                clock.sleeps.append(seconds)
                clock.advance(seconds)
                if clock.sleeps.count >= 2 { throw CancellationError() }
            },
            ping: { clock.pings.append(clock.offset) })
        await keepAlive.start().value
        #expect(clock.pings == [0, 45])
        #expect(clock.sleeps == [45, 45])
    }

    @Test("a turn that used the connection pushes the next warm-up back")
    func recentUseDefers() async {
        let clock = ManualClock()
        let box = KeepAliveBox()
        let keepAlive = ConnectionKeepAlive(
            now: { clock.now },
            sleep: { seconds in
                clock.sleeps.append(seconds)
                if clock.sleeps.count == 1 {
                    clock.advance(30)
                    await box.keepAlive?.noteUse()
                    clock.advance(seconds - 30)
                    return
                }
                throw CancellationError()
            },
            ping: { clock.pings.append(clock.offset) })
        box.keepAlive = keepAlive
        await keepAlive.start().value
        #expect(clock.pings == [0])
        #expect(clock.sleeps == [45, 30])
    }

    @Test("stopping the conversation stops the keep-alive")
    func stopEnds() async {
        let clock = ManualClock()
        let box = KeepAliveBox()
        let keepAlive = ConnectionKeepAlive(
            now: { clock.now },
            sleep: { seconds in
                clock.sleeps.append(seconds)
                await box.keepAlive?.stop()
                clock.advance(seconds)
                try Task.checkCancellation()
            },
            ping: { clock.pings.append(clock.offset) })
        box.keepAlive = keepAlive
        await keepAlive.start().value
        #expect(clock.pings == [0])
        #expect(clock.sleeps == [45])
        #expect(await keepAlive.isRunning == false)
    }

    @Test("a keep-alive stopped before it starts never pings")
    func stopBeforeStart() async {
        let clock = ManualClock()
        let keepAlive = ConnectionKeepAlive(
            now: { clock.now },
            sleep: { _ in throw CancellationError() },
            ping: { clock.pings.append(clock.offset) })
        await keepAlive.stop()
        await keepAlive.start().value
        #expect(clock.pings.isEmpty)
        #expect(await keepAlive.isRunning == false)
    }
}

/// Virtual time for the keep-alive.
private final class ManualClock: @unchecked Sendable {
    private let lock = NSLock()
    private let start = Date(timeIntervalSince1970: 1_000_000)
    private var _offset: TimeInterval = 0
    private var _pings: [TimeInterval] = []
    private var _sleeps: [TimeInterval] = []

    var offset: TimeInterval { lock.withLock { _offset } }
    var now: Date { start.addingTimeInterval(offset) }
    func advance(_ seconds: TimeInterval) { lock.withLock { _offset += seconds } }
    var pings: [TimeInterval] {
        get { lock.withLock { _pings } }
        set { lock.withLock { _pings = newValue } }
    }
    var sleeps: [TimeInterval] {
        get { lock.withLock { _sleeps } }
        set { lock.withLock { _sleeps = newValue } }
    }
}

private final class KeepAliveBox: @unchecked Sendable {
    var keepAlive: ConnectionKeepAlive?
}
