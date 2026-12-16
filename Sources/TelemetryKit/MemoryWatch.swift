import Darwin
import Foundation

/// `phys_footprint` from `TASK_VM_INFO`: the number jetsam and Activity Monitor count.
public enum MemoryFootprint {
    public static func current() -> UInt64? {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        return result == KERN_SUCCESS ? info.phys_footprint : nil
    }
}

/// Each threshold fires once per process; a jump over several reports only the highest.
public struct MemoryWatch: Sendable {
    public struct Crossing: Sendable, Equatable {
        public let thresholdMB: Int
        public let footprintMB: Int
        public let growthMBPerMinute: Int?
    }

    public static let defaultThresholdsMB = [1024, 2048, 4096, 8192, 16384, 32768, 65536]

    private let thresholdsMB: [Int]
    private var crossedMB = 0
    private var previous: (mb: Int, at: Date)?

    public init(thresholdsMB: [Int] = Self.defaultThresholdsMB) {
        self.thresholdsMB = thresholdsMB.sorted()
    }

    public mutating func observe(footprintBytes: UInt64, at time: Date) -> Crossing? {
        let mb = Int(footprintBytes / 1_048_576)
        var growth: Int?
        if let previous, time > previous.at {
            growth = Int(Double(mb - previous.mb) / time.timeIntervalSince(previous.at) * 60)
        }
        previous = (mb, time)
        guard let reached = thresholdsMB.last(where: { $0 <= mb }), reached > crossedMB else { return nil }
        crossedMB = reached
        return Crossing(thresholdMB: reached, footprintMB: mb, growthMBPerMinute: growth)
    }
}
