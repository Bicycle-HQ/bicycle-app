import Foundation

// A kind of editable document: a file in `Board/Kinds/` plus one entry in `DocumentKinds.shipped`.

public struct DocumentKind: Sendable, Equatable {
    public typealias ID = String

    public enum SendAction: String, Sendable, Equatable {
        case dispatchToAgent
    }

    public struct DraftRecipe: Sendable, Equatable {
        public enum Reads: String, Sendable, CaseIterable {
            case conversation, workingMemory, anchored, inFlight, board, topic, filesInPlay, assembledContext
            case notepad
        }

        /// System prompt.
        public var instructions: String
        public var reads: Set<Reads>

        public init(instructions: String, reads: Set<Reads>) {
            self.instructions = instructions
            self.reads = reads
        }
    }

    public let id: ID
    public let displayName: String
    /// What Jev reads when picking a kind.
    public let spokenDescription: String
    public let sections: [String]
    public let draft: DraftRecipe
    public let send: SendAction?
    public let sendLabel: String?
    /// Lowercased display name plus aliases ("post" for a blog post).
    public let spokenNames: [String]
    /// For a kind whose document is approved instead of sent.
    public let approveLabel: String?

    public init(id: ID, displayName: String, spokenDescription: String, sections: [String],
                draft: DraftRecipe, send: SendAction?, sendLabel: String?, otherNames: [String] = [],
                approveLabel: String? = nil) {
        self.approveLabel = approveLabel
        self.spokenNames = [displayName.lowercased()] + otherNames
        self.id = id
        self.displayName = displayName
        self.spokenDescription = spokenDescription
        self.sections = sections
        self.draft = draft
        self.send = send
        self.sendLabel = sendLabel
    }
}

public struct DocumentKinds: Sendable, Equatable {
    public let all: [DocumentKind]
    /// Written by Bicycle itself: found by id, never named, offered or picked.
    public let unlisted: [DocumentKind]

    public init(_ all: [DocumentKind], unlisted: [DocumentKind] = []) {
        self.all = all
        self.unlisted = unlisted
    }

    /// A new kind is its own declaration file plus one entry here.
    public static let shipped = DocumentKinds([.brief, .note, .blogPost, .tweet], unlisted: [.design, .agentRunBrief])

    public static let defaultKindID: DocumentKind.ID = "note"

    public func kind(_ id: DocumentKind.ID) -> DocumentKind? {
        all.first { $0.id == id } ?? unlisted.first { $0.id == id }
    }

    /// By the longest spoken name ("a blog post" beats "post").
    public func named(in text: String) -> DocumentKind? {
        let words = " " + text.lowercased().split { !$0.isLetter && !$0.isNumber }.joined(separator: " ") + " "
        return all.flatMap { kind in kind.spokenNames.map { (kind, $0) } }
            .filter { words.contains(" \($0.1) ") }
            .max { $0.1.count < $1.1.count }?.0
    }

    public var options: [JevAnswers.Option] {
        all.map { JevAnswers.Option(key: $0.id, label: $0.spokenDescription) }
    }
}
