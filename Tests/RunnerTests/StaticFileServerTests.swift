import Foundation
import Testing
@testable import Runtime

@Suite("Static file server")
struct StaticFileServerTests {
    private func site() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("mock-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root.appendingPathComponent("css"), withIntermediateDirectories: true)
        try Data("<h1>Onboarding</h1>".utf8).write(to: root.appendingPathComponent("index.html"))
        try Data("h1{}".utf8).write(to: root.appendingPathComponent("css/site.css"))
        return root
    }

    private func get(_ port: Int, _ path: String) async throws -> (Int, String, String?) {
        var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)\(path)")!)
        request.cachePolicy = .reloadIgnoringLocalCacheData
        let (data, response) = try await URLSession(configuration: .ephemeral).data(for: request)
        let http = response as! HTTPURLResponse
        return (http.statusCode, String(decoding: data, as: UTF8.self), http.value(forHTTPHeaderField: "Content-Type"))
    }

    /// Sends `request` byte for byte over a plain socket, so no client normalises `..` out of the path, and
    /// returns the whole response.
    private func raw(_ port: Int, _ request: String) throws -> String {
        let descriptor = socket(AF_INET, SOCK_STREAM, 0)
        try #require(descriptor >= 0)
        defer { close(descriptor) }
        var timeout = timeval(tv_sec: 5, tv_usec: 0)
        setsockopt(descriptor, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = UInt32(0x7F00_0001).bigEndian
        address.sin_port = UInt16(port).bigEndian
        let connected = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        try #require(connected == 0)
        let bytes = Array(request.utf8)
        try #require(bytes.withUnsafeBytes { send(descriptor, $0.baseAddress, $0.count, 0) } == bytes.count)
        var response = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while true {
            let count = recv(descriptor, &buffer, buffer.count, 0)
            if count <= 0 { break }
            response.append(contentsOf: buffer[0..<count])
        }
        return String(decoding: response, as: UTF8.self)
    }

    @Test("serves index.html at / and files with their content type")
    func servesFiles() async throws {
        let server = StaticFileServer(root: try site(), log: LogRing(capacity: 20))
        let port = try #require(LoopbackPort.free())
        try server.start(port: port); defer { server.stop() }
        let (status, body, type) = try await get(port, "/")
        #expect(status == 200 && body.contains("Onboarding") && type?.hasPrefix("text/html") == true)
        #expect(try await get(port, "/css/site.css").2?.hasPrefix("text/css") == true)
        #expect(try await get(port, "/missing.html").0 == 404)
    }

    @Test("refuses traversal outside the root, plain and percent-encoded")
    func refusesTraversal() async throws {
        let server = StaticFileServer(root: try site(), log: LogRing(capacity: 20))
        let port = try #require(LoopbackPort.free())
        try server.start(port: port); defer { server.stop() }
        for path in ["/../../etc/passwd", "/%2e%2e/%2e%2e/etc/passwd", "/css/..%2f..%2f..%2fetc/passwd"] {
            let status = try await get(port, path).0
            #expect(status == 403 || status == 404, "\(path) returned \(status)")
        }
    }

    @Test("refuses a raw dot-dot path to a real file beside the root")
    func refusesRawTraversal() throws {
        let root = try site()
        let secret = root.deletingLastPathComponent().appendingPathComponent("secret-\(UUID().uuidString).txt")
        try Data("do not serve".utf8).write(to: secret)
        defer { try? FileManager.default.removeItem(at: secret) }
        let server = StaticFileServer(root: root, log: LogRing(capacity: 20))
        let port = try #require(LoopbackPort.free())
        try server.start(port: port); defer { server.stop() }
        for path in ["/../\(secret.lastPathComponent)", "/css/%2e%2e/%2e%2e/\(secret.lastPathComponent)"] {
            let response = try raw(port, "GET \(path) HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n")
            #expect(response.hasPrefix("HTTP/1.1 403"), "\(path) returned \(response.prefix(40))")
            #expect(!response.contains("do not serve"))
        }
    }

    @Test("answers HEAD without a body and refuses other methods")
    func methods() throws {
        let server = StaticFileServer(root: try site(), log: LogRing(capacity: 20))
        let port = try #require(LoopbackPort.free())
        try server.start(port: port); defer { server.stop() }
        let head = try raw(port, "HEAD / HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n")
        #expect(head.hasPrefix("HTTP/1.1 200"))
        #expect(head.contains("Cache-Control: no-store"))
        #expect(!head.contains("Onboarding"))
        #expect(try raw(port, "POST / HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n").hasPrefix("HTTP/1.1 405"))
    }

    @Test("stop frees the port")
    func stopFreesPort() throws {
        let server = StaticFileServer(root: try site(), log: LogRing(capacity: 20))
        let port = try #require(LoopbackPort.free())
        try server.start(port: port)
        #expect(LoopbackPort.answers(port: port))
        server.stop()
        #expect(!server.isAlive)
    }
}
