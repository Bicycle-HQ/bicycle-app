import AssemblyCore
import Base
import Foundation
import WebRuntime

/// Built on `start` so the skill packs it carries are registered before the first turn; events before `start` are dropped.
@MainActor
final class AssembledEngine: EngineDriving {
    nonisolated let commands: AsyncStream<CoreCommand>
    private nonisolated let output: AsyncStream<CoreCommand>.Continuation
    private let host: WebHost
    private(set) var engine: BicycleEngine?

    nonisolated init(host: WebHost) {
        self.host = host
        (commands, output) = AsyncStream<CoreCommand>.makeStream()
    }

    /// System One first, falling back to the voice model when it fails.
    static func capabilities(_ host: WebHost, flags: CapabilityFlags) -> CapabilitySet {
        CapabilitySet(models: host.models, http: host.http, sockets: host.webSockets,
                      jev: HTTPSystemOne(http: host.http), blobs: host.blobs,
                      sessions: NoSessions(),
                      // The host says `hasAgents` only once the person connected Claude.
                      agents: flags.hasAgents ? WebAgentRunner(http: host.http) : nil,
                      events: host.productEvents, hostFlags: flags)
    }

    func handle(_ event: CoreEvent) async {
        if engine == nil {
            guard case let .start(config) = event else {
                output.yield(.trace(["[core] \(event.type) before start; dropped"]))
                return
            }
            let skills = config.skillPackFiles
            let engine = CoreAssembler.make(capabilities: Self.capabilities(host, flags: config.capabilities),
                                            skills: skills, openUIPrompt: config.openUIPrompt ?? "")
            self.engine = engine
            let output = output
            Task { for await command in engine.commands { output.yield(command) } }
            output.yield(.trace(["[core] engine started packs=\(config.skillPacks.joined(separator: ",")) "
                                 + "files=\(skills.count) openUIPrompt=\(config.openUIPrompt?.count ?? 0)"]))
        }
        await engine?.handle(event)
    }
}
