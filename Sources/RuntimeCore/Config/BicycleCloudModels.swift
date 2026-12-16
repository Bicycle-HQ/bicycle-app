import Base
import Foundation

/// Bicycle Cloud routing is per purpose. Older backends map unknown names to `saral-fast`; a nil
/// effort sends no `reasoning_effort`, so the server decides.
public struct BicycleCloudModels: Sendable, Equatable {
    public enum Effort: String, Sendable, Equatable, CaseIterable, Codable {
        case low, medium, high

        public var displayName: String {
            switch self {
            case .low: return "Low"
            case .medium: return "Medium"
            case .high: return "High"
            }
        }
    }

    public enum Name {
        public static let fast = FastMode.modelID
        public static let voice = "saral-voice"
        public static let author = "saral-author"
        public static let island = "saral-island"
        public static let example = "saral-example"
    }

    public struct Slot: Sendable, Equatable {
        public let model: String
        public let effort: Effort?

        public init(model: String, effort: Effort?) {
            self.model = model
            self.effort = effort
        }
    }

    /// As `ModelTrace.purpose` names them.
    public enum Purpose {
        public static let voice = "voice"
        public static let author = "author"
        public static let exampleWriter = "example_writer"
        public static let whiteboard = "whiteboard"
        public static let sourceAnswer = "source_answer"
        public static let pastePlan = "paste_plan"
        public static let brief = "brief"
        public static let changeMapNotes = "change_map_notes"
    }

    /// `whiteboard` sends none, so the server decides.
    public static let fixedEfforts: [String: Effort] = [
        Purpose.pastePlan: .low,
        Purpose.brief: .low,
        Purpose.changeMapNotes: .low,
    ]

    public static let serverDefaultRaw = "default"

    public static func displayName(_ effort: Effort?) -> String {
        effort?.displayName ?? "Server default"
    }

    public static let effortChoices: [Effort?] = [nil] + Effort.allCases.map { $0 }

    /// Ships nil: Mercury 3 at medium timed out on every authoring call.
    public var authorEffort: Effort?
    public var exampleWriterEffort: Effort?

    public init(authorEffort: Effort? = nil, exampleWriterEffort: Effort? = nil) {
        self.authorEffort = authorEffort
        self.exampleWriterEffort = exampleWriterEffort
    }

    public static let shipped = BicycleCloudModels()

    /// Nil keeps `saral-fast` and the original body.
    public func slot(for purpose: String) -> Slot? {
        switch purpose {
        case Purpose.voice:
            return Slot(model: Name.voice, effort: nil)
        case Purpose.author:
            return Slot(model: Name.island, effort: authorEffort)
        case Purpose.exampleWriter:
            return Slot(model: Name.example, effort: exampleWriterEffort)
        case Purpose.whiteboard, Purpose.sourceAnswer:
            return Slot(model: Name.author, effort: nil)
        default:
            guard let effort = Self.fixedEfforts[purpose] else { return nil }
            return Slot(model: Name.author, effort: effort)
        }
    }

    /// Dev mode off runs shipped defaults; routing is the same either way.
    public static func effective(devModeOn: Bool, stored: BicycleCloudModels) -> BicycleCloudModels {
        devModeOn ? stored : .shipped
    }

    // MARK: - The process-wide value the request builders read

    private final class Box: @unchecked Sendable {
        let lock = NSLock()
        var value = BicycleCloudModels.shipped
    }

    private static let box = Box()

    /// The app sets it at launch and on every dev-mode change.
    public static var current: BicycleCloudModels {
        box.lock.lock(); defer { box.lock.unlock() }
        return box.value
    }

    public static func setCurrent(_ value: BicycleCloudModels) {
        box.lock.lock(); defer { box.lock.unlock() }
        box.value = value
    }

    /// Nil for any route other than a Bicycle Cloud `saral-fast` request.
    public static func slot(credential: VoiceCredential, model: String, purpose: String) -> Slot? {
        guard credential.kind == .bicycleFastMode, model == Name.fast else { return nil }
        return current.slot(for: purpose)
    }
}
