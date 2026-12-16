import Foundation

/// Removes tool-call markup a model wrote as text, and the text between tags, before it is spoken.
/// Streaming: a `<` is held until it is known to open such a tag.
public struct ToolMarkupStripper: Sendable {
    /// Whole or cut off at the end.
    public private(set) var sawMarkup = false

    private var pending = ""
    private var depth = 0

    /// Compared after any namespace prefix ("x:invoke").
    static let tagNames: Set<String> = [
        "function", "function_calls", "function_results", "invoke", "parameter",
        "tool_call", "tool_use", "tool_result",
    ]

    /// Characters held after a `<` while waiting for `>`.
    static let heldLimit = 400

    public init() {}

    public mutating func feed(_ delta: String) -> String {
        var out = ""
        for character in delta { consume(character, into: &out) }
        return out
    }

    /// A tag cut off by the end of the text is dropped, not spoken.
    public mutating func finish() -> String {
        var out = ""
        if !pending.isEmpty {
            switch Self.classify(pending) {
            case .tag, .unterminatedTag:
                sawMarkup = true
            case .partialName where Self.isCutOffTagName(Self.localName(of: pending)):
                sawMarkup = true
            case .partialName, .notTag:
                if depth == 0 { out = pending }
            }
        }
        pending = ""
        depth = 0
        return out
    }

    public static func strip(_ text: String) -> (text: String, sawMarkup: Bool) {
        var stripper = ToolMarkupStripper()
        let out = stripper.feed(text) + stripper.finish()
        return (out, stripper.sawMarkup)
    }

    private mutating func consume(_ character: Character, into out: inout String) {
        if pending.isEmpty {
            if character == "<" { pending = "<" } else if depth == 0 { out.append(character) }
            return
        }
        pending.append(character)
        switch Self.classify(pending) {
        case let .tag(closing, selfClosing):
            sawMarkup = true
            pending = ""
            if closing { depth = max(0, depth - 1) } else if !selfClosing { depth += 1 }
        case .partialName, .unterminatedTag:
            if pending.count > Self.heldLimit {
                if case .unterminatedTag = Self.classify(pending) { sawMarkup = true; pending = "" }
                else { releasePending(into: &out) }
            }
        case .notTag:
            releasePending(into: &out)
        }
    }

    /// Feeds the rest again, since it may hold another `<`.
    private mutating func releasePending(into out: inout String) {
        let rest = pending.dropFirst()
        pending = ""
        if depth == 0 { out.append("<") }
        for character in rest { consume(character, into: &out) }
    }

    private enum Classification {
        case tag(closing: Bool, selfClosing: Bool)
        case partialName
        case unterminatedTag
        case notTag
    }

    /// Long enough to be a tag name's start ("</func") rather than "<b".
    private static func isCutOffTagName(_ local: String) -> Bool {
        local.count >= 3 && tagNames.contains { $0.hasPrefix(local) }
    }

    private static func isNameCharacter(_ character: Character) -> Bool {
        character.isLetter || character.isNumber || character == "_" || character == ":" || character == "-"
    }

    private static func localName(of held: String) -> String {
        var body = held.dropFirst()
        if body.first == "/" { body = body.dropFirst() }
        let name = body.prefix(while: isNameCharacter)
        return String(name.split(separator: ":").last ?? "").lowercased()
    }

    private static func classify(_ held: String) -> Classification {
        var body = held.dropFirst()
        let closing = body.first == "/"
        if closing { body = body.dropFirst() }
        let name = body.prefix(while: isNameCharacter)
        let afterName = body.dropFirst(name.count)
        let local = String(name.split(separator: ":", omittingEmptySubsequences: false).last ?? "").lowercased()
        if afterName.isEmpty {
            // A namespace ("x:") may come first, so a name is undecided until it ends.
            if name.isEmpty { return body.isEmpty ? .partialName : .notTag }
            if name.hasSuffix(":") { return .partialName }
            return tagNames.contains { $0.hasPrefix(local) } || !name.contains(":") ? .partialName : .notTag
        }
        guard tagNames.contains(local) else { return .notTag }
        guard let close = afterName.firstIndex(of: ">") else { return .unterminatedTag }
        let selfClosing = afterName[..<close].hasSuffix("/")
        return .tag(closing: closing, selfClosing: selfClosing)
    }
}
