import Foundation
import Testing
@testable import Base
@testable import Stage

// 2026-10-28: the companion-video worker ran `find / -name narrate.mjs` and
// `find ~ -maxdepth 6`, and Bicycle took the privacy prompts. The card's
// "Open the video" (`@OpenUrl("file://…/video.mp4")`) opened nothing.

@Suite struct VideoWorkerGuardTests {
    @Test func promptNamesNoRelativeScriptAndForbidsDiskSearch() {
        let prompt = VideoWorkerPrompt.prompt(brief: "/jobs/a/video-brief.json", workdir: "/jobs/a")
        #expect(!prompt.contains("video-gen"))
        #expect(!prompt.contains("narrate.mjs"))
        #expect(prompt.contains("`explainer-video` skill"))
        #expect(prompt.contains("/jobs/a/video-brief.json"))
        #expect(prompt.contains("render to /jobs/a/<slug>.mp4"))
        #expect(prompt.contains("/jobs/a/result.json"))
        #expect(prompt.contains("Never search the disk"))
        #expect(prompt.contains("mdfind"))
        #expect(prompt.contains("status \"failed\" and an error naming the missing path"))
    }

    @Test func skillFileIsClaudeCodePersonalSkill() {
        #expect(VideoWorkerPrompt.skillFile(home: URL(fileURLWithPath: "/Users/x")).path
                == "/Users/x/.claude/skills/explainer-video/SKILL.md")
    }

    @Test func servesNamedVideosOnly() {
        for name in ["barge-in-decisions.mp4", "video.mp4", "Clip.MP4"] {
            #expect(VideoWorkerPrompt.isServableVideoName(name))
        }
        for name in ["", ".mp4", "../x.mp4", "a/b.mp4", "result.json", ".hidden.mp4", "my video.mp4"] {
            #expect(!VideoWorkerPrompt.isServableVideoName(name))
        }
    }

    private let root = URL(fileURLWithPath: "/tmp/canvas-test-video-jobs")
    private func open(_ url: String) -> IslandLink.Resolution? {
        IslandLink.resolve(action: IslandAction(actionType: IslandLink.actionType,
                                                paramsJSON: #"{"url":"\#(url)"}"#, message: ""),
                           videoJobsRoot: root)
    }

    @Test func opensAJobVideo() {
        let id = UUID().uuidString
        #expect(open("file:///tmp/canvas-test-video-jobs/\(id)/video.mp4")
                == .open(URL(fileURLWithPath: "/tmp/canvas-test-video-jobs/\(id)/video.mp4").resolvingSymlinksInPath()))
    }

    @Test func refusesOtherFiles() {
        let id = UUID().uuidString
        for url in ["file:///etc/passwd",
                    "file:///tmp/canvas-test-video-jobs/\(id)/../../x.mp4",
                    "file:///tmp/canvas-test-video-jobs/not-a-uuid/video.mp4",
                    "file:///tmp/canvas-test-video-jobs/\(id)/result.json"] {
            guard case .refused = open(url) else { Issue.record("opened \(url)"); continue }
        }
        #expect(open("https://example.com/a") == .open(URL(string: "https://example.com/a")!))
    }
}
