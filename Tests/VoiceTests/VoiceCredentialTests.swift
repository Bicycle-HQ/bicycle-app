import Foundation
import Testing
@testable import Base
@testable import Runtime

/// How the voice loop finds a credential to talk to a model with.
struct VoiceCredentialTests {

    static func tempDirectory() -> URL {
        URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("voicecred-\(UUID().uuidString)", isDirectory: true)
    }

    static func writeDotEnv(_ contents: String) throws -> URL {
        let dir = tempDirectory()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent(".env")
        try Data(contents.utf8).write(to: url)
        return url
    }

    // MARK: - Parsing a .env file

    /// A `.env` is edited by hand, so it has to tolerate what hands produce: comments, blank lines, `export`
    /// prefixes, quotes, and padding around the `=`.
    @Test("a hand-written .env parses through comments, exports, quotes and padding")
    func dotEnvParsingToleratesHandWrittenFiles() throws {
        let url = try Self.writeDotEnv("""
            # Canvas local development
            CLAUDE_CODE_OAUTH_TOKEN=sk-ant-oat-plain

            export ANTHROPIC_API_KEY="sk-ant-quoted"
              OPENAI_API_KEY  =  'sk-openai-padded'
            EMPTY=
            # trailing comment line
            """)
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }

        let parsed = DotEnv.parse(at: url)

