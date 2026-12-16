import Foundation
import Base
import Runtime
import Stage

/// The agent never runs a server: it returns a recipe, which Canvas checks, asks consent for, and serves. Raw agent preview URLs are refused.
@MainActor
public final class PreviewHandoffDriver {

    public enum Outcome: Equatable, Sendable {
        /// Private authoring work must never change the person's board.
        case ignored
        case registered(islandID: String)
        /// The same completion or folder+command updates its existing island instead of adding a second.
        case updated(islandID: String)
        /// The answer remains useful, but its preview was refused.
        case rejected(String)
        case unavailable(String)
        /// Nothing runs until the person approves this command for this folder.
        case needsConsent(command: String, folder: String)

        public var showsIsland: Bool {
            switch self {
            case .registered, .updated: true
            case .ignored, .rejected, .unavailable, .needsConsent: false
            }
        }
    }

    private struct Prepared {
        let boardID: UUID
        let coordinator: BoardCanvasCoordinator
        let recipe: ServeRecipe
        let resolved: ResolvedServeRecipe
        /// The run's folder, or Canvas's slide workspace for a deck there.
        let projectRoot: String
    }

    private enum Preparation {
        case ready(Prepared)
        case done(Outcome)
    }

    public enum CanvasDeck: Sendable, Equatable {
        case ready
        /// Islands are placed and show the setup, which starts them when it finishes.
        case installing
    }

    /// Canvas's own deck command runs without asking. Nil for other folders. Set by the app.
    public var canvasDeck: (@MainActor (_ folder: String) -> CanvasDeck?)?
    /// Set by the app.
    public var prepareCanvasDeck: (@MainActor () -> Void)?

    private let registry: CanvasCoordinatorRegistry
    private let supervisor: ServeSupervisor
    private let approvals: CommandApprovals
    private let trace: @Sendable (String) -> Void

    public init(registry: CanvasCoordinatorRegistry, supervisor: ServeSupervisor,
                approvals: CommandApprovals,
                trace: @escaping @Sendable (String) -> Void = { Trace.line($0) }) {
        self.registry = registry
        self.supervisor = supervisor
        self.approvals = approvals
        self.trace = trace
        supervisor.onURLChange = { [weak self] key, url in self?.unitMoved(key, to: url) }
    }

    /// Identities come from `run` only (id, cwd, scope), never from the model payload.
    @discardableResult
    public func handoff(_ answer: LookupAnswer, from run: WorkRun) -> Outcome {
        let began = Date()
        var kind: String?
        let outcome: Outcome
        switch prepare(answer, from: run) {
        case let .done(done):
            outcome = done
        case let .ready(prepared):
            kind = String(describing: prepared.resolved.kind)
            outcome = consentNeeded(prepared.resolved) ?? place(prepared, from: run)
        }
        traceOutcome(outcome, answer: answer, run: run, kind: kind, began: began)
        return outcome
    }

    private func traceOutcome(_ outcome: Outcome, answer: LookupAnswer, run: WorkRun, kind: String?, began: Date) {
        var attributes: [String: ProductEventValue] = ["canvas.task_id": .string(run.id.uuidString.lowercased())]
        if let kind { attributes["canvas.preview.recipe_kind"] = .string(kind) }
        switch outcome {
        case .ignored:
            attributes["canvas.preview.outcome"] = .string("ignored")
            let answered = if case .answered = run.state { true } else { false }
            attributes["canvas.preview.ignored_reason"] = .string(
                run.purpose != .person ? "not_person" : !answered ? "not_answered" : "no_recipe_or_preview")
        case .registered, .updated:
            attributes["canvas.preview.outcome"] = .string("served")
        case let .rejected(message):
            attributes["canvas.preview.outcome"] = .string("refused")
            attributes["canvas.preview.refusal_reason"] = .string(String(message.prefix(300)))
        case let .unavailable(message):
            attributes["canvas.preview.outcome"] = .string("unavailable")
            attributes["canvas.preview.refusal_reason"] = .string(String(message.prefix(300)))
        case .needsConsent:
            attributes["canvas.preview.outcome"] = .string("needs_consent")
        }
        TurnTracing.record(TurnTracing.turn(ofRun: run.id), "turn.preview", key: "turn.preview.\(run.id)",
                           start: began, attributes: attributes)
    }

