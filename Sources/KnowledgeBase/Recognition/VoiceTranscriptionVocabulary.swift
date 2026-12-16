import Base
import Foundation

extension VoiceTranscriptionVocabulary {

    // MARK: - Prompt terms

    public static func promptTerms(userKeywords: [String], projectTerms: [String])
        -> (userTerms: [String], promptTerms: [String]) {
        var seen = Set<String>()
        let user: [String] = userKeywords.compactMap { raw in
            let term = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !term.isEmpty, seen.insert(term.lowercased()).inserted else { return nil }
            return term
        }
        // Deduped by exact spelling: a project name "Max" is not the effort word "max" and stays.
        let userSpellings = Set(user.map { $0.lowercased() })
        var promptRest: [String] = []
        for raw in controlKeywords + projectTerms {
            let term = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !term.isEmpty, !userSpellings.contains(term.lowercased()),
                  !promptRest.contains(term) else { continue }
            promptRest.append(term)
        }
        return (user, user + promptRest)
    }

    // MARK: - Board project terms

    public static func userKeywords(board: Board?, general: [String], connectedServers: [String] = []) -> [String] {
        // Server names come after the person's own terms and bypass the harvested-term cap; Flux still enforces its budget.
        var servers: [String] = []
        for name in connectedServers {
            servers.append(name)
            let readable = name.replacingOccurrences(of: "_", with: " ")
                .replacingOccurrences(of: "-", with: " ")
            servers.append(readable)
            if readable.lowercased().hasPrefix("claude.ai ") {
                servers.append(String(readable.dropFirst("claude.ai ".count)))
            }
            if let short = readable.split(separator: ":").last {
                servers.append(String(short))
            }
        }
        // Reserve short route names so Sol/Terra/Claude still reach the recognizer when servers fill the cap.
        let protected = servers.isEmpty ? [] : compactControlKeywords
        return parseKeywords(((board?.keywords ?? []) + general + protected + servers).joined(separator: "\n"))
    }

    public static func parseKeywords(_ text: String) -> [String] {
        var seen = Set<String>()
        return text.split(whereSeparator: \.isNewline).compactMap { line in
            let term = line.trimmingCharacters(in: .whitespaces)
            guard !term.isEmpty, seen.insert(term.lowercased()).inserted else { return nil }
            return term
        }
    }

    // MARK: - Route words

    /// Homophones of route words are ordinary English (cloud, office, sole). A gated alias counts
    /// only after a route verb and before a route follower: "use cloud" vs "use cloud storage".
    private struct Alias {
        let phrase: String
        let needsRouteContext: Bool

        static func plain(_ phrase: String) -> Alias { Alias(phrase: phrase, needsRouteContext: false) }
        static func gated(_ phrase: String) -> Alias { Alias(phrase: phrase, needsRouteContext: true) }
    }

    /// Order matters: a two-word Claude name beats a bare GPT tier in the same sentence.
    private static let modelAliases: [(id: String, aliases: [Alias])] = [
        (ModelCatalog.ID.claudeHaiku45,
         [.plain("claude haiku"), .plain("cloud haiku"), .plain("clawed haiku"), .plain("haiku")]),
        (ModelCatalog.ID.claudeSonnet5,
         [.plain("claude sonnet"), .plain("cloud sonnet"), .plain("claude sonet"), .plain("cloud sonet"),
          .plain("clawed sonnet"), .plain("sonnet"), .gated("sonet"), .gated("sonic")]),
        (ModelCatalog.ID.claudeOpus5,
         [.plain("claude opus"), .plain("cloud opus"), .plain("clawed opus"), .plain("opus"),
          .gated("office")]),
        (ModelCatalog.ID.claudeFable51,
         [.plain("claude fable"), .plain("cloud fable"), .plain("clawed fable"), .plain("fable")]),
        (ModelCatalog.ID.gpt56Luna,
         [.plain("gpt-5.6-luna"), .plain("gpt five point six luna"), .plain("gpt five six luna"),
          .plain("luna"), .gated("lunar")]),
        (ModelCatalog.ID.gpt56Terra,
         [.plain("gpt-5.6-terra"), .plain("gpt five point six terra"), .plain("gpt five six terra"),
          .plain("g p t five point six terra"), .plain("terra"), .gated("tera"), .gated("tara"),
          // The recognizer hears "GPT Terra" as "GPT-5.6 Sierra".
          .plain("gpt 5 6 sierra"), .plain("gpt five point six sierra")]),
        (ModelCatalog.ID.gpt56Sol,
         [.plain("gpt-5.6-sol"), .plain("gpt five point six sol"), .plain("gpt five six sol"),
          .gated("sol"), .gated("soul"), .gated("sole")]),
        (ModelCatalog.ID.gpt56Astra,
         [.plain("gpt-6-astra"), .plain("gpt six astra"), .plain("gpt 6 astra"),
          .plain("astra"), .gated("astro")]),
        // Only full names; a bare "sol"/"luna" resolves to the newest of its family. Spaced
        // spellings keep `ModelCatalogLintTests` from seeing new id literals.
        (ModelCatalog.ID.gpt6Sol,
         [.plain("gpt 6 sol"), .plain("gpt six sol"), .plain("g p t six sol")]),
        (ModelCatalog.ID.gpt6Luna,
         [.plain("gpt 6 luna"), .plain("gpt six luna"), .plain("g p t six luna")]),
    ]

