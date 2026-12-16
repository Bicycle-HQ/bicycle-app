import AppKit
import Base
import Foundation
import PerceiveCore
import Stage
import Whiteboard
import Work

// A mockup looks like real code. One screen description drives the sketch and both HTML states, and the HTML is checked against it.
// A loop's card is never used: the loop rewrites it from its own state. Every statement carries the card's prefix, so each stage replaces the one before.

@MainActor
final class MockupCards {
    static let shared = MockupCards()

    struct Card {
        let island: String
        let board: UUID
        let prefix: String
        var at: Date
    }

    struct Sketch {
        let id: String
        let summary: String
        let description: ScreenDescription?
        let at: Date
    }

    /// Recorded from the moment a sketch starts, so a request while it runs joins it instead of starting a second.
    struct Pending {
        let id: UUID
        let task: Task<ScreenDescription?, Never>
        let at: Date
    }

    private(set) var cards: [String: Card] = [:]
    private(set) var sketches: [UUID: Sketch] = [:]
    private(set) var pending: [UUID: Pending] = [:]

    func put(_ card: Card) { cards[card.island] = card }
    func put(_ sketch: Sketch, board: UUID) { sketches[board] = sketch }
    func start(_ sketch: Pending, board: UUID) { pending[board] = sketch }
    func finish(_ id: UUID, board: UUID) {
        if pending[board]?.id == id { pending[board] = nil }
    }
}

extension AppModel {
    static let mockupRecentTurns = 6
    static let mockupRecentWindow: TimeInterval = 20 * 60
    static let mockupFollowUpWindow: TimeInterval = 15 * 60
    static let mockupPendingLimit: TimeInterval = 5 * 60
    static let mockupImageCap = 2

    func renderTurnMockup(_ mockup: Decide.MockupRender, boardID: UUID) {
        guard canvasRegistry.coordinator(for: boardID) != nil else {
            Self.trace("render_mockup not started board=\(boardID.uuidString.prefix(8)) reason=no board")
            return
        }
        // The pill shows "Drawing the screen…" for the mockup's whole life.
        let op = TurnLedger.latest
        TurnLedger.mark(op, "render_mockup", .started, background: true)
        let folder = manager.boards.first(where: { $0.id == boardID })?.cwd
        let files = ScreenMockup.namedFiles(voice.boardContextProvider?.record(for: boardID).facts.filesInPlay
            .map(\.source) ?? [])
        let turns = brainstormTurns(boardID: boardID, since: Date().addingTimeInterval(-Self.mockupRecentWindow))
        let request = Self.mockupRequest(mockup.request, recent: turns.words.map(\.text), words: mockup.words)
        let images = Self.mockupImages(pasted: pastedItems(boardID: boardID), conversation: turns.images)
        let realScreen = mockupHasFolder(mockup, folder: folder)
        let project = mockup.hasProjectFolder && folder.map { !$0.isEmpty } == true
            && !manager.hasNoProject(boardID: boardID)
        let cards = MockupCards.shared
        let earlier = cards.sketches[boardID]
            .flatMap { Date().timeIntervalSince($0.at) < Self.mockupFollowUpWindow ? $0 : nil }
        let inFlight = cards.pending[boardID]
            .flatMap { Date().timeIntervalSince($0.at) < Self.mockupPendingLimit ? $0 : nil }
        let started = Date()
        let described: Task<ScreenDescription?, Never>
        let sketch: String
        if let inFlight {
            described = inFlight.task
            sketch = "joined"
        } else if realScreen, let earlier, let description = earlier.description {
            described = Task { description }
            sketch = "kept:" + earlier.id
        } else {
            described = startMockupSketch(request, words: mockup.words, folder: project ? folder : nil, files: files,
                                          images: images,
                                          boardID: boardID, about: mockup.island, started: started,
                                          screenFollows: realScreen)
            sketch = "new"
        }
        Self.trace("render_mockup started board=\(boardID.uuidString.prefix(8))"
                   + " fidelity=\(mockup.fidelity.rawValue) real_screen=\(realScreen ? "yes" : "no")"
                   + " project_folder=\(mockup.hasProjectFolder ? "yes" : "no") sketch=\(sketch)"
                   + " named_files=\(files.count) images=\(images.count) request_chars=\(request.count)")
        guard realScreen, let folder, let coordinator = canvasRegistry.coordinator(for: boardID) else {
            Task {
                let description = await described.value
                Self.endMockup(op, ok: description != nil, reason: "no screen description")
            }
            return
        }
        let kind = ScreenMockup.projectKind(folder: folder)
        let web = kind?.web == true
        Self.trace("render_mockup project kind=\(web ? "web" : "native") reason=\(kind?.reason ?? "folder not found")"
                   + " folder=\(folder)")
        let card = mockupCard(mockup, boardID: boardID, coordinator: coordinator, takesView: sketch.hasPrefix("kept"),
                              web: web)
        let island = card.island
        func ms() -> Int { Int(Date().timeIntervalSince(started) * 1000) }
        Task { [weak self] in
            // The real screen uses the sketch's description, so it waits for it.
            let description = await described.value
            guard let self else { return Self.endMockup(op, ok: false, reason: "app gone") }
            Self.trace("render_mockup description for real screen ok=\(description != nil) ms=\(ms())"
                       + (description.map { " screen=\"\($0.screen)\" view=\($0.view) parts=\($0.parts.count)"
                           + " edits=\($0.edits.count)" } ?? ""))
            let screen = web
                ? await self.writeWebScreen(mockup.words, folder: folder, boardID: boardID, about: mockup.island,
                                            files: files, flow: description?.summary, card: card)
                : await self.writeNativeScreen(mockup.words, folder: folder, boardID: boardID, about: mockup.island,
                                               files: files, description: description, images: images, card: card)
            let blocks = [card.prefix + "_screen", card.prefix + "_note"]
            if let screen, !screen.screens.isEmpty {
                self.writeMockup(island, boardID: boardID, blocks: blocks,
                                 statements: [Self.screenVariants(card.prefix + "_screen", screens: screen.screens),
                                              Self.prose(card.prefix + "_note", screen.caption)])
                self.presentMockupCard(island, boardID: boardID)
                self.voice.announceMilestone(boardID: boardID, context: "Mockup: the real "
                    + (description?.screen ?? "screen") + " is on the card now, as it is and with the change"
                    + (web ? "" : ", ready to try") + ". Say only that, in one short sentence.")
                Self.trace("render_mockup done island=\(island) fidelity=high kind=\(web ? "web" : "native") ok=true"
                           + " ms=\(ms()) screens=\(screen.screens.count) chars=\(screen.screens.map(\.count))")
                Self.endMockup(op, ok: true, reason: "")
            } else {
                let note = screen?.caption ?? (web ? "The real page could not be shown."
                    : "The real screen could not be drawn from the project's code.")
                self.writeMockup(island, boardID: boardID, blocks: [card.prefix + "_note"],
                                 statements: [Self.prose(card.prefix + "_note", note)])
                Self.trace("render_mockup done island=\(island) fidelity=high kind=\(web ? "web" : "native") ok=false"
                           + " ms=\(ms())")
                Self.endMockup(op, ok: false, reason: "no real screen")
            }
        }
    }