    @discardableResult
    public func handoffApproved(_ answer: LookupAnswer, from run: WorkRun) -> Outcome {
        let began = Date()
        switch prepare(answer, from: run) {
        case let .done(outcome):
            traceOutcome(outcome, answer: answer, run: run, kind: nil, began: began)
            return outcome
        case let .ready(prepared):
            approvals.approve(prepared.resolved.key)
            let outcome = place(prepared, from: run)
            traceOutcome(outcome, answer: answer, run: run, kind: String(describing: prepared.resolved.kind),
                         began: began)
            return outcome
        }
    }

    /// After relaunch: same checks and consent as `handoff`, then repoints the island.
    @discardableResult
    public func start(islandID: String, boardID: UUID) -> Outcome {
        switch prepareStart(islandID: islandID, boardID: boardID) {
        case let .done(outcome):
            return outcome
        case let .ready(prepared):
            if let ask = consentNeeded(prepared.resolved) { return ask }
            return restart(islandID, prepared)
        }
    }

    @discardableResult
    public func startApproved(islandID: String, boardID: UUID) -> Outcome {
        switch prepareStart(islandID: islandID, boardID: boardID) {
        case let .done(outcome):
            return outcome
        case let .ready(prepared):
            approvals.approve(prepared.resolved.key)
            return restart(islandID, prepared)
        }
    }

    // MARK: - Checks

    private func prepare(_ answer: LookupAnswer, from run: WorkRun) -> Preparation {
        guard run.purpose == .person, case .answered = run.state,
              answer.recipe != nil || answer.preview != nil else { return .done(.ignored) }
        guard case let .board(boardID, _) = run.scope else {
            return .done(unavailable("preview not shown — run \(run.id.uuidString.lowercased()) has no board"))
        }
        guard let coordinator = registry.coordinator(for: boardID) else {
            return .done(unavailable("preview not shown — board \(boardID.uuidString.lowercased()) is unavailable"))
        }
        guard let recipe = answer.recipe else {
            // The agent started a server itself; Canvas does not show it.
            return .done(rejected("The agent started its own server. Ask again and Bicycle will run it."))
        }
        return resolve(recipe, projectRoot: run.cwd, boardID: boardID, coordinator: coordinator)
    }

    private func prepareStart(islandID: String, boardID: UUID) -> Preparation {
        guard let coordinator = registry.coordinator(for: boardID) else {
            return .done(unavailable("preview not started — board \(boardID.uuidString.lowercased()) is unavailable"))
        }
        guard let descriptor = coordinator.previewDescriptor(for: islandID),
              let recipe = descriptor.recipe, let projectPath = descriptor.projectPath else {
            return .done(.ignored)
        }
        return resolve(recipe, projectRoot: projectPath, boardID: boardID, coordinator: coordinator)
    }

    /// Only Canvas starts px0, so a `code` recipe is refused; mockups must sit in `design/mockups/`.
    private func resolve(_ agentRecipe: ServeRecipe, projectRoot: String, boardID: UUID,
                         coordinator: BoardCanvasCoordinator) -> Preparation {
        var recipe = agentRecipe
        // Any run may make a deck in Canvas's slide workspace.
        var projectRoot = projectRoot
        if recipe.kind == .openSlide, recipe.cwd.hasPrefix("/") {
            let workspace = SlidesWorkspace.shared.folder.resolvingSymlinksInPath().standardizedFileURL.path
            let folder = URL(fileURLWithPath: recipe.cwd).resolvingSymlinksInPath().standardizedFileURL.path
            if folder == workspace || folder.hasPrefix(workspace + "/") { projectRoot = workspace }
        }
        if recipe.kind == .code {
            return .done(rejected("Bicycle opens code views itself; an agent cannot ask for one."))
        }
        do {
            if recipe.kind == .openSlide, recipe.command == nil {
                let folder = try recipe.resolved(projectRoot: projectRoot).folder
                guard let deck = Self.deck(at: folder, within: projectRoot) else {
                    return .done(rejected("No open-slide deck in \(folder)"))
                }
                recipe.command = deck.devCommand
                // One server for every deck in the workspace.
                if deck.folder.path != folder {
                    recipe.cwd = deck.folder.path
                    if recipe.readyPath == "/" { recipe.readyPath = "/s/" + URL(fileURLWithPath: folder).lastPathComponent }
                }
            }
            let resolved = try recipe.resolved(projectRoot: projectRoot)
            if recipe.kind == .mockup {
                let root = URL(fileURLWithPath: projectRoot).resolvingSymlinksInPath().standardizedFileURL.path
                let mockups = (root.hasSuffix("/") ? root : root + "/") + "design/mockups/"
                guard resolved.folder.hasPrefix(mockups) else {
                    return .done(rejected("A mockup must be in design/mockups/ in the project."))
                }
            }
            return .ready(Prepared(boardID: boardID, coordinator: coordinator, recipe: recipe, resolved: resolved,
                                   projectRoot: projectRoot))
        } catch {
            return .done(rejected("preview rejected — the serve recipe is not valid (\(error))"))
        }
    }