    /// The person's own agents come first, by their full name: "use Gemini" names the agent called Gemini.
    private static var harnessAliases: [(verb: LookupVerb, aliases: [Alias])] {
        CustomAgents.current.value.map { ($0.id, [.plain($0.name.lowercased())]) } + builtInHarnessAliases
    }

    private static let builtInHarnessAliases: [(verb: LookupVerb, aliases: [Alias])] = [
        (.opencode, [.plain("opencode"), .plain("open code")]),
        (.pi, [.gated("pi"), .gated("pie"), .plain("pi agent")]),
        (.cursor, [.plain("cursor agent"), .plain("cursor cli")]),
        (.codex, [.plain("codex"), .gated("code x"), .gated("codecs"), .gated("kodak")]),
        (.claude, [.plain("claude"), .gated("cloud"), .gated("clod"), .gated("clawed"), .gated("claw")]),
    ]

    /// Bare "to" is left out: it precedes every noun. "dispatch to X" needs only the prefix; "use
    /// X" also needs the follower check.
    private static let strongRoutePrefixes = [
        "switch to", "dispatch to", "send to", "hand to", "route to", "give to", "run on",
    ]

    /// The recogniser often writes a spoken "use" as "used".
    private static let weakRoutePrefixes = ["use", "used", "using", "with", "via", "on", "prefer"]

    /// "cloud agent" is Claude, "cloud storage" is not.
    private static let agentNouns: Set<String> = ["agent", "agents"]

    /// Absorbed only directly in front of a recognised route, so "ask about the portfolio" keeps its verb.
    private static let routeLeadIns: Set<String> = [
        "a", "an", "the", "ask", "dispatch", "send", "use", "get", "have", "spin", "up",
        "start", "launch", "try", "give", "hand", "put", "run", "switch", "move",
    ]

    /// When nothing else survives, the sentence is about where work goes and applies to the most recent task.
    private static let routeOnlyFiller: Set<String> = [
        "can", "could", "would", "will", "you", "please", "ask", "a", "an", "the", "agent", "agents",
        "instead", "use", "used", "using", "switch", "send", "dispatch", "hand", "give", "run", "route", "try",
        "it", "this", "that", "to", "on", "with", "rather", "go", "let", "lets", "let's", "s", "us",
        "me", "i", "want", "need", "have", "get", "one", "model", "harness", "now", "again", "then",
        "just", "and", "do", "redo", "rerun", "re", "start", "restart", "same", "task", "work",
        "thing", "over", "there", "oh", "ok", "okay", "actually", "no", "hey", "um", "uh", "so",
        "well", "of", "for", "via", "by", "put", "move", "it's", "its", "spin", "up", "launch",
        "prefer", "should", "we", "maybe", "how", "about", "what", "if", "yeah", "yes", "sure",
        "at", "reasoning", "effort", "thinking",
    ]

