import AppKit
import Base
import Stage
import SwiftUI

// Every decision lives in `BaseCanvasModel`; this view draws what the model says and forwards gestures to it.

public struct BaseCanvasView<IslandContent: View>: View {
    @Bindable private var model: BaseCanvasModel
    private let islandContent: (CanvasObject) -> IslandContent
    private let onPaste: () -> Void
    /// Wispr mode: words a dictation app inserted through Accessibility. `nil` leaves an ordinary view.
    private let onDictatedText: ((String) -> Void)?
    private let onClearBoard: (() -> Void)?
    private let onDuplicateBoard: (() -> Void)?
    @Environment(\.colorScheme) private var scheme
    /// Runs after the model's own focus change; `nil` means empty ground.
    private let onBoardTap: ((String?) -> Void)?
    private let onDropImage: (URL) -> Void
    @State private var taskAreaFrames = TaskAreaHitFrames()
    @State private var escMonitor: Any?
    private let laser: LaserSession?

    public init(
        model: BaseCanvasModel,
        onPaste: @escaping () -> Void = {},
        onDictatedText: ((String) -> Void)? = nil,
        onClearBoard: (() -> Void)? = nil,
        onDuplicateBoard: (() -> Void)? = nil,
        onBoardTap: ((String?) -> Void)? = nil,
        onDropImage: @escaping (URL) -> Void = { _ in },
        laser: LaserSession? = nil,
        @ViewBuilder islandContent: @escaping (CanvasObject) -> IslandContent
    ) {
        self.model = model
        self.onPaste = onPaste
        self.onDictatedText = onDictatedText
        self.onClearBoard = onClearBoard
        self.onDuplicateBoard = onDuplicateBoard
        self.onBoardTap = onBoardTap
        self.onDropImage = onDropImage
        self.laser = laser
        self.islandContent = islandContent
    }