    /// The nearest open-slide workspace at or above `folder`, up to the project root.
    static func deck(at folder: String, within projectRoot: String) -> OpenSlideProject? {
        let root = URL(fileURLWithPath: projectRoot).resolvingSymlinksInPath().standardizedFileURL.path
        var candidate = URL(fileURLWithPath: folder)
        while true {
            if let deck = OpenSlideProject.detect(folder: candidate) { return deck }
            guard candidate.path != root, candidate.path.hasPrefix(root), candidate.pathComponents.count > 1 else {
                return nil
            }
            candidate.deleteLastPathComponent()
        }
    }

    /// Mockups and Canvas's own deck workspace need no consent.
    private func consentNeeded(_ resolved: ResolvedServeRecipe) -> Outcome? {
        guard resolved.kind == .devServer || resolved.kind == .openSlide,
              canvasDeck?(resolved.folder) == nil,
              !approvals.isApproved(resolved.key) else { return nil }
        trace("preview waits for consent: \(resolved.key)")
        return .needsConsent(command: resolved.key.command, folder: resolved.folder)
    }

    // MARK: - Starting

    private func place(_ prepared: Prepared, from run: WorkRun) -> Outcome {
        let coordinator = prepared.coordinator
        let taskID = run.id.uuidString.lowercased()
        // A later run with the same folder+command shares the unit and so the island.
        let existing = coordinator.preview(forTaskID: taskID)
            ?? coordinator.preview(forRecipeKey: prepared.resolved.key)
        let islandID = existing?.id ?? "preview-\(taskID)"
        if canvasDeck?(prepared.resolved.folder) == .installing {
            return placeWhileInstalling(prepared, existing: existing, taskID: taskID, from: run)
        }
        let holder = ServeHolder(boardID: prepared.boardID, token: islandID)
        let handle: ServeHandle
        do {
            // Acquire releases any other key a reused island held.
            handle = try supervisor.acquire(prepared.resolved, launch: launch(prepared.resolved), holder: holder)
        } catch {
            supervisor.release(holder)
            return unavailable("preview not started — \(error)")
        }
        do {
            if let existing {
                let viewport = coordinator.previewDescriptor(for: existing.id)?.viewport ?? .desktop
                let updated = try coordinator.updatePreview(
                    existing.id, url: handle.url.absoluteString, title: prepared.recipe.title,
                    projectPath: prepared.projectRoot, taskID: taskID, viewport: viewport, recipe: prepared.recipe,
                    author: .model
                )
                trace("preview updated island=\(updated.id) task=\(taskID)")
                return .updated(islandID: updated.id)
            }
            let registered = try coordinator.registerPreview(
                url: handle.url.absoluteString, title: prepared.recipe.title, projectPath: prepared.projectRoot,
                taskID: taskID, viewport: .desktop, recipe: prepared.recipe, author: .model
            )
            trace("preview registered island=\(registered.id) task=\(taskID)")
            return .registered(islandID: registered.id)
        } catch {
            if existing == nil { supervisor.release(holder) }
            return unavailable("preview not shown — \(error.localizedDescription)")
        }
    }