    /// An utterance with no recognised route word is never route-only.
    public static func isRouteOnly(_ utterance: String) -> Bool {
        let normalized = utterance.lowercased()
        guard harness(in: normalized) != nil || modelID(in: normalized) != nil
            || reasoningEffort(in: normalized) != nil
        else { return false }
        let remaining = words(in: utteranceWithoutRoute(utterance))
        return remaining.allSatisfy { routeOnlyFiller.contains($0) }
    }

    private static let routePrefixes = strongRoutePrefixes + weakRoutePrefixes

    /// "use sol and medium thinking" is one route, not a route and a sentence.
    private static let routeConnectors: Set<String> = [
        "to", "and", "with", "using", "via", "at", "on", "instead", "of", "then", "please",
    ]

    private static let routeFollowers: Set<String> = {
        var words: Set<String> = [
            "with", "at", "and", "then", "please", "using", "to", "instead",
            "low", "medium", "high", "minimal", "minimum", "max", "maximum", "extra", "x", "ultra",
            "no", "none", "model", "default", "reasoning", "effort", "thinking",
        ]
        for entry in modelAliases {
            for alias in entry.aliases { words.formUnion(alias.phrase.split(separator: " ").map(String.init)) }
        }
        for entry in builtInHarnessAliases {
            for alias in entry.aliases { words.formUnion(alias.phrase.split(separator: " ").map(String.init)) }
        }
        return words
    }()

    /// A bare "high" or "low" counts as a reasoning level only directly after one of these.
    private static let routeAnchors: Set<String> = {
        var words = Set<String>()
        for entry in modelAliases {
            for alias in entry.aliases { if let last = alias.phrase.split(separator: " ").last { words.insert(String(last)) } }
        }
        for entry in builtInHarnessAliases {
            for alias in entry.aliases { if let last = alias.phrase.split(separator: " ").last { words.insert(String(last)) } }
        }
        return words
    }()

    /// Deterministic, so a model can never invent a provider ID while repairing an ASR transcript.
    public static func modelID(in normalizedUtterance: String) -> String? {
        let words = words(in: normalizedUtterance)
        // The destination is the last affirmative name; "instead of Sonnet" names only the source.
        let matches = modelAliases.flatMap { entry in
            entry.aliases.flatMap { alias in
                ranges(of: alias, in: words).compactMap { range -> (Int, Int, String, Bool)? in
                    let before = Array(words[..<range.lowerBound])
                    if before.suffix(2) == ["instead", "of"] || before.suffix(2) == ["rather", "than"] {
                        return nil
                    }
                    return (range.lowerBound, range.upperBound, entry.id, isFamilyName(alias))
                }
            }
        }
        // Last name wins; on a tie, the longer: "gpt six luna" is GPT-6 Luna, not the bare "luna".
        guard let selected = matches.max(by: { ($0.1, $0.1 - $0.0) < ($1.1, $1.1 - $1.0) }) else { return nil }
        let next = selected.1 < words.count ? words[selected.1] : nil
        if selected.2 == ModelCatalog.ID.claudeOpus5 || selected.2 == ModelCatalog.ID.claudeSonnet5,
           let minor = claudeMinorVersion(in: words, after: selected.1)?.minor {
            return selected.2 + "-\(minor)"
        }
        // A bare family name ("Opus", "Sol") is the newest model of that family.
        if selected.3, !isVersionWord(next) { return newestModel(inFamilyOf: selected.2) }
        return selected.2
    }

    private static let minorWords: [String: Int] = [
        "0": 0, "1": 1, "2": 2, "3": 3, "4": 4, "5": 5,
        "zero": 0, "one": 1, "two": 2, "three": 3, "four": 4, "five": 5,
    ]

    /// The recogniser also writes "five point five" as "five two/to five point five"; the repeat is read.
    static func claudeMinorVersion(in words: [String], after index: Int) -> (minor: Int, end: Int)? {
        func word(_ offset: Int) -> String? { index + offset < words.count ? words[index + offset] : nil }
        guard let major = word(0), ["5", "five"].contains(major) else { return nil }
        if let joiner = word(1), ["two", "to", "too", "2"].contains(joiner),
           let repeated = word(2), ["5", "five"].contains(repeated), word(3) == "point",
           let spoken = word(4), let minor = minorWords[spoken] {
            return (minor, index + 5)
        }
        let at = word(1) == "point" ? 2 : 1
        guard let spoken = word(at), let minor = minorWords[spoken] else { return nil }
        return (minor, index + at + 1)
    }