        #expect(parsed["CLAUDE_CODE_OAUTH_TOKEN"] == "sk-ant-oat-plain")
        #expect(parsed["ANTHROPIC_API_KEY"] == "sk-ant-quoted", "double quotes must be stripped")
        #expect(parsed["OPENAI_API_KEY"] == "sk-openai-padded", "single quotes and padding must be stripped")
        #expect(parsed["EMPTY"] == "", "a declared-but-empty key is present and empty, not absent")
        #expect(parsed["# Canvas local development"] == nil, "comments are not keys")
    }

    /// A value can legitimately contain `=` — tokens and base64 both do.
    @Test("a value containing = is preserved rather than truncated at the first one")
    func valuesMayContainEquals() throws {
        let url = try Self.writeDotEnv("TOKEN=abc=def==\n")
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }

        #expect(DotEnv.parse(at: url)["TOKEN"] == "abc=def==")
    }

    /// An absent file is an ordinary state, not an error: most users will never have a `.env` at all.
    @Test("an absent .env parses to nothing rather than failing")
    func absentDotEnvIsEmpty() {
        let missing = Self.tempDirectory().appendingPathComponent(".env")
        #expect(DotEnv.parse(at: missing).isEmpty)
    }

    // MARK: - Choosing a credential

    /// The local-development path the ticket settled on.
    @Test("a Claude OAuth token in .env is found and identified as an OAuth credential")
    func oauthTokenFromDotEnvIsFound() throws {
        let credential = try #require(VoiceCredential.resolve(
            environment: [:],
            dotEnv: ["CLAUDE_CODE_OAUTH_TOKEN": "sk-ant-oat-local"]
        ))

        #expect(credential.token == "sk-ant-oat-local")
        #expect(credential.kind == .claudeOAuth)
        #expect(credential.wireFormat == .anthropicMessages, "an OAuth token talks to the Messages API")
    }

    /// The seam the ticket asked for, exercised: swapping to a user's own key changes configuration only.
    @Test("a user-supplied Anthropic key is a first-class source, not a special case")
    func anthropicAPIKeyIsAFirstClassSource() throws {
        let credential = try #require(VoiceCredential.resolve(
            environment: ["ANTHROPIC_API_KEY": "sk-ant-user"],
            dotEnv: [:]
        ))

        #expect(credential.token == "sk-ant-user")
        #expect(credential.kind == .anthropicAPIKey)
        #expect(credential.wireFormat == .anthropicMessages)
    }

    /// And an OpenAI key selects a different wire format entirely, which is the point of keeping `wireFormat`
    /// on the credential: the transport is a property of which credential you hold, so no caller has to
    /// branch on provider names.
    @Test("an OpenAI key selects the OpenAI wire format")
    func openAIKeySelectsItsOwnWireFormat() throws {
        let credential = try #require(VoiceCredential.resolve(
            environment: ["OPENAI_API_KEY": "sk-openai-user"],
            dotEnv: [:]
        ))

        #expect(credential.kind == .openAIAPIKey)
        #expect(credential.wireFormat == .openAIResponses)
    }

    /// Precedence, and the reasoning matters more than the order: a `.env` is a per-project file a developer
    /// deliberately placed for THIS project, while environment variables are ambient and set for everything
    /// on the machine.
    @Test("a machine-wide fallback .env unlocks a repo that has none of its own")
    func machineWideFallback() throws {
        // The voice agent is Canvas's own; its key is a machine fact, not a per-repo one.
        let credential = try #require(VoiceCredential.resolve(
            environment: [:],
            dotEnv: [:],
            fallbackDotEnv: ["CLAUDE_CODE_OAUTH_TOKEN": "machine-token"]))
        #expect(credential.token == "machine-token")
    }

    @Test("the repo's own .env and the environment both beat the machine-wide fallback")
    func fallbackIsLast() throws {
        let viaRepo = try #require(VoiceCredential.resolve(
            environment: [:], dotEnv: ["ANTHROPIC_API_KEY": "repo"],
            fallbackDotEnv: ["ANTHROPIC_API_KEY": "machine"]))
        #expect(viaRepo.token == "repo")
        let viaEnv = try #require(VoiceCredential.resolve(
            environment: ["ANTHROPIC_API_KEY": "ambient"], dotEnv: [:],
            fallbackDotEnv: ["ANTHROPIC_API_KEY": "machine"]))
        #expect(viaEnv.token == "ambient")
    }

    @Test("a .env credential beats an ambient environment variable")
    func dotEnvBeatsAmbientEnvironment() throws {
        let credential = try #require(VoiceCredential.resolve(
            environment: ["ANTHROPIC_API_KEY": "sk-ant-ambient"],
            dotEnv: ["CLAUDE_CODE_OAUTH_TOKEN": "sk-ant-oat-local"]
        ))

        #expect(credential.token == "sk-ant-oat-local", "the deliberately-placed per-project file wins")
    }

    /// Within one source, a stated order still has to exist so the result is deterministic when someone sets several.
    @Test("with several keys in one source the order is fixed, not incidental")
    func orderWithinASourceIsDeterministic() throws {
        let credential = try #require(VoiceCredential.resolve(
            environment: [
                "OPENAI_API_KEY": "sk-openai",
                "ANTHROPIC_API_KEY": "sk-ant",
                "CLAUDE_CODE_OAUTH_TOKEN": "sk-oat"
            ],
            dotEnv: [:]
        ))

        #expect(credential.kind == .claudeOAuth, "OAuth first, then Anthropic key, then OpenAI")
    }

    /// No credential is a legitimate first-run state that has to be reportable, not a crash and not an
    /// empty-string token that fails later with an opaque 401.
    @Test("no credential anywhere resolves to nil rather than an empty token")
    func absentCredentialResolvesToNil() {
        #expect(VoiceCredential.resolve(environment: [:], dotEnv: [:]) == nil)
    }

    /// A key present but blank is the same as absent.
    @Test("a blank value is treated as absent, not as a credential")
    func blankValuesAreNotCredentials() {
        #expect(VoiceCredential.resolve(environment: [:], dotEnv: ["ANTHROPIC_API_KEY": ""]) == nil)
        #expect(VoiceCredential.resolve(environment: ["ANTHROPIC_API_KEY": "   "], dotEnv: [:]) == nil)
    }

    /// A credential must never be printable.
    @Test("a credential does not render its token in its description")
    func credentialDoesNotPrintItsToken() throws {
        let credential = try #require(VoiceCredential.resolve(
            environment: [:], dotEnv: ["CLAUDE_CODE_OAUTH_TOKEN": "sk-ant-oat-supersecret"]
        ))

        #expect(!String(describing: credential).contains("supersecret"),
                "String(describing:) must not expose the token")
        #expect(!credential.debugDescription.contains("supersecret"),
                "and neither must the debug description")
        #expect(credential.debugDescription.contains("claudeOAuth"),
                "it should still say which kind it is, which is the useful half")
    }

    // MARK: - What Settings is allowed to know

    /// Settings has to render "Connected" or "Connect Claude", which needs exactly one bit of information
    /// about a file full of secrets.
    @Test("Settings can ask whether a credential is stored without holding one")
    func kindStoredInAFile() throws {
        let empty = try Self.writeDotEnv("# nothing here yet\n")
        #expect(VoiceCredential.kindStored(in: empty) == nil)

        let oauth = try Self.writeDotEnv("CLAUDE_CODE_OAUTH_TOKEN=sk-ant-oat01-secret\n")
        #expect(VoiceCredential.kindStored(in: oauth) == .claudeOAuth)

        let openAI = try Self.writeDotEnv("OPENAI_API_KEY=sk-openai-secret\n")
        #expect(VoiceCredential.kindStored(in: openAI) == .openAIAPIKey)

        // A file that is not there is the first-run state, not an error.
        #expect(VoiceCredential.kindStored(in: Self.tempDirectory().appendingPathComponent(".env")) == nil)
    }
}
