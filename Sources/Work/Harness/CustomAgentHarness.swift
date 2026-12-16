import Base
import Runtime
import KnowledgeBase
import Foundation

/// What every agent the person added shares, whatever it speaks.
public protocol CustomAgentHarness: HarnessAdapter {
    var agent: CustomAgent { get }
}

extension CustomAgentHarness {
    public var id: HarnessID { agent.id }
    public var displayName: String { agent.name }
    public var departureSentence: String? { HarnessRoster.current.departureSentence(for: id) }
    public var readOnlyGovernance: String? { ExternalHarnessRunner.readOnlyGovernance }
    public func executablePath() -> String? { CustomAgentStore.executable(agent.command) }
    public func reasoningEfforts(model: String?) -> [ReasoningEffort] { [.modelDefault] }
    public func compatibleEffort(_ effort: ReasoningEffort, model: String) -> ReasoningEffort { .modelDefault }
    public func defaultModel(in settings: VoiceTuningSettings) -> String { agent.models?.first ?? "default" }

    /// A custom agent changes no files until the person allows it in Settings.
    func readOnly(_ settings: HarnessRunSettings) -> Bool {
        !agent.editsAllowed || settings.governance == ExternalHarnessRunner.readOnlyGovernance
    }

    func recorder(_ request: LookupRequest, binary: String, args: [String], prompt: String,
                  settings: HarnessRunSettings) -> AgentRunRecorder {
        AgentRunRecorder(runID: request.runID, harness: id.rawValue, binary: binary, args: args, prompt: prompt,
                         model: settings.model, effort: nil, governance: readOnly(settings) ? "read-only" : "edits",
                         mcpServers: [], authMode: nil)
    }
}

/// The agent files in `~/.canvas-mac/agents`, one JSON file per agent. Loading publishes them to
/// `CustomAgents.current`, which every list of agents reads.
public enum CustomAgentStore {
    public static var folder: URL {
        SupportDirectories.supportDirectory.appendingPathComponent("agents", isDirectory: true)
    }

    @discardableResult
    public static func reload() -> [CustomAgent] {
        let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        let agents = files.filter { $0.pathExtension == "json" }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
            .compactMap { url -> CustomAgent? in
                guard let data = try? Data(contentsOf: url) else { return nil }
                do {
                    var agent = try JSONDecoder().decode(CustomAgent.self, from: data)
                    agent.slug = CustomAgent.slug(for: url.deletingPathExtension().lastPathComponent)
                    return agent.slug.isEmpty ? nil : agent
                } catch {
                    Trace.line("custom agent skipped file=\(url.lastPathComponent) error=\(error)")
                    return nil
                }
            }
        CustomAgents.current.set(agents)
        RouteLaunchCheck.forgetCached()
        return agents
    }

    public static func save(_ agent: CustomAgent) throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        try encoder.encode(agent).write(to: file(agent.slug), options: .atomic)
        reload()
    }

    public static func remove(_ agent: CustomAgent) throws {
        try FileManager.default.removeItem(at: file(agent.slug))
        reload()
    }

    /// A free slug for a new agent's name: "Gemini" twice is `gemini` then `gemini-2`.
    public static func newSlug(for name: String) -> String {
        let base = CustomAgent.slug(for: name).isEmpty ? "agent" : CustomAgent.slug(for: name)
        let taken = Set(CustomAgents.current.value.map(\.slug))
        var slug = base
        var n = 2
        while taken.contains(slug) { slug = "\(base)-\(n)"; n += 1 }
        return slug
    }

    /// A path, or a name looked up on the login shell's PATH.
    public static func executable(_ command: String) -> String? {
        let command = (command as NSString).expandingTildeInPath
        if command.contains("/") { return FileManager.default.isExecutableFile(atPath: command) ? command : nil }
        return LoginShellPath.find(command)
    }

    /// The ACP agent's own answer to `initialize`, kept so resume is offered only when it works.
    static func noteLoadSession(_ advertised: Bool, slug: String) {
        guard var agent = CustomAgents.current.value.first(where: { $0.slug == slug }),
              agent.loadSession != advertised else { return }
        agent.loadSession = advertised
        try? save(agent)
    }

    private static func file(_ slug: String) -> URL {
        folder.appendingPathComponent(slug + ".json")
    }
}
