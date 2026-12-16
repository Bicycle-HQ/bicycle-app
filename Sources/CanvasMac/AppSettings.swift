import Base
import Runtime
import KnowledgeBase
import Decide
import Compose
import Work
import Foundation
import AssemblyCore
import SettingsKit

/// The one settings service. Not `Settings`: SwiftUI owns that name. Falls back to in-memory defaults if the database will not open.
enum AppSettings {

    /// Spoken family names resolve to these saved wire IDs.
    static func preferredBackgroundModel(for familyID: String) -> String {
        let key: String
        switch familyID {
        case ModelCatalog.ID.claudeHaiku45: key = "preferredClaudeHaikuModel"
        case ModelCatalog.ID.claudeSonnet5, ModelCatalog.ID.claudeSonnet55: key = "preferredClaudeSonnetModel"
        case ModelCatalog.ID.claudeOpus5, ModelCatalog.ID.claudeOpus55: key = "preferredClaudeOpusModel"
        case ModelCatalog.ID.claudeFable51: key = "preferredClaudeFableModel"
        case ModelCatalog.ID.gpt56Luna, ModelCatalog.ID.gpt6Luna: key = "preferredCodexLunaModel"
        case ModelCatalog.ID.gpt56Terra: key = "preferredCodexTerraModel"
        case ModelCatalog.ID.gpt56Sol, ModelCatalog.ID.gpt6Sol: key = "preferredCodexSolModel"
        case ModelCatalog.ID.gpt56Astra: key = "preferredCodexAstraModel"
        default: return familyID
        }
        let saved = (try? shared.value(.agent, key))?.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let saved, let model = BackgroundModelCatalog.model(id: saved),
              let family = BackgroundModelCatalog.model(id: familyID),
              model.harness == family.harness, model.tier == family.tier
        else { return familyID }
        return saved
    }

    static let shared: SettingsService = {
        do {
            let service = try SettingsService.standard()
            // Older installs saved the former Claude default explicitly; restore the board-owned default for that legacy value.
            let harness = (try? service.value(.agent, "baseHarness")) ?? Board.Agent.codex.rawValue
            if harness == Board.Agent.codex.rawValue,
               service.settings.workingMemoryModel == ModelCatalog.ID.claudeOpus5 {
                try? service.set(.app, "workingMemoryModel", "")
            }
            return service
        } catch {
            Trace.line("settings database would not open — using defaults: \(error)")
            // Writes are lost at quit, which beats a settings window whose controls do nothing.
            return try! SettingsService(store: try! SettingsStore.inMemory())
        }
    }()

    static var current: VoiceTuningSettings { shared.settings }

    /// One JSON value; absent or unreadable means the defaults.
    static let notificationPolicyKey = "notificationPolicy"

    static var notificationPolicy: NotificationPolicy {
        guard let raw = try? shared.value(.app, notificationPolicyKey),
              let policy = try? JSONDecoder().decode(NotificationPolicy.self, from: Data(raw.utf8))
        else { return NotificationPolicy() }
        return policy
    }

    static func setNotificationPolicy(_ policy: NotificationPolicy) {
        guard let data = try? JSONEncoder().encode(policy) else { return }
        try? shared.set(.app, notificationPolicyKey, String(decoding: data, as: UTF8.self))
    }

    /// Read only when a board is created, never on the voice hot path.
    static var baseHarness: Board.Agent {
        guard let raw = try? shared.value(.agent, "baseHarness"),
              let agent = HarnessRegistry.current.resolve(raw)
        else { return .codex }
        return agent
    }

    /// Absent until "Only new boards"; a later `baseHarness` change asks again.
    static let declinedBoardMoveKey = "declinedBoardMove"

    static var declinedBoardMove: Board.Agent? {
        guard let raw = try? shared.value(.agent, declinedBoardMoveKey),
              !raw.isEmpty,
              let agent = HarnessRegistry.current.resolve(raw) else { return nil }
        return agent
    }

