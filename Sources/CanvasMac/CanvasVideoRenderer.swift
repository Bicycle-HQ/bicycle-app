import Foundation
import Base
import Runtime
import Stage
import Work

enum CanvasVideoRenderer {
    /// Rendering can be compute-bound with no CLI output, so allow 30 quiet minutes.
    private static let renderIdleDeadline: TimeInterval = 30 * 60

    private struct WorkerBrief: Encodable {
        let jobID: String
        let title: String
        let summary: String
        let narration: String
        let evidence: [String]
        let targetUnitTitles: [String]
        let aspectRatio: String

        private enum CodingKeys: String, CodingKey {
            case title, summary, narration, evidence
            case jobID = "job_id"
            case targetUnitTitles = "target_unit_titles"
            case aspectRatio = "aspect_ratio"
        }

        init(_ brief: VideoBrief) {
            jobID = brief.jobID
            title = brief.title
            summary = brief.summary
            narration = brief.narration
            evidence = brief.evidence
            targetUnitTitles = brief.targetUnitTitles
            aspectRatio = "16:9"
        }
    }

    /// Canvas writes the failed shape when a worker exits without one, so a retry can tell unfinished from unreadable.
    private struct WorkerResult: Codable {
        // Optional: a worker that left them out still wrote a usable result.
        let version: Int?
        let jobID: String?
        let status: String
        let videoPath: String?
        let transcriptPath: String?
        let error: String?

        private enum CodingKeys: String, CodingKey {
            case version, status, error
            case jobID = "job_id"
            case videoPath = "video_path"
            case transcriptPath = "transcript_path"
        }

        init(status: String, jobID: String, videoPath: String? = nil,
             transcriptPath: String? = nil, error: String? = nil) {
            version = 1
            self.status = status
            self.jobID = jobID
            self.videoPath = videoPath
            self.transcriptPath = transcriptPath
            self.error = error
        }
    }

