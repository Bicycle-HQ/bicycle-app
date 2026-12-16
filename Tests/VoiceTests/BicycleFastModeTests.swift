import Foundation
import Testing
@testable import Base
@testable import Runtime
@testable import Compose
@testable import Decide

struct BicycleFastModeTests {

    @Test("Fast Mode builds an unauthenticated Bicycle chat-completions request")
    func requestHasNoClientCredential() throws {
        let request = try VoiceRequest.build(
            credential: FastMode.credential,
            context: VoiceRequestTests.context(),
            messages: [ConversationMessage(role: .user, text: "hello")],
            model: FastMode.modelID,
            streaming: true
        )
        #expect(request.url.absoluteString == "https://api-backend.usebicycle.app/v1/chat/completions")
        #expect(request.value(forHTTPHeaderField: "Authorization") == nil)
        let data = try #require(request.body)
        let body = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        // 320c23b5: a voice request asks for the voice slot by name.
        #expect(body["model"] as? String == BicycleCloudModels.Name.voice)
        #expect(body["stream"] as? Bool == true)
    }

    @Test("Fast Mode accepts a local keyless Bicycle gateway")
    func localGatewayCanUseHTTP() throws {
        let credential = VoiceCredential(
            kind: .bicycleFastMode,
            token: "",
            baseURL: "http://127.0.0.1:8000"
        )
        let request = try VoiceRequest.build(
            credential: credential,
            context: VoiceRequestTests.context(),
            messages: [ConversationMessage(role: .user, text: "hello")],
            model: FastMode.modelID,
            streaming: true
        )
        #expect(request.url.absoluteString == "http://127.0.0.1:8000/v1/chat/completions")
        #expect(request.value(forHTTPHeaderField: "Authorization") == nil)
    }

    @Test("Fast Mode classifier routes use Bicycle's stable model label")
    func classifierRouteUsesBicycle() throws {
        let settings = VoiceTuningSettings(firstChunkCharacters: 40)
        let route = try ClassifierRoute.voice(settings: settings, credential: FastMode.credential)
        #expect(route.model == FastMode.modelID)
        #expect(route.credential.kind == .bicycleFastMode)
        let request = try route.request(instructions: "Choose.", message: "hello")
        #expect(request.url?.absoluteString == "https://api-backend.usebicycle.app/v1/chat/completions")
        #expect(request.value(forHTTPHeaderField: "Authorization") == nil)
    }

    @Test("a reachable Bicycle gateway is usable without a key or allowance")
    func statusNeedsOnlyGateway() {
        let status = FastModeStatus(keySaved: false, hostReachable: true, remaining: 0)
        #expect(status.isUsable)
        #expect(LanePrecedence.resolve(LaneInputs(
            speed: .fast, customEndpointConfigured: false, fastMode: status, hostedRouteConfigured: false
        )).source == .fastMode)
    }

    @Test("a custom endpoint uses Bicycle only when its lane explicitly asks for it")
    func customEndpointCanOptIntoBicycle() {
        let direct = VoiceTuningSettings(
            firstChunkCharacters: 40,
            modelChoice: .customEndpoint,
            authoringRoute: .customEndpoint,
            authoringModel: "mercury-2.5",
            authoringEndpointBaseURL: "https://api.inceptionlabs.ai",
            voiceEndpointModel: "mercury-2.5"
        )
        #expect(!direct.usesBicycleVoice)
        #expect(!direct.usesBicycleAuthoring)

        let bicycle = VoiceTuningSettings(
            firstChunkCharacters: 40,
            modelChoice: .customEndpoint,
            authoringRoute: .customEndpoint,
            authoringModel: "mercury-2.5",
            authoringEndpointBaseURL: "https://api.inceptionlabs.ai",
            voiceEndpointModel: "mercury-2.5",
            voiceUsesBicycleDefault: true,
            authoringUsesBicycleDefault: true
        )
        #expect(bicycle.usesBicycleVoice)
        #expect(bicycle.usesBicycleAuthoring)
    }
}