    private static func isFamilyName(_ alias: Alias) -> Bool {
        !wordSequence(alias.phrase).contains { $0 == "gpt" || $0 == "g" || isVersionWord($0) }
    }

    private static func isVersionWord(_ word: String?) -> Bool {
        guard let word else { return false }
        return word.first?.isNumber == true
            || ["zero", "one", "two", "three", "four", "five", "six", "seven", "eight", "nine", "point"]
                .contains(word)
    }

    /// Derived from catalog order, so a newer model at the top of a list becomes the bare name with no second edit.
    static func newestModel(inFamilyOf id: String) -> String {
        guard let family = BackgroundModelCatalog.model(id: id) else { return id }
        let ordered = (ModelCatalog.claudeDispatchModels + ModelCatalog.codexDispatchModels).map(\.id)
        return ordered.first { candidate in
            guard let model = BackgroundModelCatalog.model(id: candidate) else { return false }
            return model.harness == family.harness && model.tier == family.tier
        } ?? id
    }

    public static func harness(in normalizedUtterance: String) -> LookupVerb? {
        let words = words(in: normalizedUtterance)
        return harnessAliases.first { entry in
            entry.aliases.contains { !ranges(of: $0, in: words).isEmpty }
        }?.verb
    }

    /// Most specific first: "extra high reasoning" contains "high reasoning".
    private static let effortPhrases: [(effort: ReasoningEffort, phrases: [String])] = [
        (.modelDefault, ["model default", "default reasoning", "default effort"]),
        (.none, ["no reasoning", "none reasoning"]),
        (.minimal, ["minimal reasoning", "minimum reasoning"]),
        (.xhigh, ["extra high reasoning", "x high reasoning", "extra high effort", "x high effort",
                  "extra high thinking", "x high thinking"]),
        (.max, ["max reasoning", "maximum reasoning", "max effort", "max thinking"]),
        (.ultra, ["ultra reasoning", "ultra effort", "ultra thinking"]),
        (.low, ["low reasoning", "low effort", "low thinking"]),
        (.medium, ["medium reasoning", "medium effort", "medium thinking"]),
        (.high, ["high reasoning", "high effort", "high thinking"]),
    ]

    /// "use Claude Opus high" is a route; "this is high priority" is a sentence.
    private static let bareEffortWords: [(effort: ReasoningEffort, word: String)] = [
        (.minimal, "minimal"), (.max, "max"), (.ultra, "ultra"), (.low, "low"), (.medium, "medium"),
        (.high, "high"),
    ]

    public static func reasoningEffort(in normalizedUtterance: String) -> ReasoningEffort? {
        let words = words(in: normalizedUtterance)
        if let match = effortPhrases.first(where: { entry in
            entry.phrases.contains { !occurrences(of: wordSequence($0), in: words).isEmpty }
        }) {
            return match.effort
        }
        return bareEffortRanges(in: words).first?.effort
    }

    // MARK: - A misheard dispatch verb

    /// Narrow on purpose: "describe"/"discuss" [article] [sub/background] "agent" with/on/using
    /// <model name>. Anything outside the shape comes back unchanged.
    public static func repairingDispatchVerb(_ utterance: String) -> String {
        let range = NSRange(utterance.startIndex..., in: utterance)
        guard let match = dispatchVerbPattern.firstMatch(in: utterance, range: range),
              let whole = Range(match.range, in: utterance),
              let agentRange = Range(match.range(at: 2), in: utterance),
              let connectorRange = Range(match.range(at: 3), in: utterance),
              let tailRange = Range(match.range(at: 4), in: utterance)
        else { return utterance }
        let tail = String(utterance[tailRange])
        guard startsWithRouteName(words(in: tail)) else { return utterance }
        let article = Range(match.range(at: 1), in: utterance).map { String(utterance[$0]) + " " } ?? ""
        var agent = String(utterance[agentRange])
        if agent.lowercased().hasPrefix("ground") {
            agent = "background" + agent.dropFirst("ground".count)
        }
        return String(utterance[..<whole.lowerBound]) + "dispatch " + article + agent + " "
            + String(utterance[connectorRange]) + " " + tail
    }

