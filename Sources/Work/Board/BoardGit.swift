import Runtime
import Foundation

/// Reads a board folder's `HEAD` and commits for change runs. Every call runs git and blocks; keep it off the main actor.
public enum BoardGit {

    public static func head(in folder: String) -> String? {
        guard let out = git(["rev-parse", "HEAD"], in: folder), out.status == 0 else { return nil }
        let sha = out.out.trimmingCharacters(in: .whitespacesAndNewlines)
        return sha.isEmpty ? nil : sha
    }

    /// Nil on a detached `HEAD`.
    public static func branch(in folder: String) -> String? {
        guard let out = git(["rev-parse", "--abbrev-ref", "HEAD"], in: folder), out.status == 0 else { return nil }
        let name = out.out.trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty || name == "HEAD" ? nil : name
    }

    /// Newest first, short SHA and subject.
    public static func commits(in folder: String, from start: String, to end: String) -> [String] {
        guard start != end,
              let out = git(["log", "--format=%h %s", "\(start)..\(end)"], in: folder),
              out.status == 0 else { return [] }
        return out.out.split(separator: "\n").map(String.init).filter { !$0.isEmpty }
    }

    // MARK: - git

    static func git(_ args: [String], in cwd: String,
                            timeout: TimeInterval = 30) -> (status: Int32, out: String, err: String)? {
        let binary = ["/usr/bin/git", "/opt/homebrew/bin/git", "/usr/local/bin/git"]
            .first { FileManager.default.isExecutableFile(atPath: $0) }
        guard let binary, let output = try? ProcessRunner.run(
            binary: binary, args: args, idleTimeout: timeout, readerGrace: 5,
            label: ProcessRunner.lookupLabel,
            currentDirectory: URL(fileURLWithPath: cwd, isDirectory: true)
        ) else { return nil }
        return (output.status, String(decoding: output.stdout, as: UTF8.self),
                String(decoding: output.stderr, as: UTF8.self))
    }
}
