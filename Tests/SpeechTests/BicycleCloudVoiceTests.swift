import Foundation
import Testing
@testable import Base

/// Canvas names its own voices because the two Bicycle backends do not share theirs.
struct BicycleCloudVoiceTests {

    @Test("nine voices, because nine is what the self-hosted pack can cover")
    func theCatalogueIsNine() {
        #expect(BicycleCloudVoice.all.count == 9)
        #expect(Set(BicycleCloudVoice.all.map(\.id)).count == 9)
        #expect(Set(BicycleCloudVoice.all.map(\.selfHostedID)).count == 9,
                "two Canvas names sharing one self-hosted speaker would sound identical")
    }

    /// The point of the indirection: neither provider's vocabulary reaches Settings, and no Canvas name is a
    /// provider name in disguise.
    @Test("no Canvas name is borrowed from either provider catalogue")
    func canvasNamesAreOurOwn() {
        let hosted = Set(BicycleCloudVoice.all.map(\.selfHostedID))
        let cloud = Set(BicycleCloudVoice.all.map(\.cloudID))
        for voice in BicycleCloudVoice.all {
            #expect(!hosted.contains(voice.id), "\(voice.id) collides with a self-hosted id")
            #expect(!cloud.contains(voice.id), "\(voice.id) collides with a cloud id")
        }
    }

    /// `vivian` is the one id both catalogues actually have, so the default is the only row that cannot be
    /// refused by whichever Nari was reached.
    @Test("the default is the pair both backends already share")
    func theDefaultIsTheGroundedPair() {
        #expect(BicycleCloudVoice.defaultID == "maya")
        let maya = BicycleCloudVoice.all.first { $0.id == "maya" }
        #expect(maya?.selfHostedID == "vivian")
        #expect(maya?.cloudID == "vivian")
    }

    /// A voice saved before this catalogue existed is a provider id, which must not be passed through to a
    /// backend that may not have it.
    @Test("a stored provider id falls back rather than failing upstream")
    func storedProviderIDsResolveToTheDefault() {
        for stored in ["diana", "ravi", "vivian", "uncle_fu", "", "   "] {
            #expect(BicycleCloudVoice.resolve(stored) == BicycleCloudVoice.defaultID,
                    "got \(BicycleCloudVoice.resolve(stored)) for \(stored)")
        }
    }

    @Test("a Canvas name survives a round trip, whitespace and all")
    func canvasNamesResolveToThemselves() {
        #expect(BicycleCloudVoice.resolve("juno") == "juno")
        #expect(BicycleCloudVoice.resolve("  soren  ") == "soren")
    }
}