    static func setDeclinedBoardMove(_ agent: Board.Agent?) {
        try? shared.set(.agent, declinedBoardMoveKey, agent?.rawValue ?? "")
    }

    /// Read once per conversation, when the pipeline is built.
    static var boardRetrieval: BoardRetrievalSettings {
        var rows: [String: String] = [:]
        for key in BoardRetrievalSettings.fieldNames {
            if let value = try? shared.value(.app, key) { rows[key] = value }
        }
        return BoardRetrievalSettings(rows: rows)
    }

    static var retrievalEnabled: Bool {
        guard let raw = try? shared.value(.app, BoardRetrievalSettings.enabledKey) else { return false }
        return ["true", "1", "yes"].contains(raw.lowercased())
    }

    /// Seconds to wait after the last whiteboard edit or words before replying to a drawing.
    static let drawingWaitKey = "drawingWaitSeconds"

    static var drawingWaitSeconds: Int {
        guard let raw = try? shared.value(.app, drawingWaitKey),
              let seconds = Int(raw.trimmingCharacters(in: .whitespaces)),
              EditResponseGate.waitRange.contains(TimeInterval(seconds))
        else { return Int(EditResponseGate.defaultWait) }
        return seconds
    }

    static func setDrawingWaitSeconds(_ seconds: Int) {
        try? shared.set(.app, drawingWaitKey, String(seconds))
    }

    /// Saves microphone audio per conversation to compare echo cancellers. Absent means off.
    static let microphoneRecordingKey = "microphoneRecordingEnabled"

    static var microphoneRecordingEnabled: Bool {
        guard let raw = try? shared.value(.app, microphoneRecordingKey) else { return false }
        return ["true", "1", "yes"].contains(raw.lowercased())
    }

    /// Only while dev mode is on; the toggle keeps its value otherwise.
    static var microphoneRecordingActive: Bool {
        DevModeStore.shared.isOn && microphoneRecordingEnabled
    }

    static func setMicrophoneRecordingEnabled(_ enabled: Bool) {
        try? shared.set(.app, microphoneRecordingKey, enabled)
    }

    /// Absent means on. Read live on every event.
    static var telemetryEnabled: Bool { shared.telemetryEnabled }

    static func setTelemetryEnabled(_ enabled: Bool) {
        try? shared.setTelemetryEnabled(enabled)
    }

    /// Absent means on. Read live on every span and request.
    static var traceTextEnabled: Bool { shared.traceTextEnabled }

    static func setTraceTextEnabled(_ enabled: Bool) {
        try? shared.setTraceTextEnabled(enabled)
    }

    static func setBoardRetrieval(_ settings: BoardRetrievalSettings) {
        for (key, value) in settings.rows { try? shared.set(.app, key, value) }
    }

    /// Absent means off. Read once at launch into `DevModeStore`.
    static let devModeKey = "devModeEnabled"

    static var devModeOn: Bool {
        guard let raw = try? shared.value(.app, devModeKey) else { return false }
        return ["true", "1", "yes"].contains(raw.lowercased())
    }

    static func setDevModeOn(_ on: Bool) {
        try? shared.set(.app, devModeKey, on)
    }

    /// "Remote access": control this Mac's boards from the web over Tailscale. Absent means off.
    static let remoteAccessKey = "remoteAccess"

    static var remoteAccessOn: Bool {
        guard let raw = try? shared.value(.app, remoteAccessKey) else { return false }
        return ["true", "1", "yes"].contains(raw.lowercased())
    }

    static func setRemoteAccessOn(_ on: Bool) {
        try? shared.set(.app, remoteAccessKey, on)
    }

    /// Syncs boards with Bicycle Cloud (`/v1/boards`). Hidden; absent means off.
    static let syncBoardsToCloudKey = "syncBoardsToCloud"

    static var syncBoardsToCloud: Bool {
        guard let raw = try? shared.value(.app, syncBoardsToCloudKey) else { return false }
        return ["true", "1", "yes"].contains(raw.lowercased())
    }

