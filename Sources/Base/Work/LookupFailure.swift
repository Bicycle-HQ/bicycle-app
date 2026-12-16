import Foundation

/// Each case carries a sentence: nothing in this lane fails silently.
public enum LookupFailure: Error, Sendable, Equatable {
    case binaryNotFound(HarnessID)
    case launchFailed(String)
    case commandFailed(status: Int32, stderr: String)
    /// `reason` is what the person hears; `stderr` keeps the full diagnostic for the trace.
    case commandFailedExplained(status: Int32, stderr: String, reason: String)
    /// The agent was silent for `seconds`; a working run is never stopped on total duration. `partial`: its text so far.
    case idle(seconds: Double, partial: String?)
    /// One tool call stayed in flight for the whole tool cap. `partial` as for `idle`.
    case toolStalled(tool: String, seconds: Double, partial: String?)
    case incompleteOutput
    case envelopeUnparseable(String)
    case payloadIncomplete(missing: [String])
    /// The CLI's `is_error` message, verbatim.
    case agentError(String)
    case cancelled
    /// A programming error: the registry picks the adapter by harness.
    case wrongRunner(LookupVerb)
    /// A board saved by a build that had this harness, read by one that does not.
    case harnessUnavailable(HarnessID)
    /// Not started: too little free space on the working directory's volume (`AgentDiskCheck`).
    case lowDisk(freeBytes: Int64, minimumBytes: Int64)
}