    static func render(_ brief: VideoBrief) async -> Result<VideoAsset, VideoRenderFailure> {
        // The narrator has no session of its own; it sends this token to Bicycle.
        let bicycleToken = await BicycleAccount.shared.accessToken() ?? ""
        return await Task.detached(priority: .utility) {
            guard UUID(uuidString: brief.jobID) != nil else {
                return .failure(.failed("Bicycle did not assign a valid video job id."))
            }
            var jobDirectoryURL: URL?
            do {
                let directory = try jobDirectory(for: brief.jobID, create: true)
                jobDirectoryURL = directory
                // Fail now, not after minutes of storyboarding, when the voice engine cannot narrate.
                if let reason = NarrationRendererFactory.unavailableReason(
                    engine: AppSettings.current.ttsEngine,
                    pocketModelInstalled: PocketTTSCache.inspection().isComplete,
                    bicycleBaseURL: FastMode.baseURL
                ) {
                    writeFailureResult(in: directory, brief: brief, detail: reason)
                    return .failure(.failed(reason))
                }
                let input = directory.appendingPathComponent("video-brief.json")
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
                try encoder.encode(WorkerBrief(brief)).write(to: input, options: .atomic)

                guard let binary = SessionDiscovery.candidateBinaries.first(where: {
                    FileManager.default.isExecutableFile(atPath: $0)
                }) else {
                    writeFailureResult(in: directory, brief: brief,
                                       detail: "Claude is not installed or is not executable.")
                    return .failure(.unavailable)
                }
                let home = FileManager.default.homeDirectoryForCurrentUser
                guard FileManager.default.fileExists(atPath: VideoWorkerPrompt.skillFile(home: home).path) else {
                    let detail = "The \(VideoWorkerPrompt.skillName) skill is not installed in ~/.claude/skills. Relaunch Bicycle to install it."
                    writeFailureResult(in: directory, brief: brief, detail: detail)
                    return .failure(.failed(detail))
                }
                let prompt = VideoWorkerPrompt.prompt(brief: input.path, workdir: directory.path, jobID: brief.jobID)
                let output = try ProcessRunner.run(
                    binary: binary, args: ["-p", prompt, "--permission-mode", "auto"]
                        + (PrivacyGuard.claudeSettingsJSON(label: "video worker").map { ["--settings", $0] } ?? []),
                    idleTimeout: renderIdleDeadline, readerGrace: 20,
                    label: "canvas-video", currentDirectory: directory,
                    // The job directory cannot reach the checkout's `.env`, so pass the resolved Bicycle address.
                    environmentOverrides: [
                        "CANVAS_VIDEO_NARRATOR": voiceNarratorPath(),
                        "SARAL_BASE_URL": FastMode.baseURL,
                        BicycleAuthorization.environmentKey: bicycleToken,
                    ]
                )
                writeDiagnostics(output, in: directory)
                guard output.status == 0 else {
                    let message = String(decoding: output.stderr.prefix(500), as: UTF8.self)
                    writeFailureResult(
                        in: directory, brief: brief,
                        detail: message.isEmpty ? "Video worker exited with status \(output.status)." : message
                    )
                    return .failure(.failed("Video worker could not finish. The written explanation is still available."))
                }

                let resultURL = directory.appendingPathComponent("result.json")
                guard FileManager.default.fileExists(atPath: resultURL.path) else {
                    writeFailureResult(
                        in: directory, brief: brief,
                        detail: "Video worker exited successfully without writing result.json. See worker.stdout.log and worker.stderr.log."
                    )
                    return .failure(.failed("Video worker finished without a render result. The written explanation is still available."))
                }
                let result: WorkerResult
                do {
                    result = try JSONDecoder().decode(WorkerResult.self, from: Data(contentsOf: resultURL))
                } catch {
                    let kept = directory.appendingPathComponent("result.worker.json")
                    try? FileManager.default.removeItem(at: kept)
                    try? FileManager.default.moveItem(at: resultURL, to: kept)
                    writeFailureResult(
                        in: directory, brief: brief,
                        detail: "Video worker wrote an unreadable result.json (kept as result.worker.json): \(error.localizedDescription)"
                    )
                    return .failure(.failed("Video worker returned an invalid render result. The written explanation is still available."))
                }
                guard result.status == "ready", let renderedPath = result.videoPath else {
                    return .failure(.failed(result.error ?? "Video worker did not produce a ready result."))
                }
                let rendered = URL(fileURLWithPath: renderedPath)
                guard FileManager.default.fileExists(atPath: rendered.path),
                      (try rendered.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0) > 0 else {
                    return .failure(.failed("Video worker reported an unreadable MP4."))
                }
                var name = rendered.lastPathComponent
                if !VideoWorkerPrompt.isServableVideoName(name) { name = "video.mp4" }
                let served = directory.appendingPathComponent(name)
                if rendered.standardizedFileURL != served.standardizedFileURL {
                    try? FileManager.default.removeItem(at: served)
                    try FileManager.default.copyItem(at: rendered, to: served)
                }
                let transcript = result.transcriptPath.flatMap { try? String(contentsOfFile: $0, encoding: .utf8) }
                    ?? brief.narration
                return .success(VideoAsset(
                    source: "canvas-media://\(brief.jobID)/\(name)", transcript: transcript
                ))
            } catch {
                if let directory = jobDirectoryURL {
                    writeFailureResult(
                        in: directory, brief: brief,
                        detail: "Bicycle video worker error: \(error.localizedDescription)"
                    )
                }
                return .failure(.failed("Video worker could not start. The written explanation is still available."))
            }
        }.value
    }

    private static func writeDiagnostics(_ output: ProcessRunner.Output, in directory: URL) {
        try? output.stdout.write(to: directory.appendingPathComponent("worker.stdout.log"), options: .atomic)
        try? output.stderr.write(to: directory.appendingPathComponent("worker.stderr.log"), options: .atomic)
    }

    private static func voiceNarratorPath() -> String {
        let executableDirectory = Bundle.main.executableURL?.deletingLastPathComponent()
            ?? URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent()
        return executableDirectory.appendingPathComponent("CanvasVoiceNarrator").path
    }

    private static func writeFailureResult(in directory: URL, brief: VideoBrief, detail: String) {
        let result = WorkerResult(status: "failed", jobID: brief.jobID, error: detail)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try? encoder.encode(result).write(to: directory.appendingPathComponent("result.json"), options: .atomic)
    }

    /// The UUID check keeps a page-controlled URL from escaping into arbitrary user files.
    static func assetURL(jobID: String, name: String) -> URL? {
        guard UUID(uuidString: jobID) != nil,
              VideoWorkerPrompt.isServableVideoName(name),
              let directory = try? jobDirectory(for: jobID, create: false) else { return nil }
        let candidate = directory.appendingPathComponent(name)
        return FileManager.default.fileExists(atPath: candidate.path) ? candidate : nil
    }

    private static func jobDirectory(for jobID: String, create: Bool) throws -> URL {
        let base = try FileManager.default.url(
            for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: create
        ).appendingPathComponent("Canvas/video-jobs", isDirectory: true)
        if create { try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true) }
        let directory = base.appendingPathComponent(jobID, isDirectory: true)
        if create { try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true) }
        return directory
    }
}