    static func setSyncBoardsToCloud(_ on: Bool) {
        try? shared.set(.app, syncBoardsToCloudKey, on)
    }

    /// Stored whether or not dev mode is on; used only while it is.
    static var storedJevThresholds: JevThresholds {
        var rows: [String: String] = [:]
        for key in JevThresholds.storageKeys {
            if let value = try? shared.value(.app, key) { rows[key] = value }
        }
        return JevThresholds(rows: rows)
    }

    static func setStoredJevThresholds(_ thresholds: JevThresholds) {
        for (key, value) in thresholds.rows { try? shared.set(.app, key, value) }
    }

    static var storedRetrievalKnobs: BoardRetrievalKnobs {
        var rows: [String: String] = [:]
        for key in BoardRetrievalKnobs.storageKeys {
            if let value = try? shared.value(.app, key) { rows[key] = value }
        }
        return BoardRetrievalKnobs(rows: rows)
    }

    static func setStoredRetrievalKnobs(_ knobs: BoardRetrievalKnobs) {
        for (key, value) in knobs.rows { try? shared.set(.app, key, value) }
    }

    static var storedEventUrgencies: Decide.EventUrgencyDefaults {
        var rows: [String: String] = [:]
        for key in Decide.EventUrgencyDefaults.storageKeys {
            if let value = try? shared.value(.app, key) { rows[key] = value }
        }
        return Decide.EventUrgencyDefaults(rows: rows)
    }

    static func setStoredEventUrgencies(_ urgencies: Decide.EventUrgencyDefaults) {
        for (key, value) in urgencies.rows { try? shared.set(.app, key, value) }
    }

    /// Absent means off; only while dev mode is on.
    static let logRouterCallsKey = "devLogRouterCalls"

    static var logRouterCalls: Bool {
        guard let raw = try? shared.value(.app, logRouterCallsKey) else { return false }
        return ["true", "1", "yes"].contains(raw.lowercased())
    }

    static func setLogRouterCalls(_ on: Bool) {
        try? shared.set(.app, logRouterCallsKey, on)
    }

    /// Absent means on; only while dev mode is on.
    static let speakOnServerKey = "devSpeakOnServer"

    static var speakOnServer: Bool {
        guard let raw = try? shared.value(.app, speakOnServerKey) else { return true }
        return ["true", "1", "yes"].contains(raw.lowercased())
    }

    static func setSpeakOnServer(_ on: Bool) {
        try? shared.set(.app, speakOnServerKey, on)
    }

    /// Absent means the default efforts; only while dev mode is on.
    static let bicycleCloudAuthorEffortKey = "devBicycleCloudAuthorEffort"
    static let bicycleCloudExampleWriterEffortKey = "devBicycleCloudExampleWriterEffort"

    static var storedBicycleCloudModels: BicycleCloudModels {
        var models = BicycleCloudModels()
        // "default", absent or unknown is the server default.
        if let raw = try? shared.value(.app, bicycleCloudAuthorEffortKey) {
            models.authorEffort = BicycleCloudModels.Effort(rawValue: raw)
        }
        if let raw = try? shared.value(.app, bicycleCloudExampleWriterEffortKey) {
            models.exampleWriterEffort = BicycleCloudModels.Effort(rawValue: raw)
        }
        return models
    }

    static func setStoredBicycleCloudModels(_ models: BicycleCloudModels) {
        try? shared.set(.app, bicycleCloudAuthorEffortKey,
                        models.authorEffort?.rawValue ?? BicycleCloudModels.serverDefaultRaw)
        try? shared.set(.app, bicycleCloudExampleWriterEffortKey,
                        models.exampleWriterEffort?.rawValue ?? BicycleCloudModels.serverDefaultRaw)
    }

    /// One per line; read when a conversation starts.
    static let recognitionKeywordsKey = "recognitionKeywords"