    static func endMockup(_ op: UUID?, ok: Bool, reason: String) {
        TurnLedger.mark(op, "render_mockup", Task.isCancelled ? .cancelled : ok ? .done : .failed,
                        reason: ok ? nil : reason)
    }

    private func mockupHasFolder(_ mockup: Decide.MockupRender, folder: String?) -> Bool {
        mockup.drawsRealScreen && folder.map { !$0.isEmpty } == true
    }

    static func mockupImages(pasted: [PastedItem], conversation: [String]) -> [String] {
        let tray = pasted.filter { $0.kind == .image }.sorted { $0.pastedAt > $1.pastedAt }.map(\.text)
        var seen = Set<String>()
        return (tray + conversation.reversed())
            .filter { $0.hasPrefix("/") && FileManager.default.fileExists(atPath: $0) && seen.insert($0).inserted }
            .prefix(mockupImageCap).map { $0 }
    }

    private func startMockupSketch(_ request: String, words: String, folder: String?, files: [String], images: [String],
                                   boardID: UUID, about island: String?, started: Date,
                                   screenFollows: Bool) -> Task<ScreenDescription?, Never> {
        let id = UUID()
        let task = Task { @MainActor [weak self] () -> ScreenDescription? in
            guard let self else { return nil }
            let description = await self.drawMockupSketch(request, words: words, folder: folder, files: files,
                                                          images: images,
                                                          boardID: boardID, about: island, started: started,
                                                          screenFollows: screenFollows)
            MockupCards.shared.finish(id, board: boardID)
            Self.trace("render_mockup sketch ended ms=\(Int(Date().timeIntervalSince(started) * 1000))"
                       + " description=\(description != nil)")
            return description
        }
        MockupCards.shared.start(MockupCards.Pending(id: id, task: task, at: Date()), board: boardID)
        return task
    }

