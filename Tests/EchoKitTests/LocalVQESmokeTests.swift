import Testing
import Foundation
import Perceive
@testable import EchoKit

/// Does the vendored library load and run on this machine?
@Suite("LocalVQE")
struct LocalVQESmokeTests {

    @Test("each LocalVQE mode selects the matching model weights")
    func modelSelection() {
        #expect(LocalVQEEchoCanceller.Model.echoOnly.fileName
                == "localvqe-v1.4-aec-200K-f32.gguf")
        #expect(LocalVQEEchoCanceller.Model.echoAndNoiseSuppression.fileName
                == "localvqe-v1.2-1.3M-f32.gguf")
        #expect(LocalVQEEchoCanceller.modelFileName(for: .echoOnly)
                == LocalVQEEchoCanceller.Model.echoOnly.fileName)
        #expect(LocalVQEEchoCanceller.modelFileName(for: .echoAndNoiseSuppression)
                == LocalVQEEchoCanceller.Model.echoAndNoiseSuppression.fileName)
    }

    @Test("both models load and report LocalVQE's own 16 kHz / 256-sample contract")
    func loads() throws {
        for model in LocalVQEEchoCanceller.Model.allCases {
            guard let url = LocalVQEEchoCanceller.modelURL(for: model) else {
                // Not a failure: a clean checkout has no built library or weights.
                withKnownIssue("Models/\(model.fileName) is absent — run scripts/build-localvqe.sh") {
                    Issue.record("no model")
                }
                continue
            }
            let aec = try LocalVQEEchoCanceller(model: model, modelURL: url)
            #expect(aec.hopSamples == EchoReferenceAligner.hopSamples)
        }
    }

    @Test("a short or mismatched buffer passes the microphone through rather than trapping")
    func degradesSafely() throws {
        guard let url = LocalVQEEchoCanceller.modelURL() else { return }
        let aec = try LocalVQEEchoCanceller(modelURL: url)
        let short = [Float](repeating: 0.5, count: 100)
        #expect(aec.process(near: short, far: short) == short)
        let near = [Float](repeating: 0.5, count: 256)
        #expect(aec.process(near: near, far: [Float](repeating: 0, count: 128)) == near)
    }
}

/// The bus pairs the far end with the microphone at the same stream position and adds no delay of its own.
@Suite("Muesli-style echo reference")
struct EchoReferenceBusTests {

    @Test("the rendered far end is available at its stream position without priming latency")
    func renderedReferenceIsImmediatelyAvailable() {
        let bus = EchoReferenceBus()
        // 384 samples at 24 kHz becomes one 256-sample LocalVQE hop.
        bus.publishFarEnd(Array(repeating: 0.25, count: 384))

        let reference = bus.takeReference(hops: 1)
        #expect(reference?.count == 256)
        #expect(reference?.dropFirst().allSatisfy { abs($0 - 0.25) < 0.001 } == true)
    }

    @Test("an incomplete rendered reference waits rather than being padded with invented silence")
    func incompleteReferenceWaits() {
        let bus = EchoReferenceBus()
        // Fewer than the 256 samples one LocalVQE frame needs.
        bus.publishFarEnd(Array(repeating: 0.25, count: 300))
        #expect(bus.takeReference(hops: 1) == nil)
    }

    @Test("a naturally completed reply keeps its rendered tail until the mic consumes it")
    func completedReplyDrainsReferenceTail() {
        let bus = EchoReferenceBus()
        bus.publishFarEnd(Array(repeating: 0.25, count: 768))
        bus.replyEnded()

        #expect(bus.takeReference(hops: 1)?.count == 256)
        #expect(bus.takeReference(hops: 1)?.count == 256)
        #expect(bus.takeReference(hops: 1) == nil)
    }
}