    public var body: some View {
        GeometryReader { geometry in
            ZStack(alignment: .bottomLeading) {
                // A ZStack sibling below the islands, not an `.overlay`: its `CatcherView` would otherwise win every hit-test.
                GestureCatcher(
                    onPan: { delta in model.pan(by: BoardSize(delta)) },
                    onZoomFactor: { factor, point in
                        model.zoom(to: model.viewport.zoom * factor, around: BoardPoint(point))
                    },
                    onPaste: onPaste,
                    onDictatedText: onDictatedText,
                    onClearBoard: onClearBoard,
                    onDuplicateBoard: onDuplicateBoard,
                    onDropImage: onDropImage,
                    onNavigatorKey: { key in handleNavigatorKey(key) },
                    taskAreaHit: { point in taskAreaHit(at: point) },
                    onTaskAreaClick: { id, part in taskAreaClicked(id, part: part) },
                    onTaskAreaDrag: { id, translation in taskAreaDragged(id, translation: translation) },
                    onTaskAreaDrop: { id in taskAreaDropped(id) }
                )

                // While an island is presented, the rest is hidden, not unmounted, so pages stay as they were.
                TaskAreaLayer(model: model, hitFrames: taskAreaFrames)
                    .opacity(model.presentedIslandID == nil ? 1 : 0)
                    .onAppear {
                        guard escMonitor == nil else { return }
                        let model = model
                        escMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
                            guard event.keyCode == 53, model.presentedCompanionID != nil else { return event }
                            model.endSplit("escape")
                            return nil
                        }
                    }
                    .onDisappear {
                        if let monitor = escMonitor { NSEvent.removeMonitor(monitor) }
                        escMonitor = nil
                    }

                ConversationEdgeLayer(model: model)
                    .opacity(model.presentedIslandID == nil ? 1 : 0)

                ForEach(model.displayedIslands.filter { $0.kind == .island }) { object in
                    let hidden = model.presentedIslandID.map { $0 != object.id && model.presentedCompanionID != object.id } ?? false
                    islandContent(object)
                        .overlay {
                            if model.flashedIslandID == object.id {
                                RoundedRectangle(cornerRadius: max(Space.sm, Glass.islandRadius * model.viewport.zoom),
                                                 style: .continuous)
                                    .strokeBorder(Glass.accent(scheme), lineWidth: 3)
                                    .allowsHitTesting(false)
                                    .transition(.opacity)
                            }
                        }
                        .animation(.easeOut(duration: 0.18), value: model.flashedIslandID)
                        .frame(
                            width: model.islandScreenFrame(object).width,
                            height: model.islandScreenFrame(object).height
                        )
                        .position(
                            x: model.islandScreenFrame(object).midX,
                            y: model.islandScreenFrame(object).midY
                        )
                        .opacity(hidden ? 0 : 1)
                        .allowsHitTesting(!hidden)
                }

                // Above the islands; must not win the hit-test while off (its `hitTest` returns nil then).
                if let laser {
                    LaserOverlayView(laser: laser, isOn: laser.isOn, strokes: laser.strokes,
                                     viewport: model.viewport)
                        .allowsHitTesting(laser.isOn)
                }

                if model.presentedIslandID == nil {
                    zoomReadout
                        .padding(Space.xxl + Space.xs)
                }
            }
            .coordinateSpace(.named(TaskAreaHitFrames.space))
            .contentShape(Rectangle())
            .gesture(tapGesture(viewportSize: geometry.size))
            // The model clamps the camera against the window size.
            .onAppear { model.viewportSize = BoardSize(geometry.size) }
            .onChange(of: geometry.size) { _, size in model.viewportSize = BoardSize(size) }
        }
        .clipped()
    }

    // MARK: - Empty-ground vs. island tap

    private func tapGesture(viewportSize: CGSize) -> some Gesture {
        SpatialTapGesture()
            .onEnded { value in
                let hitID = model.islandAt(screenPoint: BoardPoint(value.location))
                // Task-area clicks are resolved by the gesture catcher, never here.
                if let hitID {
                    model.capture(hitID)
                } else {
                    model.unfocus("tap on empty board")
                }
                onBoardTap?(hitID)
            }
    }

    // MARK: - Task areas (hand run v47)

    /// An island (or a focused or presented one) keeps the click; then topmost area first.
    private func taskAreaHit(at point: CGPoint) -> (UUID, TaskAreaPart)? {
        guard model.focusedIslandID == nil, model.presentedIslandID == nil,
              model.islandAt(screenPoint: BoardPoint(point)) == nil else { return nil }
        let zoom = model.viewport.zoom
        for area in model.taskAreas.reversed() {
            if let close = taskAreaFrames.closes[area.id], close.insetBy(dx: -3, dy: -3).contains(point) {
                return (area.id, .close)
            }
            if let label = taskAreaFrames.labels[area.id], label.contains(point) {
                return (area.id, .label)
            }
            let origin = model.viewport.toScreen(area.rect.origin)
            let screen = CGRect(x: origin.x, y: origin.y, width: area.rect.width * zoom,
                                height: area.rect.height * zoom)
            guard screen.contains(point) else { continue }
            let band = TaskAreaLayout.labelBand * zoom
            return (area.id, point.y < screen.minY + band ? .label : .padding)
        }
        return nil
    }

    private func taskAreaClicked(_ id: UUID, part: TaskAreaPart) {
        guard let area = model.taskAreas.first(where: { $0.id == id }) else { return }
        switch part {
        case .close:
            Trace.line("task area close task=\(BoardTaskStore.traceID(id))")
            model.onCloseTaskArea?(id)
        case .label, .padding:
            Trace.line("map fit task=\(BoardTaskStore.traceID(id)) from=\(part == .label ? "board-label" : "board-area")")
            _ = model.fitArea(area.rect)
        }
    }

    private func taskAreaDragged(_ id: UUID, translation: CGSize) {
        guard let area = model.taskAreas.first(where: { $0.id == id }) else { return }
        let zoom = max(model.viewport.zoom, 0.01)
        model.taskAreaDrag = TaskAreaDrag(
            taskID: id, islandIDs: Set(area.islandIDs),
            offset: BoardSize(width: translation.width / zoom, height: translation.height / zoom))
    }

    private func taskAreaDropped(_ id: UUID) {
        guard let drag = model.taskAreaDrag, drag.taskID == id else { return }
        model.onMoveTaskArea?(id, drag.offset)
        model.taskAreaDrag = nil
    }

    // MARK: - Zoom readout

    private var zoomReadout: some View {
        Text("\(Int((model.viewport.zoom * 100).rounded()))%")
            .font(Typography.label.monospacedDigit())
            .padding(.horizontal, Space.xl)
            .padding(.vertical, Space.sm)
            .glassPanel(Capsule())
    }

    /// Keyboard navigation belongs to the board's responder, not an app-wide command, so a live island keeps its keys.
    private func handleNavigatorKey(_ key: GestureCatcher.NavigatorKey) -> Bool {
        guard model.focusedIslandID == nil else { return false }

        switch key {
        case .fitAll:
            return model.fitAll()
        case .fitSelected:
            guard let id = model.selectedIslandID else { return false }
            return model.fit(id)
        case let .cycle(forward):
            let navigator = NavigatorModel(
                islands: model.islands,
                viewport: model.viewport,
                viewportSize: model.viewportSize,
                minimapSize: BoardSize(width: 1, height: 1)
            )
            let order = navigator.readingOrder
            guard !order.isEmpty else { return false }
            let current = model.selectedIslandID.flatMap { order.firstIndex(of: $0) }
            let index: Int
            if let current {
                index = forward ? (current + 1) % order.count : (current - 1 + order.count) % order.count
            } else {
                index = forward ? 0 : order.count - 1
            }
            return model.fit(order[index])
        }
    }
}

