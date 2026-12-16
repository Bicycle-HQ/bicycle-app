import Foundation
import Testing
@testable import Base
@testable import KnowledgeBase
@testable import Perceive
@testable import Work

/// One term list, two uses.
@Suite("Recognition terms — one list for the prompt and the recognisers")
struct RecognitionTermsTests {

    private static let nemotron = RecogniserSpec.nemotron(
        customDirectory: nil, chunkSize: .ms2240, language: .automatic, placement: .neuralEngine)

    @Test("the list runs user keywords, then control words, then project terms")
    func orderIsUserControlProject() {
        let terms = VoiceTranscriptionVocabulary.recognitionTerms(
            userKeywords: ["Zorblax", "Quillmate"], projectTerms: ["UploadRetry"])
        let prompt = terms.promptTerms
        #expect(Array(prompt.prefix(2)) == ["Zorblax", "Quillmate"])
        let codex = prompt.firstIndex(of: "Codex") ?? -1
        let project = prompt.firstIndex(of: "UploadRetry") ?? -1
        #expect(codex > 1 && project > codex)
        #expect(Array(terms.recognizerTerms.prefix(2)) == ["Zorblax", "Quillmate"])
        #expect(terms.recognizerTerms.last == "UploadRetry")
    }

    @Test("the recogniser list drops short and common words, never a user's own")
    func filterSparesUserKeywords() {
        let terms = VoiceTranscriptionVocabulary.recognitionTerms(
            userKeywords: ["Qi", "send"], projectTerms: ["ab", "Medium", "UploadRetry"])
        let recognizer = terms.recognizerTerms
        for dropped in ["low", "high", "max", "medium", "Medium", "ultra", "reasoning", "ab"] {
            #expect(!recognizer.contains(dropped), "\(dropped)")
        }
        #expect(recognizer.contains("Qi"))
        #expect(recognizer.contains("send"))
        #expect(recognizer.contains("Codex"))
        #expect(recognizer.contains("Pi"))
        #expect(recognizer.contains("UploadRetry"))
        // The prompt keeps everything.
        for kept in ["Pi", "low", "ab", "Qi"] {
            #expect(terms.promptTerms.contains(kept), "\(kept)")
        }
    }

    @Test("the cap keeps every user keyword and fills to 40 after them")
    func capKeepsUserKeywords() {
        let many = (1...45).map { "Userterm\($0)" }
        let flooded = VoiceTranscriptionVocabulary.recognitionTerms(userKeywords: many, projectTerms: ["UploadRetry"])
        #expect(flooded.recognizerTerms == many)

        let few = VoiceTranscriptionVocabulary.recognitionTerms(
            userKeywords: ["Zorblax"], projectTerms: (1...30).map { "Projectterm\($0)" })
        #expect(few.recognizerTerms.count == VoiceTranscriptionVocabulary.recognizerTermCap)
        #expect(VoiceTranscriptionVocabulary.recognizerTermCap == 40)
        #expect(few.recognizerTerms.first == "Zorblax")
    }

