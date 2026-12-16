#if canImport(Darwin)
import Darwin
#endif
import Foundation
import Synchronization

/// One trace line per launch, process start to the first board whose Talk control is ready.
public enum LaunchClock {
    private static let reported = Mutex(false)

    /// From the kernel. `nil` when unreadable.
    static let processStart: Date? = {
        #if os(macOS)
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, getpid()]
        guard sysctl(&mib, u_int(mib.count), &info, &size, nil, 0) == 0 else { return nil }
        let start = info.kp_proc.p_un.__p_starttime
        return Date(timeIntervalSince1970: TimeInterval(start.tv_sec) + TimeInterval(start.tv_usec) / 1_000_000)
        #else
        return nil
        #endif
    }()

    /// -1 when the start is unknown.
    public static var millisecondsSinceStart: Int {
        guard let processStart else { return -1 }
        return Int(Date().timeIntervalSince(processStart) * 1000)
    }

    /// Only the first call writes.
    public static func noteBoardUsable(_ board: UUID) {
        let first = reported.withLock { done -> Bool in
            guard !done else { return false }
            done = true
            return true
        }
        guard first else { return }
        Trace.line("launch board usable board=\(board.uuidString.prefix(8)) ms_since_process_start=\(millisecondsSinceStart)")
    }
}
