import Foundation
import Base
import KnowledgeBase

extension Decide {

    public enum Words {

        /// Read only when the turn router said nothing about stopping. Not the barge-in vocabulary in `TurnDetection`.
        static let stopWords: Set<String> = [
            "stop", "stopped", "stopping",
            "cancel", "cancelled", "canceled", "cancelling", "canceling",
            "abort", "kill", "halt", "scrap", "terminate",
        ]

        static let stopPhrases = ["never mind", "nevermind", "forget it"]

        public static func namesAStop(_ utterance: String) -> Bool {
            let lowered = utterance.lowercased()
            let words = lowered.split { !$0.isLetter }.map(String.init)
            if words.contains(where: stopWords.contains) { return true }
            let spaced = " " + words.joined(separator: " ") + " "
            return stopPhrases.contains { spaced.contains(" \($0) ") }
        }

        /// Jev decides; this stays only for the workflow parsers, which act on the words alone.
        public static func asksWorkflowAsQuestion(_ utterance: String) -> Bool {
            let trimmed = utterance.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.hasSuffix("?") { return true }
            let words = trimmed.lowercased().split { !$0.isLetter && $0 != "'" }.map(String.init)
            // A leading "but", "and", "so" or "okay" does not hide the question.
            let fillers: Set<String> = ["but", "and", "so", "okay", "ok", "then", "well", "hey", "canvas"]
            guard let first = words.first(where: { !fillers.contains($0) }) else { return false }
            return workflowQuestionStarts.contains(first)
        }

        private static let workflowQuestionStarts: Set<String> = [
            "how", "what", "why", "do", "does", "is", "are", "can", "should", "where", "when", "who",
        ]

        /// No particular task ("stop that"), so the most recent one is meant.
        public static func isGenericStop(_ utterance: String) -> Bool {
            guard namesAStop(utterance) else { return false }
            let words = utterance.lowercased().split { !$0.isLetter }.map(String.init)
            let generic: Set<String> = [
                "stop", "cancel", "abort", "kill", "halt", "scrap", "terminate",
                "that", "this", "it", "the", "one", "task", "work", "current",
                "please", "now", "hey", "can", "you", "just",
            ]
            return words.allSatisfy(generic.contains)
        }

        /// "Okay", "sure" or "fine" acknowledge as often as they agree, so they do not count.
        public static func isPlainYes(_ utterance: String) -> Bool {
            let words = utterance.lowercased().components(separatedBy: CharacterSet.letters.inverted)
                .filter { !$0.isEmpty }.joined(separator: " ")
            return ["yes", "yeah", "yep", "go ahead", "send it", "yes go ahead", "yes send it",
                    "yes please", "yeah go ahead"].contains(words)
        }

        // MARK: Workflows

        private static func wordList(_ text: String) -> [String] {
            text.lowercased().split { !$0.isLetter && !$0.isNumber && $0 != "'" }.map(String.init)
        }

        /// So part of the turn can be given back as the person wrote it.
        private static func wordRanges(_ text: String) -> [(word: String, range: Range<String.Index>)] {
            var result: [(String, Range<String.Index>)] = []
            var start: String.Index?
            var index = text.startIndex
            func isWordCharacter(_ c: Character) -> Bool { c.isLetter || c.isNumber || c == "'" }
            while index < text.endIndex {
                if isWordCharacter(text[index]) {
                    if start == nil { start = index }
                } else if let begun = start {
                    result.append((text[begun..<index].lowercased(), begun..<index))
                    start = nil
                }
                index = text.index(after: index)
            }
            if let begun = start { result.append((text[begun..<text.endIndex].lowercased(), begun..<text.endIndex)) }
            return result
        }

        /// A harness word ("Claude", "GPT") counts only when no tier of that harness is named, so "gpt-5.6-sol" is one model.
        static func namedModels(in words: [String]) -> Set<String> {
            let tiers = Set(words.compactMap(BackgroundModelTier.init(rawValue:)))
            var named = Set(tiers.map(\.rawValue))
            let harnessOf = { (tier: BackgroundModelTier) in BackgroundModelCatalog.model(tier: tier)?.harness }
            if words.contains("claude"), !tiers.contains(where: { harnessOf($0) == .claude }) { named.insert("claude") }
            if words.contains(where: { $0 == "gpt" || $0 == "codex" }),
               !tiers.contains(where: { harnessOf($0) == .codex }) { named.insert("codex") }
            if words.contains("gemini") { named.insert("gemini") }
            return named
        }

        static let workflowOrderWords: Set<String> = [
            "then", "after", "afterwards", "next", "finally", "followed", "loop", "loops", "until", "round",
            "rounds", "approves", "approved", "step", "steps",
        ]