// MARK: - Default island placeholder

extension BaseCanvasView where IslandContent == DefaultIslandPlaceholder {
    public init(model: BaseCanvasModel) {
        self.init(model: model, islandContent: { DefaultIslandPlaceholder(object: $0) })
    }
}

public struct DefaultIslandPlaceholder: View {
    let object: CanvasObject

    public init(object: CanvasObject) {
        self.object = object
    }

    public var body: some View {
        RoundedRectangle(cornerRadius: Space.md)
            .strokeBorder(.secondary.opacity(0.4))
            .background(.quaternary.opacity(0.12), in: RoundedRectangle(cornerRadius: Space.md))
            .overlay(
                Text(object.label ?? object.id)
                    .font(Typography.label)
                    .foregroundStyle(.secondary)
                    .padding(Space.sm)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            )
    }
}

// MARK: - Trackpad/scroll gesture catcher

/// SwiftUI has no generic two-finger-scroll gesture outside `ScrollView`. Plain scroll pans; ⌘-scroll or pinch zooms.
private struct GestureCatcher: NSViewRepresentable {
    enum NavigatorKey {
        case fitAll
        case fitSelected
        case cycle(forward: Bool)
    }

    let onPan: (CGSize) -> Void
    let onZoomFactor: (CGFloat, CGPoint) -> Void
    let onPaste: () -> Void
    let onDictatedText: ((String) -> Void)?
    let onClearBoard: (() -> Void)?
    let onDuplicateBoard: (() -> Void)?
    let onDropImage: (URL) -> Void
    let onNavigatorKey: (NavigatorKey) -> Bool
    let taskAreaHit: (CGPoint) -> (UUID, TaskAreaPart)?
    let onTaskAreaClick: (UUID, TaskAreaPart) -> Void
    let onTaskAreaDrag: (UUID, CGSize) -> Void
    let onTaskAreaDrop: (UUID) -> Void

    func makeNSView(context: Context) -> CatcherView {
        let view = CatcherView()
        view.onPan = onPan
        view.onZoomFactor = onZoomFactor
        view.onPaste = onPaste
        view.onDictatedText = onDictatedText
        view.onClearBoard = onClearBoard
        view.onDuplicateBoard = onDuplicateBoard
        view.onDropImage = onDropImage
        view.onNavigatorKey = onNavigatorKey
        wireTaskAreas(view)
        return view
    }