    private func drawMockupSketch(_ request: String, words: String, folder: String?, files: [String], images: [String],
                                  boardID: UUID, about island: String?, started: Date,
                                  screenFollows: Bool) async -> ScreenDescription? {
        func ms() -> Int { Int(Date().timeIntervalSince(started) * 1000) }
        var written = folder != nil
            ? await writeProjectDescription(words, folder: folder!, files: files, images: images, boardID: boardID,
                                            about: island)
            : await Self.writeMockupDescription(request, folder: nil)
        var source = folder != nil ? "code" : "words"
        if folder != nil, written.description == nil {
            Self.trace("render_mockup description from code failed ms=\(ms()) reason=\(written.failure) next=words")
            written = await Self.writeMockupDescription(request, folder: folder)
            source = "words"
        }
        guard let description = written.description else {
            Self.trace("render_mockup sketch ok=false ms=\(ms()) reason=\(written.failure)")
            return nil
        }
        Self.trace("render_mockup description ok=true ms=\(ms()) source=\(source) screen=\"\(description.screen)\""
                   + " view=\(description.view) file=\(description.file) parts=\(description.parts.count)"
                   + " conditional=\(description.parts.filter { !$0.always }.count) state=\"\(description.state)\""
                   + " edits=\(description.edits.map(\.op.rawValue)) reach=\(description.reach != nil)")
        // The sketch draws only what shows in the current state.
        let spec = WireframeSketch.spec(description.current)
        let id = "wire-" + String(UUID().uuidString.lowercased().replacingOccurrences(of: "-", with: "").prefix(8))
        let operation = WireframeSketch.operation(spec, id: id)
        let outcome = await CanvasDrawer(registry: canvasRegistry, boardID: boardID).draw([operation])
        Self.trace("render_mockup sketch ok=\(outcome.wrote) id=\(id) ms=\(ms()) source=\(source)"
                   + " screens=\(spec.screens.count) parts=\(spec.screens.map(\.parts.count)) steps=\(spec.steps.count)"
                   + " marked=\(spec.screens.flatMap(\.parts).filter { $0.mark != .none }.count)"
                   + " notes=\(spec.screens.flatMap(\.parts).filter { $0.note != nil }.count)"
                   + " size=\(Int(operation.geometry?.width ?? 0))x\(Int(operation.geometry?.height ?? 0))")
        Self.trace("render_mockup description summary=" + description.summary.replacingOccurrences(of: "\n", with: " | "))
        guard outcome.wrote else { return description }
        MockupCards.shared.put(MockupCards.Sketch(id: id, summary: description.summary, description: description,
                                                  at: Date()), board: boardID)
        canvasRegistry.coordinator(for: boardID)?.focusDrawing(around: [id])
        // One milestone line per stage; "ready to try" only once the screen is on the card.
        voice.announceMilestone(boardID: boardID, context: screenFollows
            ? "Mockup: a rough sketch of " + description.spokenName + " is on the whiteboard; the real screen"
                + " is still being drawn. Say only that, in one short sentence. Do not say it is ready."
            : "Mockup: the sketch of " + description.spokenName + " is on the whiteboard now. Say only that, in one"
                + " short sentence, naming the screen.")
        return description
    }

    /// The person's words lead the brief; the board adds the conversation.
    private func writeProjectDescription(_ words: String, folder: String, files: [String], images: [String],
                                         boardID: UUID, about island: String?)
        async -> (description: ScreenDescription?, failure: String) {
        let brief = ScreenMockup.describeProjectInstructions(folder: folder, files: files,
                                                             images: images)
        let verb = manager.lookupVerb(forSessionID: manager.boards.first { $0.id == boardID }?.sessionID ?? "")
            ?? HarnessRegistry.current.defaultID
        var choice = AppSettings.current.dispatchDefaults(for: verb)
        choice.effort = .low
        guard let run = startMockupRun(BoardJob(boardID: boardID, words: [words], islandID: island, job: brief.line,
                                                howTo: brief.howTo,
                                                purpose: .author, writes: false, choice: choice)) else {
            return (nil, "run not started")
        }
        Self.trace("render_mockup description run=\(run.id.uuidString.prefix(8)) purpose=author read_only=yes"
                   + " effort=low images=\(images.count)")
        guard let answer = await manager.lookups.answer(for: run.id) else { return (nil, "run ended") }
        let description = [answer.detail, answer.spoken].lazy.compactMap(ScreenDescription.parse).first
        return (description, description == nil ? "not a description" : "")
    }

    /// A mockup job's live feed shows without a click.
    private func startMockupRun(_ job: BoardJob) -> WorkRun? {
        guard let run = manager.run(job) else { return nil }
        workingIslands.showOnDemand(run)
        return run
    }

