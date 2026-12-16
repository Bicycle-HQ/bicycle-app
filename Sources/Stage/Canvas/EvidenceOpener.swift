import Base
import Foundation

/// One "Open code in" setting for every way code opens.
public enum CodeOpenTarget: String, CaseIterable, Sendable {
    /// A board without its own project folder opens in px0 instead.
    case sidePanel
    case px0
    /// A folder's changes have no Mac app, so they open as `px0` does.
    case macApp

    public static let storageKey = "openCodeIn"
    static let legacyKey = "openCodeCitationsOnBoard"

    public static func current(_ defaults: UserDefaults = .standard) -> CodeOpenTarget {
        migrate(defaults)
        return defaults.string(forKey: storageKey).flatMap(CodeOpenTarget.init(rawValue:)) ?? .px0
    }

    /// Old toggle stored off means the Mac's app; absent or on means px0. No-op once the key exists.
    public static func migrate(_ defaults: UserDefaults = .standard) {
        guard defaults.object(forKey: storageKey) == nil else { return }
        let choseMacApp = defaults.object(forKey: legacyKey) != nil && !defaults.bool(forKey: legacyKey)
        defaults.set((choseMacApp ? CodeOpenTarget.macApp : .px0).rawValue, forKey: storageKey)
    }
}

@MainActor
public protocol EvidenceOpenerHost: AnyObject {
    var codeOpenTarget: CodeOpenTarget { get }
    func openExternally(_ url: URL)
    func px0URL(for path: String, lines: ClosedRange<Int>?, cwd: String, boardID: UUID) async -> URL?
    /// False when the board has no side panel or the path is outside its folder.
    func openInSidePanel(boardID: UUID, path: String, lines: ClosedRange<Int>?) async -> Bool
}

/// Opens a file or a web page; never becomes a turn.
@MainActor
public final class EvidenceOpener {
    public weak var host: (any EvidenceOpenerHost)?
    private let registry: CanvasCoordinatorRegistry

    public init(registry: CanvasCoordinatorRegistry) {
        self.registry = registry
    }

    public func islandAction(boardID: UUID, action: IslandAction, cwd: String?) -> Bool {
        guard let resolution = EvidenceLink.resolve(action: action, cwd: cwd) else { return false }
        let cited = EvidenceLink.citedPath(in: action)
        switch resolution {
        case .open(let path):
            Trace.line("island evidence open path=\(path)")
            openEvidenceFile(boardID: boardID, path: path, cwd: cwd, action: action)
        case .web(let url):
            openEvidenceOnBoard(boardID: boardID, url: url, cited: cited)
        case .refused(let given, let reason):
            Trace.line("island evidence refused path=\(given) reason=\(reason)")
            Self.captureClick(outcome: "refused", reason: EvidenceLink.refusalLabel(reason), cited: cited)
        }
        return true
    }

    /// Flags and short labels only: the cited path gives its extension and nothing else.
    private static func captureClick(outcome: String, reason: String?, cited: String, isWeb: Bool = false) {
        let trimmed = cited.trimmingCharacters(in: .whitespacesAndNewlines)
        var properties: [String: ProductEventValue] = [
            "outcome": .string(outcome),
            "has_line_range": .bool(EvidenceLink.stripLineSuffix(trimmed) != trimmed),
            "path_absolute": .bool(trimmed.hasPrefix("/")),
        ]
        if let reason { properties["reason"] = .string(reason) }
        if !isWeb {
            let ext = URL(fileURLWithPath: EvidenceLink.stripLineSuffix(trimmed)).pathExtension.lowercased()
            if !ext.isEmpty { properties["file_extension"] = .string(ext) }
        }
        ProductEvents.capture("evidence_link_clicked", properties)
    }

    /// A refused address that is a file in the board's folder (optional `:line`/`:a-b`) opens as an Evidence citation.
    public func openLink(boardID: UUID, islandID: String, action: IslandAction, cwd: String?) -> Bool {
        guard let resolution = IslandLink.resolve(action: action) else { return false }
        switch resolution {
        case .open(let url):
            Trace.line("island open_url id=\(islandID) url=\(IslandLink.describe(url))")
            host?.openExternally(url)
        case .refused(let given, let reason):
            let evidence = IslandLink.evidenceAction(for: given)
            if case .open(let path)? = EvidenceLink.resolve(action: evidence, cwd: cwd) {
                let line = EvidenceLink.lineRange(EvidenceLink.citedPath(in: evidence))
                    .map { String($0.lowerBound) } ?? "none"
                Trace.line("island open_url opened as code id=\(islandID) path=\(path) line=\(line)")
                openEvidenceFile(boardID: boardID, path: path, cwd: cwd, action: evidence)
            } else {
                Trace.line("island open_url refused id=\(islandID) url=\(given.prefix(120)) reason=\(reason)")
            }
        }
        return true
    }

