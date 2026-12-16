import Base
import Foundation
import KnowledgeBase
import RuntimeCore

// The voice prompt's layout: cache boundary, block order and prefaces. Decide reads `VoiceContext.Assembled` but never assembles one.

extension VoiceContext {

    /// Stable half first: everything above `# RECENT WORK` is a cacheable prefix; nothing that changes between turns may go above the boundary.
    /// `inFlight` is the most volatile block, last and absent when nothing runs; `currentState` is fixed per conversation, so above.
    public func assemble(sessionID: String, conversationSummary: String? = nil,
                         currentState: CurrentState? = nil,
                         inFlight: String? = nil, canvas: String? = nil,
                         sketchSelection: [SketchSelection] = [],
                         turnImageLines: [String] = [],
                         pastedItems: [PastedItem] = [],
                         pastedItem: PastedItem? = nil,
                         recentUserDrawing: [String]? = nil,
                         boardID: UUID? = nil,
                         userKeywords: [String] = [],
                         boardContext: BoardContext? = nil,
                         indexingInProgress: Bool = false,
                         guide: String? = nil,
                         capabilityLine: String? = nil,
                         teachingDepth: String? = nil) throws -> Assembled {
        // Read-only `load(boardID:)`: the voice loop never writes memory.
        let memory: WorkingMemory? = try boardID.flatMap { try memoryStore.load(boardID: $0) }
        // The memory replaces the fact store's metadata and summaries, so the
        // session document is not read at all when there is one.
        let document: FactStoreDocument? = memory == nil
            ? try Self.groundingRepoFacts(in: try store.load(sessionID: sessionID), cache: repoCache)
            : nil

        return Self.layout(memory: memory, document: document, conversationSummary: conversationSummary,
                           currentState: currentState, inFlight: inFlight, canvas: canvas,
                           sketchSelection: sketchSelection, turnImageLines: turnImageLines,
                           pastedItems: pastedItems, pastedItem: pastedItem, recentUserDrawing: recentUserDrawing,
                           userKeywords: userKeywords, boardContext: boardContext,
                           indexingInProgress: indexingInProgress, guide: guide,
                           capabilityLine: capabilityLine, teachingDepth: teachingDepth)
    }

