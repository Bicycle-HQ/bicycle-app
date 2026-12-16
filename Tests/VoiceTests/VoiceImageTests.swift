import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers
@testable import Base
@testable import Runtime
@testable import KnowledgeBase
@testable import Perceive
@testable import Decide
@testable import Compose

/// Images sent to a voice model marked as seeing them.
@Suite struct VoiceImageTests {

    private func writePNG(width: Int, height: Int) throws -> String {
        let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                space: CGColorSpaceCreateDeviceRGB(),
                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.setFillColor(CGColor(red: 1, green: 0, blue: 0, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let path = FileManager.default.temporaryDirectory
            .appendingPathComponent("voice-image-\(UUID().uuidString).png").path
        let destination = CGImageDestinationCreateWithURL(URL(fileURLWithPath: path) as CFURL,
                                                          UTType.png.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(destination, context.makeImage()!, nil)
        #expect(CGImageDestinationFinalize(destination))
        return path
    }

    private func body(_ request: HTTPRequest) throws -> [String: Any] {
        let data = try #require(request.body)
        return try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    private func context(_ images: [VoiceImage]) -> VoiceContext.Assembled {
        var assembled = VoiceContext.Assembled(prompt: "p", cacheablePrefixLength: 0, hasFacts: false)
        assembled.images = images
        return assembled
    }

    private let history = [
        ConversationMessage(role: .user, text: "first"),
        ConversationMessage(role: .assistant, text: "ok"),
        ConversationMessage(role: .user, text: "what is in it"),
    ]

    @Test func downscalesTheLongestEdgeToTheCap() throws {
        let path = try writePNG(width: 3000, height: 1500)
        let image = try #require(VoiceImage.downscaled(fileAt: path))
        #expect(image.mediaType == "image/jpeg")
        let data = try #require(Data(base64Encoded: image.base64))
        let source = try #require(CGImageSourceCreateWithData(data as CFData, nil))
        let decoded = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
        #expect(max(decoded.width, decoded.height) == VoiceImage.maxEdge)
        #expect(decoded.width == 1024 && decoded.height == 512)
    }

    @Test func onlyAMarkedModelGetsImages() throws {
        let path = try writePNG(width: 40, height: 40)
        let pastes = [PasteClassifier.image(savedAt: path), PastedItem(kind: .text, text: "hello")]
        #expect(VoiceImage.images(of: pastes.map { TurnAttachment($0) }).map(\.path) == [path])
    }

    @Test func anthropicAttachesTheImageToTheLastUserMessageOnly() throws {
        let image = VoiceImage(path: "/tmp/a.png", mediaType: "image/jpeg", base64: "QUJD")
        let request = try VoiceRequest.build(credential: VoiceCredential(kind: .anthropicAPIKey, token: "k"),
                                             context: context([image]), messages: history)
        let messages = try #require(body(request)["messages"] as? [[String: Any]])
        #expect(messages[0]["content"] as? String == "first")
        let parts = try #require(messages[2]["content"] as? [[String: Any]])
        #expect(parts.map { $0["type"] as? String } == ["text", "image", "text"])
        let source = try #require(parts[1]["source"] as? [String: Any])
        #expect(source["data"] as? String == "QUJD")
        #expect(parts[2]["text"] as? String == "what is in it")
    }

    @Test func chatCompletionsSendsADataURL() throws {
        let image = VoiceImage(path: "/tmp/a.png", mediaType: "image/jpeg", base64: "QUJD")
        let credential = VoiceCredential(kind: .customAPIKey, token: "k", baseURL: "https://example.com/v1")
        let request = try VoiceRequest.build(credential: credential, context: context([image]),
                                             messages: history, model: "m")
        let messages = try #require(body(request)["messages"] as? [[String: Any]])
        let parts = try #require(messages.last?["content"] as? [[String: Any]])
        let url = try #require(parts[1]["image_url"] as? [String: Any])
        #expect(url["url"] as? String == "data:image/jpeg;base64,QUJD")
    }

    @Test func noImagesLeavesEveryMessageAString() throws {
        let request = try VoiceRequest.build(credential: VoiceCredential(kind: .anthropicAPIKey, token: "k"),
                                             context: context([]), messages: history)
        let messages = try #require(body(request)["messages"] as? [[String: Any]])
        #expect(messages.allSatisfy { $0["content"] is String })
    }

    @Test func theMarkIsPerModelAndPersists() {
        var list = VoiceImageModels.setting("", model: "gpt-4o", seesImages: true)
        list = VoiceImageModels.setting(list, model: "claude-haiku-4-5", seesImages: true)
        list = VoiceImageModels.setting(list, model: "gpt-4o", seesImages: false)
        #expect(!VoiceImageModels.contains(list, model: "gpt-4o"))
        #expect(VoiceImageModels.contains(list, model: "claude-haiku-4-5"))
        let config = VoiceLLMConfig(rows: VoiceLLMConfig(voiceImageModels: list).rows)
        #expect(config.voiceImageModels == list)
    }
    /// Bicycle Cloud declares on its health route whether its voice model sees images; the per-model mark
    /// does not apply there.
    @Test func bicycleCloudFollowsTheDeclaredCapability() {
        let marked = VoiceImageModels.setting("", model: FastMode.modelID, seesImages: true)
        let yes = Data(#"{"status":"ok","capabilities":{"voice_images":true}}"#.utf8)
        let no = Data(#"{"status":"ok","capabilities":{"voice_images":false}}"#.utf8)
        let absent = Data(#"{"service":"saral-fast-mode","status":"ok"}"#.utf8)
        #expect(BicycleVoiceCapabilities.voiceImages(fromHealth: yes) == true)
        #expect(BicycleVoiceCapabilities.voiceImages(fromHealth: no) == false)
        #expect(BicycleVoiceCapabilities.voiceImages(fromHealth: absent) == nil)
        #expect(BicycleVoiceCapabilities.voiceImages(fromHealth: Data("not json".utf8)) == nil)

        func sees(_ declared: Bool?) -> Bool {
            VoiceImageModels.voiceSeesImages(onBicycleCloud: true, bicycleDeclares: declared,
                                             list: marked, model: FastMode.modelID)
        }
        #expect(sees(true))
        #expect(!sees(false))
        #expect(sees(nil))
        // Other routes keep the per-model mark, whatever Bicycle declares.
        #expect(VoiceImageModels.voiceSeesImages(onBicycleCloud: false, bicycleDeclares: false,
                                                 list: "gpt-4o", model: "gpt-4o"))
        #expect(!VoiceImageModels.voiceSeesImages(onBicycleCloud: false, bicycleDeclares: true,
                                                  list: "", model: "gpt-4o"))
    }
}
