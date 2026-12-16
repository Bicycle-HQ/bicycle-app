import Foundation
import Testing
@testable import Work

/// Reading `claude setup-token` as it actually writes to a terminal.
struct SetupTokenFlowTests {

    // MARK: - Fixtures

    /// A token of the observed shape.
    static let fakeToken =
        "sk-ant-oat01-FAKEfake0123456789_abcdefghijklmnopqrstuvwxyz-ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789xxAA"

    /// The URL the CLI hands out, with the per-run PKCE values replaced.
    static let fullAuthorizationURL =
        "https://claude.com/cai/oauth/authorize?code=true"
        + "&client_id=00000000-0000-0000-0000-000000000000"
        + "&response_type=code"
        + "&redirect_uri=https%3A%2F%2Fplatform.claude.com%2Foauth%2Fcode%2Fcallback"
        + "&scope=user%3Ainference"
        + "&code_challenge=FAKEchallengeFAKEchallengeFAKEchallenge"
        + "&code_challenge_method=S256"
        + "&state=FAKEstateFAKEstateFAKEstateFAKEstate"

    /// What is actually *visible* on the terminal: the CLI truncates the hyperlink's label to the window
    /// width, so the eye sees a URL that stops mid-query-parameter.
    static let truncatedVisibleURL =
        "https://claude.com/cai/oauth/authorize?code=true"
        + "&client_id=00000000-0000-0000-0000-000000000000&response_type=code&redir"

    static let intro =
        "\u{1B}[2G\u{1B}[1mThis\u{1B}[7Gwill\u{1B}[12Gguide\u{1B}[18Gyou\u{1B}[22Gthrough"
        + "\u{1B}[30Glong-lived\u{1B}[41G(1-year)\u{1B}[50Gauth\u{1B}[55Gtoken\u{1B}[61Gsetup"
        + "\u{1B}[67Gfor\u{1B}[71Gyour\u{1B}[76GClaude\u{1B}[83Gaccount.\u{1B}[92GClaude"
        + "\u{1B}[99Gsubscription\u{1B}[112Grequired.\u{1B}[22m\r\r\n"

    static let openingBrowser =
        "\u{1B}[2G\u{1B}[30m\u{00B7}\u{1B}[4G\u{1B}[39mOpening\u{1B}[12Gbrowser"
        + "\u{1B}[20Gto\u{1B}[23Gsign\u{1B}[28Gin\u{2026}\r\r\n"

    static let didntOpenHint =
        "\r\u{1B}[1C\u{1B}[1A\u{1B}[90mBrowser didn't open? "
        + "Use the url below to sign in (c to copy)\u{1B}[39m\r\r\n"

    /// One of the three wrapped rows the CLI paints for the link.
    static let hyperlinkRow =
        "\u{1B}]8;id=3dpi1u;\(fullAuthorizationURL)\u{1B}\\"
        + "\u{1B}[90m\(truncatedVisibleURL)\u{1B}[39m"
        + "\u{1B}]8;;\u{1B}\\\r\r\n"

    static let codePrompt =
        "\u{1B}[2GPaste\u{1B}[8Gcode\u{1B}[13Ghere\u{1B}[18Gif\u{1B}[21Gprompted\u{1B}[30G>\r\r\n"

    static let tokenBlock =
        "\r\u{1B}[1C\u{1B}[8A\u{1B}[K\r\u{1B}[1C\u{1B}[1B\u{1B}[32m"
        + "\u{2713} Long-lived authentication token created successfully!"
        + "\r\u{1B}[1B\u{1B}[39m\u{1B}[K\r\u{1B}[1B Your OAuth token (valid for 1 year):\u{1B}[K"
        + "\r\u{1B}[1B\u{1B}[K\r\u{1B}[1C\u{1B}[1B\u{1B}[33m\(fakeToken)"
        + "\r\u{1B}[1C\u{1B}[2B\u{1B}[90mStore this token securely. "
        + "You won't be able to see it again.\u{1B}[39m\r\r\n"

    /// The last thing the CLI prints.
    static let exportHint =
        "\u{1B}[2G\u{1B}[90mUse\u{1B}[6Gthis\u{1B}[11Gtoken\u{1B}[17Gby\u{1B}[20Gsetting:"
        + "\u{1B}[29Gexport\u{1B}[36GCLAUDE_CODE_OAUTH_TOKEN=<token>\u{1B}[39m\r\r\n"

    /// Everything up to and including the paste prompt — what the buffer holds while a person is still
    /// approving in the browser.
    static var beforeApproval: String {
        intro + openingBrowser + didntOpenHint + hyperlinkRow + hyperlinkRow + hyperlinkRow + codePrompt
    }

    /// The complete run.
    static var wholeRun: String { beforeApproval + tokenBlock + exportHint }

    // MARK: - Rendering the painted screen back to text