    /// One layout for both hosts (Mac and web); a block a host has nothing for is left out.
    public static func layout(memory: WorkingMemory? = nil, document: FactStoreDocument? = nil,
                              conversationSummary: String? = nil, currentState: CurrentState? = nil,
                              inFlight: String? = nil, canvas: String? = nil,
                              sketchSelection: [SketchSelection] = [], turnImageLines: [String] = [],
                              pastedItems: [PastedItem] = [], pastedItem: PastedItem? = nil,
                              recentUserDrawing: [String]? = nil, userKeywords: [String] = [],
                              boardContext: BoardContext? = nil, indexingInProgress: Bool = false,
                              guide: String? = nil, capabilityLine: String? = nil,
                              teachingDepth: String? = nil) -> Assembled {
        var stable = Self.preamble
        if let capabilityLine, !capabilityLine.isEmpty {
            stable += "## What you can do here\n" + capabilityLine + "\n\n"
        }
        if let currentState {
            stable += currentState.render() + "\n\n"
        }
        // Repository state, memory, conversation summary, then the boundary: the section that changes most is last in the cached prefix.
        // `render()` is byte-stable for an unchanged memory, which keeps it cached.
        var capped: (text: String, droppedEntries: Int)?
        var volatilePart: String
        if let memory {
            let rendered = memory.renderCappedForVoice()
            capped = rendered
            stable += Self.workingMemoryPreface
                + VoiceTranscriptionVocabulary.promptBlock(memoryKeywords: memory.transcriptionKeywords,
                                                           userKeywords: userKeywords)
                + rendered.text
            volatilePart = ""
        } else {
            if !userKeywords.isEmpty {
                stable += VoiceTranscriptionVocabulary.promptBlock(memoryKeywords: [], userKeywords: userKeywords)
            }
            if let document {
                // A board with no folder has no knowledge base to wait for.
                if !(document.repoPath.isEmpty && document.metadataOrigin == .pending) {
                    stable += FactStoreRenderer.metadata(document)
                }
                // An empty "# RECENT WORK" heading tells the voice nothing.
                volatilePart = document.summaries.isEmpty ? "" : FactStoreRenderer.summaries(document)
            } else {
                volatilePart = ""
            }
        }
        // Above the boundary: it changes once per regeneration, not per turn.
        if let summary = conversationSummary, !summary.isEmpty {
            stable += Self.summaryPreface + summary + "\n\n"
        }

        if let teachingDepth, !teachingDepth.isEmpty {
            volatilePart += "\n## How deep to teach\n" + teachingDepth + "\n"
        }
        if let boardContext {
            volatilePart += Self.boardContextBlock(boardContext, sketchSelection: sketchSelection)
        }
        // Below the boundary: it changes with every write.
        else if let canvas, !canvas.isEmpty {
            volatilePart += "\n" + Self.canvasPreface + canvas + "\n"
        }
        // Capped: the selection is a handle for what to talk about, not a record of every click.
        if boardContext == nil {
            for selected in sketchSelection.prefix(Self.sketchSelectionCap) {
                volatilePart += Self.sketchSelectionPreface + "\(selected.label) (\(selected.id))\n"
            }
        }
        for line in turnImageLines {
            volatilePart += "\n" + line + "\n"
        }
        // Below the boundary: above it, any paste would invalidate the prefix for the whole conversation.
        let effectivePastes = pastedItems.isEmpty ? pastedItem.map { [$0] } ?? [] : pastedItems
        if boardContext == nil, !effectivePastes.isEmpty {
            volatilePart += "\n" + Self.pastedPreface(effectivePastes) + "\n"
        }
        // After the canvas block it explains, before the in-flight block (the most volatile stays last).
        if boardContext == nil, let recentUserDrawing, !recentUserDrawing.isEmpty {
            volatilePart += "\n" + Self.recentUserDrawingPreface
                + recentUserDrawing.joined(separator: "\n") + "\n"
        }
        // While the overlay indexes, the agent hears only this one line: no counts, no module names.
        if indexingInProgress {
            volatilePart += "\n" + Self.indexingInProgressLine + "\n"
        }
        if let guide, !guide.isEmpty {
            volatilePart += "\n" + guide + "\n"
        }
        // Last, below everything: the most volatile thing in the prompt.
        if let inFlight, !inFlight.isEmpty {
            volatilePart += "\n" + Self.inFlightPreface + inFlight + "\n"
        }

        return Assembled(
            prompt: stable + volatilePart,
            cacheablePrefixLength: stable.count,
            hasFacts: memory != nil || document.map(Self.holdsAnything) == true,
            memoryVersion: memory?.version,
            memoryText: capped?.text,
            memoryCharacters: capped?.text.count ?? 0,
            droppedMemoryEntries: capped?.droppedEntries ?? 0,
            summaryText: (conversationSummary?.isEmpty == false) ? conversationSummary : nil,
            inFlightText: (inFlight?.isEmpty == false) ? inFlight : nil
        )
    }

    /// Work and files in play are left out: the in-flight block and `LLMProcessor` already add them, and two copies could disagree.
    static func boardContextBlock(_ record: BoardContext,
                                  sketchSelection: [SketchSelection]) -> String {
        var voiceRecord = record
        voiceRecord.work = BoardContext.Work()
        voiceRecord.facts.filesInPlay = []
        var block = ""
        let section = BoardContextViews.voicePromptSection(voiceRecord)
        if !section.isEmpty { block += "\n" + section + "\n" }
        for selected in sketchSelection.prefix(sketchSelectionCap) {
            block += sketchSelectionPreface + "\(selected.label) (\(selected.id))\n"
        }
        if !voiceRecord.facts.pastes.isEmpty { block += pastedInstruction + "\n" }
        return block
    }

    public static let indexingInProgressLine = "Indexing in progress."

    /// Here, not in the preamble, so a prompt with no memory stays byte-identical.
    public static let workingMemoryPreface = """
        What this board knows. Answer from it when it covers the question, \
        and say so when it does not. Do not invent facts.

        """

