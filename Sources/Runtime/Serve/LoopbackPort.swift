import Foundation

public enum LoopbackPort {
    /// Binds loopback (not every interface) to avoid the firewall prompt; the close-to-bind race costs one failed start.
    public static func free() -> Int? {
        withLoopbackSocket(port: 0) { descriptor in
            var assigned = sockaddr_in()
            var length = socklen_t(MemoryLayout<sockaddr_in>.size)
            let read = withUnsafeMutablePointer(to: &assigned) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(descriptor, $0, &length) }
            }
            guard read == 0 else { return nil }
            let port = Int(UInt16(bigEndian: assigned.sin_port))
            return (1024...65_535).contains(port) ? port : nil
        } ?? nil
    }

    public static func isFree(_ port: Int) -> Bool {
        guard (1...65_535).contains(port) else { return false }
        return withLoopbackSocket(port: port) { _ in true } ?? false
    }

    public static func answers(port: Int) -> Bool {
        guard (1...65_535).contains(port) else { return false }
        let descriptor = socket(AF_INET, SOCK_STREAM, 0)
        guard descriptor >= 0 else { return false }
        defer { close(descriptor) }
        var address = loopbackAddress(port: port)
        let size = socklen_t(MemoryLayout<sockaddr_in>.size)
        let connected = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(descriptor, $0, size) }
        }
        return connected == 0
    }

    /// The first loopback URL in a log line, reduced to its base; strips ANSI colour codes first.
    public static func firstLoopbackURL(in line: String) -> URL? {
        let plain = ansiColour.stringByReplacingMatches(
            in: line, range: NSRange(line.startIndex..., in: line), withTemplate: "")
        guard let match = loopbackURL.firstMatch(in: plain, range: NSRange(plain.startIndex..., in: plain)),
              let scheme = Range(match.range(at: 1), in: plain).map({ String(plain[$0]) }),
              let host = Range(match.range(at: 2), in: plain).map({ String(plain[$0]) }),
              let port = Range(match.range(at: 3), in: plain).flatMap({ Int(plain[$0]) }),
              (1...65_535).contains(port)
        else { return nil }
        return URL(string: "\(scheme)://\(host):\(port)/")
    }

    // MARK: - Private

    private static let ansiColour = try! NSRegularExpression(pattern: "\u{1B}\\[[0-9;]*m")
    private static let loopbackURL = try! NSRegularExpression(
        pattern: #"(https?)://(localhost|127\.0\.0\.1|\[::1\]):(\d{4,5})(?!\d)"#)

    private static func loopbackAddress(port: Int) -> sockaddr_in {
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = UInt32(0x7F00_0001).bigEndian
        address.sin_port = UInt16(port).bigEndian
        return address
    }

    private static func withLoopbackSocket<T>(port: Int, _ body: (Int32) -> T) -> T? {
        let descriptor = socket(AF_INET, SOCK_STREAM, 0)
        guard descriptor >= 0 else { return nil }
        defer { close(descriptor) }
        var address = loopbackAddress(port: port)
        let size = socklen_t(MemoryLayout<sockaddr_in>.size)
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(descriptor, $0, size) }
        }
        guard bound == 0 else { return nil }
        return body(descriptor)
    }
}
