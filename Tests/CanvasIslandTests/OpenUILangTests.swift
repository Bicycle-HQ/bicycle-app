import Foundation
import Testing
@testable import Base

// VOI-28: the two pure helpers every openui-lang line goes through — quoting
// text the way the parser expects (`web/openui-island/CONTRACT.md` section
// 3: `\"`, `\n`, `\\`), and assembling a `id = expr` statement or a `[a, b]`
// list without hand-rolling string interpolation at every call site.

@Suite("OpenUILang")
struct OpenUILangTests {
    @Test("strings are quoted and escaped") func escaping() {
        #expect(OpenUILang.string(#"say "hi"\ now"#) == #""say \"hi\"\\ now""#)
        #expect(OpenUILang.string("a\nb") == #""a\nb""#)
    }
    @Test("statements and lists") func shapes() {
        #expect(OpenUILang.statement("root", "Card([a, b])") == "root = Card([a, b])")
        #expect(OpenUILang.list(["a", "b"]) == "[a, b]")
    }

    @Test("an owned media statement is inserted once at the end of the root card")
    func upsertsOwnedRootChild() {
        let first = OpenUILang.upsertingRootChild(
            "intuitionVideo", statement: "intuitionVideo = Video(\"one\")",
            in: "root = Card([p])\np = Prose(\"hello\")"
        )
        #expect(first == "root = Card([p, intuitionVideo])\np = Prose(\"hello\")\nintuitionVideo = Video(\"one\")")

        let second = OpenUILang.upsertingRootChild(
            "intuitionVideo", statement: "intuitionVideo = Video(\"two\")", in: first
        )
        #expect(second == "root = Card([p, intuitionVideo])\np = Prose(\"hello\")\nintuitionVideo = Video(\"two\")")
    }

    @Test("owned content stays in visible children when a card has additional arguments")
    func ownedRootChildUsesFirstArray() {
        let document = "root = Card([header, body], [history, questions])\nheader = CardHeader(\"H\", \"\")\nbody = Prose(\"B\")"
        let first = OpenUILang.upsertingRootChild("answer", statement: "answer = Prose(\"one\")", in: document)
        #expect(first.hasPrefix("root = Card([header, body, answer], [history, questions])\n"))
        let second = OpenUILang.upsertingRootChild("answer", statement: "answer = Prose(\"two\")", in: first)
        #expect(second.hasPrefix("root = Card([header, body, answer], [history, questions])\n"))
        #expect(second.components(separatedBy: "answer = ").count == 2)
        let leading = OpenUILang.leadingRootChild("answer", statement: "answer = Prose(\"first\")", in: second)
        #expect(leading.hasPrefix("root = Card([answer, header, body], [history, questions])\n"))
    }

    // VOI-135: a figure's array handed to a call as a bare positional
    // argument is a reference too.
    //
    // `referencedIDs` counted bare identifiers only inside `[...]`, so
    // `Flow(boxes, hops, "t")` — which is exactly how the author's own worked
    // example writes a loop's figure — read as naming nothing, and
    // `AuthoringCoordinator.errors(in:)` reported `boxes` and `hops` as
    // "never shown". The errors-back-to-author retry then fired on a document
    // the house rules themselves had told the model to write.
    @Test("a bare positional identifier is a reference")
    func positionalIdentifiersAreReferences() {
        #expect(OpenUILang.referencedIDs(in: #"english = Sequence(lanes, [m1])"#) == ["lanes", "m1"])
    }

    @Test("the call's own name is not a reference")
    func theCallNameIsNotAReference() {
        #expect(OpenUILang.referencedIDs(in: #"wire = Flow(boxes, hops, "x")"#) == ["boxes", "hops"])
    }

    /// The rule that made string literals come out first, unchanged: a
    /// bracketed word inside quoted text is prose, not a name.
    @Test("an identifier inside a string is still not a reference")
    func stringsAreNotReferences() {
        #expect(OpenUILang.referencedIDs(in: #"p = Prose("[whys]")"#).isEmpty)
    }

    @Test("a bracketed child list is unchanged")
    func bracketedListsAreUnchanged() {
        #expect(OpenUILang.referencedIDs(in: "root = Card([a, b])") == ["a", "b"])
    }

    /// A literal is not a name. `Diff(file, note, hunk, true)` has an
    /// `open?: boolean` in its signature, and a `true` read as an identifier
    /// would come back as an undefined reference on every island that uses it.
    @Test("literals in positional argument lists are not references")
    func literalsAreNotReferences() {
        #expect(OpenUILang.referencedIDs(in: #"d = Diff("a.swift", "why", "@@", true)"#).isEmpty)
        #expect(OpenUILang.referencedIDs(in: #"s = Series("n", [1, 2])"#).isEmpty)
    }

    /// VOI-227: what an amendment changed, by block id. Added and rewritten
    /// statements count; untouched and removed ones do not; `root` never
    /// counts, because pointing at the whole card points at nothing. The
    /// order is the order a reader meets the blocks in, not the order the
    /// lines were written.
    @Test("changed statement ids: added and rewritten in reading order, unchanged and removed left out")
    func changedStatementIDs() {
        let previous = """
        root = Card([a, b, c])
        a = Prose("one")
        b = Prose("two")
        c = Prose("three")
        """
        let next = """
        root = Card([a, d, b])
        e = Prose("five")
        a = Prose("one")
        b = Prose("TWO")
        d = SectionItem("d", "Four", [e])
        """
        #expect(OpenUILang.changedStatementIDs(from: previous, to: next) == ["d", "e", "b"])
        #expect(OpenUILang.changedStatementIDs(from: previous, to: previous).isEmpty)
    }

    /// Review of VOI-227: what an amendment ADDED is what it is about, so
    /// added blocks come before rewritten ones; and a line that only gained
    /// spaces outside its strings did not change.
    @Test("changed statement ids: added before rewritten, whitespace-only changes ignored")
    func changedStatementIDsPreferAdded() {
        let previous = """
        root = Card([h, a])
        h = CardHeader("Cold start", "Why")
        a = Prose("one")
        """
        let next = """
        root = Card([h, a, ans])
        h = CardHeader("Cold start", "Why the suite is slow")
        a =  Prose( "one" )
        ans = Prose("The answer.")
        """
        #expect(OpenUILang.changedStatementIDs(from: previous, to: next) == ["ans", "h"])
        #expect(OpenUILang.changedStatementIDs(from: "a = Prose(\"one\")", to: "a = Prose(\"one \")") == ["a"],
                "a space inside a string is a change")
    }
}
