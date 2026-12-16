import Foundation
import Testing
@testable import Base
@testable import Runtime
import TestSupport

@Suite("Serve supervisor")
@MainActor
struct ServeSupervisorTests {
    private let folder = FileManager.default.temporaryDirectory.path
    private func recipe(_ command: String = "pnpm dev", path: String = "/") -> ResolvedServeRecipe {
        ResolvedServeRecipe(kind: .devServer, command: command, folder: folder, portHint: nil, readyPath: path, title: "Web")
    }
    private let boardA = UUID(), boardB = UUID()

    @Test("two holders on one key start one unit; it stops only when the last lets go")
    func sharedUnitSurvivesOneRelease() throws {
        let launcher = FakeServeLauncher()
        let supervisor = ServeSupervisor(launcher: launcher, probe: { _, _ in true })
        var started: [(ServeKey, ServeRecipe.Kind)] = [], forgotten: [ServeKey] = []
        supervisor.onUnitStarted = { started.append(($0, $1)) }
        supervisor.onUnitForgotten = { forgotten.append($0) }
        let a = try supervisor.acquire(recipe(), launch: .shell("pnpm dev"), holder: .init(boardID: boardA, token: "i1"))
        let b = try supervisor.acquire(recipe(path: "/storybook"), launch: .shell("pnpm dev"), holder: .init(boardID: boardB, token: "i2"))
        #expect(launcher.launches.count == 1)
        #expect(started.count == 1 && started.first?.1 == .devServer)
        #expect(a.key == b.key && a.url.port == b.url.port && b.url.path == "/storybook")
        #expect(supervisor.keys(boardID: boardB) == [b.key])
        supervisor.releaseAll(boardID: boardA)
        #expect(launcher.units[0].isAlive)
        #expect(forgotten.isEmpty)
        supervisor.release(.init(boardID: boardB, token: "i2"))
        #expect(!launcher.units[0].isAlive)
        #expect(supervisor.key(for: .init(boardID: boardB, token: "i2")) == nil)
        #expect(forgotten == [b.key])
        #expect(supervisor.keys(boardID: boardB).isEmpty)
    }

    @Test("acquire on a key whose unit crashed launches a new unit")
    func acquireRelaunchesADeadUnit() async throws {
        let launcher = FakeServeLauncher()
        let supervisor = ServeSupervisor(launcher: launcher, probe: { _, _ in true })
        let handle = try supervisor.acquire(recipe(), launch: .shell("pnpm dev"), holder: .init(boardID: boardA, token: "1"))
        _ = await supervisor.waitUntilReady(handle.key)
        launcher.units[0].crash(1)
        await Task.yield()
        _ = try supervisor.acquire(recipe(), launch: .shell("pnpm dev"), holder: .init(boardID: boardA, token: "2"))
        #expect(launcher.launches.count == 2)
        #expect(launcher.units[1].isAlive)
    }

    @Test("a different command in the same folder is a different unit")
    func commandIsPartOfTheKey() throws {
        let launcher = FakeServeLauncher()
        let supervisor = ServeSupervisor(launcher: launcher, probe: { _, _ in true })
        _ = try supervisor.acquire(recipe("pnpm dev"), launch: .shell("pnpm dev"), holder: .init(boardID: boardA, token: "1"))
        _ = try supervisor.acquire(recipe("pnpm storybook"), launch: .shell("pnpm storybook"), holder: .init(boardID: boardA, token: "2"))
        #expect(launcher.launches.count == 2)
    }