    private func mockupCard(_ mockup: Decide.MockupRender, boardID: UUID,
                            coordinator: BoardCanvasCoordinator, takesView: Bool, web: Bool) -> MockupCards.Card {
        let cards = MockupCards.shared
        let prefix = Self.newMockupPrefix()
        let hex = String(prefix.dropFirst("mock_".count))
        let waiting = Self.mockupWaiting(web: web)
        func show(_ island: String) {
            if takesView { _ = coordinator.showRequested(Address(surface: island)) }
        }
        if let inView = mockup.island, cards.cards[inView] != nil, coordinator.document[inView] != nil {
            let card = MockupCards.Card(island: inView, board: boardID, prefix: prefix, at: Date())
            cards.put(card)
            writeMockup(inView, boardID: boardID, blocks: [prefix + "_note"],
                        statements: [Self.prose(prefix + "_note", waiting)])
            show(inView)
            Self.trace("render_mockup card=\(inView) why=mockup card in view")
            return card
        }
        if let inView = mockup.island {
            let loopCards = [BrainstormStore.shared.session(board: boardID)?.islandID,
                             AgentRunStore.shared.session(board: boardID)?.islandID,
                             DecisionStore.shared.session(board: boardID)?.islandID].compactMap { $0 }
            let object = coordinator.document[inView]
            let document = object?.island?.document
            var why = ""
            if loopCards.contains(inView) {
                why = "island in view is a loop card"
            } else if object?.island?.islandType != "openui" || document?.kind != "openui" {
                why = "island in view is not openui"
            } else if document?.status != .complete {
                why = "island in view is still written"
            }
            if why.isEmpty {
                let card = MockupCards.Card(island: inView, board: boardID, prefix: prefix, at: Date())
                cards.put(card)
                writeMockup(inView, boardID: boardID, blocks: [prefix + "_note"],
                            statements: [Self.prose(prefix + "_note", waiting)])
                if takesView { _ = coordinator.showRequested(Address(surface: inView, part: prefix + "_note")) }
                Self.trace("render_mockup card=\(inView) why=island in view")
                return card
            }
            Self.trace("render_mockup island in view not used: \(why)")
        }
        let island = "mockup-" + hex
        let text = "root = Card([\(prefix)_note])\n" + Self.prose(prefix + "_note", waiting)
        let document = IslandDocument(text: text, status: .complete,
                                      source: .authored(jobID: UUID(), model: "render_mockup"))
        let parent = coordinator.parentForNewWorkingIsland(clickedIslandID: nil).parent
        coordinator.mintIsland(id: island, type: "openui", title: "How it would look", document: document,
                               parentIslandID: parent, cause: "render_mockup")
        // Shown at mint, as an agent run's card is; the sketch takes the view when it is drawn.
        _ = coordinator.showRequested(Address(surface: island))
        let card = MockupCards.Card(island: island, board: boardID, prefix: prefix, at: Date())
        cards.put(card)
        Self.trace("render_mockup card=\(island) why=new card")
        return card
    }

    /// Presented at real size, so the prototype is in view and clickable.
    private func presentMockupCard(_ island: String, boardID: UUID) {
        guard let coordinator = canvasRegistry.coordinator(for: boardID) else { return }
        let presented = coordinator.canvas.presentedIslandID == island || coordinator.presentIsland(island)
        if !presented { _ = coordinator.showRequested(Address(surface: island)) }
        Self.trace("render_mockup card shown island=\(island) presented=\(presented)")
    }

    static func mockupWaiting(web: Bool) -> String {
        web ? "Making the change in a separate copy of the project and opening the real page, before and after\u{2026}"
            : "Studying the screen's code to draw it as it looks now and with the change\u{2026}"
    }

    /// At most once a second. `stop()` it once the run's answer is in.
    func watchMockupRun(_ run: UUID, card: MockupCards.Card, web: Bool) -> MockupProgress {
        let waiting = Self.mockupWaiting(web: web)
        return MockupProgress(runID: run, lookups: manager.lookups) { [weak self] line in
            let step = line.count > 160 ? String(line.prefix(159)) + "\u{2026}" : line
            self?.writeMockup(card.island, boardID: card.board, blocks: [card.prefix + "_note", card.prefix + "_step"],
                              statements: [Self.prose(card.prefix + "_note", waiting),
                                           Self.prose(card.prefix + "_step", "Now: " + step)],
                              journal: false)
        }
    }

    static func writeMockupDescription(_ request: String,
                                       folder: String?) async -> (description: ScreenDescription?, failure: String) {
        guard let call = await LivePastePlanCall.make(repoPath: folder) else { return (nil, "no route") }
        do {
            let description = ScreenDescription.parse(try await call(ScreenMockup.describeInstructions, request))
            return (description, description == nil ? "not a description" : "")
        } catch {
            return (nil, "call(\(error))")
        }
    }