    func updateNSView(_ nsView: CatcherView, context: Context) {
        nsView.onPan = onPan
        nsView.onZoomFactor = onZoomFactor
        nsView.onPaste = onPaste
        nsView.onDictatedText = onDictatedText
        nsView.onClearBoard = onClearBoard
        nsView.onDuplicateBoard = onDuplicateBoard
        nsView.onDropImage = onDropImage
        nsView.onNavigatorKey = onNavigatorKey
        wireTaskAreas(nsView)
    }

    private func wireTaskAreas(_ view: CatcherView) {
        view.taskAreaHit = taskAreaHit
        view.onTaskAreaClick = onTaskAreaClick
        view.onTaskAreaDrag = onTaskAreaDrag
        view.onTaskAreaDrop = onTaskAreaDrop
    }

    final class CatcherView: NSView {
        var onPan: (CGSize) -> Void = { _ in }
        var onZoomFactor: (CGFloat, CGPoint) -> Void = { _, _ in }
        var onPaste: () -> Void = {}
        /// When set, the board tells Accessibility it is an empty editable text area so Wispr Flow can insert its words.
        var onDictatedText: ((String) -> Void)?
        var onClearBoard: (() -> Void)?
        var onDuplicateBoard: (() -> Void)?
        var onDropImage: (URL) -> Void = { _ in }
        var onNavigatorKey: (NavigatorKey) -> Bool = { _ in false }
        var taskAreaHit: (CGPoint) -> (UUID, TaskAreaPart)? = { _ in nil }
        var onTaskAreaClick: (UUID, TaskAreaPart) -> Void = { _, _ in }
        var onTaskAreaDrag: (UUID, CGSize) -> Void = { _, _ in }
        var onTaskAreaDrop: (UUID) -> Void = { _ in }
        private var areaPress: (id: UUID, part: TaskAreaPart, start: CGPoint, dragging: Bool)?

        // Top-left origin, matching SwiftUI, so event locations go to the model unflipped.
        override var isFlipped: Bool { true }

        // MARK: - Paste

        /// A responder, not a global ⌘V command, so a focused text field or `WKWebView` keeps its own paste.
        override var acceptsFirstResponder: Bool { true }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            registerForDraggedTypes([.fileURL])
            NotificationCenter.default.removeObserver(self, name: WisprMode.keyDownNotification, object: nil)
            if window != nil {
                NotificationCenter.default.addObserver(self, selector: #selector(wisprKeyDown),
                                                       name: WisprMode.keyDownNotification, object: nil)
            }
        }

        /// Wispr needs a text target, so the board takes the keyboard unless a text field or caret has it.
        @objc private func wisprKeyDown() {
            guard isDictationTarget, let window, !isHiddenOrHasHiddenAncestor else {
                WisprLog.line("board skipped focus target=\(isDictationTarget) window=\(window != nil) hidden=\(isHiddenOrHasHiddenAncestor)")
                return
            }
            let current = window.firstResponder
            let name = current.map { String(describing: type(of: $0)) } ?? "nil"
            if current === self || current is NSText || current is NSTextView {
                WisprLog.line("focus kept responder=\(name) key=\(window.isKeyWindow)")
                return
            }
            let took = window.makeFirstResponder(self)
            WisprLog.line("board took focus from=\(name) ok=\(took) key=\(window.isKeyWindow)")
        }

