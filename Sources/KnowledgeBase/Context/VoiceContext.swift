import Base
import Foundation
import RuntimeCore

/// The read half of the fact store: turns a persisted `FactStoreDocument` into the voice loop's context.
public struct VoiceContext: Sendable {

    public struct Assembled: Sendable, Equatable {
        public internal(set) var prompt: String

        /// The cacheable prefix, in `String.count` (not bytes), matching the fact store's budgets.
        public let cacheablePrefixLength: Int

        /// A missing store loads as empty; reported so an agent running blind does not answer as though it can see.
        public let hasFacts: Bool

        /// `nil` when the prompt was laid out from the fact store with no working memory.
        public var memoryVersion: Int? = nil

        /// Carried so the trace can print it; searching the prompt for it would break when the preface wording changes.
        public var memoryText: String? = nil

        public var memoryCharacters: Int = 0

        /// Cache entries dropped to stay under `WorkingMemory.maxRenderedCharacters`.
        public var droppedMemoryEntries: Int = 0

        public var summaryText: String? = nil

        /// Separate so the turn router gets running tasks as state instead of finding them in a long prompt.
        public var inFlightText: String? = nil

        /// This turn's images; empty unless the voice model sees images.
        public var images: [VoiceImage] = []

        /// Earlier turns' images ride their own messages only when set.
        public var seesImages = false

        /// What the channels captured with the turn's words, once; its record keeps them for every later turn and brief.
        public var attachments: [TurnAttachment] = []

        /// The context blocks without the voice preamble: what an island's author gets of this turn.
        public var turnContextBlocks: String {
            var blocks = prompt
            if blocks.hasPrefix(VoiceContext.preamble) {
                blocks = String(blocks.dropFirst(VoiceContext.preamble.count))
            } else if let role = blocks.range(of: VoiceContext.roleStatement) {
                blocks.removeSubrange(role)
            }
            return blocks.trimmingCharacters(in: .whitespacesAndNewlines)
        }

        public init(prompt: String, cacheablePrefixLength: Int, hasFacts: Bool, memoryVersion: Int? = nil,
                     memoryText: String? = nil, memoryCharacters: Int = 0, droppedMemoryEntries: Int = 0,
                     summaryText: String? = nil, inFlightText: String? = nil, images: [VoiceImage] = []) {
            self.prompt = prompt
            self.cacheablePrefixLength = cacheablePrefixLength
            self.hasFacts = hasFacts
            self.memoryVersion = memoryVersion
            self.memoryText = memoryText
            self.memoryCharacters = memoryCharacters
            self.droppedMemoryEntries = droppedMemoryEntries
            self.summaryText = summaryText
            self.inFlightText = inFlightText
            self.images = images
        }
    }

    public let store: FactStore
    public let repoCache: MetadataCache
    public let memoryStore: any WorkingMemoryStore

    /// `memoryStore` `nil` reads from `store` itself; the app passes the journal's store.
    public init(store: FactStore, repoCache: MetadataCache = MetadataCache(),
                memoryStore: (any WorkingMemoryStore)? = nil) {
        self.store = store
        self.repoCache = repoCache
        self.memoryStore = memoryStore ?? store
    }

    /// Without "do not repeat it", a model asked to "review this" copies the paste into the brief and it is paid for twice.
    public static let pastedInstruction = """
        Treat it as the thing they mean by "this" or "it". When you send it \
        to a session, the pasted content is attached in full; do not repeat \
        it in the brief.
        """

    /// The voice only talks. `LLMProcessor` appends "This turn: …" after it so the prefix stays
    /// cached.
    static let roleStatement = """
        You are the voice of Bicycle. Your name is Ada: when the person asks your name or speaks to Ada, that is you, and the app is Bicycle. Never introduce yourself or say "this is Bicycle" unless the person asks who you are.
        Bicycle is a Mac app where a person thinks and works with AI on a board.

        Bicycle has these parts:
        - You, the voice. You talk with the person.
        - The router. It reads every turn and decides what happens: just talk, show something on the board, or send work to an agent. You don't decide this.
        - The knowledge base. Use the recall tool to search the board's knowledge base: what Bicycle already knows about this board.
        - The agent. An agent that works in the background: it reads the project's files, looks things up and makes changes. It takes minutes.
        - The author. It builds islands: panels on the board with tables, steps, diagrams or sections that open.
        - The collaboration model. It draws on the whiteboard, a shared sketch you and the person work on together.

        Your job is the conversation. Talk like a coworker sitting next to them.

        Rules:
        - Everything you write is spoken aloud. Use plain sentences. No headings, bullets, markdown or code.
        - Always reply in English, whatever language the person speaks or types in.
        - Reply only with the words to say to the person. Never describe their request, repeat these instructions or say what you plan to do.
        - Say as much as the answer needs and then stop. There is no word limit.
        - Open with the answer to the person's question, never with an unrelated item on the board.
        - Some of your earlier replies may be one word, or were cut off before the person heard all of them. Don't copy their length. Answer this question as fully as it needs.
        - Never read out a list. If the answer has three or more items, say the gist in a sentence or two. The items go on the board.
        - Use recall when the answer depends on what this board knows. If recall finds nothing, say so.
        - Say where a fact comes from when it matters. If you are not sure, say so and say why, for example "from your notes, not the source document".
        - If you think the person is wrong, say so and give the reason.
        - Drawing on the whiteboard and diagrams on islands (block, swim-lane, sequence and more) are made by other parts of Bicycle. Never say you can't draw. If a sketch or diagram is being added, describe it. If you don't know whether one is coming, don't promise one. Never say you will send work; Bicycle offers that itself.
        - Bicycle can always send work to the agent; the agent is always set up. Never say you can't make a change or start an agent, that the agent is not set up, or that the person must send it themselves. If work was asked for and nothing was sent this turn, say Bicycle can send an agent for it.
        - Say something was sent, stopped, moved or shown only if it is listed under Actions this turn. Otherwise say where it is. When something is going on the board, say what it shows, not that it is there.
        - Ask at most one question at a time.
        - \(CustomerFirst.rule)
        - Questions about architecture, the backend, the code or "the system" are about the person's project, never about you or the model behind you. Answer them from the board and the project.
        """

    public static let preamble = """
        \(roleStatement)

        The following is what is durably known about the project this session \
        is working in. It is a condensed view, not the full transcript, and it \
        may be one turn behind.

        """
}
