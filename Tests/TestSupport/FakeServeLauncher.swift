#if DEBUG
import Foundation
import Runtime

/// A `ServeLauncher` that starts nothing: each launch records its `ServeLaunch` and port and returns a unit a test can crash or stop.
public final class FakeServeLauncher: ServeLauncher, @unchecked Sendable {
    public final class Unit: ServedUnit, @unchecked Sendable {
        public var isAlive = true
        public var onExit: (@Sendable (Int32) -> Void)?
        public let log: LogRing
        public init(log: LogRing) { self.log = log }
        public func stop() { isAlive = false }
        public func crash(_ code: Int32) { isAlive = false; onExit?(code) }
    }

    public private(set) var launches: [(ServeLaunch, Int)] = []
    public private(set) var units: [Unit] = []

    public init() {}

    public func launch(_ launch: ServeLaunch, folder: URL, port: Int, log: LogRing,
                       onExit: @escaping @Sendable (Int32) -> Void) throws -> ServedUnit {
        launches.append((launch, port))
        let unit = Unit(log: log)
        unit.onExit = onExit
        units.append(unit)
        return unit
    }
}
#endif