    /// The URL is a placeholder until the unit starts and repoints it.
    private func placeWhileInstalling(_ prepared: Prepared, existing: CanvasObject?, taskID: String,
                                      from run: WorkRun) -> Outcome {
        let coordinator = prepared.coordinator
        prepareCanvasDeck?()
        do {
            if let existing {
                let descriptor = coordinator.previewDescriptor(for: existing.id)
                try coordinator.updatePreview(
                    existing.id, url: descriptor?.url.absoluteString ?? Self.placeholderURL(prepared.recipe),
                    title: prepared.recipe.title, projectPath: prepared.projectRoot, taskID: taskID,
                    viewport: descriptor?.viewport ?? .desktop, recipe: prepared.recipe, author: .model)
                trace("preview updated island=\(existing.id) task=\(taskID) waiting for the deck install")
                return .updated(islandID: existing.id)
            }
            let registered = try coordinator.registerPreview(
                url: Self.placeholderURL(prepared.recipe), title: prepared.recipe.title, projectPath: prepared.projectRoot,
                taskID: taskID, viewport: .desktop, recipe: prepared.recipe, author: .model)
            trace("preview registered island=\(registered.id) task=\(taskID) waiting for the deck install")
            return .registered(islandID: registered.id)
        } catch {
            return unavailable("preview not shown — \(error.localizedDescription)")
        }
    }

    /// A preview URL must name a port.
    public static func placeholderURL(_ recipe: ServeRecipe) -> String {
        "http://127.0.0.1:5173" + recipe.readyPath
    }

    private func restart(_ islandID: String, _ prepared: Prepared) -> Outcome {
        if canvasDeck?(prepared.resolved.folder) == .installing {
            prepareCanvasDeck?()
            trace("preview island=\(islandID) waits for the deck install")
            return .updated(islandID: islandID)
        }
        let holder = ServeHolder(boardID: prepared.boardID, token: islandID)
        do {
            let handle = try supervisor.acquire(prepared.resolved, launch: launch(prepared.resolved), holder: holder)
            try repoint(islandID, on: prepared.coordinator, to: handle.url)
            trace("preview started island=\(islandID) key=\(handle.key)")
            return .updated(islandID: islandID)
        } catch {
            supervisor.release(holder)
            return unavailable("preview not started — \(error)")
        }
    }

    /// Canvas's own workspace serves `npm run dev` on its recorded node and npm.
    private func launch(_ resolved: ResolvedServeRecipe) -> ServeLaunch {
        if resolved.kind == .mockup { return .staticRoot(URL(fileURLWithPath: resolved.folder)) }
        if resolved.kind == .openSlide,
           resolved.command?.trimmingCharacters(in: .whitespacesAndNewlines) == "npm run dev",
           let node = SlidesNode.recorded(in: URL(fileURLWithPath: resolved.folder)) {
            return node.npmLaunch(["run", "dev"])
        }
        return .shell(resolved.command ?? "")
    }

    // MARK: - A unit's URL moved

    /// Every island on the unit moves, each keeping its own ready path.
    private func unitMoved(_ key: ServeKey, to base: URL) {
        guard var origin = URLComponents(url: base, resolvingAgainstBaseURL: false) else { return }
        // The host is left as parsed so an IPv6 host keeps its brackets.
        origin.percentEncodedPath = ""
        origin.percentEncodedQuery = nil
        origin.percentEncodedFragment = nil
        guard let root = origin.string else { return }
        for holder in supervisor.holders(key) {
            guard let coordinator = registry.coordinator(for: holder.boardID),
                  let descriptor = coordinator.previewDescriptor(for: holder.token),
                  let url = URL(string: root + (descriptor.recipe?.readyPath ?? "/")) else { continue }
            do {
                try repoint(holder.token, on: coordinator, to: url)
                trace("preview moved island=\(holder.token) url=\(url.absoluteString)")
            } catch {
                trace("preview not moved island=\(holder.token) — \(error)")
            }
        }
    }

    private func repoint(_ islandID: String, on coordinator: BoardCanvasCoordinator, to url: URL) throws {
        guard let descriptor = coordinator.previewDescriptor(for: islandID) else {
            throw PreviewCoordinatorError.previewNotFound(islandID)
        }
        try coordinator.updatePreview(
            islandID, url: url.absoluteString, title: descriptor.title, projectPath: descriptor.projectPath,
            taskID: descriptor.taskID, viewport: descriptor.viewport, recipe: descriptor.recipe, author: .model
        )
    }

    // MARK: - Outcomes

    private func rejected(_ message: String) -> Outcome {
        trace("preview rejected — \(message)")
        return .rejected(message)
    }

    private func unavailable(_ message: String) -> Outcome {
        trace(message)
        return .unavailable(message)
    }
}
