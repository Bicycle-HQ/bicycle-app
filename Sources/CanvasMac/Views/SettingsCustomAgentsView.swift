import AppKit
import Base
import Runtime
import Work
import Foundation
import SwiftUI

/// The person adds any coding agent, over ACP or as a plain command line. A new agent
/// is read-only until "Allow file edits" is on.
struct CustomAgentsSection: View {
    @State private var agents = CustomAgents.current.value
    @State private var adding = false
    @State private var tests: [String: AgentTest] = [:]

    var body: some View {
        SettingsSection(title: "Agents",
                        subtitle: "The agents Bicycle can hand work to. Add any agent that speaks the Agent Client "
                            + "Protocol, or any command line that answers a prompt.") {
            ForEach(HarnessRegistry.builtIn.ids, id: \.self) { id in
                row(name: id.displayName, detail: "Built in",
                    installed: HarnessRegistry.builtIn.adapter(for: id)?.executablePath() != nil)
            }
            ForEach(agents, id: \.slug) { agent in
                VStack(alignment: .leading, spacing: Space.xs) {
                    row(name: agent.name, detail: agent.kind == .acp ? "Agent Client Protocol" : "Command line",
                        installed: CustomAgentStore.executable(agent.command) != nil)
                    HStack(spacing: Space.md) {
                        Toggle("Allow file edits", isOn: Binding(
                            get: { agent.editsAllowed },
                            set: { allowed in
                                var changed = agent
                                changed.editsAllowed = allowed
                                save(changed)
                            }))
                        .toggleStyle(.switch)
                        Button("Test") { test(agent) }
                            .disabled(tests[agent.slug] == .running)
                        Button("Remove", role: .destructive) {
                            try? CustomAgentStore.remove(agent)
                            agents = CustomAgents.current.value
                        }
                    }
                    if let result = tests[agent.slug] { Consequence(result.line, warns: result.failed) }
                }
            }
            Button("Add agent…") { adding = true }
            Consequence("Say “use <name>” to send a task to an added agent. A new agent can read files but "
                        + "not change them until you allow file edits.")
        }
        .sheet(isPresented: $adding) {
            AddCustomAgentSheet { agent in
                save(agent)
                adding = false
                test(agent)
            } onCancel: { adding = false }
        }
    }

    private func row(name: String, detail: String, installed: Bool) -> some View {
        HStack {
            Text(name).font(Typography.body)
            Text(detail).font(Typography.label).foregroundStyle(.secondary)
            Spacer()
            if !installed {
                Text("Not found on this Mac").font(Typography.label).foregroundStyle(Palette.warning)
            }
        }
    }

    private func save(_ agent: CustomAgent) {
        do {
            try CustomAgentStore.save(agent)
        } catch {
            tests[agent.slug] = .failed("Bicycle could not save \(agent.name): \(error.localizedDescription)")
        }
        agents = CustomAgents.current.value
    }

    private func test(_ agent: CustomAgent) {
        tests[agent.slug] = .running
        Task {
            let result = await AgentTest.run(agent)
            tests[agent.slug] = result
            agents = CustomAgents.current.value
        }
    }
}

/// One tiny read-only brief through the same path a real dispatch takes.
enum AgentTest: Equatable {
    case running
    case passed(String)
    case failed(String)

    var failed: Bool { if case .failed = self { true } else { false } }

    var line: String {
        switch self {
        case .running: "Testing…"
        case let .passed(line), let .failed(line): line
        }
    }

    nonisolated static func run(_ agent: CustomAgent) async -> AgentTest {
        let adapter = HarnessRegistry.current.adapter(for: agent.id)
        guard let adapter else { return .failed("Bicycle could not load \(agent.name).") }
        guard adapter.executablePath() != nil else {
            return .failed("Bicycle could not find “\(agent.command)”. Choose the program with its full path.")
        }
        let folder = SupportDirectories.defaultWorkspaceDirectory
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var request = LookupRequest(runID: UUID(), brief: "Reply with OK.", cwd: folder.path,
                                    parentSessionID: nil, verb: agent.id)
        request.readOnly = true
        let settings = HarnessRunSettings(governance: adapter.readOnlyGovernance)
        let result = await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(returning: adapter.run(request, settings: settings, cancellation: nil,
                                                           permissionHandler: nil, onActivity: nil, onRawEvent: nil))
            }
        }
        switch result {
        case let .success(answer):
            let resume = CustomAgents.agent(for: agent.id)?.loadSession == true ? " It can pick up where it left off." : ""
            return .passed("\(agent.name) started and answered: “\(answer.spoken)”.\(resume)")
        case let .failure(failure):
            return .failed("\(agent.name) did not answer: \(failure.spokenReason).")
        }
    }
}