    @Test("Nemotron gets the filtered list, Flux that list plus spoken versions; Parakeet and EOU get none")
    func recogniserVocabularyBySpec() {
        let terms = VoiceTranscriptionVocabulary.recognitionTerms(
            userKeywords: ["Zorblax"], projectTerms: [])
        #expect(Self.nemotron.recognitionVocabulary(terms) == terms.recognizerTerms)
        #expect(RecogniserSpec.bicycleCloud.recognitionVocabulary(terms)
                == VoiceTranscriptionVocabulary.fluxKeyterms(terms.fluxTerms))
        #expect(terms.fluxTerms.starts(with: terms.recognizerTerms))
        #expect(RecogniserSpec.parakeet.recognitionVocabulary(terms) == nil)
        #expect(RecogniserSpec.eou(chunkSize: .ms160, placement: .neuralEngine).recognitionVocabulary(terms) == nil)
    }

    @Test("switching boards changes the list the next recogniser is given")
    func boardSwitchChangesTheList() {
        var first = Board.headless(name: "Alpha", cwd: "/tmp/a", agent: .claude)
        first.keywords = ["Zorblax"]
        var second = Board.headless(name: "Beta", cwd: "/tmp/b", agent: .claude)
        second.keywords = ["Quillmate"]
        let general = ["Bicyclecast"]

        let onFirst = VoiceTranscriptionVocabulary.recognitionTerms(
            userKeywords: VoiceTranscriptionVocabulary.userKeywords(board: first, general: general),
            projectTerms: [])
        let onSecond = VoiceTranscriptionVocabulary.recognitionTerms(
            userKeywords: VoiceTranscriptionVocabulary.userKeywords(board: second, general: general),
            projectTerms: [])
        #expect(Self.nemotron.recognitionVocabulary(onFirst)?.prefix(2) == ["Zorblax", "Bicyclecast"])
        #expect(Self.nemotron.recognitionVocabulary(onSecond)?.prefix(2) == ["Quillmate", "Bicyclecast"])
        #expect(Self.nemotron.recognitionVocabulary(onSecond)?.contains("Zorblax") == false)
    }

    // MARK: - Fix round

    @Test("a board saved before keywords existed decodes, and keywords survive a save and reload")
    func boardKeywordsPersist() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("voi220-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = BoardStore(directory: directory)
        var board = Board.headless(name: "Alpha", cwd: "/tmp/a", agent: .claude)
        let legacy = try JSONEncoder().encode(board)
        #expect(!String(decoding: legacy, as: UTF8.self).contains("keywords"))
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try legacy.write(to: directory.appendingPathComponent("\(board.id.uuidString).json"))
        #expect(try store.loadAll().first?.keywords == nil)
        #expect(try store.loadAll().first?.name == "Alpha")

        board.keywords = ["Zorblax", "Quillmate"]
        try store.save(board)
        #expect(try store.loadAll().first?.keywords == ["Zorblax", "Quillmate"])
    }

    @Test("with no user keywords the prompt's keyword line is the pre-VOI-220 one, Max included")
    func promptLineUnchangedWithoutUserKeywords() {
        let memory = VoiceTranscriptionVocabulary.controlKeywords + ["Max", "UploadRetry", "Send", "High"]
        let block = VoiceTranscriptionVocabulary.promptBlock(memoryKeywords: memory)
        // Before memoryKeywords.filter { !controlKeywords.contains($0) }, case-sensitive.
        let expected = memory.filter { !VoiceTranscriptionVocabulary.controlKeywords.contains($0) }
        #expect(expected == ["Max", "UploadRetry", "Send", "High"])
        #expect(block.contains("Project recognition keywords: \(expected.joined(separator: ", "))\n"))
    }

    @Test("Flux's keyterms stop at the token budget, user keywords first")
    func fluxKeytermsFitTheBudget() {
        let many = (1...200).map { "Userkeyword\($0)" }
        let terms = VoiceTranscriptionVocabulary.recognitionTerms(userKeywords: many, projectTerms: [])
        let flux = RecogniserSpec.bicycleCloud.recognitionVocabulary(terms) ?? []
        let budget = VoiceTranscriptionVocabulary.fluxKeytermTokenBudget
        #expect(budget == 400)
        #expect(!flux.isEmpty && flux.count < many.count)
        #expect(flux == Array(many.prefix(flux.count)))
        #expect(VoiceTranscriptionVocabulary.estimatedKeytermTokens(flux) <= budget)
        #expect(VoiceTranscriptionVocabulary.estimatedKeytermTokens(many.prefix(flux.count + 1).map { $0 }) > budget)
        // The prompt keeps every keyword.
        #expect(terms.promptTerms.prefix(200) == many[...])
    }

    @Test("with no user keywords Nemotron gets no vocabulary; Flux still gets the list")
    func noUserKeywordsNoNemotronVocabulary() {
        let terms = VoiceTranscriptionVocabulary.recognitionTerms(userKeywords: [], projectTerms: ["UploadRetry"])
        #expect(Self.nemotron.recognitionVocabulary(terms) == nil)
        #expect(RecogniserSpec.bicycleCloud.recognitionVocabulary(terms)?.contains("Codex") == true)
    }
}
