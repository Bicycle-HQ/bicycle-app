import Foundation
#if canImport(Observation)
import Observation
#endif
import Base

/// The base canvas's state, so `BaseCanvasView` stays a thin renderer. While `focusedIslandID` is
/// set, `pan`/`zoom` are rejected.
@MainActor
@Observable
public final class BaseCanvasModel {
    /// Mutate only through `pan`/`zoom`, which enforce the focus gate.
    public private(set) var viewport: CanvasViewport

    /// Z-order: the last element is topmost, for drawing and for `islandAt(screenPoint:)`.
    public var islands: [CanvasObject] {
        // The camera follows the presented island's frame, or it slides off the window.
        didSet {
            guard let id = presentedIslandID,
                  let new = islands.first(where: { $0.id == id })?.frame,
                  let old = oldValue.first(where: { $0.id == id })?.frame, new != old else { return }
            placePresentationCamera()
        }
    }

    /// Edges left out of the diagram summary because both ends are islands. Set by the coordinator.
    public var conversationEdges: [CanvasObject] = []
    public var litEdgeID: String?

    /// Open tasks' areas are drawn under the islands and on the map.
    public var taskAreas: [TaskArea] = []
    @ObservationIgnored public var onCloseTaskArea: ((UUID) -> Void)?
    /// `offset` is in canvas units; the area and its islands draw moved until the drop.
    public var taskAreaDrag: TaskAreaDrag?
    /// Offset in canvas units.
    @ObservationIgnored public var onMoveTaskArea: ((UUID, BoardSize) -> Void)?

    /// Left alone by `unfocus()`: selection can outlive focus.
    public var selectedIslandID: String?

    public private(set) var focusedIslandID: String?

    /// Drawn at `displayFrame(of:)` while presented; the journaled frame is untouched.
    public private(set) var presentedIslandID: String?
    /// Display only; the document is unchanged.
    public private(set) var presentedCompanionID: String?
    /// Stacked when side by side would put the drawing under the floor.
    public var splitStacked = false
    @ObservationIgnored private var cameraBeforePresentation: CanvasViewport?
    @ObservationIgnored public var onPresentationEnd: ((String) -> Void)?

    /// Screen points, written by the view. `.zero` means not laid out yet; the clamp is inert until then.
    public var viewportSize: BoardSize = .zero {
        didSet {
            guard oldValue != viewportSize else { return }
            Trace.line("canvas viewport size from=\(Int(oldValue.width))x\(Int(oldValue.height)) "
                       + "to=\(Int(viewportSize.width))x\(Int(viewportSize.height)) presented=\(presentedIslandID ?? "none")")
            if presentedIslandID != nil { placePresentationCamera() }
        }
    }

    /// Screen points. A leash, not a scroll bound: panning past content is allowed, losing it entirely is not.
    public static let keepVisible: Double = 48

    public init(
        viewport: CanvasViewport = CanvasViewport(),
        islands: [CanvasObject] = [],
        selectedIslandID: String? = nil
    ) {
        self.viewport = viewport
        self.islands = islands
        self.selectedIslandID = selectedIslandID
    }

    // MARK: - Camera

    /// Rejected while an island is focused.
    @discardableResult
    public func pan(by screenDelta: BoardSize) -> Bool {
        guard focusedIslandID == nil else { return false }
        jump(to: clampedToContent(viewport.panned(by: screenDelta)), cause: "pan", gesture: true)
        cameraLeftRevealedIsland()
        return true
    }

    /// Screen edges always pan, even with an island focused, and the pan unfocuses it.
    @discardableResult
    public func gazePan(by screenDelta: BoardSize) -> Bool {
        if focusedIslandID != nil || presentedIslandID != nil { unfocus("gaze pan at the screen edge") }
        return pan(by: screenDelta)
    }

    /// Rejected while an island is focused.
    @discardableResult
    public func zoom(to newZoom: Double, around screenPoint: BoardPoint) -> Bool {
        guard focusedIslandID == nil else { return false }
        jump(to: clampedToContent(viewport.zoomed(to: newZoom, around: screenPoint)), cause: "zoom", gesture: true)
        cameraLeftRevealedIsland()
        return true
    }