    static var recognitionKeywords: [String] {
        VoiceTranscriptionVocabulary.parseKeywords((try? shared.value(.asr, recognitionKeywordsKey)) ?? "")
    }

    static func setRecognitionKeywords(_ keywords: [String]) {
        try? shared.set(.asr, recognitionKeywordsKey, keywords.joined(separator: "\n"))
    }

    static func setBaseHarness(_ agent: Board.Agent) {
        try? shared.set(.agent, "baseHarness", agent.rawValue)
        // Existing boards still resolve through their own target.
        try? shared.set(.app, "workingMemoryModel", "")
    }

    static var islandRepair: IslandRepairSetting {
        var rows: [String: String] = [:]
        for key in IslandRepairSetting.storageKeys {
            if let value = try? shared.value(.app, key) { rows[key] = value }
        }
        return IslandRepairSetting(rows: rows)
    }

    static func setIslandRepair(_ setting: IslandRepairSetting) {
        for (key, value) in setting.rows { try? shared.set(.app, key, value) }
    }

    static var unsureBand: UnsureBandChoice {
        UnsureBandChoice(stored: try? shared.value(.agent, UnsureBandChoice.storageKey))
    }

    /// `quick`, `standard` or `deep`; absent is `standard`, which adds no line. Same key as the web.
    static let teachingDepthKey = "teachingDepth"

    static var teachingDepth: String {
        let raw = (try? shared.value(.app, teachingDepthKey)) ?? "standard"
        var settings = CoreAssemblerSettings()
        settings.apply(CoreSettings([teachingDepthKey: .string(raw)]))
        return settings.teachingDepth
    }

    static func setTeachingDepth(_ depth: String) {
        try? shared.set(.app, teachingDepthKey, depth)
    }

    static var teachingDepthLine: String? {
        CoreAssemblerSettings(teachingDepth: teachingDepth).teachingDepthLine
    }

    /// Absent means on. Read once per conversation.
    static var speculativeJev: Bool {
        SpeculativeTurnRouter.isOn(stored: try? shared.value(.agent, SpeculativeTurnRouter.storageKey))
    }

    /// "Browse websites by voice (experimental)". Absent means off. Not the older `openBrowserByVoice` key.
    static let browsesWebByVoiceKey = "browseWebByVoice"
    static var browsesWebByVoice: Bool {
        (try? shared.value(.agent, browsesWebByVoiceKey)) == "true"
    }

    static var snapshot: SettingsSnapshot {
        var extra: [String: String] = [:]
        for key in [DecisionRoute.storageKey, DecisionRoute.endpointKey, UnsureBandChoice.storageKey,
                    PermissionLevel.storageKey, BackgroundPermissions.claudeOverrideKey,
                    BackgroundPermissions.codexOverrideKey] {
            if let value = try? shared.value(.agent, key) { extra[key] = value }
        }
        return SettingsSnapshot(settings: current, extraAgentRows: extra)
    }

    /// Run once at launch, before anything dispatches. No-op once a level is stored.
    static func migratePermissionLevels() {
        var rows: [String: String] = [:]
        for key in [PermissionLevel.storageKey, "backgroundPermissionMode", "codexSandbox"] {
            if let value = try? shared.value(.agent, key) { rows[key] = value }
        }
        guard let writes = BackgroundPermissions.migration(agentRows: rows) else { return }
        for (key, value) in writes { try? shared.set(.agent, key, value) }
        Trace.line("settings: permission level set to \(writes[PermissionLevel.storageKey] ?? "?") "
                             + "(claude \(writes["backgroundPermissionMode"] ?? "?"), "
                             + "codex \(writes["codexSandbox"] ?? "?"))")
    }

    static func write(_ rows: [SettingsRow]) {
        for row in rows {
            guard let domain = SettingsDomain(rawValue: row.area.rawValue) else { continue }
            try? shared.set(domain, row.key, row.value)
        }
    }
}