    @Test("cursor-column jumps read as the spaces they paint")
    func columnJumpsBecomeWhitespace() {
        let text = SetupTokenFlow.plainText(Self.intro)
        #expect(text.contains("This will guide you through long-lived (1-year) auth token setup"))
        #expect(text.contains("Claude subscription required."))
        // The colour codes themselves must leave nothing behind.
        #expect(!text.contains("\u{1B}"))
        #expect(!text.contains("[1m"))
    }

    @Test("an OSC 8 hyperlink leaves its visible label and no escape bytes")
    func hyperlinkStripsToItsLabel() {
        let text = SetupTokenFlow.plainText(Self.hyperlinkRow)
        #expect(!text.contains("\u{1B}"))
        #expect(!text.contains("]8;"))
        #expect(text.contains(Self.truncatedVisibleURL))
    }

    // MARK: - The authorization URL

    /// The load-bearing assertion of this whole file.
    @Test("the URL comes from the hyperlink target, not the truncated label")
    func authorizationURLPrefersTheHyperlinkTarget() throws {
        let url = try #require(SetupTokenFlow.authorizationURL(in: Self.beforeApproval))
        #expect(url.absoluteString == Self.fullAuthorizationURL)
        #expect(url.absoluteString.contains("&state=FAKEstate"))
    }

    @Test("a plain URL with no hyperlink escape is still found")
    func authorizationURLFallsBackToPlainText() throws {
        let buffer = "Open this to sign in: \(Self.fullAuthorizationURL)\r\n"
        let url = try #require(SetupTokenFlow.authorizationURL(in: buffer))
        #expect(url.absoluteString == Self.fullAuthorizationURL)
    }

    @Test(
        "no URL yet is not a URL",
        arguments: [
            "",
            SetupTokenFlowTests.intro,
            "Welcome to Claude Code v2.1.247\r\n",
        ]
    )
    func authorizationURLIsAbsentUntilPrinted(buffer: String) {
        #expect(SetupTokenFlow.authorizationURL(in: buffer) == nil)
    }

    // MARK: - Did the CLI open the browser itself?

    /// Observed: it does.
    @Test(
        "the CLI announcing its own browser launch is detected",
        arguments: [
            (SetupTokenFlowTests.openingBrowser, true),
            (SetupTokenFlowTests.beforeApproval, true),
            (SetupTokenFlowTests.intro, false),
            ("", false),
        ]
    )
    func browserLaunchAnnouncement(buffer: String, expected: Bool) {
        #expect(SetupTokenFlow.announcedBrowserLaunch(in: buffer) == expected)
    }

    // MARK: - The paste prompt

    @Test(
        "the paste prompt is recognised through its column jumps",
        arguments: [
            (SetupTokenFlowTests.codePrompt, true),
            (SetupTokenFlowTests.beforeApproval, true),
            ("Paste code here if prompted >", true),
            ("  paste  the  code  here:  ", true),
            (SetupTokenFlowTests.intro, false),
            (SetupTokenFlowTests.openingBrowser, false),
            ("", false),
        ]
    )
    func codePromptDetection(buffer: String, expected: Bool) {
        #expect(SetupTokenFlow.looksLikeCodePrompt(buffer) == expected)
    }

    // MARK: - The token

    @Test("the token is lifted out of the repainted success block")
    func tokenIsExtracted() throws {
        let token = try #require(SetupTokenFlow.extractToken(in: Self.wholeRun))
        #expect(token == Self.fakeToken)
    }

    /// The `export CLAUDE_CODE_OAUTH_TOKEN=<token>` hint trails the real token by two lines.
    @Test("the export hint's placeholder is never mistaken for a credential")
    func placeholderIsNotAToken() {
        #expect(SetupTokenFlow.extractToken(in: Self.exportHint) == nil)
    }

    @Test(
        "nothing token-shaped, nothing returned",
        arguments: [
            "",
            SetupTokenFlowTests.beforeApproval,
            "sk-ant-short",
            "Error: Claude subscription required.\r\n",
        ]
    )
    func noTokenYet(buffer: String) {
        #expect(SetupTokenFlow.extractToken(in: buffer) == nil)
    }