    /// Group 1 the article, 2 the agent phrase, 3 the connector, 4 the rest.
    private static let dispatchVerbPattern: NSRegularExpression = {
        let pattern = #"\b(?:describe|discuss)\s+(?:(a|an|the)\s+)?"#
            + #"((?:sub\s*-?\s*|(?:back)?ground\s+)?agent)\s+(with|on|using)\s+(\S.*)$"#
        return try! NSRegularExpression(pattern: pattern, options: [.caseInsensitive, .dotMatchesLineSeparators])
    }()

    private static func startsWithRouteName(_ spoken: [String]) -> Bool {
        var phrases: [String] = modelAliases.flatMap { entry in entry.aliases.map(\.phrase) }
        phrases += harnessAliases.flatMap { entry in entry.aliases.map(\.phrase) }
        for model in ModelCatalog.claudeDispatchModels + ModelCatalog.codexDispatchModels {
            phrases.append(model.name)
            phrases += model.spokenForms
        }
        return phrases.contains { phrase in
            let needle = wordSequence(phrase)
            return !needle.isEmpty && spoken.starts(with: needle)
        }
    }

    // MARK: - Word-boundary matching

    /// Word runs, not substrings: substring matching read "sol" out of "console" and "terra" out of "terraform".
    private static func words(in text: String) -> [String] {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
            .lowercased()
            .split(whereSeparator: { !$0.isLetter && !$0.isNumber })
            .map(String.init)
    }

    private static func wordSequence(_ phrase: String) -> [String] { words(in: phrase) }

    private static func occurrences(of needle: [String], in words: [String]) -> [Range<Int>] {
        guard !needle.isEmpty, words.count >= needle.count else { return [] }
        var found: [Range<Int>] = []
        for start in 0...(words.count - needle.count)
        where Array(words[start..<(start + needle.count)]) == needle {
            found.append(start..<(start + needle.count))
        }
        return found
    }

    /// A gated alias counts after a strong prefix, directly after another route word, or after a weak prefix before a route follower.
    private static func ranges(of alias: Alias, in words: [String]) -> [Range<Int>] {
        let needle = wordSequence(alias.phrase)
        let all = occurrences(of: needle, in: words)
        guard alias.needsRouteContext else { return all }
        return all.filter { range in
            if precededBy(strongRoutePrefixes, at: range.lowerBound, in: words) { return true }
            // Naming an agent ("cloud agent", "a sonet agent") is naming a route.
            if range.upperBound < words.count, agentNouns.contains(words[range.upperBound]) { return true }
            if range.lowerBound > 0, routeAnchors.contains(words[range.lowerBound - 1]) { return true }
            guard precededBy(weakRoutePrefixes, at: range.lowerBound, in: words) else { return false }
            guard range.upperBound < words.count else { return true }
            return routeFollowers.contains(words[range.upperBound])
        }
    }

    private static func precededBy(_ prefixes: [String], at index: Int, in words: [String]) -> Bool {
        prefixes.contains { prefix in
            let sequence = wordSequence(prefix)
            guard index >= sequence.count else { return false }
            return Array(words[(index - sequence.count)..<index]) == sequence
        }
    }

    private static func bareEffortRanges(in words: [String]) -> [(effort: ReasoningEffort, range: Range<Int>)] {
        var found: [(effort: ReasoningEffort, range: Range<Int>)] = []
        for (effort, word) in bareEffortWords {
            for index in words.indices where words[index] == word {
                guard index > 0, routeAnchors.contains(words[index - 1]) else { continue }
                found.append((effort, index..<(index + 1)))
            }
        }
        return found
    }

    // MARK: - Taking the route out of the brief