struct AddCustomAgentSheet: View {
    let onAdd: (CustomAgent) -> Void
    let onCancel: () -> Void

    @State private var name = ""
    @State private var command = ""
    @State private var kind = CustomAgent.Kind.acp
    @State private var args = ""
    @State private var jsonLines = false
    @State private var textPath = ""
    @State private var readOnlyArgs = ""
    @State private var editsAllowed = false

    var body: some View {
        VStack(alignment: .leading, spacing: Space.xl) {
            Text("Add an agent").font(Typography.paneTitle)
            SettingItem(label: "Name") {
                TextField("Gemini", text: $name).textFieldStyle(.roundedBorder)
            }
            SettingItem(label: "Program") {
                HStack {
                    TextField("gemini, or a full path", text: $command).textFieldStyle(.roundedBorder)
                    Button("Choose…", action: choose)
                }
            }
            SettingItem(label: "How Bicycle talks to it") {
                Picker("How Bicycle talks to it", selection: $kind) {
                    Text("Agent Client Protocol").tag(CustomAgent.Kind.acp)
                    Text("Command line").tag(CustomAgent.Kind.cli)
                }
                .labelsHidden()
                .pickerStyle(.segmented)
            }
            SettingItem(label: "Arguments") {
                TextField(kind == .acp ? "--experimental-acp" : "-p {prompt}", text: $args)
                    .textFieldStyle(.roundedBorder)
                Consequence(kind == .acp
                            ? "Whatever starts the agent in its Agent Client Protocol mode."
                            : "Bicycle fills in {prompt}, {model} and {cwd}. Without {prompt}, the prompt goes last.")
            }
            if kind == .cli {
                Toggle("It prints one JSON object per line", isOn: $jsonLines)
                if jsonLines {
                    SettingItem(label: "Where the answer is in each line") {
                        TextField("result", text: $textPath).textFieldStyle(.roundedBorder)
                    }
                }
                SettingItem(label: "Arguments that keep it from changing files") {
                    TextField("--read-only", text: $readOnlyArgs).textFieldStyle(.roundedBorder)
                    Consequence("Added to every run until you allow file edits.")
                }
            }
            Toggle("Allow file edits", isOn: $editsAllowed)
            Consequence(editsAllowed
                        ? "The agent may change files in the folder it works in."
                        : "The agent can read files but not change them.")
            HStack {
                Spacer()
                Button("Cancel", action: onCancel).keyboardShortcut(.cancelAction)
                Button("Add and test") { onAdd(agent) }
                    .keyboardShortcut(.defaultAction)
                    .disabled(name.trimmingCharacters(in: .whitespaces).isEmpty
                              || command.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
        .padding(Space.xxl)
        .frame(width: 460)
    }

    private var agent: CustomAgent {
        let name = name.trimmingCharacters(in: .whitespaces)
        return CustomAgent(slug: CustomAgentStore.newSlug(for: name), kind: kind, name: name,
                           command: command.trimmingCharacters(in: .whitespaces), args: Self.words(args),
                           output: kind == .cli ? (jsonLines ? .jsonLines : .text) : nil,
                           textPath: jsonLines && !textPath.isEmpty ? textPath : nil,
                           readOnlyArgs: kind == .cli && !readOnlyArgs.isEmpty ? Self.words(readOnlyArgs) : nil,
                           editsAllowed: editsAllowed)
    }

    /// Split on spaces; a quoted part stays whole.
    static func words(_ line: String) -> [String] {
        var words: [String] = []
        var current = ""
        var quote: Character?
        for character in line {
            if let open = quote {
                if character == open { quote = nil } else { current.append(character) }
            } else if character == "\"" || character == "'" {
                quote = character
            } else if character == " " {
                if !current.isEmpty { words.append(current); current = "" }
            } else {
                current.append(character)
            }
        }
        if !current.isEmpty { words.append(current) }
        return words
    }

    private func choose() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.directoryURL = URL(fileURLWithPath: "/opt/homebrew/bin")
        if panel.runModal() == .OK, let url = panel.url {
            command = url.path
            if name.isEmpty { name = url.lastPathComponent.capitalized }
        }
    }
}