    /// Anthropic answered 401 "OAuth access token is invalid", which reads as anything except what it was.
    @Test("a 79-character fragment is rejected, and reported as truncation")
    func fragmentIsRejectedAndVisible() {
        let fragment = "sk-ant-oat01-" + String(repeating: "x", count: 66)
        #expect(fragment.count == 79)
        #expect(SetupTokenFlow.extractToken(in: "   \(fragment)\r\n") == nil)
        #expect(SetupTokenFlow.sawTruncatedToken(in: "   \(fragment)\r\n"),
                "the flow must be able to say WHY nothing was captured")
        #expect(!SetupTokenFlow.sawTruncatedToken(in: Self.wholeRun),
                "a complete token is not a truncation")
        #expect(!SetupTokenFlow.sawTruncatedToken(in: Self.beforeApproval))
    }

    /// The .env holding one clean line is consistent with exactly this — the extractor only ever stores a
    /// contiguous run.
    @Test("a token split across two reads is rejected at the boundary and captured whole after")
    func readBoundaryMidToken() throws {
        let cut = Self.fakeToken.index(Self.fakeToken.startIndex, offsetBy: 79)
        let firstRead = Self.beforeApproval + "   " + Self.fakeToken[..<cut]
        #expect(SetupTokenFlow.extractToken(in: firstRead) == nil,
                "79 characters is a fragment, not a credential")
        let secondRead = firstRead + Self.fakeToken[cut...] + "\r\n"
        #expect(try #require(SetupTokenFlow.extractToken(in: secondRead)) == Self.fakeToken)
    }

    /// What the CLI ACTUALLY paints, from the redacted dump of the fourth failed capture: the token wrapped
    /// by the painter itself into a 79-run and a 29-run separated by CR + cursor-down + colour codes — at any
    /// terminal width.
    @Test("a token the painter wraps across rows is joined and captured whole")
    func painterWrappedTokenIsJoined() throws {
        let cut = Self.fakeToken.index(Self.fakeToken.startIndex, offsetBy: 79)
        let painted = " \u{1B}[33m" + Self.fakeToken[..<cut]
            + "\r\u{1B}[1B\u{1B}[39m \u{1B}[33m" + Self.fakeToken[cut...]
            + "\r\u{1B}[1C\u{1B}[2B\u{1B}[90mStore this token securely."
        #expect(try #require(SetupTokenFlow.extractToken(in: painted)) == Self.fakeToken)
        #expect(!SetupTokenFlow.sawTruncatedToken(in: painted))
    }

    /// The join must not leap over real text: prose after a genuine short fragment stays prose.
    @Test("the join never absorbs words across a gap that contains printable text")
    func joinStopsAtProse() {
        let fragment = "sk-ant-oat01-" + String(repeating: "x", count: 40) + " ends here. Use this token by setting"
        #expect(SetupTokenFlow.extractToken(in: fragment) == nil,
                "40 chars then prose is a fragment, not a credential plus vocabulary")
    }

    /// An API key pasted into the same field is a legitimate credential of a different kind, and the shape
    /// check must not reject it.
    @Test("a plain API key is token-shaped too")
    func apiKeyShape() throws {
        let key = "sk-ant-api03-" + String(repeating: "a", count: 90)
        #expect(try #require(SetupTokenFlow.extractToken(in: "here you go: \(key)\n")) == key)
    }

    /// Output arrives in whatever chunks the pty hands over, so the parsers run against an accumulating
    /// buffer and must not depend on a chunk boundary falling anywhere convenient.
    @Test("parsing an accumulating buffer reaches the same answers")
    func incrementalAccumulation() throws {
        var buffer = ""
        var sawURL = false
        var sawPrompt = false
        var found: String?

        for chunk in [Self.intro, Self.openingBrowser, Self.didntOpenHint,
                      Self.hyperlinkRow, Self.codePrompt, Self.tokenBlock, Self.exportHint] {
            buffer += chunk
            if SetupTokenFlow.authorizationURL(in: buffer) != nil { sawURL = true }
            if SetupTokenFlow.looksLikeCodePrompt(buffer) { sawPrompt = true }
            if let token = SetupTokenFlow.extractToken(in: buffer) { found = token }
        }

        #expect(sawURL)
        #expect(sawPrompt)
        #expect(found == Self.fakeToken)
    }

    /// Three garbled captures in a row and not one byte of evidence: the flow needs to show what it saw
    /// without showing the secret.
    @Test("the debug dump redacts every long run and keeps the structure readable")
    func debugDumpRedacts() {
        let dump = SetupTokenFlow.redactedDump("ab \u{1B}[2Gsk-ant-oat01-" + String(repeating: "Q", count: 66) + "\r\nfin")
        #expect(!dump.contains("QQQQ"), "no fragment of the secret survives")
        #expect(dump.contains("«run79»"), "the run's LENGTH is the evidence")
        #expect(dump.contains("␛[2G"), "escape sequences are visible, not interpreted")
        #expect(dump.contains("␍␊\nfin"), "line structure is visible — ␊ keeps a real newline for readability")
    }

    /// Live-gated: inert unless CANVAS_LIVE_CAPTURE names a raw pty capture of a real `claude setup-token` run.
    @Test("live capture parses to a plausible token")
    func liveCaptureParses() throws {
        guard let path = ProcessInfo.processInfo.environment["CANVAS_LIVE_CAPTURE"],
              let out = ProcessInfo.processInfo.environment["CANVAS_LIVE_OUT"] else { return }
        let raw = try String(contentsOfFile: path, encoding: .isoLatin1)
        let token = try #require(SetupTokenFlow.extractToken(in: raw), "no token found in the live capture")
        #expect(token.count >= 96, "token length \(token.count)")
        try token.write(toFile: out, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: out)
    }
}