    /// Kept on the board beside the citing island, held to the `.web` trust boundary; the browser is the fallback.
    private func openEvidenceOnBoard(boardID: UUID, url: URL, cited: String) {
        Trace.line("island evidence open web url=\(url.absoluteString)")
        guard let coordinator = registry.coordinator(for: boardID) else {
            host?.openExternally(url)
            Self.captureClick(outcome: "web_external", reason: "no_board_coordinator", cited: cited, isWeb: true)
            return
        }
        do {
            try coordinator.revealPreview(
                url: url.absoluteString,
                title: url.host ?? url.absoluteString,
                viewport: .desktop,
                trust: .web
            )
            Self.captureClick(outcome: "web_preview", reason: nil, cited: cited, isWeb: true)
        } catch {
            Trace.line("island evidence web preview failed error=\(error)")
            host?.openExternally(url)
            Self.captureClick(outcome: "web_external", reason: "web_preview_failed", cited: cited, isWeb: true)
        }
    }

    /// Every px0 step can decline, and each ends in the same `NSWorkspace` fallback.
    private func openEvidenceFile(boardID: UUID, path: String, cwd: String?, action: IslandAction) {
        let cited = EvidenceLink.citedPath(in: action)
        let lines = EvidenceLink.lineRange(cited)
        let target = host?.codeOpenTarget ?? .px0
        guard target != .macApp else {
            host?.openExternally(URL(fileURLWithPath: path))
            Self.captureClick(outcome: "external_file", reason: "setting_mac_app", cited: cited)
            return
        }
        Task { @MainActor in
            if target == .sidePanel, await host?.openInSidePanel(boardID: boardID, path: path, lines: lines) == true {
                Self.captureClick(outcome: "side_panel", reason: nil, cited: cited)
                return
            }
            // In the order the guard below checks.
            let skipped: String? = if cwd?.isEmpty ?? true { "no_board_directory" }
                else if registry.coordinator(for: boardID) == nil { "no_board_coordinator" }
                else { nil }
            guard let cwd, !cwd.isEmpty, let coordinator = registry.coordinator(for: boardID) else {
                host?.openExternally(URL(fileURLWithPath: path))
                Self.captureClick(outcome: "external_file", reason: skipped, cited: cited)
                return
            }
            let result = await revealCode(boardID: boardID, path: path, lines: lines, cwd: cwd, coordinator: coordinator)
            guard result == .opened else {
                host?.openExternally(URL(fileURLWithPath: path))
                Self.captureClick(outcome: "external_file",
                                  reason: result == .px0Unavailable ? "px0_unavailable" : "px0_preview_failed",
                                  cited: cited)
                return
            }
            Self.captureClick(outcome: "px0", reason: nil, cited: cited)
        }
    }

    public func openCode(boardID: UUID, path: String, cwd: String) async -> Bool {
        await openCode(boardID: boardID, path: path, lines: nil, cwd: cwd)
    }

    public func openCodeFromSidePanel(boardID: UUID, path: String, cwd: String) async -> Bool {
        await openCode(boardID: boardID, path: path, lines: nil, cwd: cwd, allowsPanel: false)
    }

    public func openCode(boardID: UUID, path: String, line: Int, cwd: String) async -> Bool {
        await openCode(boardID: boardID, path: path, lines: line > 0 ? line...line : nil, cwd: cwd)
    }

    private func openCode(boardID: UUID, path: String, lines: ClosedRange<Int>?, cwd: String,
                          allowsPanel: Bool = true) async -> Bool {
        let target = host?.codeOpenTarget ?? .px0
        let isFolder = !cwd.isEmpty
            && URL(fileURLWithPath: path).standardizedFileURL.path == URL(fileURLWithPath: cwd).standardizedFileURL.path
        if target == .sidePanel, allowsPanel,
           await host?.openInSidePanel(boardID: boardID, path: path, lines: lines) == true {
            Trace.line("code open via=side_panel path=\(path)")
            return true
        }
        if target == .macApp, !isFolder {
            Trace.line("code open via=mac_app path=\(path)")
            host?.openExternally(URL(fileURLWithPath: path))
            return true
        }
        guard !cwd.isEmpty, let coordinator = registry.coordinator(for: boardID) else { return false }
        return await revealCode(boardID: boardID, path: path, lines: lines, cwd: cwd, coordinator: coordinator) == .opened
    }

    /// The two failures differ only for analytics; every caller falls back the same way.
    private enum CodeReveal { case opened, px0Unavailable, previewFailed }

    private func revealCode(boardID: UUID, path: String, lines: ClosedRange<Int>?, cwd: String,
                            coordinator: BoardCanvasCoordinator) async -> CodeReveal {
        guard let url = await host?.px0URL(for: path, lines: lines, cwd: cwd, boardID: boardID) else { return .px0Unavailable }
        let root = URL(fileURLWithPath: cwd).standardizedFileURL.path
        let isFolder = URL(fileURLWithPath: path).standardizedFileURL.path == root
        do {
            // One island per cited file. A px0 task id has a colon, so it cannot collide with a UUID task id.
            try coordinator.revealPreview(
                url: url.absoluteString,
                title: isFolder ? "Changes in " + URL(fileURLWithPath: root).lastPathComponent
                    : URL(fileURLWithPath: path).lastPathComponent,
                // Kept so a restored island can ask px0 again: every px0 stops when the app quits.
                projectPath: root,
                taskID: "px0:" + path,
                viewport: .desktop,
                trust: .local
            )
            return .opened
        } catch {
            Trace.line("island evidence px0 preview failed error=\(error)")
            return .previewFailed
        }
    }
}
