import Foundation

/// The prompt for the companion-video `claude -p` worker, which runs the bundled `explainer-video` skill.
public enum VideoWorkerPrompt {
    public static let skillName = "explainer-video"

    // Whole-disk searches are refused by `PrivacyGuard` (Work), not here.

    public static func skillFile(home: URL) -> URL {
        home.appendingPathComponent(".claude/skills/\(skillName)/SKILL.md")
    }

    /// Letters, digits, `-`, `_` and `.` only, so the name goes into a `canvas-media://` URL unescaped.
    public static func isServableVideoName(_ name: String) -> Bool {
        let allowed = Set("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_.")
        return name.count > 4 && !name.hasPrefix(".") && name.allSatisfy(allowed.contains)
            && name.lowercased().hasSuffix(".mp4")
    }

    /// Every path is absolute: a relative one sends the worker searching the disk for it.
    public static func prompt(brief: String, workdir: String, jobID: String? = nil) -> String {
        let identity = jobID.map { "\"job_id\": \"\($0)\"" } ?? "\"job_id\" copied from the brief's job_id"
        return """
        Use the `\(skillName)` skill to make the video described in \(brief), unattended.

        This is a product-owned, non-interactive render. Nobody is there to answer, so:
        - The work directory is \(workdir). Use it instead of `<root>/videos/<slug>/`, and render to \(workdir)/<slug>.mp4, where <slug> is a short lowercase-hyphenated name for the video's topic (for example `barge-in-decisions.mp4`).
        - Do not stop to show the script or ask anything. Run the script loop to approval, then narrate and render.
        - The narrator is `$CANVAS_VIDEO_NARRATOR`. If it reports the `blocked` route, or any step cannot finish, do not switch voices or improvise: fail.

        Do not finish until you have written \(workdir)/result.json. Always write \"version\": 1 and \(identity) in it. On any failure, write it with status \"failed\" and a concise error. On success, write status \"ready\" with absolute video_path and transcript_path (the approved narration as plain text).

        Never search the disk. Do not run `find`, `mdfind`, `locate` or a recursive `ls` on `/`, `~` or any folder outside \(workdir) and the skill's own folder. Use only \(workdir), the skill's folder and the absolute paths the brief names. If a file you need is not where it is named, do not look for it: work without it, or write result.json with status \"failed\" and an error naming the missing path.
        """
    }
}
