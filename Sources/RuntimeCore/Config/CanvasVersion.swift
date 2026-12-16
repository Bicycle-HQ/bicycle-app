import Foundation

/// Names come from the Linear milestone tickets; none is invented where a ticket has no vehicle name.
public enum CanvasMilestone: String, Sendable, Equatable, CaseIterable {
    case skateboard
    case readback
    case scooter
    case bike
    case motorcycle
    case car
    case ferrari

    public static var ladder: [CanvasMilestone] { allCases }

    public var number: Int? {
        switch self {
        case .skateboard: return 1
        case .readback: return 2
        case .scooter: return 3
        case .bike: return 4
        case .motorcycle: return 5
        case .car: return 6
        case .ferrari: return nil
        }
    }

    public var name: String {
        switch self {
        case .skateboard: return "Skateboard"
        case .readback: return "Read-back"
        case .scooter: return "Scooter"
        case .bike: return "Bike"
        case .motorcycle: return "Motorcycle"
        case .car: return "Car"
        case .ferrari: return "Ferrari"
        }
    }
}

/// The version string lives only in `Resources/Info.plist`; the minor version is the milestone number.
public enum CanvasVersion {

    /// Falls back rather than trapping: a missing key should not blank the footer.
    public static var current: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "unknown"
    }

    /// A major of 1 or more is the destination.
    public static func milestone(for version: String) -> CanvasMilestone? {
        let parts = version.split(separator: ".").map(String.init)
        guard parts.count >= 2, let major = Int(parts[0]), let minor = Int(parts[1]) else { return nil }
        guard major == 0 else { return .ferrari }

        // Past the end of the ladder resolves to the destination.
        return CanvasMilestone.ladder.first { $0.number == minor } ?? .ferrari
    }

    /// An unreadable version still renders itself, so a packaging mistake stays visible.
    public static func summary(for version: String) -> String {
        guard let milestone = milestone(for: version) else { return version }
        guard let number = milestone.number else { return "\(version) · \(milestone.name)" }
        return "\(version) · M\(number) \(milestone.name)"
    }

    public static var summary: String { summary(for: current) }
}
