import Foundation
import Testing
@testable import Base
@testable import KnowledgeBase
@testable import Perceive
@testable import Work

/// On Bicycle Cloud (Flux) the board's own words were misheard, "classifier" as "efficient" or "sapphire",
/// because the pipeline sent Flux no project terms at all.
@Suite("Board recognition terms — the board's vocabulary reaches Flux")
struct BoardRecognitionTermsTests {

    /// A module note in the shape the repo map writes.
    static let note = """
        # Module: Sources/CanvasMac/Paste

        PURPOSE: Classifies what the person pasted and hands it to the voice turn.

        BEHAVIORS:
        - when the clipboard holds a URL → PasteClassifier returns a link; the
          PastedItem carries it to Jev (PasteClassifierTests.swift:14).
        - when an image is pasted → the classifier refuses it, and the island
          shows the toast. The Excalidraw whiteboard is not touched.
        - when Jev says the paste is a question → the classifier hands the
          PastedItem to the voice model (PasteClassifier.swift:40).
        - see web/excalidraw-island/src/main.tsx for the Excalidraw island.
        """

    @Test("project terms from the board's notes: type names, their words, and proper names")
    func termsFromNotes() {
        let terms = VoiceTranscriptionVocabulary.boardTerms(documents: [Self.note])
        for expected in ["PasteClassifier", "PastedItem", "classifier", "Jev", "Excalidraw"] {
            #expect(terms.contains(expected), "\(expected) missing from \(terms)")
        }
        // A test file's name is the type it tests, once.
        #expect(!terms.contains("PasteClassifierTests"))
        // Sentence-initial capitals and ordinary words are not names.
        for dropped in ["When", "Classifies", "PURPOSE", "the", "swift"] {
            #expect(!terms.contains(dropped), "\(dropped)")
        }
        // Case-insensitively unique.
        #expect(Set(terms.map { $0.lowercased() }).count == terms.count)
    }

    @Test("the board's terms reach Flux's keyterms, after the person's keywords")
    func boardTermsReachFlux() {
        let project = VoiceTranscriptionVocabulary.boardTerms(documents: [Self.note])
        let terms = VoiceTranscriptionVocabulary.recognitionTerms(userKeywords: ["Zorblax"], projectTerms: project)
        let flux = RecogniserSpec.bicycleCloud.recognitionVocabulary(terms) ?? []
        #expect(flux.first == "Zorblax")
        for expected in ["PasteClassifier", "PastedItem", "classifier"] {
            #expect(flux.contains(expected), "\(expected)")
        }
        #expect(VoiceTranscriptionVocabulary.estimatedKeytermTokens(flux) <= VoiceTranscriptionVocabulary.fluxKeytermTokenBudget)
    }

    @Test("the budget drops board terms before any user keyword; files in play beat board-wide terms")
    func budgetOrder() {
        let user = (1...20).map { "Userkeyword\($0)" }
        let board = (1...80).map { "BoardWideTerm\($0)" }
        let files = VoiceTranscriptionVocabulary.filesInPlayTerms(paths: ["Sources/CanvasMac/PasteClassifier.swift"])
        #expect(files.contains("PasteClassifier"))
        #expect(files.contains("classifier"))
        let terms = VoiceTranscriptionVocabulary.recognitionTerms(userKeywords: user, projectTerms: files + board)
        let flux = RecogniserSpec.bicycleCloud.recognitionVocabulary(terms) ?? []
        #expect(Array(flux.prefix(user.count)) == user)
        #expect(flux.contains("PasteClassifier"))
        #expect(!flux.contains("BoardWideTerm80"))
        #expect(VoiceTranscriptionVocabulary.estimatedKeytermTokens(flux) <= VoiceTranscriptionVocabulary.fluxKeytermTokenBudget)
    }

    @Test("Flux hears model versions both as written and as spoken")
    func spokenModelVariants() {
        let terms = VoiceTranscriptionVocabulary.recognitionTerms(userKeywords: [], projectTerms: [])
        let flux = RecogniserSpec.bicycleCloud.recognitionVocabulary(terms) ?? []
        #expect(flux.contains("Sonnet 5.5"))
        #expect(flux.contains("Sonnet five point five"))
        #expect(flux.contains("Opus five point five"))
        // Nemotron's list stays written forms only.
        #expect(!terms.recognizerTerms.contains("Sonnet five point five"))
    }