    struct RealScreen {
        var screens: [String]
        var caption: String
    }

    /// Bicycle follows its sky clock, not the macOS appearance, and its look lives in its design tokens.
    static func mockupRunTime(folder: String) -> ScreenMockup.RunTime {
        let clock = DateFormatter()
        clock.dateFormat = "EEEE HH:mm zzz"
        var accent = ""
        if let color = NSColor.controlAccentColor.usingColorSpace(.sRGB) {
            accent = String(format: "#%02X%02X%02X", Int(color.redComponent * 255),
                            Int(color.greenComponent * 255), Int(color.blueComponent * 255))
        }
        let browsers = [("Google Chrome", "Google Chrome"), ("Chromium", "Chromium"),
                        ("Microsoft Edge", "Microsoft Edge"), ("Brave Browser", "Brave Browser")]
            .map { "/Applications/\($0.0).app/Contents/MacOS/\($0.1)" }
            .filter { FileManager.default.isExecutableFile(atPath: $0) }
        let appearance: String
        var tokens: [String] = []
        if ScreenSnapshots.isBicycle(folder: folder) {
            let sky = SkyClock.shared.palette
            func hex(_ c: SIMD3<Float>) -> String {
                String(format: "#%02X%02X%02X", Int(c.x * 255), Int(c.y * 255), Int(c.z * 255))
            }
            appearance = (sky.isDay ? "Light" : "Dark") + ", set by Bicycle's sky clock from the time of day (the"
                + " macOS appearance does not apply); sky colours now: top \(hex(sky.zenith)), middle"
                + " \(hex(sky.middle)), horizon \(hex(sky.horizon))"
            tokens = ["design/tokens.json", "web/apps/web/src/design/tokens.css"]
                .map { (folder as NSString).appendingPathComponent($0) }
                .filter { FileManager.default.fileExists(atPath: $0) }
        } else {
            let style = UserDefaults.standard.string(forKey: "AppleInterfaceStyle") == "Dark" ? "Dark" : "Light"
            let auto = UserDefaults.standard.bool(forKey: "AppleInterfaceStyleSwitchesAutomatically")
            appearance = "macOS " + style + (auto ? " (switches automatically)" : "")
        }
        return ScreenMockup.RunTime(localTime: clock.string(from: Date()), appearance: appearance,
                                    accentColor: accent, tokens: tokens, browsers: browsers)
    }

    private func writeNativeScreen(_ words: String, folder: String, boardID: UUID, about island: String?,
                                   files: [String],
                                   description: ScreenDescription?, images: [String],
                                   card: MockupCards.Card) async -> RealScreen? {
        let started = Date()
        func ms() -> Int { Int(Date().timeIntervalSince(started) * 1000) }
        let runTime = Self.mockupRunTime(folder: folder)
        let reference = await mockupReference(description, folder: folder, images: images, boardID: boardID)
        let brief = ScreenMockup.nativeInstructions(folder: folder, files: files,
                                                    description: description, reference: reference, runTime: runTime)
        guard let run = startMockupRun(BoardJob(boardID: boardID, words: [words], islandID: island, job: brief.line,
                                                howTo: brief.howTo,
                                                purpose: .author, writes: false)) else {
            Self.trace("render_mockup real screen run not started board=\(boardID.uuidString.prefix(8))")
            return nil
        }
        Self.trace("render_mockup real screen run=\(run.id.uuidString.prefix(8)) board=\(boardID.uuidString.prefix(8))"
                   + " kind=native purpose=author read_only=yes named_files=\(files.count)"
                   + " description=\(description != nil) reference=\(reference?.source.rawValue ?? "none")"
                   + (reference.map { " reference_path=\($0.path)" } ?? "")
                   + " time=\"\(runTime.localTime)\" appearance=\"\(runTime.appearance.prefix(40))\""
                   + " tokens=\(runTime.tokens.count)")
        let progress = watchMockupRun(run.id, card: card, web: false)
        let answer = await manager.lookups.answer(for: run.id)
        progress.stop()
        // The run is told to use `detail`; `spoken` is read too in case it put them there.
        var screen = answer.flatMap { [$0.detail, $0.spoken].lazy.compactMap(ScreenMockup.reply).first }
        if var found = screen, found.filesRead.isEmpty, let answer {
            found.filesRead = ScreenMockup.namedSourceFiles(answer.detail + "\n" + answer.facts)
            screen = found
        }
        Self.trace("render_mockup real screen ok=\(screen != nil) ms=\(ms())"
                   + (screen.map { " screens=\($0.screens.count) chars=\($0.screens.map(\.count)) look=\"\($0.look)\""
                       + " files_read=\($0.filesRead.joined(separator: ","))" }
                      ?? " reason=\(answer == nil ? "run ended" : "not html")"))
        guard var screen else { return nil }
        // One repair call on a mismatch; a mismatch that stays is said on the card.
        var unmatched: [String] = []
        if let description {
            if screen.screens.count < 2 {
                unmatched = ["the run drew only one of the two states"]
            } else {
                unmatched = description.mismatches(now: screen.screens[0], withChange: screen.screens[1])
                Self.trace("render_mockup check ok=\(unmatched.isEmpty) mismatches=\(unmatched.count)"
                           + (unmatched.isEmpty ? "" : " first=\"\(unmatched[0])\""))
                if !unmatched.isEmpty,
                   let repaired = await Self.repairMockupHTML(screen.screens, description: description,
                                                              mismatches: unmatched, folder: folder) {
                    let after = description.mismatches(now: repaired[0], withChange: repaired[1])
                    Self.trace("render_mockup check repair ok=\(after.isEmpty) mismatches_before=\(unmatched.count)"
                               + " mismatches_after=\(after.count)")
                    if after.count < unmatched.count {
                        screen.screens = repaired
                        unmatched = after
                    }
                } else if !unmatched.isEmpty {
                    Self.trace("render_mockup check repair ok=false reason=no repaired html")
                }
            }
        }
        // The note under the card is one short plain line.
        let file = description.map(\.file).flatMap { $0.isEmpty ? nil : $0 } ?? screen.filesRead.first
        let drawn = (file.map { " from " + URL(fileURLWithPath: $0).lastPathComponent } ?? "")
            + (reference == nil ? " without a picture of the real screen" : "")
        let caption = (drawn.isEmpty ? "" : "Drawn" + drawn + ". ") + "Click to try it."
        return RealScreen(screens: screen.screens, caption: caption)
    }

