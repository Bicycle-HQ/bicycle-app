import Foundation
import Testing
@testable import Base
@testable import Runtime
@testable import Work

/// Writing one key into `~/.canvas-mac/.env` without damaging the file.
struct CredentialWriterTests {

    static func tempDirectory() -> URL {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("credwriter-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    static func read(_ url: URL) throws -> String {
        try String(contentsOf: url, encoding: .utf8)
    }

    static func permissions(_ url: URL) throws -> Int {
        let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
        return (attrs[.posixPermissions] as? NSNumber)?.intValue ?? 0
    }

    // MARK: - A file that does not exist yet

    @Test("a fresh file is created with the one key in it")
    func createsFreshFile() throws {
        let url = Self.tempDirectory().appendingPathComponent(".env")
        try CredentialWriter.upsert(key: "CLAUDE_CODE_OAUTH_TOKEN", value: "sk-ant-oat01-fake", into: url)
        #expect(try Self.read(url) == "CLAUDE_CODE_OAUTH_TOKEN=sk-ant-oat01-fake\n")
    }

    /// A credential file readable by every process on the machine is the default outcome of `Data.write`, and
    /// it is the wrong one.
    @Test("a created file is readable only by its owner")
    func createsWithOwnerOnlyPermissions() throws {
        let url = Self.tempDirectory().appendingPathComponent(".env")
        try CredentialWriter.upsert(key: "CLAUDE_CODE_OAUTH_TOKEN", value: "sk-ant-oat01-fake", into: url)
        #expect(try Self.permissions(url) == 0o600)
    }

    @Test("a missing parent directory is created")
    func createsParentDirectory() throws {
        let url = Self.tempDirectory()
            .appendingPathComponent("nested", isDirectory: true)
            .appendingPathComponent(".env")
        try CredentialWriter.upsert(key: "ANTHROPIC_API_KEY", value: "sk-ant-api03-fake", into: url)
        #expect(try Self.read(url) == "ANTHROPIC_API_KEY=sk-ant-api03-fake\n")
    }

    // MARK: - A file someone else wrote

    /// The strongest guarantee this type makes, and the one worth a byte-for-byte assertion rather than a
    /// "contains" check.
    @Test("every other line survives unchanged, comments and blanks included")
    func preservesEveryOtherByte() throws {
        let url = Self.tempDirectory().appendingPathComponent(".env")
        let original = """
            # Canvas machine-wide credentials
            # do not commit this file

            OPENAI_API_KEY=sk-openai-existing

            export ANTHROPIC_API_KEY="sk-ant-quoted"
            # trailing note

            """
        try Data(original.utf8).write(to: url)

        try CredentialWriter.upsert(key: "CLAUDE_CODE_OAUTH_TOKEN", value: "sk-ant-oat01-new", into: url)

        #expect(try Self.read(url) == original + "CLAUDE_CODE_OAUTH_TOKEN=sk-ant-oat01-new\n")
    }

    @Test("an existing value for the key is replaced in place, not appended")
    func replacesInPlace() throws {
        let url = Self.tempDirectory().appendingPathComponent(".env")
        try Data("""
            # header
            CLAUDE_CODE_OAUTH_TOKEN=sk-ant-oat01-old
            OPENAI_API_KEY=sk-openai-keepme

            """.utf8).write(to: url)

        try CredentialWriter.upsert(key: "CLAUDE_CODE_OAUTH_TOKEN", value: "sk-ant-oat01-new", into: url)

        #expect(try Self.read(url) == """
            # header
            CLAUDE_CODE_OAUTH_TOKEN=sk-ant-oat01-new
            OPENAI_API_KEY=sk-openai-keepme

            """)
    }

    /// `export KEY=` is the form `DotEnv.parse` already accepts, so a line in that form is the same key and
    /// must be rewritten rather than shadowed by a second declaration further down the file.
    @Test("an export-prefixed declaration is the same key")
    func replacesExportPrefixedLine() throws {
        let url = Self.tempDirectory().appendingPathComponent(".env")
        try Data("export CLAUDE_CODE_OAUTH_TOKEN=\"sk-ant-oat01-old\"\nOTHER=1\n".utf8).write(to: url)

        try CredentialWriter.upsert(key: "CLAUDE_CODE_OAUTH_TOKEN", value: "sk-ant-oat01-new", into: url)

        #expect(try Self.read(url) == "export CLAUDE_CODE_OAUTH_TOKEN=sk-ant-oat01-new\nOTHER=1\n")
    }

    /// A key inside a comment is not a declaration.
    @Test("a commented-out line is left alone and the key is appended")
    func ignoresCommentedDeclarations() throws {
        let url = Self.tempDirectory().appendingPathComponent(".env")
        try Data("# CLAUDE_CODE_OAUTH_TOKEN=sk-ant-oat01-example\nOTHER=1\n".utf8).write(to: url)

        try CredentialWriter.upsert(key: "CLAUDE_CODE_OAUTH_TOKEN", value: "sk-ant-oat01-new", into: url)

        #expect(try Self.read(url) == """
            # CLAUDE_CODE_OAUTH_TOKEN=sk-ant-oat01-example
            OTHER=1
            CLAUDE_CODE_OAUTH_TOKEN=sk-ant-oat01-new

            """)
    }

    /// A hand-edited file often has no final newline.
    @Test("a file with no trailing newline gains one before the append")
    func addsNewlineBeforeAppending() throws {
        let url = Self.tempDirectory().appendingPathComponent(".env")
        try Data("OPENAI_API_KEY=sk-openai-existing".utf8).write(to: url)

        try CredentialWriter.upsert(key: "CLAUDE_CODE_OAUTH_TOKEN", value: "sk-ant-oat01-new", into: url)

        #expect(try Self.read(url) == """
            OPENAI_API_KEY=sk-openai-existing
            CLAUDE_CODE_OAUTH_TOKEN=sk-ant-oat01-new

            """)
    }

    @Test("an existing file keeps owner-only permissions after a rewrite")
    func rewriteRestrictsPermissions() throws {
        let url = Self.tempDirectory().appendingPathComponent(".env")
        try Data("OTHER=1\n".utf8).write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: url.path)

        try CredentialWriter.upsert(key: "CLAUDE_CODE_OAUTH_TOKEN", value: "sk-ant-oat01-new", into: url)

        #expect(try Self.permissions(url) == 0o600)
    }

    // MARK: - What it refuses

    /// A value carrying a newline would write a second, attacker-chosen declaration into the file.
    @Test("surrounding whitespace is trimmed, an embedded newline is refused")
    func trimsAndRefuses() throws {
        let url = Self.tempDirectory().appendingPathComponent(".env")
        try CredentialWriter.upsert(key: "A", value: "  padded  \n", into: url)
        #expect(try Self.read(url) == "A=padded\n")

        #expect(throws: CredentialWriter.Failure.self) {
            try CredentialWriter.upsert(key: "A", value: "one\ntwo", into: url)
        }
        #expect(throws: CredentialWriter.Failure.self) {
            try CredentialWriter.upsert(key: "", value: "x", into: url)
        }
        #expect(throws: CredentialWriter.Failure.self) {
            try CredentialWriter.upsert(key: "A B", value: "x", into: url)
        }
        // The refusals left the good write intact.
        #expect(try Self.read(url) == "A=padded\n")
    }

    @Test("an empty value is refused rather than written as an absent key")
    func refusesEmptyValue() throws {
        let url = Self.tempDirectory().appendingPathComponent(".env")
        #expect(throws: CredentialWriter.Failure.self) {
            try CredentialWriter.upsert(key: "A", value: "   ", into: url)
        }
        #expect(!FileManager.default.fileExists(atPath: url.path))
    }

    // MARK: - What the reader then sees

    /// The pair that matters in production: what this writes, `DotEnv.parse` reads back, and
    /// `VoiceCredential.resolve` finds as the machine-wide fallback.
    @Test("what is written round-trips through the reader that will read it")
    func roundTripsThroughDotEnv() throws {
        let url = Self.tempDirectory().appendingPathComponent(".env")
        try Data("# notes\nOPENAI_API_KEY=sk-openai-existing\n".utf8).write(to: url)
        try CredentialWriter.upsert(key: "CLAUDE_CODE_OAUTH_TOKEN", value: "sk-ant-oat01-fake", into: url)

        let parsed = DotEnv.parse(at: url)
        #expect(parsed["CLAUDE_CODE_OAUTH_TOKEN"] == "sk-ant-oat01-fake")
        #expect(parsed["OPENAI_API_KEY"] == "sk-openai-existing")

        let credential = VoiceCredential.resolve(environment: [:], dotEnv: [:], fallbackDotEnv: parsed)
        #expect(credential?.kind == .claudeOAuth)
    }
}
