import AppKit
import Base
import Runtime
import KnowledgeBase
import Foundation
import Observation

/// `DevModeStore` is the snapshot routing reads on every call, behind a lock (callers are off the main actor).
/// `DevMode` drives it from the settings window and shortcut; every change goes through it.
final class DevModeStore: @unchecked Sendable {
    static let shared = DevModeStore()

    private let lock = NSLock()
    private var on: Bool
    private var stored: JevThresholds
    private var storedKnobs: BoardRetrievalKnobs
    private var logCalls: Bool
    private var storedUrgencies: Decide.EventUrgencyDefaults
    private var speakOnServer: Bool
    private var storedCloudModels: BicycleCloudModels

    private init() {
        speakOnServer = AppSettings.speakOnServer
        storedCloudModels = AppSettings.storedBicycleCloudModels
        on = AppSettings.devModeOn
        stored = AppSettings.storedJevThresholds
        storedKnobs = AppSettings.storedRetrievalKnobs
        logCalls = AppSettings.logRouterCalls
        storedUrgencies = AppSettings.storedEventUrgencies
        Decide.EventUrgencyDefaults.setCurrent(.effective(devModeOn: on, stored: storedUrgencies))
        BicycleCloudModels.setCurrent(.effective(devModeOn: on, stored: storedCloudModels))
        AgentBriefLog.full = on
    }

    var storedBicycleCloudModels: BicycleCloudModels {
        lock.lock(); defer { lock.unlock() }
        return storedCloudModels
    }

    var storedEventUrgencies: Decide.EventUrgencyDefaults {
        lock.lock(); defer { lock.unlock() }
        return storedUrgencies
    }

    /// Mirrored into `Decide.EventUrgencyDefaults.current`, which CanvasCore producers read.
    var eventUrgencies: Decide.EventUrgencyDefaults {
        lock.lock(); defer { lock.unlock() }
        return Decide.EventUrgencyDefaults.effective(devModeOn: on, stored: storedUrgencies)
    }

    var isOn: Bool {
        lock.lock(); defer { lock.unlock() }
        return on
    }

    var storedThresholds: JevThresholds {
        lock.lock(); defer { lock.unlock() }
        return stored
    }

    /// Stored values while dev mode is on, shipped ones otherwise.
    var effective: JevThresholds {
        lock.lock(); defer { lock.unlock() }
        return JevThresholds.effective(devModeOn: on, stored: stored)
    }

    func effectiveRelevanceFloor(setting: Double?) -> Double? {
        lock.lock(); defer { lock.unlock() }
        return JevThresholds.effectiveRelevanceFloor(devModeOn: on, stored: stored, setting: setting)
    }

    var storedRetrievalKnobs: BoardRetrievalKnobs {
        lock.lock(); defer { lock.unlock() }
        return storedKnobs
    }

    var effectiveRetrieval: BoardRetrievalKnobs {
        lock.lock(); defer { lock.unlock() }
        return BoardRetrievalKnobs.effective(devModeOn: on, stored: storedKnobs)
    }

    var storedLogRouterCalls: Bool {
        lock.lock(); defer { lock.unlock() }
        return logCalls
    }

    /// Only while dev mode and the switch are both on.
    var logsRouterCalls: Bool {
        lock.lock(); defer { lock.unlock() }
        return on && logCalls
    }

    var storedSpeakOnServer: Bool {
        lock.lock(); defer { lock.unlock() }
        return speakOnServer
    }

    /// Always true with dev mode off (the shipped value).
    var speaksOnServer: Bool {
        lock.lock(); defer { lock.unlock() }
        return !on || speakOnServer
    }

    /// For the reranker, which lives in CanvasCore.
    var routerCallLog: (@Sendable (String) -> Void)? {
        guard logsRouterCalls else { return nil }
        let write: @Sendable (String) -> Void = { Trace.line($0) }
        return write
    }

    fileprivate func update(on: Bool? = nil, stored: JevThresholds? = nil,
                            knobs: BoardRetrievalKnobs? = nil, logCalls: Bool? = nil,
                            urgencies: Decide.EventUrgencyDefaults? = nil,
                            speakOnServer: Bool? = nil,
                            cloudModels: BicycleCloudModels? = nil) {
        lock.lock(); defer { lock.unlock() }
        if let speakOnServer { self.speakOnServer = speakOnServer }
        if let cloudModels { self.storedCloudModels = cloudModels }
        if let on { self.on = on }
        if let stored { self.stored = stored }
        if let knobs { self.storedKnobs = knobs }
        if let logCalls { self.logCalls = logCalls }
        if let urgencies { self.storedUrgencies = urgencies }
        Decide.EventUrgencyDefaults.setCurrent(.effective(devModeOn: self.on, stored: storedUrgencies))
        BicycleCloudModels.setCurrent(.effective(devModeOn: self.on, stored: storedCloudModels))
        AgentBriefLog.full = self.on
    }
}

@MainActor
@Observable
final class DevMode {
    static let shared = DevMode()

    private(set) var isOn: Bool
    private(set) var thresholds: JevThresholds
    private(set) var retrieval: BoardRetrievalKnobs
    private(set) var logRouterCalls: Bool
    private(set) var eventUrgencies: Decide.EventUrgencyDefaults
    private(set) var speakOnServer: Bool
    private(set) var cloudModels: BicycleCloudModels

    private init() {
        speakOnServer = DevModeStore.shared.storedSpeakOnServer
        cloudModels = DevModeStore.shared.storedBicycleCloudModels
        isOn = DevModeStore.shared.isOn
        thresholds = DevModeStore.shared.storedThresholds
        retrieval = DevModeStore.shared.storedRetrievalKnobs
        logRouterCalls = DevModeStore.shared.storedLogRouterCalls
        eventUrgencies = DevModeStore.shared.storedEventUrgencies
    }

