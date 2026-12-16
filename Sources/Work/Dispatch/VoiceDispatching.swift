import Runtime
import KnowledgeBase
import Base
import Foundation

/// Takes a `ConfirmedBrief`, not a `String`: that is the seal (see `DispatchSink.swift`).
public protocol VoiceDispatching: Sendable {
    func dispatch(_ confirmed: ConfirmedBrief) async throws
    func cancelBackgroundTask(named target: String) async throws

    /// `quietTurn`: the model said nothing this turn, so the app names what it stopped.
    func cancelBackgroundTask(named target: String, quietTurn: Bool) async throws
    func cancelBackgroundTask(named target: String, quietTurn: Bool,
                              operationID: UUID?) async throws

    /// The brief is not passed: the running task's stored brief is reused.
    func rerouteBackgroundTask(task: UUID?, to route: BackgroundRoutePreference,
                               operationID: UUID?) async throws

    /// `site` is what the person named; empty opens Google.
    func openBrowserTab(site: String) async throws

    /// A requirement, not only an extension default: `any VoiceDispatching` binds extension
    /// defaults statically, so a conformer's override would never be reached.
    func dispatchDisposition(_ confirmed: ConfirmedBrief) async throws -> VoiceDispatchDisposition
}

public extension VoiceDispatching {
    func cancelBackgroundTask(named target: String) async throws {}
    /// Defaults to the older call, which stays silent.
    func cancelBackgroundTask(named target: String, quietTurn: Bool) async throws {
        try await cancelBackgroundTask(named: target)
    }
    func cancelBackgroundTask(named target: String, quietTurn: Bool,
                              operationID: UUID?) async throws {
        try await cancelBackgroundTask(named: target, quietTurn: quietTurn)
    }
    func rerouteBackgroundTask(task: UUID?, to route: BackgroundRoutePreference,
                               operationID: UUID?) async throws {}
    func openBrowserTab(site: String) async throws {}
    func dispatchDisposition(_ confirmed: ConfirmedBrief) async throws -> VoiceDispatchDisposition {
        try await dispatch(confirmed)
        return .sent
    }
}

/// A distinct result so the pipeline never reports a second agent that was not sent.
public enum VoiceDispatchDisposition: Sendable, Equatable {
    case sent
    case awaitingBriefReview
    case alreadyInFlight
    /// Delivered to the task already open in the conversation; no run started.
    case sentToOpenTask
}