    private func mockupReference(_ description: ScreenDescription?, folder: String, images: [String],
                                 boardID: UUID) async -> ScreenMockup.Reference? {
        if let pasted = images.first {
            Self.trace("render_mockup reference source=pasted path=\(pasted)")
            return ScreenMockup.Reference(path: pasted, source: .pasted)
        }
        guard let view = description?.view, let key = ScreenSnapshots.key(view) else {
            Self.trace("render_mockup reference source=none reason=view \"\(description?.view ?? "")\" not in the"
                       + " registry (\(ScreenSnapshots.covered.joined(separator: ",")))")
            return nil
        }
        guard ScreenSnapshots.isBicycle(folder: folder) else {
            Self.trace("render_mockup reference source=none reason=project is not Bicycle folder=\(folder)")
            return nil
        }
        let appearance = NSAppearance(named: SkyClock.shared.colorScheme == .dark ? .darkAqua : .aqua)
        let hex = String(UUID().uuidString.lowercased().prefix(8))
        guard let png = await ScreenSnapshots.png(key, model: self, appearance: appearance),
              let file = PasteIntake.saveImageFile(png, ext: "png", islandID: "mockup-reference-\(key)-\(hex)",
                                                   boardID: boardID) else {
            Self.trace("render_mockup reference source=none reason=off-screen render failed view=\(key)")
            return nil
        }
        Self.trace("render_mockup reference source=rendered view=\(key) path=\(file.path) bytes=\(png.count)"
                   + " appearance=\(appearance?.name.rawValue ?? "none")")
        return ScreenMockup.Reference(path: file.path, source: .rendered)
    }

    static func repairMockupHTML(_ screens: [String], description: ScreenDescription, mismatches: [String],
                                 folder: String) async -> [String]? {
        guard screens.count >= 2, let call = await LivePastePlanCall.make(repoPath: folder) else { return nil }
        let message = "The screen description:\n```json\n" + description.json + "\n```\n\nWhat does not match:\n"
            + mismatches.map { "- " + $0 }.joined(separator: "\n")
            + "\n\nThe screen now:\n```html\n" + screens[0] + "\n```\n\nThe screen with the change:\n```html\n"
            + screens[1] + "\n```"
        guard let reply = try? await call(ScreenMockup.htmlRepairInstructions, message),
              let repaired = ScreenMockup.reply(reply), repaired.screens.count >= 2 else { return nil }
        return repaired.screens
    }