    @discardableResult
    func toggle() -> Bool {
        isOn.toggle()
        AppSettings.setDevModeOn(isOn)
        DevModeStore.shared.update(on: isOn)
        Trace.line("dev mode \(isOn ? "on" : "off")")
        return isOn
    }

    /// `persist` is false during a slider drag, so a drag writes one row when it ends.
    func set(_ cut: JevThresholds.Cut, to value: Double, persist: Bool = true) {
        apply(thresholds.setting(cut, to: value), persist: persist)
    }

    func setRelevanceFloor(_ value: Double?, persist: Bool = true) {
        var next = thresholds
        next.relevanceFloor = value.map { (Swift.min(Swift.max($0, 0), 1) * 100).rounded() / 100 }
        apply(next, persist: persist)
    }

    func setAnswerSizeIslandFrom(_ value: Double, persist: Bool = true) {
        apply(thresholds.settingAnswerSizeIslandFrom(value), persist: persist)
    }

    func setOneReadingAskBelow(_ value: Double, persist: Bool = true) {
        apply(thresholds.settingOneReadingAskBelow(value), persist: persist)
    }

    func setVisualExplanationNeed(_ value: Double, persist: Bool = true) {
        apply(thresholds.settingVisualExplanationNeed(value), persist: persist)
    }

    func setPasteOpeningWaitSeconds(_ value: Double, persist: Bool = true) {
        apply(thresholds.settingPasteOpeningWaitSeconds(value), persist: persist)
    }

    func setExplainWayMaxPieces(_ value: Double, persist: Bool = true) {
        apply(thresholds.settingExplainWayMaxPieces(value), persist: persist)
    }

    /// Answered questions before a loop asks Jev whether there is enough to start.
    func setLoopEnoughAfter(_ value: Double, persist: Bool = true) {
        apply(thresholds.settingLoopEnoughAfter(value), persist: persist)
    }

    /// The hard cap on a loop's answered questions.
    func setLoopQuestionCap(_ value: Double, persist: Bool = true) {
        apply(thresholds.settingLoopQuestionCap(value), persist: persist)
    }

    func setBriefWaitSeconds(_ value: Double) {
        apply(thresholds.settingBriefWaitSeconds(value), persist: true)
    }

    func setCaretWaitSeconds(_ value: Double) {
        apply(thresholds.settingCaretWaitSeconds(value), persist: true)
    }

    func set(_ knob: BoardRetrievalKnobs.Knob, to value: Double, persist: Bool = true) {
        retrieval = retrieval.setting(knob, to: value)
        DevModeStore.shared.update(knobs: retrieval)
        if persist { AppSettings.setStoredRetrievalKnobs(retrieval) }
    }

    func setUrgency(_ urgency: Urgency, for kind: Decide.NoticeKind) {
        eventUrgencies.urgencies[kind] = urgency
        DevModeStore.shared.update(urgencies: eventUrgencies)
        AppSettings.setStoredEventUrgencies(eventUrgencies)
    }

    func setSpeakOnServer(_ on: Bool) {
        speakOnServer = on
        AppSettings.setSpeakOnServer(on)
        DevModeStore.shared.update(speakOnServer: on)
    }

    func setCloudModels(_ models: BicycleCloudModels) {
        cloudModels = models
        AppSettings.setStoredBicycleCloudModels(models)
        DevModeStore.shared.update(cloudModels: models)
        Trace.line("bicycle cloud models author_effort=\(models.authorEffort?.rawValue ?? BicycleCloudModels.serverDefaultRaw) "
                   + "example_writer_effort=\(models.exampleWriterEffort?.rawValue ?? BicycleCloudModels.serverDefaultRaw) dev_mode=\(isOn ? "on" : "off")")
    }

    func setLogRouterCalls(_ on: Bool) {
        logRouterCalls = on
        AppSettings.setLogRouterCalls(on)
        DevModeStore.shared.update(logCalls: on)
    }

    func persist() {
        AppSettings.setStoredJevThresholds(thresholds)
        AppSettings.setStoredRetrievalKnobs(retrieval)
    }

    /// The log switch is not a tuned value and is left as it is.
    func resetAll() {
        apply(.shipped, persist: true)
        retrieval = .shipped
        DevModeStore.shared.update(knobs: .shipped)
        AppSettings.setStoredRetrievalKnobs(.shipped)
        eventUrgencies = .shipped
        DevModeStore.shared.update(urgencies: .shipped)
        AppSettings.setStoredEventUrgencies(.shipped)
    }

    var isAllShipped: Bool {
        thresholds == .shipped && retrieval == .shipped && eventUrgencies == .shipped
    }

    private func apply(_ next: JevThresholds, persist: Bool) {
        thresholds = next
        DevModeStore.shared.update(stored: next)
        if persist { AppSettings.setStoredJevThresholds(next) }
    }
}

/// App-local monitor: a global one needs Accessibility. No menu item, on purpose.
@MainActor
final class DevModeShortcut {
    private var monitor: Any?
    private let notice = RecordingHUDController()

    /// Matched by character too, for layouts where `/` is elsewhere.
    private static let slashKeyCode: UInt16 = 44

    func install() {
        guard monitor == nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, Self.matches(event) else { return event }
            let on = DevMode.shared.toggle()
            self.notice.showNotice(on ? "Dev mode on" : "Dev mode off",
                                   systemImage: on ? "hammer.fill" : "hammer")
            return nil
        }
    }

    private static func matches(_ event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection([.command, .option, .control, .shift])
        guard flags == [.command, .option] else { return false }
        return event.keyCode == slashKeyCode || event.charactersIgnoringModifiers == "/"
    }
}