    @Test("an empty board adds nothing: the prompt and Nemotron lists are unchanged")
    func emptyBoardUnchanged() {
        #expect(VoiceTranscriptionVocabulary.boardTerms(documents: []).isEmpty)
        #expect(VoiceTranscriptionVocabulary.filesInPlayTerms(paths: []).isEmpty)
        let before = VoiceTranscriptionVocabulary.recognitionTerms(userKeywords: ["Zorblax"], projectTerms: [])
        let flux = RecogniserSpec.bicycleCloud.recognitionVocabulary(before) ?? []
        // Flux gets the recogniser list plus the spoken model versions, nothing else.
        let extra = flux.filter { !before.recognizerTerms.contains($0) }
        #expect(Set(extra).isSubset(of: Set(VoiceTranscriptionVocabulary.spokenModelVariants)))
        #expect(Array(flux.prefix(before.recognizerTerms.count)) == before.recognizerTerms)
    }

    @Test("a board's terms are read from its module notes once, files in play first")
    func readsModuleNotes() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("board-terms-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let boardID = UUID()
        let modules = directory.appendingPathComponent(boardID.uuidString, isDirectory: true)
            .appendingPathComponent(Archivist.modulesFolder, isDirectory: true)
        try FileManager.default.createDirectory(at: modules, withIntermediateDirectories: true)
        try Self.note.write(to: modules.appendingPathComponent("Sources-CanvasMac-Paste.md"), atomically: true, encoding: .utf8)

        let terms = BoardRecognitionTerms.terms(boardID: boardID, filesInPlay: ["Sources/Ledger/WhiteboardLedger.swift"],
                                                memory: [], directory: directory)
        #expect(terms.first == "WhiteboardLedger")
        #expect(terms.contains("PasteClassifier"))
        #expect(terms.contains("Excalidraw"))

        let missing = BoardRecognitionTerms.terms(boardID: UUID(), filesInPlay: [], memory: [], directory: directory)
        #expect(missing.isEmpty)
    }
    @Test("an acronym the board names twice is a term; header words, one-offs and common acronyms are not")
    func acronymsAreTerms() {
        let doc = """
            # Module: Sources/Java

            PURPOSE: javac turns source into bytecode and the JVM loads it.
            - the JVM sets up memory; see Sources/AST/x.md and the GC.
            - the API returns a URL; the API and URL are logged. MCP and MCP.
            - the ClassLoader reads it.
            """
        let terms = VoiceTranscriptionVocabulary.boardTerms(documents: [doc])
        #expect(terms.contains("JVM"))
        #expect(!terms.contains("GC"), "named once")
        #expect(!terms.contains("PURPOSE"))
        #expect(!terms.contains("AST"), "inside a path")
        for common in ["API", "URL", "MCP"] {
            #expect(!terms.contains(common), "\(common) is common or already a control word")
        }
        // A noise acronym never outranks a project name named once.
        #expect(terms.contains("ClassLoader"))
    }

    @Test("an acronym with a digit (S3, R2) is a term")
    func digitAcronymsAreTerms() {
        let terms = VoiceTranscriptionVocabulary.boardTerms(documents: ["Upload to S3 or R2.\nThe S3 bucket and the R2 bucket."])
        #expect(terms.contains("S3"))
        #expect(terms.contains("R2"))
    }

    @Test("the repo knowledge base's notes are read; an overlay's note hides its base's")
    func readsRepoKnowledgeFolders() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("repo-terms-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let base = root.appendingPathComponent("base", isDirectory: true)
        let overlay = root.appendingPathComponent("overlay", isDirectory: true)
        for (folder, text) in [(base, "uses the GrumbleWidget and LegacyGizmo"), (overlay, "uses the GrumbleWidget")] {
            let modules = folder.appendingPathComponent(Archivist.modulesFolder, isDirectory: true)
            try FileManager.default.createDirectory(at: modules, withIntermediateDirectories: true)
            try text.write(to: modules.appendingPathComponent("Sources-Thing.md"), atomically: true, encoding: .utf8)
        }
        try "the BaseOnlyEngine".write(
            to: base.appendingPathComponent(Archivist.modulesFolder).appendingPathComponent("Sources-Other.md"),
            atomically: true, encoding: .utf8)

        let terms = BoardRecognitionTerms.terms(boardID: UUID(), filesInPlay: [], memory: [],
                                                knowledgeFolders: [overlay, base],
                                                directory: root.appendingPathComponent("boards"))
        #expect(terms.contains("GrumbleWidget"))
        #expect(terms.contains("BaseOnlyEngine"))
        #expect(!terms.contains("LegacyGizmo"), "the overlay's note hides the base's note of the same name")
    }
}