        /// A run verb, a determiner and "workflow", with nothing else but politeness.
        public static func asksToRunWorkflow(_ utterance: String) -> Bool {
            let words = wordList(utterance)
            let verbs: Set<String> = ["run", "start", "execute", "launch"]
            let allowed = verbs.union([
                "workflow", "this", "that", "the", "my", "our", "it", "please", "now", "can", "could", "you", "ok",
                "okay", "hey", "canvas", "go", "ahead", "and", "just", "for", "me",
            ])
            return words.contains("workflow") && words.contains(where: verbs.contains)
                && words.allSatisfy(allowed.contains)
        }

        /// Read only while the whiteboard has a selection.
        public static func asksToRunSelection(_ utterance: String) -> Bool {
            let words = wordList(utterance)
            let verbs: Set<String> = ["run", "execute", "start"]
            let objects: Set<String> = ["this", "that", "these", "those", "it", "them", "drawing", "diagram",
                                        "sketch", "flow", "selection", "selected", "boxes"]
            let allowed = verbs.union(objects).union([
                "the", "plan", "please", "can", "could", "you", "now", "okay", "ok", "hey", "canvas", "go",
                "ahead", "and", "just", "for", "me",
            ])
            return words.contains(where: verbs.contains) && words.contains(where: objects.contains)
                && words.allSatisfy(allowed.contains)
        }

        static let workflowWorkVerbs: Set<String> = [
            "draft", "drafts", "write", "writes", "review", "reviews", "check", "checks", "edit", "edits", "fix",
            "fixes", "test", "tests", "implement", "implements", "plan", "plans", "build", "builds", "summarize",
            "summarizes", "research", "researches", "critique", "critiques", "approve", "approves", "polish",
            "polishes", "refactor", "refactors", "code", "codes", "design", "designs", "verify", "verifies",
            "rewrite", "rewrites", "does", "make", "makes", "handle", "handles", "revise", "revises",
        ]

        /// Two or more models each doing a work verb, plus ordering words. Not a question, comparison, or one model with a count.
        public static func describesWorkflow(_ utterance: String) -> Bool {
            let words = wordList(utterance)
            guard !utterance.contains("?"), !asksWorkflowAsQuestion(utterance),
                  let first = words.first, !["which", "whether", "whose"].contains(first),
                  words.contains(where: workflowOrderWords.contains) else { return false }
            // A model word counts when a work verb follows it, or "have", "let", "ask" or "get" precedes it.
            let modelWords = Set(BackgroundModelTier.allCases.map(\.rawValue)).union(["claude", "codex", "gpt", "gemini"])
            let subjects = words.indices.filter { index in
                guard modelWords.contains(words[index]) else { return false }
                let next = words.dropFirst(index + 1).first { Int($0) == nil }
                let before = index > 0 ? words[index - 1] : ""
                return next.map(workflowWorkVerbs.contains) == true || ["have", "let", "ask", "get"].contains(before)
            }.map { words[$0] }
            return namedModels(in: subjects).count >= 2
        }

        public static func confirmsWorkflow(_ utterance: String) -> Bool {
            let words = wordList(utterance)
            guard !words.isEmpty, words.count <= 6 else { return false }
            let allowed: Set<String> = [
                "run", "go", "start", "yes", "yeah", "yep", "it", "the", "workflow", "plan", "ahead", "please",
                "now", "ok", "okay", "do", "that", "this", "sure", "let's", "lets",
            ]
            return words.allSatisfy(allowed.contains)
                && words.contains { ["run", "go", "start", "yes", "yeah", "yep"].contains($0) }
        }

        static let savedWorkflowDeterminers: Set<String> = ["my", "the", "our", "a", "an", "saved", "please"]

