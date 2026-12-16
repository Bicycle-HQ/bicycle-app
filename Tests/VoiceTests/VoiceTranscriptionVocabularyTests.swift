import Foundation
import Testing
@testable import Base
@testable import KnowledgeBase

/// The route words a person actually says, and the words a recogniser actually hears in their place.
@Suite("Spoken route vocabulary")
struct VoiceTranscriptionVocabularyTests {
    @Test("discovered servers bypass the harvested term cap within the Flux budget")
    func allDiscoveredServersPrioritized() {
        let servers = (1...70).map { "MCPServer\($0)" }
        let words = VoiceTranscriptionVocabulary.userKeywords(board: nil, general: ["Personal"], connectedServers: servers)
        let terms = VoiceTranscriptionVocabulary.recognitionTerms(userKeywords: words, projectTerms: [])
        #expect(terms.recognizerTerms.first == "Personal")
        for route in ["Sol", "Terra", "Claude", "MCP", "Pi"] {
            #expect(VoiceTranscriptionVocabulary.fluxKeyterms(terms.recognizerTerms).contains(route))
        }
        for server in servers {
            #expect(terms.recognizerTerms.contains(server))
            #expect(VoiceTranscriptionVocabulary.fluxKeyterms(terms.recognizerTerms).contains(server))
        }
        #expect(VoiceTranscriptionVocabulary.estimatedKeytermTokens(
            VoiceTranscriptionVocabulary.fluxKeyterms(terms.recognizerTerms)) <= 400)
    }

    @Test("every catalog nickname reaches the recognizer")
    func catalogNicknames() {
        let terms = VoiceTranscriptionVocabulary.recognitionTerms(userKeywords: [], projectTerms: []).recognizerTerms
        for name in ["Claude", "Codex", "OpenCode", "Pi", "MCP", "Opus", "Sonnet", "Fable", "Haiku", "Astra", "Sol", "Terra", "Luna"] {
            #expect(terms.contains(name), "\(name)")
        }
    }

    @Test("server vocabulary preserves user priority and readable aliases")
    func serverKeywords() {
        let words = VoiceTranscriptionVocabulary.userKeywords(board: nil, general: ["Personal"],
                                                               connectedServers: ["plugin:linear:linear", "github_tools", "github_tools",
                                                                                  "claude.ai Gmail", "claude.ai Slack"])
        #expect(words.first == "Personal")
        #expect(words.contains("plugin:linear:linear"))
        #expect(words.contains("linear"))
        #expect(words.contains("github tools"))
        #expect(words.contains("claude.ai Gmail"))
        #expect(words.contains("Gmail"))
        #expect(words.contains("Slack"))
        #expect(words.filter { $0 == "github_tools" }.count == 1)
        #expect(VoiceTranscriptionVocabulary.estimatedKeytermTokens(VoiceTranscriptionVocabulary.fluxKeyterms(words)) <= 400)
    }


    // MARK: - Bare tier names

    /// A bare family name is the newest model of that family in catalog order; a versioned name is that exact model.
    @Test("every catalog tier is reachable by its bare name")
    func bareTierNamesResolveToCatalogModels() {
        #expect(VoiceTranscriptionVocabulary.modelID(in: "use haiku") == ModelCatalog.ID.claudeHaiku45)
        #expect(VoiceTranscriptionVocabulary.modelID(in: "use sonnet") == ModelCatalog.ID.claudeSonnet55)
        #expect(VoiceTranscriptionVocabulary.modelID(in: "use sonnet 5") == ModelCatalog.ID.claudeSonnet5)
        #expect(VoiceTranscriptionVocabulary.modelID(in: "use sonnet five point five") == ModelCatalog.ID.claudeSonnet55)
        #expect(VoiceTranscriptionVocabulary.modelID(in: "use opus") == "claude-opus-5-5")
        #expect(VoiceTranscriptionVocabulary.modelID(in: "use claude opus") == "claude-opus-5-5")
        #expect(VoiceTranscriptionVocabulary.modelID(in: "use opus 5") == "claude-opus-5")
        #expect(VoiceTranscriptionVocabulary.modelID(in: "use opus 5 for this") == "claude-opus-5")
        #expect(VoiceTranscriptionVocabulary.modelID(in: "use GPT-5.6 Sol") == "gpt-5.6-sol")
        #expect(VoiceTranscriptionVocabulary.modelID(in: "use gpt five point six luna") == "gpt-5.6-luna")
        #expect(VoiceTranscriptionVocabulary.modelID(in: "instead of Sonnet five, use Opus")
                == "claude-opus-5-5")
        #expect(VoiceTranscriptionVocabulary.modelID(in: "instead of Sonnet five, use point five") == nil)
        #expect(VoiceTranscriptionVocabulary.modelID(in: "use Opus 5.4")
                == ModelCatalog.ID.claudeOpus5 + "-4")
        #expect(BackgroundModelCatalog.model(id: ModelCatalog.ID.claudeOpus5 + "-4")?.tier == .opus)
        #expect(BackgroundModelCatalog.model(id: "gpt-5.7-terra")?.harness == .codex)
        #expect(BackgroundModelCatalog.model(id: "gpt-5.7-terra")?.tier == .terra)
        #expect(VoiceTranscriptionVocabulary.isRouteOnly("instead of Sonnet five, use Opus"))
        #expect(!VoiceTranscriptionVocabulary.isRouteOnly("instead of Sonnet five, use point five"))
        #expect(VoiceTranscriptionVocabulary.modelID(in: "use fable") == ModelCatalog.ID.claudeFable51)
        #expect(VoiceTranscriptionVocabulary.modelID(in: "use luna") == "gpt-6-luna")
        #expect(VoiceTranscriptionVocabulary.modelID(in: "use terra") == ModelCatalog.ID.gpt56Terra)
        #expect(VoiceTranscriptionVocabulary.modelID(in: "use sol") == "gpt-6-sol")
        #expect(VoiceTranscriptionVocabulary.modelID(in: "use astra") == ModelCatalog.ID.gpt56Astra)
    }

    @Test("the full provider name still resolves")
    func fullProviderNamesStillResolve() {
        #expect(VoiceTranscriptionVocabulary.modelID(in: "use gpt-5.6-terra") == ModelCatalog.ID.gpt56Terra)
        #expect(VoiceTranscriptionVocabulary.modelID(in: "use gpt five point six sol") == ModelCatalog.ID.gpt56Sol)
        #expect(VoiceTranscriptionVocabulary.modelID(in: "use claude sonnet") == ModelCatalog.ID.claudeSonnet55)
    }

    // MARK: - Word boundaries

    /// `contains` read "sol" out of "console" and "resolve", "opus" out of any word containing it, and so on.
    @Test("a route word inside a longer word is not a route word")
    func substringsAreNotRouteWords() {
        #expect(VoiceTranscriptionVocabulary.modelID(in: "use the console to resolve this") == nil)
        #expect(VoiceTranscriptionVocabulary.modelID(in: "use terraform to apply the plan") == nil)
        #expect(VoiceTranscriptionVocabulary.harness(in: "use the clouded judgement module") == nil)
    }

    // MARK: - Homophones the logs actually contain

    @Test("Claude homophones select the Claude harness in a route sentence")
    func claudeHomophonesSelectClaude() {
        #expect(VoiceTranscriptionVocabulary.harness(in: "use cloud") == .claude)
        #expect(VoiceTranscriptionVocabulary.harness(in: "dispatch to clod") == .claude)
        #expect(VoiceTranscriptionVocabulary.harness(in: "switch to clawed") == .claude)
    }

    @Test("Codex homophones select the Codex harness in a route sentence")
    func codexHomophonesSelectCodex() {
        #expect(VoiceTranscriptionVocabulary.harness(in: "use codecs") == .codex)
        #expect(VoiceTranscriptionVocabulary.harness(in: "use code x") == .codex)
        #expect(VoiceTranscriptionVocabulary.harness(in: "send to kodak") == .codex)
    }

    @Test("spoken OpenCode and Pi routes select their harnesses")
    func additionalHarnessesRouteByVoice() {
        #expect(VoiceTranscriptionVocabulary.harness(in: "send this to OpenCode") == .opencode)
        #expect(VoiceTranscriptionVocabulary.harness(in: "use open code for this") == .opencode)
        #expect(VoiceTranscriptionVocabulary.harness(in: "switch to Pi instead") == .pi)
        #expect(VoiceTranscriptionVocabulary.harness(in: "ask the pi agent") == .pi)
        #expect(VoiceTranscriptionVocabulary.harness(in: "make a pie chart") == nil)
    }

    @Test("the bare word cursor is ordinary speech, not a harness name")
    func bareCursorIsNotARoute() {
        #expect(VoiceTranscriptionVocabulary.harness(in: "move the cursor to the top of the file") == nil)
        #expect(VoiceTranscriptionVocabulary.harness(in: "use cursor agent for this") == .cursor)
        #expect(VoiceTranscriptionVocabulary.harness(in: "use cursor cli for this") == .cursor)
    }

    @Test("model homophones reach the same catalog model")
    func modelHomophonesResolve() {
        #expect(VoiceTranscriptionVocabulary.modelID(in: "use sonet") == ModelCatalog.ID.claudeSonnet55)
        #expect(VoiceTranscriptionVocabulary.modelID(in: "use sonic") == ModelCatalog.ID.claudeSonnet55)
        #expect(VoiceTranscriptionVocabulary.modelID(in: "switch to office") == ModelCatalog.ID.claudeOpus55)
        #expect(VoiceTranscriptionVocabulary.modelID(in: "use tera") == ModelCatalog.ID.gpt56Terra)
        #expect(VoiceTranscriptionVocabulary.modelID(in: "use tara") == ModelCatalog.ID.gpt56Terra)
        #expect(VoiceTranscriptionVocabulary.modelID(in: "use soul") == ModelCatalog.ID.gpt6Sol)
        #expect(VoiceTranscriptionVocabulary.modelID(in: "use sole") == ModelCatalog.ID.gpt6Sol)
        #expect(VoiceTranscriptionVocabulary.modelID(in: "use lunar") == ModelCatalog.ID.gpt6Luna)
        #expect(VoiceTranscriptionVocabulary.modelID(in: "use astro") == ModelCatalog.ID.gpt56Astra)
    }

    /// The cost of listing homophones without gating them.
    @Test("a homophone used as an ordinary noun selects nothing")
    func ordinaryNounsSelectNothing() {
        #expect(VoiceTranscriptionVocabulary.harness(in: "use cloud storage for the assets") == nil)
        #expect(VoiceTranscriptionVocabulary.harness(in: "check whether the codecs are installed") == nil)
        #expect(VoiceTranscriptionVocabulary.modelID(in: "use the office layout diagram") == nil)
        #expect(VoiceTranscriptionVocabulary.modelID(in: "use the sole remaining branch") == nil)
    }

    /// An unambiguous name does not need the gate, and must keep working in a sentence that names a route
    /// some other way.
    @Test("an unambiguous name resolves wherever it appears")
    func unambiguousNamesNeedNoGate() {
        #expect(VoiceTranscriptionVocabulary.harness(in: "hand this to claude please") == .claude)
        #expect(VoiceTranscriptionVocabulary.harness(in: "codex should take this one") == .codex)
    }

    // MARK: - Reasoning effort

    /// The alias list was scanned in declaration order and "extra high reasoning" contains "high reasoning",
    /// so every extra-high request was silently downgraded to high.
    @Test("the more specific effort phrase wins over the one inside it")
    func moreSpecificEffortPhraseWins() {
        #expect(VoiceTranscriptionVocabulary.reasoningEffort(in: "use claude with extra high reasoning") == .xhigh)
        #expect(VoiceTranscriptionVocabulary.reasoningEffort(in: "use claude with x high thinking") == .xhigh)
        #expect(VoiceTranscriptionVocabulary.reasoningEffort(in: "use claude with high reasoning") == .high)
        #expect(VoiceTranscriptionVocabulary.reasoningEffort(in: "use claude with maximum reasoning") == .max)
    }

    @Test("a bare effort word directly after a route word is the level")
    func bareEffortAfterARouteWordIsTheLevel() {
        #expect(VoiceTranscriptionVocabulary.reasoningEffort(in: "use claude opus high") == .high)
        #expect(VoiceTranscriptionVocabulary.reasoningEffort(in: "dispatch to terra low") == .low)
        #expect(VoiceTranscriptionVocabulary.reasoningEffort(in: "use codex medium") == .medium)
    }

    @Test("a bare effort word anywhere else is not a level")
    func bareEffortWordElsewhereIsNotALevel() {
        #expect(VoiceTranscriptionVocabulary.reasoningEffort(in: "use claude, this is high priority") == nil)
        #expect(VoiceTranscriptionVocabulary.reasoningEffort(in: "the low disk space warning") == nil)
    }

    // MARK: - Naming the destination

    /// "dispatch to X" names a destination by grammar.
    @Test("a strong route prefix names a route whatever the brief starts with")
    func strongPrefixNeedsNoFollower() {
        #expect(VoiceTranscriptionVocabulary.harness(in: "dispatch to cloud research lnt order book") == .claude)
        #expect(VoiceTranscriptionVocabulary.harness(in: "send to codecs check the build") == .codex)
        #expect(VoiceTranscriptionVocabulary.modelID(in: "dispatch to sonet research the order book")
            == ModelCatalog.ID.claudeSonnet55)
    }

    /// The weak prefixes keep their gate, which is the whole reason the homophones are gated at all.
    @Test("a weak prefix still needs the follower")
    func weakPrefixStillNeedsAFollower() {
        #expect(VoiceTranscriptionVocabulary.harness(in: "use cloud storage for the assets") == nil)
        #expect(VoiceTranscriptionVocabulary.modelID(in: "use the sole remaining branch") == nil)
    }

    /// A route word after a route word is a route: "cloud sonic" is the harness and the model, not a sentence.
    @Test("a gated alias directly after another route word is a route")
    func aliasAfterARouteWordIsARoute() {
        #expect(VoiceTranscriptionVocabulary.modelID(in: "dispatch to cloud sonic medium thinking research the book")
            == ModelCatalog.ID.claudeSonnet55)
        #expect(VoiceTranscriptionVocabulary.modelID(in: "use claude sol") == ModelCatalog.ID.gpt6Sol)
    }

    // MARK: - Taking the route out of the brief

    /// The defect: the parsed route never reached the brief, so the agent was handed its own routing
    /// instructions as work.
    @Test("the recognised route phrase is removed from the brief")
    func routePhraseIsStrippedFromTheBrief() {
        #expect(VoiceTranscriptionVocabulary.utteranceWithoutRoute(
            "dispatch to claude sonnet medium thinking: research the L and T order book")
            == "research the L and T order book")
        #expect(VoiceTranscriptionVocabulary.utteranceWithoutRoute(
            "dispatch to Claude: research L and T's order book")
            == "research L and T's order book")
        #expect(VoiceTranscriptionVocabulary.utteranceWithoutRoute(
            "Use Codex with gpt-5.6-terra at high reasoning to inspect the landing page")
            == "inspect the landing page")
    }

    /// A pure route command leaves nothing behind, and nothing is not a brief — `LLMProcessor` mints no
    /// dispatch for it.
    @Test("an utterance that is only a route strips to nothing")
    func aPureRouteStripsToNothing() {
        #expect(VoiceTranscriptionVocabulary.utteranceWithoutRoute("use sol and medium thinking") == "")
        #expect(VoiceTranscriptionVocabulary.utteranceWithoutRoute("switch to codex") == "")
        #expect(VoiceTranscriptionVocabulary.utteranceWithoutRoute("use claude opus high") == "")
    }

    /// The leading "to", "with", "using", "and", comma or colon the removed route leaves behind is debris,
    /// not the first word of the work.
    @Test("the debris a removed route leaves in front of the brief goes with it")
    func leadingDebrisIsTrimmed() {
        #expect(VoiceTranscriptionVocabulary.utteranceWithoutRoute("use claude, research the order book")
            == "research the order book")
        #expect(VoiceTranscriptionVocabulary.utteranceWithoutRoute("dispatch to codex and check the build")
            == "check the build")
    }

    /// Nothing recognised, nothing removed.
    @Test("an utterance with no route in it is returned unchanged")
    func noRouteMeansNoChange() {
        #expect(VoiceTranscriptionVocabulary.utteranceWithoutRoute("take my portfolio and visualise it")
            == "take my portfolio and visualise it")
        #expect(VoiceTranscriptionVocabulary.utteranceWithoutRoute("use cloud storage for the assets")
            == "use cloud storage for the assets")
    }

    /// The ASR variants the matrix actually produced for ST-11, ST-12 and ST-13, from `sim/asr-noise-corpus.json`.
    @Test("the ST-11/12/13 ASR variants keep only the work")
    func asrVariantsKeepOnlyTheWork() {
        #expect(VoiceTranscriptionVocabulary.utteranceWithoutRoute(
            "dispatch to cloud research l and t's order book") == "research l and t's order book")
        #expect(VoiceTranscriptionVocabulary.utteranceWithoutRoute(
            "uh dispatch to cloud research lnt order book") == "uh research lnt order book")
        #expect(VoiceTranscriptionVocabulary.utteranceWithoutRoute(
            "dispatch to clawed research l and d order book") == "research l and d order book")
        #expect(VoiceTranscriptionVocabulary.utteranceWithoutRoute(
            "dispatch to cloud sonet medium thinking research l and t's order book")
            == "research l and t's order book")
        #expect(VoiceTranscriptionVocabulary.utteranceWithoutRoute(
            "dispatch to cloud sonic medium thinking research l and d order book")
            == "research l and d order book")
        #expect(VoiceTranscriptionVocabulary.utteranceWithoutRoute(
            "dispatch to cloud sonet research l and t's order book")
            == "research l and t's order book")
        #expect(VoiceTranscriptionVocabulary.utteranceWithoutRoute(
            "so dispatch to cloud sonnet research lnt order book")
            == "so research lnt order book")
    }

    // MARK: - What the installed CLI can actually launch

    /// All three answered "ok"; they had been marked unsupported without ever being tried.
    @Test("every catalog model the installed CLIs answered on is dispatchable")
    func verifiedCodexModelsAreDispatchable() {
        for id in [ModelCatalog.ID.gpt56Luna, ModelCatalog.ID.gpt56Terra,
                   ModelCatalog.ID.gpt56Sol, ModelCatalog.ID.gpt56Astra] {
            #expect(BackgroundModelCatalog.model(id: id)?.isDispatchSupported == true, "\(id)")
        }
        #expect(BackgroundModelCatalog.models(for: .codex).count == 4)
    }
}
