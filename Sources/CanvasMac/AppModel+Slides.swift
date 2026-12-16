import AppKit
import Base
import Foundation
import Runtime
import Stage
import CanvasAssembly
import Work

// Decks live in ~/.canvas-mac/Slides unless a deck island is the subject.

extension AppModel {

    func installSlides() {
        manager.slidesRouter = { [weak self] request in self?.routeSlides(request) }
        slidesSetup.onNeedsNode = { [weak self] _ in
            guard let self else { return }
            Task { await self.voice.speakNotice(SlidesSetup.needsNodeLine, urgency: .waitForPause) }
        }
    }

    /// Routed by facts, never words.
    func routeSlides(_ request: SlidesRouteRequest) -> SlidesRoute? {
        guard let boardID = request.boardID, let coordinator = canvasRegistry.coordinator(for: boardID) else {
            return nil
        }
        for case let id? in [request.subjectIslandID, request.originIslandID] {
            guard let folder = deckFolder(islandID: id, on: coordinator) else { continue }
            Trace.line("slides route anchored island=\(id) folder=\(folder)")
            return slidesRoute(folder: folder)
        }
        if let id = coordinator.canvas.islandInViewID, let folder = deckFolder(islandID: id, on: coordinator) {
            Trace.line("slides route in view island=\(id) folder=\(folder)")
            return slidesRoute(folder: folder)
        }
        return nil
    }

    func slidesRoute(folder: String) -> SlidesRoute {
        SlidesRoute(folder: folder, canvasOwned: SlidesSetup.same(folder, slidesSetup.workspace.folder.path))
    }

    private func deckFolder(islandID: String, on coordinator: BoardCanvasCoordinator) -> String? {
        coordinator.previewDescriptor(for: islandID).flatMap(deckFolder)
    }

    func deckFolder(_ descriptor: PreviewDescriptor) -> String? {
        guard let recipe = descriptor.recipe, recipe.kind == .openSlide,
              let projectPath = descriptor.projectPath,
              let resolved = try? recipe.resolved(projectRoot: projectPath) else { return nil }
        return resolved.folder
    }

    // MARK: - Island controls by voice

    func deckButtons(folder: String) -> [Decide.ServeControl] {
        var buttons: [Decide.ServeControl] = []
        switch slidesSetup.waitingState(folder: folder) {
        case .failed: buttons = [.retry]
        case .needsNode: buttons = [.downloadNode, .retry]
        default: break
        }
        if slideApplies[SlidesSetup.key(folder)] != nil { buttons.append(.applyComments) }
        return buttons
    }

    @discardableResult
    func applySlideComments(folder: String) -> Bool {
        guard let apply = slideApplies.removeValue(forKey: SlidesSetup.key(folder)) else { return false }
        Trace.line("slides comments applied deck=\(folder)")
        apply()
        return true
    }

    /// Pages and present repoint the island within its own origin; nothing runs inside the page.
    func controlDeck(boardID: UUID, control: Decide.ServeControl, islandID: String,
                     descriptor: PreviewDescriptor) -> Decide.ServeOutcome {
        guard let folder = deckFolder(descriptor) else {
            Trace.line("deck control island=\(islandID) control=\(control.rawValue) not run reason=not a deck")
            return .failed
        }
        Trace.line("deck control island=\(islandID) control=\(control.rawValue) url=\(descriptor.url.absoluteString)")
        switch control {
        case .retry:
            slidesSetup.retry()
            return .done
        case .downloadNode:
            NSWorkspace.shared.open(SlidesSetup.nodeDownloadURL)
            return .done
        case .applyComments:
            return applySlideComments(folder: folder) ? .done : .failed
        case .page, .next, .previous, .present, .exitPresent:
            guard let coordinator = canvasRegistry.coordinator(for: boardID),
                  let url = Self.deckURL(descriptor.url, control: control, readyPath: descriptor.recipe?.readyPath,
                                         pages: Self.deckPages(folder: folder)) else { return .failed }
            do {
                try coordinator.updatePreview(islandID, url: url.absoluteString, title: descriptor.title,
                                              projectPath: descriptor.projectPath, taskID: descriptor.taskID,
                                              viewport: descriptor.viewport, recipe: descriptor.recipe,
                                              author: .model)
                Trace.line("deck control island=\(islandID) moved to \(url.absoluteString)")
                return .done
            } catch {
                Trace.line("deck control island=\(islandID) not moved — \(error)")
                return .failed
            }
        case .start, .restart, .stop:
            return .failed
        }
    }

    static func deckPages(folder: String) -> (deck: String, pages: Int)? {
        let file = URL(fileURLWithPath: folder).appendingPathComponent("node_modules/.open-slide/current.json")
        guard let data = try? Data(contentsOf: file),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let deck = object["slideId"] as? String, let pages = object["totalPages"] as? Int else { return nil }
        return (deck, pages)
    }

    static func deckURL(_ current: URL, control: Decide.ServeControl, readyPath: String?,
                        pages: (deck: String, pages: Int)?) -> URL? {
        guard var components = URLComponents(url: current, resolvingAgainstBaseURL: false) else { return nil }
        func deckID(_ path: String) -> String? {
            let parts = path.split(separator: "/").map(String.init)
            guard parts.count >= 2, parts[0] == "s" else { return nil }
            return parts[1]
        }
        guard let deck = deckID(components.path) ?? readyPath.flatMap(deckID) ?? pages?.deck else { return nil }
        let presenting = components.path.hasSuffix("/preview")
        let page = components.queryItems?.first { $0.name == "p" }?.value.flatMap(Int.init) ?? 1
        var next: Int
        var present = presenting
        switch control {
        case let .page(number): next = number
        case .next: next = page + 1
        case .previous: next = page - 1
        case .present: next = page; present = true
        case .exitPresent: next = page; present = false
        default: return nil
        }
        if let pages, pages.deck == deck, pages.pages > 0 { next = min(next, pages.pages) }
        next = max(1, next)
        components.path = "/s/\(deck)" + (present ? "/preview" : "")
        components.queryItems = [URLQueryItem(name: "p", value: String(next))]
        return components.url
    }
}