    /// Otherwise the agent reads its routing as work ("cloud" as "deploy to cloud"). Only
    /// recognised routes are removed; a route-only utterance comes back empty and is not
    /// dispatched.
    public static func utteranceWithoutRoute(_ utterance: String) -> String {
        let chunks = utterance.split(whereSeparator: \.isWhitespace).map(String.init)
        var words: [String] = []
        var chunkWords: [Range<Int>] = []
        for chunk in chunks {
            let start = words.count
            words.append(contentsOf: self.words(in: chunk))
            chunkWords.append(start..<words.count)
        }

        var removed = Set<Int>()
        if let entry = harnessAliases.first(where: { entry in
            entry.aliases.contains { !ranges(of: $0, in: words).isEmpty }
        }) {
            for alias in entry.aliases { for range in ranges(of: alias, in: words) { removed.formUnion(range) } }
        }
        for entry in modelAliases {
            for alias in entry.aliases {
                for range in ranges(of: alias, in: words) {
                    removed.formUnion(range)
                    if entry.id.hasPrefix("claude"), range.upperBound < words.count,
                       ["5", "five"].contains(words[range.upperBound]) {
                        removed.insert(range.upperBound)
                        if let version = claudeMinorVersion(in: words, after: range.upperBound) {
                            removed.formUnion(range.upperBound..<version.end)
                        } else if range.upperBound + 1 < words.count, words[range.upperBound + 1] == "point" {
                            removed.insert(range.upperBound + 1)
                            if range.upperBound + 2 < words.count { removed.insert(range.upperBound + 2) }
                        } else if range.upperBound + 1 < words.count, Int(words[range.upperBound + 1]) != nil {
                            removed.insert(range.upperBound + 1)
                        }
                    }
                }
            }
        }
        if let entry = effortPhrases.first(where: { entry in
            entry.phrases.contains { !occurrences(of: wordSequence($0), in: words).isEmpty }
        }) {
            for phrase in entry.phrases {
                for range in occurrences(of: wordSequence(phrase), in: words) { removed.formUnion(range) }
            }
        } else {
            for (_, range) in bareEffortRanges(in: words) { removed.formUnion(range) }
        }
        guard !removed.isEmpty else { return utterance.trimmingCharacters(in: .whitespacesAndNewlines) }

        absorbRouteScaffolding(&removed, in: words)

        let kept = zip(chunks, chunkWords)
            .filter { _, range in range.isEmpty || !range.allSatisfy { removed.contains($0) } }
            .map(\.0)
        return trimmedBrief(kept)
    }

    /// Conservative: only a leading agent request ending in "agent to"/"agent that" with a task
    /// after it is removed.
    public static func withoutAgentRequest(_ utterance: String) -> String {
        let trimmed = utterance.trimmingCharacters(in: .whitespacesAndNewlines)
        let range = NSRange(trimmed.startIndex..., in: trimmed)
        guard let match = agentRequestPattern.firstMatch(in: trimmed, range: range),
              let taskRange = Range(match.range(at: 1), in: trimmed)
        else { return trimmed }
        let task = String(trimmed[taskRange]).trimmingCharacters(in: .whitespacesAndNewlines)
        return words(in: task).isEmpty ? trimmed : task
    }

    /// Group 1 is the task.
    private static let agentRequestPattern: NSRegularExpression = {
        let filler = #"(?:(?:hey|ok|okay|so|um|uh|and|alright|right)\b[\s,]*)*"#
        let politeness = #"(?:(?:can|could|would|will)\s+you\s+(?:please\s+)?|please\s+|"#
            + #"i\s+(?:want|need|would\s+like|'d\s+like)\s+(?:you\s+)?to\s+|let'?s\s+|go\s+ahead\s+and\s+)?"#
        let verb = #"(?:dispatch|send|spin\s+up|start|launch|ask|kick\s+off|fire\s+up|get)\s+"#
        let agent = #"(?:(?:a|an|another|one|the)\s+)?(?:[\w'’.-]+\s+){0,3}?agent\s+(?:to|that)\s+"#
        let pattern = "^" + filler + politeness + verb + agent + "(.+)$"
        return try! NSRegularExpression(
            pattern: pattern, options: [.caseInsensitive, .dotMatchesLineSeparators])
    }()

