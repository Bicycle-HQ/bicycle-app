import Foundation

public enum ResumeModel: String, Sendable, Equatable, Codable {
    case none
    /// Known before the run and the run executes under it (Claude `--session-id` / `--resume`).
    case pinnedAtStart
    /// Minted by the harness during the run (Codex `thread.started`); stored after the run answers.
    case learnedAfterRun
}
