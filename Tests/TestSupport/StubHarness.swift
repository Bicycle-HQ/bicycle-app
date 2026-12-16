import Foundation
import Base
import Runtime
import Work

/// An in-process harness proving a harness is added by an adapter alone; spawns nothing and records every call in `recorder`.
struct StubHarness: HarnessAdapter {
    /// What the stub saw, from whichever thread the coordinator ran it on.
    final class Recorder: @unchecked Sendable {
        struct Call: Sendable {
            let request: LookupRequest
            let settings: HarnessRunSettings
            let receivedPermissionHandler: Bool
        }

        private let lock = NSLock()
        private var _calls: [Call] = []
        private var minted = 0
        private var released = false

        var calls: [Call] { lock.lock(); defer { lock.unlock() }; return _calls }

        func record(_ call: Call) -> Int {
            lock.lock(); defer { lock.unlock() }
            _calls.append(call)
            minted += 1
            return minted
        }

        /// Lets every run parked in `.held` mode answer.
        func release() { lock.lock(); released = true; lock.unlock() }
        var isReleased: Bool { lock.lock(); defer { lock.unlock() }; return released }
    }

    enum Mode: Sendable {
        /// Answers at once.
        case answer
        /// Waits until `recorder.release()` or the cancel token fires.
        case held
        /// No executable: `run` fails the way shipped adapters do when their binary is missing.
        case executableMissing
    }

    static let id = HarnessID("stub")

    let recorder: Recorder
    let mode: Mode
    let spoken: String
    /// True makes the stub ask mid-run, the way Claude does.
    let interactiveApprovals: Bool

    init(recorder: Recorder = Recorder(), mode: Mode = .answer, spoken: String = "stub answer",
         interactiveApprovals: Bool = false) {
        self.recorder = recorder
        self.mode = mode
        self.spoken = spoken
        self.interactiveApprovals = interactiveApprovals
    }

    /// The continuation id the stub announces on its `n`th run.
    static func continuationID(_ n: Int) -> String { "stub-thread-\(n)" }

    var id: HarnessID { Self.id }
    var displayName: String { "Stub" }
    var departureSentence: String? { "I'll hand this to the stub." }

    var capabilities: HarnessCapabilities {
        HarnessCapabilities(resume: .learnedAfterRun, forksParentSession: false, interactiveApprovals: interactiveApprovals,
                            modelSelection: false, governance: .none, runOutlivesCanvas: false)
    }

    var dispatchModels: [(id: String, name: String)] { [] }
    var defaultRunSettings: HarnessRunSettings { HarnessRunSettings() }

    func executablePath() -> String? {
        mode == .executableMissing ? nil : "in-process"
    }

    func reasoningEfforts(model: String?) -> [ReasoningEffort] { [.modelDefault] }

    func compatibleEffort(_ effort: ReasoningEffort, model: String) -> ReasoningEffort { .modelDefault }

    /// No model choice and no governance, so nothing from the choice is sent.
    func settings(from choice: DispatchChoice) -> HarnessRunSettings { HarnessRunSettings() }

    func defaultModel(in settings: VoiceTuningSettings) -> String { "" }

    func run(_ request: LookupRequest, settings: HarnessRunSettings,
             cancellation: ProcessRunner.CancelToken?,
             permissionHandler: AgentConversation.PermissionHandler?,
             onActivity: (@Sendable (String) -> Void)?,
             onRawEvent: (@Sendable (AgentStreamEvent) -> Void)?)
        -> Result<LookupAnswer, LookupFailure> {
        let n = recorder.record(.init(request: request, settings: settings,
                                      receivedPermissionHandler: permissionHandler != nil))
        if mode == .executableMissing { return .failure(.binaryNotFound(id)) }
        if cancellation?.isCancelled == true { return .failure(.cancelled) }
        onActivity?("stub working")
        if mode == .held {
            while !recorder.isReleased {
                if cancellation?.isCancelled == true { return .failure(.cancelled) }
                Thread.sleep(forTimeInterval: 0.02)
            }
        }
        return .success(LookupAnswer(spoken: spoken, detail: "stub detail for: \(request.brief)",
                                            sessionID: Self.continuationID(n)))
    }
}