    /// Borrows the per-repo cache for one render when the session has no metadata yet; read-only, since the voice loop never writes facts. The session's own metadata wins.
    private static func groundingRepoFacts(
        in document: FactStoreDocument, cache: MetadataCache
    ) -> FactStoreDocument {
        guard document.metadata.productIntent.isEmpty,
              document.metadata.architecture.isEmpty,
              document.metadata.keyDecisions.isEmpty,
              document.metadata.invariants.isEmpty,
              document.metadata.openQuestions.isEmpty,
              !document.repoPath.isEmpty,
              let learned = cache.load(repoPath: document.repoPath)
        else { return document }

        var grounded = document
        grounded.metadata = learned
        // The origin must move too: `FactStoreRenderer` branches on `metadataOrigin`, and `.pending` would hide the facts.
        grounded.metadataOrigin = .cache
        return grounded
    }

    /// Above the metadata so the cached prefix starts at character zero; without the spoken-answer rule the model wrote ~350-word documentation (10.34 s) for a voice question.
    private static let summaryPreface = """
        The last conversation on this board ended with the following \
        understanding. Continue from it — do not re-ask what it already \
        settles, and do not recite it back unless asked:

        """

    /// Without it the model sends an agent to find what is running, or starts a second lookup for one that exists.
    private static let inFlightPreface = """
        In flight right now — answer from this if asked what is running or \
        what came back; do not start another one for the same question:

        """

    static let canvasPreface = """
        On the canvas now:

        """

    static let sketchSelectionPreface = "Selected on the sketch: "

    static let sketchSelectionCap = 3

    /// The whole text still reaches the agent on the brief; only the model's ability to quote it is traded away.
    static let pastedTextVerbatimCeiling = 600

    static let pastedTextOpeningLines = 2

    static func pastedPreface(_ item: PastedItem) -> String {
        let head: String
        switch item.kind {
        case .link:
            let pullRequest = item.pullRequestNumber.map { " (pull request \($0))" } ?? ""
            let content = PastedContentStore.shared.content(islandID: item.islandID)?
                .promptText(limit: BoardContextBuilder.pastedContentCharacters)
                ?? "Content: not read; Bicycle has only the address."
            head = "The user pasted a link: \(item.text)\(pullRequest)\n\(content)"
        case .image:
            head = "The user pasted an image, saved at \(item.text). " + PastedItem.imageVisibilityGuard
        case .text where item.text.count <= pastedTextVerbatimCeiling:
            head = "The user pasted this text:\n\(item.text)"
        case .text:
            head = "The user pasted \(item.wordCount) words of text. It begins:\n"
                + item.firstLines(pastedTextOpeningLines)
        }
        return head + "\n" + pastedInstruction
    }

    /// One item keeps the original byte layout; several share one instruction.
    public static func pastedPreface(_ items: [PastedItem]) -> String {
        guard items.count != 1 else { return pastedPreface(items[0]) }
        let descriptions = items.enumerated().map { offset, item in
            let rendered = pastedPreface(item)
            let description = rendered.hasSuffix(pastedInstruction)
                ? String(rendered.dropLast(pastedInstruction.count)).trimmingCharacters(in: .newlines)
                : rendered
            return "Paste \(offset + 1):\n\(description)"
        }
        return "The user pasted these items, oldest first:\n\n"
            + descriptions.joined(separator: "\n\n")
            + "\n\nTreat them as the things they mean by \"these\" or \"them\". When you send them "
            + "to a session, all pasted content is attached in full; do not repeat it in the brief."
    }

    /// Only the user's own edits appear here, newest last.
    static let recentUserDrawingPreface = """
        What the user just did on the canvas, newest last — if it changes \
        the picture, say so in one sentence and check you read it right:

        """

    /// Content-based: an unseen session and an empty file are the same to a voice agent.
    private static func holdsAnything(_ document: FactStoreDocument) -> Bool {
        if !document.metadata.productIntent.isEmpty { return true }
        if !document.metadata.architecture.isEmpty { return true }
        if !document.metadata.keyDecisions.isEmpty { return true }
        if !document.metadata.invariants.isEmpty { return true }
        if !document.metadata.openQuestions.isEmpty { return true }
        return !document.summaries.isEmpty
    }
}