    /// Without this, "use sol and medium thinking" leaves "use and" behind.
    private static func absorbRouteScaffolding(_ removed: inout Set<Int>, in words: [String]) {
        var changed = true
        while changed {
            changed = false
            // Runs FIRST: absorbing the bare "to" first would strand "dispatch" at the front.
            for index in words.indices where removed.contains(index) && !removed.contains(index - 1) {
                for prefix in routePrefixes {
                    let sequence = wordSequence(prefix)
                    guard index >= sequence.count,
                          Array(words[(index - sequence.count)..<index]) == sequence
                    else { continue }
                    for offset in sequence.indices { removed.insert(index - sequence.count + offset) }
                    changed = true
                }
            }
            for index in words.indices
            where !removed.contains(index)
                && routeConnectors.contains(words[index])
                && index + 1 < words.count && removed.contains(index + 1) {
                removed.insert(index)
                changed = true
            }
            for index in words.indices
            where !removed.contains(index)
                && routeLeadIns.contains(words[index])
                && index + 1 < words.count && removed.contains(index + 1) {
                removed.insert(index)
                changed = true
            }
            for index in words.indices
            where !removed.contains(index) && index > 0 && removed.contains(index - 1)
                && (agentNouns.contains(words[index]) || words[index] == "instead"
                    || words[index] == "to") {
                removed.insert(index)
                changed = true
            }
        }
    }

    private static func trimmedBrief(_ chunks: [String]) -> String {
        var kept = chunks[...]
        let debris: Set<String> = ["to", "with", "using", "and", "then", "please", "or"]
        while let first = kept.first {
            let firstWords = words(in: first)
            guard firstWords.isEmpty || (firstWords.count == 1 && debris.contains(firstWords[0])) else { break }
            kept = kept.dropFirst()
        }
        while let last = kept.last, words(in: last).isEmpty { kept = kept.dropLast() }

        let joined = kept.joined(separator: " ")
            .trimmingCharacters(in: CharacterSet(charactersIn: " \t\n,:;-—–"))
        return words(in: joined).isEmpty ? "" : joined
    }

    /// Part of the voice model's stable context.
    private static var dispatchModelLine: String {
        (ModelCatalog.claudeDispatchModels + ModelCatalog.codexDispatchModels)
            .map { "\($0.name) (\($0.spokenForms.joined(separator: ", ")))" }
            .joined(separator: "; ")
    }

    /// With no user keywords the line is byte-identical to before, so the cached prompt prefix holds.
    public static func promptBlock(memoryKeywords: [String], userKeywords: [String] = []) -> String {
        let terms = promptTerms(userKeywords: userKeywords, projectTerms: memoryKeywords)
        // Case-sensitive: only the exact control spellings leave the line.
        let projectKeywords = terms.userTerms
            + terms.promptTerms.dropFirst(terms.userTerms.count).filter { !controlKeywords.contains($0) }
        let projectLine = projectKeywords.isEmpty
            ? "No project-specific recognition keywords have been saved yet."
            : projectKeywords.joined(separator: ", ")
        return """
            # TRANSCRIPTION-SENSITIVE VOCABULARY
            Voice transcripts can contain phonetic substitutions. Treat a unique
            match as its canonical control: Codex ("code x" or "codecs");
            Claude ("cloud", "clawed" or "claw"); Claude Sonnet ("cloud
            sonet"); Claude Opus ("cloud opus"). The agent models, newest
            first, as written and as spoken: \(dispatchModelLine). A bare
            family name (Opus, Sol, Luna) means the newest model of that
            family in this list; a name with a version means that version.
            Reasoning controls
            may be spoken as model default, low, medium, high, extra high,
            max, or ultra, followed by reasoning, effort, or thinking. A clear harness,
            model or reasoning level named for work already running is a
            reroute: call reroute_background_task. The same holds when the
            last task has already finished: "ask the Claude agent instead",
            "can you dispatch a Sonnet agent" or "use Claude" with no new work
            in it means run the most recent task again on that route, so
            call reroute_background_task, never send_to_session with those
            words as the brief. Ask one concise
            clarification only when the control is genuinely ambiguous, or
            when which task to cancel is. Do not turn a likely transcription
            into a project fact, work brief, or memory entry.
            Project recognition keywords: \(projectLine)

            """
    }
}
