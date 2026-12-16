import Base
import Foundation

/// On only when `CANVAS_TRACE=1`.
public struct StderrTracer: Tracer {
    public let isEnabled: Bool

    public init(environment: [String: String] = ProcessInfo.processInfo.environment) {
        isEnabled = environment["CANVAS_TRACE"] == "1"
    }

    public func write(_ line: String) {
        FileHandle.standardError.write(Data(line.utf8))
    }
}