    /// The person's files stay untouched; the worktree is removed when the run ends.
    private func writeWebScreen(_ words: String, folder: String, boardID: UUID, about island: String?,
                                files: [String],
                                flow: String?, card: MockupCards.Card) async -> RealScreen? {
        let started = Date()
        func ms() -> Int { Int(Date().timeIntervalSince(started) * 1000) }
        let made = await Task.detached { MockupWorktree.make(folder: folder) }.value
        guard case let .success(tree) = made else {
            if case let .failure(reason) = made {
                Self.trace("render_mockup web worktree ok=false reason=\(reason.text)")
                return RealScreen(screens: [], caption: "The change could not be made in a separate copy of the"
                                  + " project: \(reason.text).")
            }
            return nil
        }
        Self.trace("render_mockup web worktree ok=true tree=\(tree.tree) uncommitted_applied=\(tree.uncommitted)"
                   + " ms=\(ms())")
        let runTime = Self.mockupRunTime(folder: folder)
        let brief = ScreenMockup.webInstructions(folder: folder, worktree: tree.folder, out: tree.out,
                                                 files: files, flow: flow, runTime: runTime)
        guard let run = startMockupRun(BoardJob(boardID: boardID, words: [words], islandID: island, job: brief.line,
                                                howTo: brief.howTo,
                                                purpose: .author, writes: true, cwd: tree.folder)) else {
            Self.trace("render_mockup web run not started board=\(boardID.uuidString.prefix(8))")
            await Task.detached { tree.remove() }.value
            return nil
        }
        Self.trace("render_mockup web run=\(run.id.uuidString.prefix(8)) board=\(boardID.uuidString.prefix(8))"
                   + " kind=web purpose=author writes=worktree cwd=\(tree.folder) browsers=\(runTime.browsers.count)")
        let progress = watchMockupRun(run.id, card: card, web: true)
        let answer = await manager.lookups.answer(for: run.id)
        progress.stop()
        let result = await Task.detached { tree.finish() }.value
        Self.trace("render_mockup web run ended ok=\(answer != nil) ms=\(ms()) now_png=\(result.now != nil)"
                   + " with_change_png=\(result.withChange != nil) changed=\(result.changed.joined(separator: ","))"
                   + " non_frontend=\(result.nonFrontend.joined(separator: ","))"
                   + " diff=\(result.diffPath ?? "none") worktree_removed=\(result.removed)")
        let detail = answer.map { $0.detail + "\n" + $0.spoken } ?? ""
        let page = ScreenMockup.field("Page", in: detail)
        var screens: [String] = []
        if let now = result.now { screens.append(Self.screenshotHTML(now)) }
        if let after = result.withChange {
            if screens.isEmpty { screens.append(Self.missingScreen) }
            screens.append(Self.screenshotHTML(after))
        } else if !screens.isEmpty {
            screens.append("<div style=\"padding:16px;font:14px -apple-system,sans-serif\">The page with the change"
                           + " was not shown.</div>")
        }
        guard !screens.isEmpty else {
            let why = detail.split(separator: "\n").first { $0.lowercased().contains("screenshot") }
            return RealScreen(screens: [], caption: "The real page could not be shown"
                              + (why.map { ": " + $0.trimmingCharacters(in: .whitespaces) } ?? "."))
        }
        let caption = "Screenshots of the real page" + (page.map { " " + $0 } ?? "")
            + ", before and after. Your files are unchanged."
        return RealScreen(screens: screens, caption: caption)
    }

    static let missingScreen = "<div style=\"padding:16px;font:14px -apple-system,sans-serif\">The screen as it is"
        + " now was not drawn.</div>"

