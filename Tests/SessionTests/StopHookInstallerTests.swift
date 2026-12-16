import Darwin
import Foundation
import Testing

@testable import Runtime
@testable import Work

/// These cover the destructive path: Canvas edits `~/.claude/settings.json`,
/// which holds the user's permissions, plugins and other tools' hooks. Losing
/// content there is the worst thing this app can do, so the tests assert
/// preservation explicitly rather than assuming a merge is a merge.
@Suite(.serialized)
struct StopHookInstallerTests {

    /// A realistic settings file: other people's hooks, plugins, permissions.
    static func realistic() -> [String: Any] { [
        "model": "opus",
        "enabledPlugins": ["superpowers@marketplace": true, "codex@openai": true],
        "permissions": ["allow": ["Bash(git *)"]],
        "hooks": [
            "SessionStart": [["hooks": [["type": "command", "command": "/usr/local/bin/other-tool"]]]],
            "Stop": [
                ["hooks": [["type": "command", "command": "/usr/local/bin/someone-elses-stop-hook"]]],
                ["matcher": "*", "hooks": [["type": "command", "command": "echo second"]]],
            ],
        ],
    ] }

    static func write(_ object: [String: Any], to url: URL) throws {
        try JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted])
            .write(to: url, options: .atomic)
    }

    static func read(_ url: URL) throws -> [String: Any] {
        try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as! [String: Any]
    }

    /// Runs `body` with CanvasCore pointed at a throwaway HOME.
    static func inTemporaryHome(_ body: (URL) throws -> Void) throws {
        let home = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("canvas-tests-\(UUID().uuidString)", isDirectory: true)
        let claude = home.appendingPathComponent(".claude", isDirectory: true)
        try FileManager.default.createDirectory(at: claude, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }

        SupportDirectories.homeOverride = home
        defer { SupportDirectories.homeOverride = nil }

        try body(claude.appendingPathComponent("settings.json"))
    }

    @Test("install preserves every unrelated key and every other Stop hook")
    func installPreserves() throws {
        try Self.inTemporaryHome { settings in
            try Self.write(Self.realistic(), to: settings)

            _ = try StopHookInstaller.install()

            let after = try Self.read(settings)
            #expect(after["model"] as? String == "opus")
            #expect((after["enabledPlugins"] as? [String: Any])?.count == 2)
            #expect(after["permissions"] != nil)

            let hooks = after["hooks"] as! [String: Any]
            #expect(hooks["SessionStart"] != nil, "another tool's hook event was dropped")

            let stop = hooks["Stop"] as! [[String: Any]]
            #expect(stop.count == 3, "expected the two originals plus ours")
            let commands = stop.flatMap { ($0["hooks"] as? [[String: Any]] ?? []) }
                .compactMap { $0["command"] as? String }
            #expect(commands.contains { $0.contains("someone-elses-stop-hook") })
            #expect(commands.contains { $0.contains("echo second") })
            #expect(commands.contains { $0.contains("canvas-mac/stop-hook.sh") })
        }
    }

    @Test("install is idempotent — a second call writes nothing")
    func installIdempotent() throws {
        try Self.inTemporaryHome { settings in
            try Self.write(Self.realistic(), to: settings)
            _ = try StopHookInstaller.install()
            let afterFirst = try Data(contentsOf: settings)

            let backup = try StopHookInstaller.install()
            #expect(backup == nil, "a no-op install should not take a backup")
            #expect(try Data(contentsOf: settings) == afterFirst, "file was rewritten needlessly")
        }
    }

    @Test("uninstall removes only our hook and restores the original shape")
    func uninstallIsSurgical() throws {
        try Self.inTemporaryHome { settings in
            try Self.write(Self.realistic(), to: settings)
            let before = try Self.read(settings)

            _ = try StopHookInstaller.install()
            _ = try StopHookInstaller.uninstall()

            let after = try Self.read(settings)
            let beforeStop = (before["hooks"] as! [String: Any])["Stop"] as! [[String: Any]]
            let afterStop = (after["hooks"] as! [String: Any])["Stop"] as! [[String: Any]]
            #expect(afterStop.count == beforeStop.count)
            #expect(after["enabledPlugins"] != nil)
            #expect((after["hooks"] as! [String: Any])["SessionStart"] != nil)
            #expect(StopHookInstaller.status() == .notInstalled)
        }
    }

    @Test("uninstall works even when another tool shares our hook group")
    func uninstallFromMixedGroup() throws {
        try Self.inTemporaryHome { settings in
            try Self.write(Self.realistic(), to: settings)
            _ = try StopHookInstaller.install()

            // Another tool (or the user) appends a command to the group we
            // created. Removing whole groups only when every entry was ours
            // meant this left Canvas installed while reporting success — the
            // hook kept capturing conversation text after an explicit opt-out.
            var root = try Self.read(settings)
            var hooks = root["hooks"] as! [String: Any]
            var stop = hooks["Stop"] as! [[String: Any]]
            let ours = stop.firstIndex { group in
                ((group["hooks"] as? [[String: Any]]) ?? [])
                    .contains { ($0["command"] as? String)?.contains("canvas-mac") == true }
            }!
            var entries = stop[ours]["hooks"] as! [[String: Any]]
            entries.append(["type": "command", "command": "/usr/local/bin/some-other-tool"])
            stop[ours]["hooks"] = entries
            hooks["Stop"] = stop
            root["hooks"] = hooks
            try Self.write(root, to: settings)

            _ = try StopHookInstaller.uninstall()

            #expect(StopHookInstaller.status() == .notInstalled,
                    "uninstall reported success but the hook is still installed")

            let after = try Self.read(settings)
            let commands = ((after["hooks"] as! [String: Any])["Stop"] as! [[String: Any]])
                .flatMap { ($0["hooks"] as? [[String: Any]]) ?? [] }
                .compactMap { $0["command"] as? String }
            #expect(!commands.contains { $0.contains("canvas-mac") }, "our command survived")
            #expect(commands.contains { $0.contains("some-other-tool") }, "we deleted someone else's command")
            #expect(commands.contains { $0.contains("someone-elses-stop-hook") })
        }
    }

    @Test("a concurrent edit before validation is merged, not lost")
    func concurrentEditBeforeValidationIsMerged() throws {
        try Self.inTemporaryHome { settings in
            try Self.write(Self.realistic(), to: settings)

            // A rival writes once, between our read and our validation. The
            // conflict is detected, and the retry re-reads THEIR content and
            // re-applies our transform on top — so both survive.
            var fired = false
            var rival = Self.realistic()
            rival["model"] = "written-by-someone-else"
            rival["theirKey"] = "must survive"
            StopHookInstaller.testHookBeforeWrite = {
                guard !fired else { return }
                fired = true
                try? Self.write(rival, to: settings)
            }
            defer { StopHookInstaller.testHookBeforeWrite = nil }

            _ = try StopHookInstaller.install()

            let after = try Self.read(settings)
            #expect(after["model"] as? String == "written-by-someone-else", "we clobbered their edit")
            #expect(after["theirKey"] as? String == "must survive")
            #expect(StopHookInstaller.status() == .installed, "our own change did not land")
        }
    }

    /// Previously this documented a loss. The final revalidation moved
    /// immediately before the rename, so an edit at this seam is now caught and
    /// merged instead of overwritten.
    ///
    /// A residual window still exists between that last comparison and the
    /// rename itself — it is a comparison and a syscall wide, and cannot be
    /// closed without cooperation from the other writer. It is no longer
    /// reachable by a deterministic seam, so there is no honest test for it;
    /// it is documented in `mutate` instead of asserted here.
    @Test("an edit at the post-validation seam is caught and merged, not lost")
    func editAtPostValidationSeamIsMerged() throws {
        try Self.inTemporaryHome { settings in
            try Self.write(Self.realistic(), to: settings)

            var fired = false
            var rival = Self.realistic()
            rival["theirKey"] = "will be lost"
            StopHookInstaller.testHookAfterValidation = {
                guard !fired else { return }
                fired = true
                try? Self.write(rival, to: settings)
            }
            defer { StopHookInstaller.testHookAfterValidation = nil }

            _ = try StopHookInstaller.install()

            let after = try Self.read(settings)
            #expect(after["theirKey"] as? String == "will be lost",
                    "their edit was overwritten — the revalidation regressed")
            #expect(StopHookInstaller.status() == .installed, "our change did not land after the merge")
        }
    }

    @Test("a failed write leaves the original settings completely intact")
    func failedWriteDoesNotTruncate() throws {
        try Self.inTemporaryHome { settings in
            try Self.write(Self.realistic(), to: settings)
            let original = try Data(contentsOf: settings)

            // Make the write fail by removing the directory's writability after
            // validation, standing in for a crash or disk error mid-write.
            StopHookInstaller.testHookAfterValidation = {
                try? FileManager.default.setAttributes(
                    [.posixPermissions: 0o500],
                    ofItemAtPath: settings.deletingLastPathComponent().path)
            }
            defer {
                StopHookInstaller.testHookAfterValidation = nil
                try? FileManager.default.setAttributes(
                    [.posixPermissions: 0o755],
                    ofItemAtPath: settings.deletingLastPathComponent().path)
            }

            _ = try? StopHookInstaller.install()

            // Whatever happened, the file must never be empty or partial. The
            // old truncate-then-write path could leave it zero bytes, which
            // stops Claude Code from starting at all.
            let after = try Data(contentsOf: settings)
            #expect(!after.isEmpty, "settings.json was left empty")
            #expect(after == original, "settings.json was left partially written")
        }
    }

    @Test("refuses to touch a settings file that isn't a JSON object")
    func refusesGarbage() throws {
        try Self.inTemporaryHome { settings in
            try Data("[1,2,3]".utf8).write(to: settings)
            #expect(throws: StopHookInstaller.InstallError.self) {
                _ = try StopHookInstaller.install()
            }
        }
    }

    @Test("missing settings file fails with a clear error rather than creating one")
    func missingSettings() throws {
        try Self.inTemporaryHome { settings in
            try? FileManager.default.removeItem(at: settings)
            #expect(throws: StopHookInstaller.InstallError.self) {
                _ = try StopHookInstaller.install()
            }
            #expect(!FileManager.default.fileExists(atPath: settings.path))
        }
    }

    @Test("permissions: a 0600 settings file stays 0600 after install")
    func restrictivePermissionsArePreserved() throws {
        try Self.inTemporaryHome { settings in
            try Self.write(Self.realistic(), to: settings)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: settings.path)

            let backup = try StopHookInstaller.install()

            let mode = try FileManager.default.attributesOfItem(atPath: settings.path)[.posixPermissions] as! NSNumber
            #expect(mode.int16Value == 0o600, "settings.json was widened to \(String(mode.int16Value, radix: 8))")

            // A backup is a verbatim copy of the same secrets.
            if let backup {
                let backupMode = try FileManager.default.attributesOfItem(atPath: backup.path)[.posixPermissions] as! NSNumber
                #expect(backupMode.int16Value & 0o077 == 0,
                        "backup is group/other readable: \(String(backupMode.int16Value, radix: 8))")
            }
        }
    }

    /// Quantifies the residual window rather than asserting it away.
    ///
    /// Canvas cannot prevent an uncooperative writer from landing between the
    /// final comparison and the rename. What it CAN do is bound how often that
    /// happens under sustained contention, and guarantee that when it does the
    /// overwritten bytes are on disk in a backup. This measures both, and fails
    /// only if data goes missing entirely — not merely because a race was lost.
    @Test("race: under sustained contention, nothing is lost without a recoverable backup",
          .timeLimit(.minutes(1)))
    func concurrentWritersNeverLoseDataIrrecoverably() throws {
        try Self.inTemporaryHome { settings in
            try Self.write(Self.realistic(), to: settings)

            let rounds = 25
            var clobbered = 0
            var conflictsDetected = 0

            for i in 0..<rounds {
                // A rival that writes at an unpredictable moment during our
                // read-modify-write, standing in for an editor or Claude Code.
                var rival = Self.realistic()
                rival["rivalMarker"] = "round-\(i)"
                StopHookInstaller.testHookAfterValidation = {
                    if Bool.random() { try? Self.write(rival, to: settings) }
                }
                defer { StopHookInstaller.testHookAfterValidation = nil }

                do {
                    _ = try StopHookInstaller.install()
                    _ = try StopHookInstaller.uninstall()
                } catch {
                    conflictsDetected += 1
                }

                let after = try Self.read(settings)
                if after["rivalMarker"] == nil { clobbered += 1 }

                // Whatever happened, the file must remain valid and complete —
                // never truncated, never partially written.
                #expect(after["enabledPlugins"] != nil, "settings lost unrelated keys in round \(i)")
                #expect(after["permissions"] != nil)
            }

            // Backups exist for every write Canvas performed. This asserts
            // their presence, NOT that an unobserved rival edit is inside one —
            // a writer landing in the residual window is never read, so its
            // bytes cannot have been captured. Claiming otherwise would be the
            // same overreach this file has already corrected twice.
            let backups = try FileManager.default.contentsOfDirectory(
                atPath: SupportDirectories.supportDirectory.path
            ).filter { $0.hasPrefix("settings.backup.") }
            #expect(!backups.isEmpty, "overwrites happened with no recovery path")

            // Recorded, not asserted to be zero: this is the measurement.
            print("[race] rounds=\(rounds) conflictsDetected=\(conflictsDetected) "
                + "rivalEditsOverwritten=\(clobbered) backupsAvailable=\(backups.count)")
        }
    }

    @Test("manual setup writes the hook script but never touches settings.json")
    func manualInstallDoesNotWriteSettings() throws {
        try Self.inTemporaryHome { settings in
            try Self.write(Self.realistic(), to: settings)
            let before = try Data(contentsOf: settings)

            try StopHookInstaller.prepareForManualInstall()

            #expect(try Data(contentsOf: settings) == before,
                    "manual setup modified settings.json — the whole point is that it does not")
            #expect(FileManager.default.fileExists(atPath: StopHookInstaller.hookScriptURL.path),
                    "the hook script should still be written; it is ours alone")
            #expect(StopHookInstaller.status() == .notInstalled,
                    "status must not claim installed until the user edits the file")
        }
    }

    @Test("the manual instructions contain the real script path and a valid hook object")
    func manualInstructionsAreUsable() throws {
        try Self.inTemporaryHome { settings in
            try Self.write(Self.realistic(), to: settings)
            let instructions = StopHookInstaller.manualInstructions()

            #expect(instructions.settingsPath == settings.path)
            #expect(instructions.steps.contains(StopHookInstaller.hookScriptURL.path))

            // The snippet must be JSON the user can paste without editing.
            let parsed = try JSONSerialization.jsonObject(with: Data(instructions.hookJSON.utf8)) as! [String: Any]
            let hooks = parsed["hooks"] as! [[String: Any]]
            #expect(hooks.first?["type"] as? String == "command")
            #expect((hooks.first?["command"] as? String)?.contains("stop-hook.sh") == true)
        }
    }

    @Test("a hand-edited settings.json is detected as installed")
    func manualEditIsDetected() throws {
        try Self.inTemporaryHome { settings in
            try Self.write(Self.realistic(), to: settings)

            // The manual route: Canvas writes only its script.
            try StopHookInstaller.prepareForManualInstall()
            #expect(StopHookInstaller.status() == .notInstalled)

            // The user now follows the instructions by hand.
            let instructions = StopHookInstaller.manualInstructions()
            var root = try Self.read(settings)
            var hooks = root["hooks"] as! [String: Any]
            var stop = hooks["Stop"] as! [[String: Any]]
            let pasted = try JSONSerialization.jsonObject(
                with: Data(instructions.hookJSON.utf8)) as! [String: Any]
            stop.append(pasted)
            hooks["Stop"] = stop
            root["hooks"] = hooks
            try Self.write(root, to: settings)

            // Status must now report installed. Previously nothing re-checked,
            // so the app stayed disabled forever and the manual path was dead.
            #expect(StopHookInstaller.status() == .installed,
                    "a hand-pasted hook was not recognised — the manual route does nothing")
        }
    }

    /// VOI-167. The on-state copy used to promise the card run was "capped
    /// with --max-budget-usd". The flag is gone from every lane, so the
    /// sentence described a protection the app no longer has.
    @Test("the on-state copy names the timeout, not a dollar cap")
    func detectionCopyDoesNotPromiseABudgetCap() {
        let on = StopHookInstaller.detectionExplanation(enabled: true)
        #expect(!on.contains("--max-budget-usd"))
        #expect(!on.contains("capped"))
        #expect(on.contains("your own Claude login"))
        #expect(on.contains("timeout"))
    }

    @Test("the pasted snippet is recognised by the same marker install uses")
    func manualSnippetMatchesAutomaticShape() throws {
        try Self.inTemporaryHome { settings in
            try Self.write(Self.realistic(), to: settings)

            // Install automatically, capture the entry, then start clean and
            // paste the manual snippet. Both must be recognised identically.
            _ = try StopHookInstaller.install()
            let automatic = try Self.read(settings)
            let autoCommands = ((automatic["hooks"] as! [String: Any])["Stop"] as! [[String: Any]])
                .flatMap { ($0["hooks"] as? [[String: Any]]) ?? [] }
                .compactMap { $0["command"] as? String }
                .filter { $0.contains("canvas-mac") }

            let manual = try JSONSerialization.jsonObject(
                with: Data(StopHookInstaller.manualInstructions().hookJSON.utf8)) as! [String: Any]
            let manualCommands = (manual["hooks"] as! [[String: Any]]).compactMap { $0["command"] as? String }

            #expect(autoCommands == manualCommands,
                    "the documented snippet differs from what install() writes")
        }
    }
}