        override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
            imageURL(from: sender.draggingPasteboard) == nil ? [] : .copy
        }

        override func prepareForDragOperation(_ sender: NSDraggingInfo) -> Bool {
            imageURL(from: sender.draggingPasteboard) != nil
        }

        override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
            guard let url = imageURL(from: sender.draggingPasteboard) else { return false }
            onDropImage(url)
            return true
        }

        /// This view sits below the islands, so a click reaching it is on empty ground.
        override func mouseDown(with event: NSEvent) {
            window?.makeFirstResponder(self)
            // Task areas have no SwiftUI hit testing, so their clicks land here.
            let point = location(of: event)
            if let (id, part) = taskAreaHit(point) {
                Trace.line("task area hit task=\(BoardTaskStore.traceID(id)) part=\(part.rawValue)")
                areaPress = (id, part, point, false)
                return
            }
            areaPress = nil
            super.mouseDown(with: event)
        }

        /// A press that moves under 4 pt stays a click; the × never drags.
        override func mouseDragged(with event: NSEvent) {
            guard var press = areaPress else { return super.mouseDragged(with: event) }
            guard press.part != .close else { return }
            let point = location(of: event)
            let translation = CGSize(width: point.x - press.start.x, height: point.y - press.start.y)
            if !press.dragging, hypot(translation.width, translation.height) >= 4 {
                press.dragging = true
                areaPress = press
            }
            if press.dragging { onTaskAreaDrag(press.id, translation) }
        }

        override func mouseUp(with event: NSEvent) {
            guard let press = areaPress else { return super.mouseUp(with: event) }
            areaPress = nil
            if press.dragging {
                let point = location(of: event)
                onTaskAreaDrag(press.id, CGSize(width: point.x - press.start.x, height: point.y - press.start.y))
                onTaskAreaDrop(press.id)
            } else {
                onTaskAreaClick(press.id, press.part)
            }
        }

        /// Not an override: the Edit menu finds `paste(_:)` by selector on the responder chain.
        @objc func paste(_ sender: Any?) {
            onPaste()
        }

        // MARK: - Wispr mode: an empty text area to Accessibility

        private var isDictationTarget: Bool { onDictatedText != nil }

        override func isAccessibilityElement() -> Bool {
            isDictationTarget || super.isAccessibilityElement()
        }

        override func accessibilityRole() -> NSAccessibility.Role? {
            isDictationTarget ? .textArea : super.accessibilityRole()
        }

        override func accessibilityLabel() -> String? {
            isDictationTarget ? "Bicycle board" : super.accessibilityLabel()
        }

        override func isAccessibilityEnabled() -> Bool {
            isDictationTarget || super.isAccessibilityEnabled()
        }

        override func accessibilityValue() -> Any? {
            isDictationTarget ? "" : super.accessibilityValue()
        }

        override func accessibilitySelectedText() -> String? {
            isDictationTarget ? "" : super.accessibilitySelectedText()
        }

        override func accessibilitySelectedTextRange() -> NSRange {
            isDictationTarget ? NSRange(location: 0, length: 0) : super.accessibilitySelectedTextRange()
        }

        override func accessibilityNumberOfCharacters() -> Int {
            isDictationTarget ? 0 : super.accessibilityNumberOfCharacters()
        }

        override func accessibilityInsertionPointLineNumber() -> Int {
            isDictationTarget ? 0 : super.accessibilityInsertionPointLineNumber()
        }

        override func isAccessibilitySelectorAllowed(_ selector: Selector) -> Bool {
            if isDictationTarget,
               selector == #selector(setAccessibilityValue(_:))
                || selector == #selector(setAccessibilitySelectedText(_:)) {
                return true
            }
            return super.isAccessibilitySelectorAllowed(selector)
        }

        override func setAccessibilityValue(_ value: Any?) {
            guard let onDictatedText else { return super.setAccessibilityValue(value) }
            takeDictated(value as? String, onDictatedText)
        }

        override func setAccessibilitySelectedText(_ text: String?) {
            guard let onDictatedText else { return super.setAccessibilitySelectedText(text) }
            takeDictated(text, onDictatedText)
        }

        private func takeDictated(_ text: String?, _ deliver: (String) -> Void) {
            let trimmed = text?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard !trimmed.isEmpty else { return }
            WisprLog.line("board took an Accessibility insert chars=\(trimmed.count)")
            deliver(trimmed)
        }

        override func keyDown(with event: NSEvent) {
            let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            let handled: Bool
            if event.keyCode == 48 { // Tab
                handled = onNavigatorKey(.cycle(forward: !modifiers.contains(.shift)))
            } else if modifiers == [.shift], event.charactersIgnoringModifiers == "1" {
                handled = onNavigatorKey(.fitAll)
            } else if modifiers == [.shift], event.charactersIgnoringModifiers == "2" {
                handled = onNavigatorKey(.fitSelected)
            } else {
                handled = false
            }

            if !handled {
                super.keyDown(with: event)
            }
        }

        override func menu(for event: NSEvent) -> NSMenu? {
            let menu = NSMenu()
            let item = NSMenuItem(title: "Paste", action: #selector(paste(_:)), keyEquivalent: "v")
            item.image = Self.symbol("doc.on.clipboard")
            item.target = self
            menu.addItem(item)
            if onDuplicateBoard != nil {
                menu.addItem(.separator())
                let duplicate = NSMenuItem(title: "Duplicate", action: #selector(duplicateBoard(_:)),
                                           keyEquivalent: "")
                duplicate.image = Self.symbol("plus.square.on.square")
                duplicate.target = self
                menu.addItem(duplicate)
            }
            if onClearBoard != nil {
                menu.addItem(.separator())
                let clear = NSMenuItem(title: "Clear board", action: #selector(clearBoard(_:)), keyEquivalent: "")
                clear.attributedTitle = NSAttributedString(string: "Clear board", attributes: [
                    .foregroundColor: NSColor.systemRed,
                    .font: NSFont.menuFont(ofSize: 0),
                ])
                clear.image = Self.symbol("eraser", color: .systemRed)
                clear.target = self
                menu.addItem(clear)
            }
            return menu
        }

        private static func symbol(_ name: String, color: NSColor? = nil) -> NSImage? {
            guard let image = NSImage(systemSymbolName: name, accessibilityDescription: nil) else { return nil }
            guard let color else {
                image.isTemplate = true
                return image
            }
            return image.withSymbolConfiguration(.init(paletteColors: [color]))
        }

        @objc func clearBoard(_ sender: Any?) {
            onClearBoard?()
        }

        @objc func duplicateBoard(_ sender: Any?) {
            onDuplicateBoard?()
        }

        override func scrollWheel(with event: NSEvent) {
            // scrollingDelta is content motion (natural scrolling applied); the model moves the camera, so both deltas are negated.
            if event.modifierFlags.contains(.command) {
                let factor = 1 - (event.scrollingDeltaY * 0.01)
                onZoomFactor(factor, location(of: event))
            } else {
                onPan(CGSize(width: -event.scrollingDeltaX, height: -event.scrollingDeltaY))
            }
        }

        override func magnify(with event: NSEvent) {
            onZoomFactor(1 + event.magnification, location(of: event))
        }

        private func location(of event: NSEvent) -> CGPoint {
            convert(event.locationInWindow, from: nil)
        }

        private func imageURL(from pasteboard: NSPasteboard) -> URL? {
            pasteboard.readObjects(forClasses: [NSURL.self], options: nil)?
                .compactMap { $0 as? URL }
                // A PDF is taken by its extension, never decoded here: this runs on every drag update.
                .first { $0.pathExtension.lowercased() == "pdf" || NSImage(contentsOf: $0) != nil }
        }
    }
}

// MARK: - Task area hits (hand run v47)

enum TaskAreaPart: String {
    case label, padding, close
}

/// A plain reference, not observed: writing it never redraws the board.
final class TaskAreaHitFrames {
    static let space = "taskAreaBoard"
    var labels: [UUID: CGRect] = [:]
    var closes: [UUID: CGRect] = [:]

    func keep(_ ids: Set<UUID>) {
        labels = labels.filter { ids.contains($0.key) }
        closes = closes.filter { ids.contains($0.key) }
    }
}