    /// Keeps zoom: the map is a second way to pan. Rejected while focused or before the viewport has a size.
    @discardableResult
    public func centre(on canvasPoint: BoardPoint) -> Bool {
        guard focusedIslandID == nil,
              viewportSize.width > 0,
              viewportSize.height > 0
        else { return false }

        let zoom = viewport.zoom
        let offset = BoardPoint(
            x: canvasPoint.x - (viewportSize.width / zoom) / 2,
            y: canvasPoint.y - (viewportSize.height / zoom) / 2
        )
        jump(to: clampedToContent(CanvasViewport(offset: offset, zoom: zoom)), cause: "centre")
        cameraLeftRevealedIsland()
        Trace.line("canvas centre \(canvasPoint)")
        return true
    }

    // MARK: - Glide

    /// The app returns 0 under Reduce Motion; 0 jumps.
    public static var glideDuration: @MainActor () -> TimeInterval = { 0 }

    @ObservationIgnored public private(set) var glideTarget: CanvasViewport?
    @ObservationIgnored private var glideTask: Task<Void, Never>?

    /// Readers of "where is the view" must not see a mid-glide frame.
    public var settledViewport: CanvasViewport { glideTarget ?? viewport }

    /// A gesture always wins over a glide.
    private func jump(to target: CanvasViewport, cause: String, gesture: Bool = false) {
        cancelGlide()
        if gesture {
            // Traced once at the start of a gesture and once 300 ms after its last event.
            if gestureStart == nil {
                gestureStart = viewport
                Trace.line("canvas camera \(cause)-start at=\(Self.cameraText(viewport)) "
                           + "presented=\(presentedIslandID ?? "none")")
            }
            gestureEnd?.cancel()
            gestureEnd = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(300))
                guard !Task.isCancelled, let self, let start = self.gestureStart else { return }
                self.gestureStart = nil
                Trace.line("canvas camera \(cause)-end from=\(Self.cameraText(start)) "
                           + "to=\(Self.cameraText(self.viewport)) presented=\(self.presentedIslandID ?? "none")")
            }
        } else if target != viewport {
            Trace.line("canvas camera jump from=\(Self.cameraText(viewport)) to=\(Self.cameraText(target)) "
                       + "presented=\(presentedIslandID ?? "none") cause=\(cause)")
        }
        viewport = target
    }

    @ObservationIgnored private var gestureStart: CanvasViewport?
    @ObservationIgnored private var gestureEnd: Task<Void, Never>?

    nonisolated static func cameraText(_ v: CanvasViewport) -> String {
        "\(Int(v.offset.x)),\(Int(v.offset.y))@\(String(format: "%.3f", Double(v.zoom)))"
    }

    private func cancelGlide() {
        glideTask?.cancel()
        glideTask = nil
        glideTarget = nil
    }

    /// Centre moves linearly and zoom changes by a constant ratio per frame, so zoom and pan read as one move.
    private func glide(to target: CanvasViewport, cause: String) {
        if let glideTarget, glideTarget == target { return }
        let duration = Self.glideDuration()
        guard duration > 0, viewportSize.width > 0, viewportSize.height > 0, target != viewport else {
            jump(to: target, cause: cause)
            return
        }
        Trace.line("canvas camera glide-start from=\(Self.cameraText(viewport)) to=\(Self.cameraText(target)) "
                   + "presented=\(presentedIslandID ?? "none") cause=\(cause)")
        cancelGlide()
        let start = viewport
        let size = viewportSize
        glideTarget = target
        Trace.line("canvas glide seconds=\(duration) zoom=\(String(format: "%.3f", Double(start.zoom)))"
                   + "→\(String(format: "%.3f", Double(target.zoom)))")
        glideTask = Task { @MainActor [weak self] in
            let began = Date()
            while !Task.isCancelled {
                let progress = min(1, Date().timeIntervalSince(began) / duration)
                guard let self else { return }
                self.viewport = Self.interpolate(start, target, eased: Self.easeInOut(progress), size: size)
                if progress >= 1 { break }
                try? await Task.sleep(for: .milliseconds(16))
            }
            guard !Task.isCancelled, let self else { return }
            self.viewport = target
            self.glideTarget = nil
            self.glideTask = nil
            Trace.line("canvas camera glide-end at=\(Self.cameraText(target)) "
                       + "presented=\(self.presentedIslandID ?? "none") cause=\(cause)")
        }
    }

    nonisolated static func easeInOut(_ t: Double) -> Double {
        t < 0.5 ? 4 * t * t * t : 1 - pow(-2 * t + 2, 3) / 2
    }

    nonisolated static func interpolate(_ from: CanvasViewport, _ to: CanvasViewport, eased t: Double,
                                        size: BoardSize) -> CanvasViewport {
        let progress = Double(t)
        let zoom = from.zoom * pow(to.zoom / from.zoom, progress)
        let fromCentre = BoardPoint(x: from.offset.x + size.width / from.zoom / 2,
                                 y: from.offset.y + size.height / from.zoom / 2)
        let toCentre = BoardPoint(x: to.offset.x + size.width / to.zoom / 2,
                               y: to.offset.y + size.height / to.zoom / 2)
        let centre = BoardPoint(x: fromCentre.x + (toCentre.x - fromCentre.x) * progress,
                             y: fromCentre.y + (toCentre.y - fromCentre.y) * progress)
        return CanvasViewport(offset: BoardPoint(x: centre.x - size.width / zoom / 2,
                                              y: centre.y - size.height / zoom / 2),
                              zoom: zoom)
    }

    // MARK: - The camera's leash

    /// Pulls the offset back until `keepVisible` points of some island are on screen. Per island,
    /// not the union: the union's empty corners let a diagonal pan lose every island.
    func clampedToContent(_ candidate: CanvasViewport) -> CanvasViewport {
        guard viewportSize.width > 0, viewportSize.height > 0 else { return candidate }
        // A task's area is a place on the board even before its first island.
        let frames = islands.filter { $0.kind == .island }.map(\.frame) + taskAreas.map(\.rect)
        guard !frames.isEmpty else { return candidate }

        let zoom = candidate.zoom
        var best: BoardPoint?
        var bestDistance = Double.infinity

        for frame in frames {
            // Capped at the island's width, or the lower bound exceeds the upper bound.
            let marginX = min(Self.keepVisible / zoom, frame.width)
            let marginY = min(Self.keepVisible / zoom, frame.height)

            // `offset` is the canvas point at screen (0, 0).
            let x = min(max(candidate.offset.x,
                            frame.minX - (viewportSize.width / zoom) + marginX),
                        frame.maxX - marginX)
            let y = min(max(candidate.offset.y,
                            frame.minY - (viewportSize.height / zoom) + marginY),
                        frame.maxY - marginY)

            let dx = x - candidate.offset.x
            let dy = y - candidate.offset.y
            let distance = dx * dx + dy * dy
            if distance < bestDistance {
                bestDistance = distance
                best = BoardPoint(x: x, y: y)
            }
        }

        guard let offset = best else { return candidate }
        if offset != candidate.offset {
            // A camera at its leash is the machine-readable form of "the canvas looks empty".
            Trace.line(
                "canvas camera at leash: \(candidate.offset) -> \(offset) zoom \(zoom)"
            )
        }
        return CanvasViewport(offset: offset, zoom: zoom)
    }

    // MARK: - Layout

    public func islandScreenFrame(_ obj: CanvasObject) -> BoardRect {
        var canvasOrigin = obj.frame.origin
        if let drag = taskAreaDrag, drag.islandIDs.contains(obj.id) {
            canvasOrigin.x += drag.offset.width
            canvasOrigin.y += drag.offset.height
        }
        let origin = viewport.toScreen(canvasOrigin)
        let size = displayFrame(of: obj).size
        return BoardRect(
            x: origin.x,
            y: origin.y,
            width: size.width * viewport.zoom,
            height: size.height * viewport.zoom
        )
    }

    // MARK: - Hit-testing

    public func islandAt(screenPoint: BoardPoint) -> String? {
        for obj in islands.reversed() where obj.kind == .island {
            if let presented = presentedIslandID, presented != obj.id, presentedCompanionID != obj.id { continue }
            if islandScreenFrame(displayedIslands.first(where: { $0.id == obj.id }) ?? obj).contains(screenPoint) {
                return obj.id
            }
        }
        return nil
    }

    // MARK: - Focus

    @ObservationIgnored
    public var onFocusChange: ((String?) -> Void)?

    public func capture(_ id: String) {
        // Traced because a silently swallowed click is otherwise invisible.
        Trace.line("canvas focus \(id)")
        if shownIslandID != id { shownIslandID = nil }
        if revealedIslandID != id { revealedIslandID = nil }
        focusedIslandID = id
        selectedIslandID = id
        noteIslandInView()
        onFocusChange?(id)
    }

    public func unfocus(_ cause: String = "not named") {
        if presentedIslandID != nil { endPresentation(cause); return }
        if let focused = focusedIslandID { Trace.line("canvas unfocus \(focused) cause=\(cause)") }
        shownIslandID = nil
        revealedIslandID = nil
        focusedIslandID = nil
        noteIslandInView()
        onFocusChange?(nil)
    }

    /// The cluster's 18 pt top, its 44 pt buttons and a 12 pt gap.
    public static let presentTopInset: Double = 18 + 44 + 12
    /// 24 pt padding, 56 pt mic, 32 pt status, 16 pt gap. The status can outlive the reply, so it stays clear too.
    public static let presentBottomInset: Double = 24 + 56 + 32 + 16
    public static let presentSideInset: Double = 24
    /// Only an ultrawide window reaches it; 21:9 (2.33) still fills.
    public static let presentMaxAspect: Double = 2.4

    /// `topExtra` keeps the island clear of an overlay under the top chrome.
    public static func presentationRect(in size: BoardSize, topExtra: Double = 0) -> BoardRect {
        let top = presentTopInset + max(0, topExtra)
        let height = max(1, size.height - top - presentBottomInset)
        let available = max(1, size.width - 2 * presentSideInset)
        let width = min(available, height * presentMaxAspect)
        return BoardRect(x: (size.width - width) / 2, y: top, width: width, height: height)
    }

    /// The paste strip's height while it shows, 0 otherwise. A presented or revealed island keeps clear of it.
    public var topOverlayInset: Double = 0 {
        didSet {
            guard topOverlayInset != oldValue, presentedIslandID != nil else { return }
            placePresentationCamera()
        }
    }

    /// The smallest zoom `reveal` zooms out to so a tall island fits between the chrome and the voice controls.
    public static let revealMinZoom: Double = 0.6

    public static let splitMainShare: Double = 0.58
    public static let splitSideMinWidth: Double = 420
    public static let splitStackBelowWidth: Double = 1100
    public static let splitGap: Double = 16

    /// Side by side about 58/42 with the side at least 420 pt, or stacked below 1100 pt. Without `split`, side is empty.
    public static func presentationRects(in size: BoardSize, split: Bool,
                                         stacked: Bool = false, topExtra: Double = 0) -> (main: BoardRect, side: BoardRect) {
        let whole = presentationRect(in: size, topExtra: topExtra)
        guard split else { return (whole, .zero) }
        if size.width < splitStackBelowWidth || stacked {
            let mainHeight = ((whole.height - splitGap) * splitMainShare).rounded()
            let main = BoardRect(x: whole.minX, y: whole.minY, width: whole.width, height: mainHeight)
            let side = BoardRect(x: whole.minX, y: main.maxY + splitGap, width: whole.width,
                              height: whole.height - mainHeight - splitGap)
            return (main, side)
        }
        var sideWidth = max(splitSideMinWidth, ((whole.width - splitGap) * (1 - splitMainShare)).rounded())
        sideWidth = min(sideWidth, whole.width - splitGap - 200)
        let mainWidth = whole.width - splitGap - sideWidth
        let main = BoardRect(x: whole.minX, y: whole.minY, width: mainWidth, height: whole.height)
        let side = BoardRect(x: main.maxX + splitGap, y: whole.minY, width: sideWidth, height: whole.height)
        return (main, side)
    }

    public var presentedMainRect: BoardRect {
        Self.presentationRects(in: viewportSize, split: presentedCompanionID != nil, stacked: splitStacked,
                               topExtra: topOverlayInset).main
    }

    /// The camera stays at zoom 1 on `main`; the companion is display only.
    @discardableResult
    public func presentSplit(main: String, companion: String) -> Bool {
        guard islands.contains(where: { $0.id == companion && $0.kind == .island }) else { return false }
        if presentedIslandID != main {
            if presentedIslandID != nil { endPresentation("split on another island") }
            presentedCompanionID = companion
            guard present(main) else { presentedCompanionID = nil; return false }
        } else {
            presentedCompanionID = companion
            placePresentationCamera()
        }
        let rects = Self.presentationRects(in: viewportSize, split: true, stacked: splitStacked, topExtra: topOverlayInset)
        Trace.line("split view rects main=\(Int(rects.main.width))x\(Int(rects.main.height))"
                   + " side=\(Int(rects.side.width))x\(Int(rects.side.height))"
                   + " stacked=\(viewportSize.width < Self.splitStackBelowWidth || splitStacked ? "yes" : "no")")
        return true
    }

    public func endSplit(_ cause: String) {
        guard let companion = presentedCompanionID else { return }
        presentedCompanionID = nil
        Trace.line("split view off companion=\(companion) cause=\(cause)")
        placePresentationCamera()
    }

    /// The presented island takes the presentation rect's size at zoom 1, so it lays out natively. Never written back.
    public func displayFrame(of obj: CanvasObject) -> BoardRect {
        if obj.id == presentedCompanionID, let mainID = presentedIslandID,
           let main = islands.first(where: { $0.id == mainID }), viewportSize.width > 0, viewportSize.height > 0 {
            let rects = Self.presentationRects(in: viewportSize, split: true, stacked: splitStacked, topExtra: topOverlayInset)
            return BoardRect(x: main.frame.minX + (rects.side.minX - rects.main.minX),
                          y: main.frame.minY + (rects.side.minY - rects.main.minY),
                          width: rects.side.width, height: rects.side.height)
        }
        guard obj.id == presentedIslandID, viewportSize.width > 0, viewportSize.height > 0 else {
            return obj.frame
        }
        let frame = BoardRect(origin: obj.frame.origin, size: presentedMainRect.size)
        if lastPresentedDraw?.id != obj.id || lastPresentedDraw?.frame != frame {
            lastPresentedDraw = (obj.id, frame)
            Trace.line("canvas presented draw \(obj.id) frame=\(Int(frame.minX)),\(Int(frame.minY)),"
                       + "\(Int(frame.width))x\(Int(frame.height))")
        }
        return frame
    }

    @ObservationIgnored private var lastPresentedDraw: (id: String, frame: BoardRect)?

    public var displayedIslands: [CanvasObject] {
        guard presentedIslandID != nil else { return islands }
        return islands.map { obj in
            var drawn = obj
            drawn.frame = displayFrame(of: obj)
            return drawn
        }
    }

    /// Repeating on the same island restores the camera. Document geometry never changes.
    @discardableResult
    public func present(_ id: String) -> Bool {
        guard islands.contains(where: { $0.id == id && $0.kind == .island }),
              viewportSize.width > 0, viewportSize.height > 0 else { return false }
        if presentedIslandID == id { endPresentation("presented again"); return true }
        if cameraBeforePresentation == nil { cameraBeforePresentation = settledViewport }
        presentedIslandID = id
        placePresentationCamera()
        capture(id)
        return true
    }

    /// Not clamped: the island itself is on screen.
    private func placePresentationCamera() {
        guard let id = presentedIslandID,
              let object = islands.first(where: { $0.id == id && $0.kind == .island }),
              viewportSize.width > 0, viewportSize.height > 0 else { return }
        let rect = presentedMainRect
        let offset = BoardPoint(x: object.frame.minX - rect.minX, y: object.frame.minY - rect.minY)
        Trace.line("canvas presentation place \(id) offset=\(Int(offset.x)),\(Int(offset.y)) "
                   + "frame=\(Int(object.frame.minX)),\(Int(object.frame.minY)),"
                   + "\(Int(object.frame.width))x\(Int(object.frame.height))")
        jump(to: CanvasViewport(offset: offset, zoom: 1), cause: "presentation place")
    }

    public func endPresentation(_ cause: String = "not named") {
        guard let prior = cameraBeforePresentation, let presented = presentedIslandID else { return }
        Trace.line("canvas presentation end \(presented) cause=\(cause)")
        cameraBeforePresentation = nil
        presentedIslandID = nil
        if let companion = presentedCompanionID {
            presentedCompanionID = nil
            Trace.line("split view off companion=\(companion) cause=\(cause)")
        }
        focusedIslandID = nil
        noteIslandInView()
        jump(to: clampedToContent(prior), cause: "presentation end")
        onFocusChange?(nil)
        onPresentationEnd?(presented)
    }

    // MARK: - Reveal

    /// Selects but does not focus, and keeps zoom. Camera is inert before `viewportSize` is known.
    @discardableResult
    public func reveal(_ id: String) -> Bool {
        guard let object = islands.first(where: { $0.id == id && $0.kind == .island }) else {
            return false
        }
        if let presented = presentedIslandID {
            // Centre the presented island by its display frame; centring the stored frame pushed it off the window.
            if presented == id {
                placePresentationCamera()
                Trace.line("canvas reveal \(id): presented, camera kept on presentation placement")
            } else {
                Trace.line("canvas reveal \(id): camera held by presented \(presented), not moved")
            }
        } else if viewportSize.width > 0, viewportSize.height > 0 {
            // The clear band between the chrome and the voice controls: centred when it fits,
            // zoomed out to `revealMinZoom` when not, top-aligned when even that is too tall.
            let band = Self.presentationRect(in: viewportSize, topExtra: topOverlayInset)
            var zoom = settledViewport.zoom
            if object.frame.height * zoom > band.height {
                zoom = max(min(zoom, Self.revealMinZoom), min(zoom, band.height / max(1, object.frame.height)))
            }
            let fits = object.frame.height * zoom <= band.height
            let centred = BoardPoint(
                x: object.frame.midX - (viewportSize.width / zoom) / 2,
                y: fits ? object.frame.midY - (band.midY / zoom) : object.frame.minY - band.minY / zoom
            )
            Trace.line("canvas reveal \(id) band=\(Int(band.minY))..\(Int(band.maxY)) zoom=\(String(format: "%.2f", zoom))"
                       + " fits=\(fits)")
            glide(to: clampedToContent(CanvasViewport(offset: centred, zoom: zoom)), cause: "reveal \(id)")
        }
        selectedIslandID = id
        revealedIslandID = id
        noteIslandInView()
        Trace.line("canvas reveal \(id)")
        return true
    }

    // MARK: - Show

    @ObservationIgnored
    public var onShowPart: ((Address, Emphasis) -> Void)?

    /// While set, no new island takes the camera.
    public var walkPlayingIsland: String?

    /// Never takes input. The camera stays put while another island holds it. `takeCamera` is only
    /// for a voice turn's new island and a voice-asked drawing.
    @discardableResult
    public func show(_ address: Address, emphasis: Emphasis = .highlight, takeCamera: Bool = false) -> Bool {
        guard islands.contains(where: { $0.id == address.surface && $0.kind == .island }) else {
            return false
        }
        // A new voice-turn island does not take the camera while a walk plays on another island.
        if takeCamera, let walking = walkPlayingIsland, walking != address.surface,
           !TypedTurnIslands.contains(address.surface) {
            Trace.line("canvas show \(address.surface): camera kept on the walk of \(walking), not taken")
            return true
        }
        shownIslandID = address.surface
        noteIslandInView()
        var holder = presentedIslandID ?? focusedIslandID
        if takeCamera, let held = holder, held != address.surface {
            Trace.line("canvas show \(address.surface): takes the camera from \(held)")
            if presentedIslandID != nil {
                // `endPresentation` restores the board camera first, so `present` keeps that as the camera to go back to.
                endPresentation("a new island takes the camera")
                present(address.surface)
            } else {
                focusedIslandID = nil
                onFocusChange?(nil)
            }
            holder = presentedIslandID
        }
        if let holder, holder != address.surface {
            Trace.line("canvas show \(address.surface): camera held by \(holder), not moved")
        } else {
            reveal(address.surface)
        }
        if address.part != nil { onShowPart?(address, emphasis) }
        let zoom = viewport.zoom
        let live = keepsLive(address.surface)
        Trace.line(
            "canvas show \(address.surface) part=\(address.part ?? "none") emphasis=\(emphasis.rawValue)"
                + " keepsLive=\(live) zoom=\(String(format: "%.3f", Double(zoom)))"
                + " detail=\(IslandHostModel.detailLevel(zoom: zoom, focused: live, hasSnapshot: true))"
                + " camera=\(holder.map { $0 == address.surface ? "self" : "held" } ?? "free")"
        )
        return true
    }

    /// A clicked island lets the camera go and full screen ends; never presents, since presenting takes input.
    @discardableResult
    public func showRequested(_ address: Address, emphasis: Emphasis = .highlight) -> Bool {
        guard islands.contains(where: { $0.id == address.surface && $0.kind == .island }) else {
            return false
        }
        if address.part == nil, isCentredInView(address.surface) {
            Trace.line("canvas show \(address.surface): already in view and centred; nothing moved")
            return false
        }
        // A show of the companion keeps the split.
        if presentedCompanionID == address.surface {
            Trace.line("canvas show \(address.surface): on screen beside \(presentedIslandID ?? "-"); split kept")
            return true
        }
        if let presented = presentedIslandID, presented != address.surface {
            Trace.line("canvas show \(address.surface): asked for, leaves full screen on \(presented)")
            endPresentation("a show was asked for")
        }
        if let focused = focusedIslandID, focused != address.surface {
            Trace.line("canvas show \(address.surface): asked for, takes the camera from \(focused)")
            focusedIslandID = nil
            onFocusChange?(nil)
        }
        return show(address, emphasis: emphasis)
    }

    /// Presented, or at least half inside the viewport with nothing else presented.
    public func isMostlyInView(_ id: String) -> Bool {
        if presentedIslandID == id || presentedCompanionID == id { return true }
        guard presentedIslandID == nil,
              let object = islands.first(where: { $0.id == id && $0.kind == .island }),
              viewportSize.width > 0, viewportSize.height > 0,
              object.frame.width > 0, object.frame.height > 0 else { return false }
        let settled = settledViewport
        let zoom = settled.zoom
        let visible = BoardRect(x: settled.offset.x, y: settled.offset.y,
                             width: viewportSize.width / zoom, height: viewportSize.height / zoom)
        let shared = visible.intersection(object.frame)
        guard !shared.isNull else { return false }
        return shared.width * shared.height >= object.frame.width * object.frame.height / 2
    }

    public func placeInView(_ id: String) -> String? {
        guard let object = islands.first(where: { $0.id == id && $0.kind == .island }),
              viewportSize.width > 0, viewportSize.height > 0 else { return nil }
        if presentedIslandID == id { return "in the middle" }
        let visible = settledViewport.visibleRect(viewportSize: viewportSize)
        let dx = (object.frame.midX - visible.midX) / max(visible.width, 1)
        let dy = (object.frame.midY - visible.midY) / max(visible.height, 1)
        // Within a sixth of the view of its centre reads as the middle.
        if abs(dx) < 1.0 / 6, abs(dy) < 1.0 / 6 { return "in the middle" }
        if abs(dx) >= abs(dy) { return dx < 0 ? "on the left" : "on the right" }
        return dy < 0 ? "at the top" : "at the bottom"
    }

    public func isCentredInView(_ id: String) -> Bool {
        guard islandInViewID == id, presentedIslandID == nil || presentedIslandID == id,
              focusedIslandID == nil || focusedIslandID == id,
              let object = islands.first(where: { $0.id == id && $0.kind == .island }),
              viewportSize.width > 0, viewportSize.height > 0 else { return false }
        if presentedIslandID == id { return true }
        let settled = settledViewport
        let zoom = settled.zoom
        let centred = clampedToContent(CanvasViewport(
            offset: BoardPoint(x: object.frame.midX - (viewportSize.width / zoom) / 2,
                            y: object.frame.midY - (viewportSize.height / zoom) / 2),
            zoom: zoom))
        return abs(centred.offset.x - settled.offset.x) < 1 && abs(centred.offset.y - settled.offset.y) < 1
    }

    /// Kept live so what was shown is a page, not a snapshot. Cleared when the person clicks
    /// elsewhere.
    public private(set) var shownIslandID: String?

    /// A held camera stays on its island while a show elsewhere only marks a block.
    public var islandInViewID: String? { presentedIslandID ?? focusedIslandID ?? revealedIslandID }

    /// Names what is in view; unlike `shownIslandID` it does not keep an island live.
    @ObservationIgnored private var revealedIslandID: String?

    /// Mirrored by the coordinator for the voice pipeline, which reads it off the main actor.
    @ObservationIgnored public var onIslandInViewChange: ((String?) -> Void)?

    private func noteIslandInView() {
        onIslandInViewChange?(islandInViewID)
    }

    /// The cue table must not keep offering an island the person moved away from.
    private func cameraLeftRevealedIsland() {
        guard revealedIslandID != nil else { return }
        revealedIslandID = nil
        noteIslandInView()
    }

    /// About liveness, not trackpad ownership; read by the mount policy as `focused`.
    public func keepsLive(_ id: String) -> Bool {
        focusedIslandID == id || shownIslandID == id
    }

    // MARK: - Fit

    /// Canvas units at zoom 1. `nonisolated` because `NavigatorModel` pads with the same constant.
    public nonisolated static let fitPadding: Double = 48

    /// Refused while focused. Before `viewportSize` is known the camera is inert but it still reports success.
    @discardableResult
    public func fitAll() -> Bool {
        guard focusedIslandID == nil else { return false }
        // Task areas count, to agree with `NavigatorModel`'s bounds.
        let frames = islands.filter { $0.kind == .island }.map(\.frame) + taskAreas.map(\.rect)
        guard let bounds = Self.union(frames) else { return false }
        applyFit(to: bounds, maximumZoom: CanvasViewport.maxZoom, cause: "fit all")
        cameraLeftRevealedIsland()
        Trace.line("canvas fit all: \(frames.count) islands")
        return true
    }

    /// Zoom capped at 1.0 so a small island is not magnified to fill the window; zooming out is not capped.
    @discardableResult
    public func fit(_ id: String) -> Bool {
        guard focusedIslandID == nil else { return false }
        guard let object = islands.first(where: { $0.id == id && $0.kind == .island }) else {
            return false
        }
        applyFit(to: object.frame, maximumZoom: 1.0, cause: "fit \(id)")
        selectedIslandID = id
        if revealedIslandID != id {
            revealedIslandID = id
            noteIslandInView()
        }
        Trace.line("canvas fit \(id)")
        return true
    }

    /// Capped at zoom 1.0; refused while an island is focused.
    @discardableResult
    public func fitArea(_ rect: BoardRect) -> Bool {
        guard focusedIslandID == nil, rect.width > 0, rect.height > 0 else { return false }
        applyFit(to: rect, maximumZoom: 1.0, cause: "fit area")
        cameraLeftRevealedIsland()
        return true
    }

    public private(set) var flashedIslandID: String?
    public static let flashSeconds = 1.6

    public func flash(_ id: String) {
        flashedIslandID = id
        Task { @MainActor [weak self] in
            try? await sleepWithoutStalling(for: .seconds(Self.flashSeconds))
            if self?.flashedIslandID == id { self?.flashedIslandID = nil }
        }
    }

    private static func union(_ frames: [BoardRect]) -> BoardRect? {
        guard var bounds = frames.first else { return nil }
        for frame in frames.dropFirst() { bounds = bounds.union(frame) }
        return bounds
    }

    private func applyFit(to bounds: BoardRect, maximumZoom: Double, cause: String) {
        guard viewportSize.width > 0, viewportSize.height > 0 else { return }
        let padded = bounds.insetBy(dx: -Self.fitPadding, dy: -Self.fitPadding)
        guard padded.width > 0, padded.height > 0 else { return }

        let fitted = min(viewportSize.width / padded.width, viewportSize.height / padded.height)
        let zoom = min(max(min(fitted, maximumZoom), CanvasViewport.minZoom), CanvasViewport.maxZoom)
        let offset = BoardPoint(
            x: padded.midX - (viewportSize.width / zoom) / 2,
            y: padded.midY - (viewportSize.height / zoom) / 2
        )
        glide(to: clampedToContent(CanvasViewport(offset: offset, zoom: zoom)), cause: cause)
    }
}

public struct TaskAreaDrag: Equatable, Sendable {
    public let taskID: UUID
    public let islandIDs: Set<String>
    /// Canvas units.
    public var offset: BoardSize

    public init(taskID: UUID, islandIDs: Set<String>, offset: BoardSize) {
        self.taskID = taskID
        self.islandIDs = islandIDs
        self.offset = offset
    }
}