        /// A one-word name also needs "my", "saved" or "workflow". The longest name wins; nil for a question or negation.
        public static func savedWorkflowRun(_ utterance: String, names: [String]) -> (name: String, rest: String)? {
            guard !names.isEmpty, !utterance.contains("?"), !asksWorkflowAsQuestion(utterance) else { return nil }
            let located = wordRanges(utterance)
            let words = located.map(\.word)
            let negations: Set<String> = ["don't", "dont", "not", "never", "won't", "can't", "cannot", "shouldn't",
                                          "wouldn't"]
            guard !words.contains(where: negations.contains) else { return nil }
            let leadIns: Set<String> = ["please", "can", "could", "would", "you", "now", "ok", "okay", "hey", "canvas",
                                        "just", "go", "ahead", "and", "let's", "lets", "so", "then"]
            let verbs: Set<String> = ["run", "start", "execute", "launch", "use", "apply"]
            guard let verbIndex = words.firstIndex(where: { !leadIns.contains($0) }),
                  verbs.contains(words[verbIndex]) else { return nil }
            let filler: Set<String> = ["workflow", "workflows"]
            let prepositions: Set<String> = ["on", "with", "for", "against", "to"]
            let closers: Set<String> = ["please", "now", "again"]
            var start = verbIndex + 1
            var owned = false
            while start < words.count, savedWorkflowDeterminers.contains(words[start]) {
                if words[start] == "my" || words[start] == "saved" { owned = true }
                start += 1
            }
            var best: (name: String, size: Int, restStart: Int?)?
            for name in names {
                // Determiners drop only before the name and "workflow" only after it: "review the code" is matched as said.
                var nameWords = Array(wordList(name).drop(while: savedWorkflowDeterminers.contains))
                while let last = nameWords.last, filler.contains(last) { nameWords.removeLast() }
                let end = start + nameWords.count
                guard !nameWords.isEmpty, end <= words.count, Array(words[start..<end]) == nameWords,
                      nameWords.count > (best?.size ?? 0) else { continue }
                var restStart = end
                let saidWorkflow = restStart < words.count && filler.contains(words[restStart])
                if saidWorkflow { restStart += 1 }
                let rest = words[restStart...]
                guard nameWords.count > 1 || owned || saidWorkflow else { continue }
                guard rest.allSatisfy(closers.contains) || rest.first.map(prepositions.contains) == true else { continue }
                best = (name, nameWords.count, rest.allSatisfy(closers.contains) ? nil : restStart)
            }
            guard let best else { return nil }
            // The input as written: paths, URLs and exact text keep their case and marks.
            guard let restStart = best.restStart else { return (best.name, "") }
            let rest = utterance[located[restStart].range.lowerBound...]
                .trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: ".!")))
            return (best.name, rest)
        }

        public static func asksForSavedWorkflows(_ utterance: String) -> Bool {
            let words = wordList(utterance)
            let asks: Set<String> = ["what", "what's", "whats", "which", "list", "show", "tell", "any", "name"]
            let allowed = asks.union([
                "workflows", "workflow", "do", "i", "we", "have", "got", "saved", "my", "our", "are", "there",
                "me", "all", "the", "can", "could", "you", "of", "is", "it", "please", "canvas", "hey", "okay",
                "ok", "so", "far", "again",
            ])
            let namesWorkflows = words.contains("workflows") || (words.contains("workflow") && words.contains("saved"))
            return namesWorkflows && words.contains(where: asks.contains) && words.allSatisfy(allowed.contains)
        }

        public static func repliesToWorkflowStep(_ utterance: String) -> Bool {
            let words = wordList(utterance)
            let replyWords: Set<String> = [
                "approve", "approved", "yes", "yeah", "yep", "lgtm", "no", "nope", "revise", "change", "fix",
                "redo", "rewrite", "rework",
            ]
            let spaced = " " + words.joined(separator: " ") + " "
            return words.contains(where: replyWords.contains)
                || [" looks good ", " ship it ", " go ahead ", " good to go "].contains(where: spaced.contains)
        }

        /// Only while a person step asks.
        public static func stopsWorkflow(_ utterance: String) -> Bool {
            namesAStop(utterance) && wordList(utterance).count <= 6
        }

        public static func stopsNamedWorkflow(_ utterance: String) -> Bool {
            guard namesAStop(utterance), !asksWorkflowAsQuestion(utterance) else { return false }
            let words = wordList(utterance)
            let negations: Set<String> = ["don't", "dont", "not", "never", "won't", "shouldn't"]
            guard !words.contains(where: negations.contains) else { return false }
            return words.contains("workflow") || words.contains("workflows")
        }

        public static func cancelsWorkflow(_ utterance: String) -> Bool {
            let words = wordList(utterance)
            if namesAStop(utterance), words.count <= 6 { return true }
            return ["no", "nope", "no thanks", "not now", "don't run it", "do not run it"]
                .contains(words.joined(separator: " "))
        }

        /// A mention of a model in an ordinary question names no route.
        public static func backgroundRouteFields(in utterance: String) -> [String: String] {
            let normalized = utterance.lowercased()
            // "ask", "agent" and "instead": "Can you ask cloud agent instead" must name Claude.
            let asksForRoute = ["use ", "switch ", "instead", "rather than", "send ", "dispatch ", "run ",
                                "ask ", " agent"]
                .contains { normalized.contains($0) }
            let movesToRoute = normalized.contains("move ") && normalized.contains(" to ")
            // A sentence that is nothing but a route ("Sonnet, please") needs no route verb.
            guard asksForRoute || movesToRoute || VoiceTranscriptionVocabulary.isRouteOnly(utterance)
            else { return [:] }

            var fields: [String: String] = [:]
            if let harness = VoiceTranscriptionVocabulary.harness(in: normalized) {
                fields[VoiceTool.backgroundHarnessKey] = harness.rawValue
            }
            if let model = VoiceTranscriptionVocabulary.modelID(in: normalized) {
                fields[VoiceTool.backgroundModelKey] = String(model)
            }
            if let effort = VoiceTranscriptionVocabulary.reasoningEffort(in: normalized) {
                fields[VoiceTool.backgroundEffortKey] = effort.rawValue
            }
            return fields
        }

        /// `countsIterations` is false for feedback to a running task, whose words reach the agent whole.
        public static func dispatchBrief(for utterance: String, countsIterations: Bool = true)
            -> (brief: String, routeFields: [String: String]) {
            var fields = backgroundRouteFields(in: utterance)
            let taskText = VoiceTranscriptionVocabulary.withoutAgentRequest(utterance)
            var brief = fields.isEmpty ? taskText : VoiceTranscriptionVocabulary.utteranceWithoutRoute(taskText)
            // An iteration count travels as a field and leaves the brief.
            if countsIterations, let iterations = requestedIterations(in: brief) {
                brief = iterations.brief
                fields[VoiceTool.iterationsKey] = String(iterations.count)
            }
            return (brief, fields)
        }

        public static let maxIterations = 20

        /// Only "N iterations", "iterate N times" and "iterate / go through N rounds or passes"; a range counts its upper number.
        public static func requestedIterations(in utterance: String) -> (count: Int, brief: String)? {
            let one = "\\d{1,3}|two|three|four|five|six|seven|eight|nine|ten"
            let number = "(" + one + ")(?:\\s*(?:-|–|to|or)\\s*(" + one + "))?"
            let lead = "(?:,\\s*|\\s+and\\s+)?"
            let trail = "(?:\\s*,)?"
            let iterate = "\\b(?:iterate|iterating)\\s+(?:(?:on|over)\\s+(?:it|this|that)\\s+)?(?:(?:in|for|over)\\s+)?"
            let goThrough = "\\bgo(?:ing)?\\s+through\\s+"
            let patterns = [
                lead + "(?:" + iterate + "|" + goThrough + "|\\b(?:in|for|over|with|do)\\s+)?\\b" + number
                    + "\\s+iterations?\\b" + trail,
                lead + iterate + number + "\\s+times\\b" + trail,
                lead + "(?:" + iterate + "|" + goThrough + ")" + number + "\\s+(?:rounds|passes)\\b" + trail,
            ]
            let words = ["two": 2, "three": 3, "four": 4, "five": 5, "six": 6, "seven": 7, "eight": 8,
                         "nine": 9, "ten": 10]
            let whole = NSRange(utterance.startIndex..., in: utterance)
            for pattern in patterns {
                guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]),
                      let match = regex.firstMatch(in: utterance, range: whole),
                      let matched = Range(match.range, in: utterance) else { continue }
                // The upper number of a range, else the one number.
                let group = match.range(at: 2).location != NSNotFound ? 2 : 1
                guard let numberRange = Range(match.range(at: group), in: utterance) else { continue }
                let token = utterance[numberRange].lowercased()
                guard let count = Int(token) ?? words[token], count > 1 else { return nil }
                // A phrase set off by commas on both sides leaves one comma.
                let phrase = utterance[matched]
                let joint = phrase.hasPrefix(",") && phrase.hasSuffix(",") && phrase.count > 1 ? "," : ""
                var brief = utterance.replacingCharacters(in: matched, with: joint)
                brief = brief.replacingOccurrences(of: "\\s+([.,;!?])", with: "$1", options: .regularExpression)
                    .replacingOccurrences(of: "\\s{2,}", with: " ", options: .regularExpression)
                    .trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: ",;")))
                return (min(count, maxIterations), brief.isEmpty ? utterance : brief)
            }
            return nil
        }

        /// Every word is a request word, a refer-back or filler, and it names an agent or is "do it/that/this".
        public static func asksToSendEarlierRequest(_ text: String) -> Bool {
            let words = text.lowercased().split { !$0.isLetter && $0 != "'" }.map(String.init)
            guard !words.isEmpty, words.count <= 10, words.allSatisfy(sendEarlierWords.contains) else { return false }
            if words.contains("agent") || words.contains("agents") { return true }
            return words.contains("do") && words.contains { ["it", "that", "this"].contains($0) }
        }

        static let sendEarlierWords: Set<String> = [
            "can", "could", "would", "will", "you", "please", "just", "go", "ahead", "and", "then", "so", "now",
            "ok", "okay", "let's", "dispatch", "send", "start", "launch", "kick", "off", "spin", "up", "fire",
            "get", "use", "a", "an", "the", "agent", "agents", "for", "on", "it", "that", "this", "to", "do", "with",
            "one",
            // "Hi. Can you dispatch a background agent?"
            "hi", "hey", "hello", "background",
        ]
    }
}
