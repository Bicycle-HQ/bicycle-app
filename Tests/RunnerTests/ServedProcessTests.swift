import Foundation
import Testing
@testable import Runtime

extension ProcessGlobalStateTests {
@Suite("Served process")
struct ServedProcessTests {
    @Test("the ring keeps the last N complete lines and joins a line split across two reads")
    func ringKeepsLastLines() {
        let ring = LogRing(capacity: 3)
        ring.append(Data("one\ntw".utf8))
        ring.append(Data("o\nthree\nfour\n".utf8))
        #expect(ring.last(10) == ["two", "three", "four"])
        #expect(ring.last(1) == ["four"])
    }

    @Test("a loopback URL in a coloured Vite line yields its host and port")
    func readsURLFromLog() {
        let vite = LoopbackPort.firstLoopbackURL(in: "  \u{1B}[32m➜\u{1B}[39m  Local:   http://localhost:5174/")
        #expect(vite?.host == "localhost" && vite?.port == 5174)
        let next = LoopbackPort.firstLoopbackURL(in: "ready - started server on 0.0.0.0:3000, url: http://127.0.0.1:3000")
        #expect(next?.host == "127.0.0.1" && next?.port == 3000)
        let v6 = LoopbackPort.firstLoopbackURL(in: "Listening on http://[::1]:8080")
        #expect(v6?.port == 8080 && v6?.absoluteString.contains("[::1]") == true)
        #expect(LoopbackPort.firstLoopbackURL(in: "Network: http://192.168.1.4:5173/") == nil)
    }

    @Test("stdout and stderr reach the ring, and exit is reported with its status")
    func capturesOutputAndExit() async throws {
        let ring = LogRing(capacity: 50)
        let exited = AsyncStream<Int32>.makeStream()
        let process = ServedProcess(launch: .shell("echo out; echo err >&2; exit 3"),
                                    folder: FileManager.default.temporaryDirectory,
                                    environment: [:], log: ring,
                                    onExit: { exited.continuation.yield($0) })
        try process.start()
        var iterator = exited.stream.makeAsyncIterator()
        #expect(await iterator.next() == 3)
        #expect(Set(ring.last(10)).isSuperset(of: ["out", "err"]))
    }

    @Test("stop kills the whole process group, including a forked grandchild")
    func stopKillsTheWholeGroup() async throws {
        let ring = LogRing(capacity: 50)
        let process = ServedProcess(launch: .shell("sleep 300 & echo child=$!; wait"),
                                    folder: FileManager.default.temporaryDirectory,
                                    environment: [:], log: ring, onExit: { _ in })
        try process.start()
        var child: pid_t = 0
        for _ in 0..<40 where child == 0 {
            try await Task.sleep(nanoseconds: 50_000_000)
            child = ring.last(10).compactMap { $0.hasPrefix("child=") ? pid_t($0.dropFirst(6)) : nil }.first ?? 0
        }
        #expect(child > 0)
        process.stop()
        try await Task.sleep(nanoseconds: UInt64((ServedProcess.stopGrace + 0.5) * 1_000_000_000))
        #expect(kill(child, 0) != 0, "the grandchild must be gone")
        #expect(!process.isAlive)
    }

    @Test("PORT reaches the child's environment")
    func passesEnvironment() async throws {
        let ring = LogRing(capacity: 10)
        let done = AsyncStream<Int32>.makeStream()
        let process = ServedProcess(launch: .shell("echo port=$PORT"),
                                    folder: FileManager.default.temporaryDirectory,
                                    environment: ["PORT": "4321"], log: ring,
                                    onExit: { done.continuation.yield($0) })
        try process.start()
        var iterator = done.stream.makeAsyncIterator()
        _ = await iterator.next()
        #expect(ring.last(5).contains("port=4321"))
    }
}
}