    /// A `data:` image, because the card's frame loads nothing else.
    static func screenshotHTML(_ png: Data) -> String {
        guard let source = NSBitmapImageRep(data: png) else { return missingScreen }
        let scale = min(1, 960 / Double(max(1, source.pixelsWide)))
        let width = Int(Double(source.pixelsWide) * scale), height = Int(Double(source.pixelsHigh) * scale)
        var jpeg: Data?
        if let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height, bitsPerSample: 8,
                                      samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                                      bytesPerRow: 0, bitsPerPixel: 0) {
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
            NSGraphicsContext.current?.imageInterpolation = .high
            NSColor.white.setFill()
            NSRect(x: 0, y: 0, width: width, height: height).fill()
            source.draw(in: NSRect(x: 0, y: 0, width: width, height: height), from: .zero, operation: .sourceOver,
                        fraction: 1, respectFlipped: false, hints: nil)
            NSGraphicsContext.restoreGraphicsState()
            jpeg = rep.representation(using: .jpeg, properties: [.compressionFactor: 0.78])
        }
        guard let data = jpeg else { return missingScreen }
        return "<style>body{margin:0}</style><img alt=\"screenshot\" width=\"\(width)\" height=\"\(height)\""
            + " style=\"display:block\" src=\"data:image/jpeg;base64," + data.base64EncodedString() + "\">"
    }

    /// `journal: false` for progress lines, which the final write replaces.
    private func writeMockup(_ island: String, boardID: UUID, blocks: [String], statements: [String],
                             journal: Bool = true) {
        guard let coordinator = canvasRegistry.coordinator(for: boardID), coordinator.document[island] != nil,
              let prefix = blocks.first.map(Self.mockupPrefix) else {
            Self.trace("render_mockup not written island=\(island) reason=island gone")
            return
        }
        coordinator.updateDocument(islandID: island, journal: journal) {
            $0.text = Self.replacingMockup(prefix: prefix, blocks: blocks, statements: statements, in: $0.text)
        }
    }

    static func newMockupPrefix() -> String {
        "mock_" + String(UUID().uuidString.lowercased().replacingOccurrences(of: "-", with: "").prefix(8))
    }

    static func mockupPrefix(_ block: String) -> String {
        let parts = block.split(separator: "_", maxSplits: 2)
        return parts.count >= 2 ? "\(parts[0])_\(parts[1])_" : block + "_"
    }

    static func replacingMockup(prefix: String, blocks: [String], statements: [String], in document: String) -> String {
        var lines = document.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        lines.removeAll { OpenUILang.statementID(of: $0)?.hasPrefix(prefix) == true }
        while let last = lines.last, last.trimmingCharacters(in: .whitespaces).isEmpty { lines.removeLast() }
        if let index = lines.firstIndex(where: { $0.trimmingCharacters(in: .whitespaces).hasPrefix("root = Card([") }),
           let open = lines[index].range(of: "Card(["),
           let close = lines[index][open.upperBound...].firstIndex(of: "]") {
            let line = lines[index]
            let kept = line[open.upperBound..<close].split(separator: ",")
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty && !$0.hasPrefix(prefix) }
            lines[index] = String(line[..<open.upperBound]) + (kept + blocks).joined(separator: ", ")
                + String(line[close...])
        } else {
            lines.insert("root = Card(\(OpenUILang.list(blocks)))", at: 0)
        }
        return (lines + statements).joined(separator: "\n")
    }

    static func prose(_ id: String, _ text: String) -> String {
        OpenUILang.statement(id, "Prose(\(OpenUILang.string(text)))")
    }

    /// A switch needs two states; with one screen the second says the current screen was not drawn.
    static func screenVariants(_ block: String, screens: [String]) -> String {
        func s(_ text: String) -> String { OpenUILang.string(text) }
        let missing = missingScreen
        let pairs: [(String, String)] = screens.count >= 2
            ? [("Now", screens[0]), ("With the change", screens[1])]
            : [("With the change", screens.first ?? missing), ("Now", missing)]
        return OpenUILang.statement(block, "Variants(\(s("How it would look")), [\(pairs.map { s($0.0) }.joined(separator: ", "))],"
                                    + " [\(pairs.map { s($0.1) }.joined(separator: ", "))], \"\", \"\", \"natural\")")
    }

    static func mockupRequest(_ request: String, recent: [String], words: String) -> String {
        let turns = recent.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && $0 != words }
            .suffix(mockupRecentTurns)
        guard !turns.isEmpty else { return request }
        return request + "\nThe person's recent words in this conversation, oldest first:\n"
            + turns.map { "- " + $0 }.joined(separator: "\n")
    }
}

/// Re-arms `withObservationTracking` after each change.
@MainActor
final class MockupProgress {
    static let gap: TimeInterval = 1

    private let runID: UUID
    private weak var lookups: LookupCoordinator?
    private let show: (String) -> Void
    private var ended = false
    private var shown: String?
    private var shownAt = Date.distantPast
    private var waiting = false

    init(runID: UUID, lookups: LookupCoordinator, show: @escaping (String) -> Void) {
        self.runID = runID
        self.lookups = lookups
        self.show = show
        arm()
        refresh()
    }

    func stop() { ended = true }

    private func arm() {
        guard !ended, let lookups else { return }
        withObservationTracking {
            _ = lookups.runs
        } onChange: { [weak self] in
            Task { @MainActor in self?.changed() }
        }
    }

    private func changed() {
        guard !ended else { return }
        arm()
        let wait = Self.gap - Date().timeIntervalSince(shownAt)
        guard wait > 0 else { return refresh() }
        guard !waiting else { return }
        waiting = true
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000))
            self?.waiting = false
            self?.refresh()
        }
    }

    private func refresh() {
        guard !ended, let run = lookups?.runs.first(where: { $0.id == runID }) else { return }
        guard !run.state.isTerminal else {
            ended = true
            return
        }
        guard let line = run.latestActivity?.trimmingCharacters(in: .whitespacesAndNewlines), !line.isEmpty,
              line != shown else { return }
        shown = line
        shownAt = Date()
        show(line)
    }
}