    @Test("the port reaches the command as PORT and {port}, in shell commands and argv arguments")
    func substitutesPort() throws {
        let launcher = FakeServeLauncher()
        let supervisor = ServeSupervisor(launcher: launcher, probe: { _, _ in true })
        let handle = try supervisor.acquire(recipe("vite --port {port}"), launch: .shell("vite --port {port}"),
                                            holder: .init(boardID: boardA, token: "1"))
        guard case let .shell(command) = launcher.launches[0].0 else { Issue.record("not shell"); return }
        #expect(command == "vite --port \(handle.url.port!)")
        let h2 = try supervisor.acquire(
            ResolvedServeRecipe(kind: .code, command: nil, folder: folder, portHint: nil, readyPath: "/", title: "px0"),
            launch: .argv(executable: URL(fileURLWithPath: "/bin/px0"), arguments: ["-port", "{port}"]),
            holder: .init(boardID: boardA, token: "px0"))
        #expect(launcher.launches[1].0 == .argv(executable: URL(fileURLWithPath: "/bin/px0"),
                                                arguments: ["-port", "\(h2.url.port!)"]))
    }

    @Test("a log line naming another loopback host and port moves the URL to it")
    func logURLOverridesAssignedPort() async throws {
        let launcher = FakeServeLauncher()
        let supervisor = ServeSupervisor(launcher: launcher, probe: { _, _ in true })
        var moved: URL?
        supervisor.onURLChange = { _, url in moved = url }
        let handle = try supervisor.acquire(recipe(), launch: .shell("pnpm dev"), holder: .init(boardID: boardA, token: "1"))
        let other = handle.url.port! == 5174 ? 5175 : 5174
        launcher.units[0].log.append(Data("  Local:   http://localhost:\(other)/\n".utf8))
        for _ in 0..<20 where moved == nil { try await Task.sleep(nanoseconds: 50_000_000) }   // up to 1 s
        #expect(moved?.port == other)
        #expect(moved?.host == "localhost", "a localhost log URL keeps its host (C19)")
        #expect(moved?.path == "/" || moved?.path == "", "onURLChange carries the base URL (C8)")
        #expect(supervisor.url(handle.key)?.port == other)
    }

    @Test("a unit that exits while held is crashed and is not restarted; Restart starts it again")
    func crashIsVisibleAndManual() async throws {
        let launcher = FakeServeLauncher()
        let supervisor = ServeSupervisor(launcher: launcher, probe: { _, _ in true })
        let handle = try supervisor.acquire(recipe(), launch: .shell("pnpm dev"), holder: .init(boardID: boardA, token: "1"))
        _ = await supervisor.waitUntilReady(handle.key)
        launcher.units[0].crash(1)
        await Task.yield()
        #expect(supervisor.status(handle.key) == .crashed(exitCode: 1))
        #expect(launcher.launches.count == 1)
        try supervisor.restart(handle.key)
        #expect(launcher.launches.count == 2)
    }

    @Test("Stop stops the unit for every holder and keeps the holders")
    func stopKeepsHolders() throws {
        let launcher = FakeServeLauncher()
        let supervisor = ServeSupervisor(launcher: launcher, probe: { _, _ in true })
        let h1 = ServeHolder(boardID: boardA, token: "1"), h2 = ServeHolder(boardID: boardB, token: "2")
        let handle = try supervisor.acquire(recipe(), launch: .shell("pnpm dev"), holder: h1)
        _ = try supervisor.acquire(recipe(), launch: .shell("pnpm dev"), holder: h2)
        supervisor.stop(handle.key)
        #expect(!launcher.units[0].isAlive)
        #expect(supervisor.status(handle.key) == .stopped)
        #expect(supervisor.holders(handle.key) == [h1, h2])
    }

    @Test("a probe that never answers ends as notReady with the unit still alive")
    func timeoutIsNotReady() async throws {
        var policy = ServePolicy(); policy.readyTimeout[.devServer] = 0.2
        let launcher = FakeServeLauncher()
        let supervisor = ServeSupervisor(policy: policy, launcher: launcher, probe: { _, _ in false })
        let handle = try supervisor.acquire(recipe(), launch: .shell("pnpm dev"), holder: .init(boardID: boardA, token: "1"))
        #expect(await supervisor.waitUntilReady(handle.key) == false)
        #expect(supervisor.status(handle.key) == .notReady)
        #expect(launcher.units[0].isAlive)
    }

    @Test("readiness checks the launching recipe's path rather than the origin root")
    func readinessUsesRecipePath() async throws {
        var policy = ServePolicy()
        policy.readyTimeout[.devServer] = 0.1
        policy.pollInterval = 0.01
        let supervisor = ServeSupervisor(policy: policy, launcher: FakeServeLauncher(), probe: { url, _ in
            url.path == "/health"
        })
        let handle = try supervisor.acquire(recipe(path: "/health"), launch: .shell("pnpm dev"),
                                            holder: .init(boardID: boardA, token: "health"))
        #expect(await supervisor.waitUntilReady(handle.key))
    }

    @Test("stopAll stops every unit")
    func stopAllStopsEverything() throws {
        let launcher = FakeServeLauncher()
        let supervisor = ServeSupervisor(launcher: launcher, probe: { _, _ in true })
        _ = try supervisor.acquire(recipe("a"), launch: .shell("a"), holder: .init(boardID: boardA, token: "1"))
        _ = try supervisor.acquire(recipe("b"), launch: .shell("b"), holder: .init(boardID: boardB, token: "2"))
        supervisor.stopAll()
        #expect(launcher.units.allSatisfy { !$0.isAlive })
    }
}

extension ProcessGlobalStateTests {
@Suite("Serve supervisor, real units")
@MainActor
struct ServeSupervisorIntegrationTests {
    @Test("a mockup recipe serves its folder and is ready through the real probe")
    func mockupEndToEnd() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("mock-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try Data("<p>hi</p>".utf8).write(to: root.appendingPathComponent("index.html"))
        let supervisor = ServeSupervisor()
        let recipe = ResolvedServeRecipe(kind: .mockup, command: nil, folder: root.path, portHint: nil, readyPath: "/", title: "Mock")
        let handle = try supervisor.acquire(recipe, launch: .staticRoot(root), holder: .init(boardID: UUID(), token: "m"))
        #expect(await supervisor.waitUntilReady(handle.key))
        supervisor.stopAll()
    }
}
}
