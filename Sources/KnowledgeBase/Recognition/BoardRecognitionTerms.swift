import Base
import RuntimeCore
import Foundation

/// Words recognition mangles that have control meaning in a turn. Beside the voice prompt, not in an ASR provider: every recogniser makes the same substitutions.
public enum VoiceTranscriptionVocabulary {

    /// Controls, not project facts: never promote them into the disk summary. Also the recogniser's
    /// keyterms. Written forms only: a spelled-out form teaches Nemotron to write "five point
    /// five".
    public static let compactControlKeywords: [String] = {
        let models = ModelCatalog.claudeDispatchModels + ModelCatalog.codexDispatchModels
        let names = ["Ada", "Codex", "Claude", "OpenCode", "Pi", "MCP"] + models.compactMap { model in
            model.name.split(whereSeparator: { !$0.isLetter }).last.map(String.init)
        }
        var seen = Set<String>()
        return names.filter { seen.insert($0.lowercased()).inserted }
    }()

    public static let controlKeywords: [String] = {
        let models = ModelCatalog.claudeDispatchModels + ModelCatalog.codexDispatchModels
        var terms = compactControlKeywords
        for model in models {
            terms.append(model.name)
            terms += model.spokenForms.filter { $0.rangeOfCharacter(from: .decimalDigits) != nil }
        }
        terms += dispatchKeywords
        terms += ["reasoning", "model default", "low", "medium", "high", "extra high", "max", "ultra"]
        var seen = Set<String>()
        return terms.filter { seen.insert($0).inserted }
    }()

    public static let dispatchKeywords = ["dispatch", "send", "background agent", "sub-agent", "subagent"]

    /// Never boosted alone: Flux hears them already and each costs budget a project word needs.
    public static let commonIdentifierWords: Set<String> = [
        "about", "action", "agent", "build", "builder", "button", "cache", "change", "check", "class",
        "client", "config", "content", "context", "controller", "count", "current", "default", "delegate",
        "document", "entry", "error", "event", "field", "first", "handler", "image", "index", "input",
        "items", "label", "layout", "level", "local", "manager", "model", "models", "option", "options",
        "output", "parser", "provider", "query", "reader", "record", "request", "response", "result",
        "route", "screen", "section", "service", "session", "settings", "sheet", "source", "speech",
        "start", "state", "store", "string", "system", "table", "tests", "trace", "update", "value",
        "values", "view", "voice", "watcher", "working", "writer",
    ]

    /// Type names, the words inside them, and capitalized names; ranked by frequency, a word inside a name counting half.
    public static func boardTerms(documents: [String], limit: Int = 80) -> [String] {
        var identifiers: [String: Int] = [:]
        var parts: [String: Int] = [:]
        var capitalized: [String: Int] = [:]
        var lowercase: [String: Int] = [:]
        var acronyms: [String: Int] = [:]
        var order: [String: Int] = [:]
        func note(_ term: String) { if order[term] == nil { order[term] = order.count } }

        for document in documents {
            for line in document.split(whereSeparator: \.isNewline) {
                let characters = Array(line)
                var index = 0
                while index < characters.count {
                    guard characters[index].isLetter, characters[index].isASCII else { index += 1; continue }
                    let start = index
                    while index < characters.count, characters[index].isASCII,
                          characters[index].isLetter || characters[index].isNumber { index += 1 }
                    let token = String(characters[start..<index])
                    let before: Character = start > 0 ? characters[start - 1] : " "
                    let after: Character = index < characters.count ? characters[index] : " "
                    let afterNext: Character = index + 1 < characters.count ? characters[index + 1] : " "
                    // Part of a path, a file name or a key.
                    let glued = "/-_.@`".contains(before) || "/-_`".contains(after)
                        || (after == "." && (afterNext.isLetter || afterNext.isNumber))
                    if let name = typeName(token) {
                        identifiers[name, default: 0] += 1
                        note(name)
                        for word in CodeSymbols.words(name).split(separator: " ").map(String.init)
                        where word.count >= 5 && !commonIdentifierWords.contains(word) {
                            parts[word, default: 0] += 1
                            note(word)
                        }
                    } else if token == token.lowercased() {
                        if !glued { lowercase[token, default: 0] += 1 }
                    } else if !glued, isAcronym(token) {
                        // Short all-capital names a recogniser swaps; a header word ("PURPOSE") is longer.
                        acronyms[token, default: 0] += 1
                        note(token)
                    } else if token.count >= 3, token.first?.isUppercase == true,
                              token.dropFirst() == token.dropFirst().lowercased(),
                              !isSentenceStart(characters, before: start) {
                        capitalized[token, default: 0] += 1
                        note(token)
                    }
                }
            }
        }

        var scored: [(term: String, score: Double)] = []
        for (name, count) in identifiers { scored.append((name, Double(count))) }
        for (word, count) in parts { scored.append((word, Double(count) / 2)) }
        // Each would take a slot from a project name on Nemotron's 40.
        let control = Set(compactControlKeywords.map { $0.uppercased() })
        for (word, count) in acronyms
        where count >= 2 && !commonAcronyms.contains(word) && !control.contains(word) {
            scored.append((word, Double(count)))
        }
        for (word, count) in capitalized where count >= 2 && count > 2 * lowercase[word.lowercased(), default: 0] {
            scored.append((word, Double(count)))
        }
        scored.sort { a, b in
            a.score != b.score ? a.score > b.score : order[a.term, default: 0] < order[b.term, default: 0]
        }
        var seen = Set<String>()
        var result: [String] = []
        for entry in scored where seen.insert(entry.term.lowercased()).inserted {
            result.append(entry.term)
            if result.count == limit { break }
        }
        return result
    }

    public static func filesInPlayTerms(paths: [String]) -> [String] {
        var seen = Set<String>()
        var result: [String] = []
        for path in paths {
            let file = (path as NSString).lastPathComponent
            let stem = (file as NSString).deletingPathExtension
            guard let name = typeName(stem) else { continue }
            let words = CodeSymbols.words(name).split(separator: " ").map(String.init)
                .filter { $0.count >= 5 && !commonIdentifierWords.contains($0) }
            for term in [name] + words where seen.insert(term.lowercased()).inserted {
                result.append(term)
            }
        }
        return result
    }

    public static func typeName(_ token: String) -> String? {
        guard token.count >= 5, token.first?.isUppercase == true else { return nil }
        let characters = Array(token)
        let camel = zip(characters, characters.dropFirst()).contains { $0.isLowercase && $1.isUppercase }
        guard camel else { return nil }
        for suffix in ["Tests", "Test"] where token.hasSuffix(suffix) && token.count > suffix.count + 3 {
            return String(token.dropLast(suffix.count))
        }
        return token
    }

    public static let commonAcronyms: Set<String> = [
        "API", "APIS", "URL", "URLS", "URI", "UI", "UX", "ID", "IDS", "PR", "PRS", "OK", "TODO", "FIXME",
        "HTTP", "HTTPS", "JSON", "YAML", "XML", "HTML", "CSS", "CLI", "SDK", "OS", "CPU", "GPU", "RAM",
        "IO", "UTF8", "ASCII", "UUID", "SQL", "AI", "LLM", "TTS", "ASR", "CI", "CD", "QA", "FAQ", "README",
        "NOTE", "TBD", "AND", "OR", "NOT", "THE", "II", "III", "IV",
    ]

    public static func isAcronym(_ token: String) -> Bool {
        (2...5).contains(token.count) && token.first?.isUppercase == true
            && token.allSatisfy { $0.isASCII && ($0.isUppercase || $0.isNumber) }
    }

    public static func isSentenceStart(_ characters: [Character], before start: Int) -> Bool {
        var cursor = start - 1
        while cursor >= 0, characters[cursor] == " " || characters[cursor] == "\t" { cursor -= 1 }
        guard cursor >= 0 else { return true }
        return ".:#!?*->→(".contains(characters[cursor])
    }

    /// A name here is only a recognition hint; it does not make an ASR guess true.
    public static func memoryKeywords(disk: String, cache: [WorkingMemory.CacheEntry]) -> [String] {
        let source = disk + "\n" + cache.map(\.text).joined(separator: "\n")
        let ignored = Set([
            "Canvas", "Claude", "Codex", "OpenCode", "Pi", "Project", "Recent", "Work", "The", "This", "That",
            "With", "From", "When", "Where", "What", "Which", "And", "For", "Into", "Your",
        ])
        var seen = Set<String>()
        var result: [String] = []

        for raw in source.split(whereSeparator: { character in
            !character.isLetter && !character.isNumber && character != "-" && character != "." && character != "_"
        }) {
            let candidate = String(raw)
            guard candidate.count >= 3, candidate.count <= 48,
                  !ignored.contains(candidate),
                  candidate.rangeOfCharacter(from: .decimalDigits) != nil
                    || candidate.contains("-") || candidate.contains("_")
                    || candidate.first?.isUppercase == true,
                  seen.insert(candidate.lowercased()).inserted
            else { continue }
            result.append(candidate)
            if result.count == 16 { break }
        }
        return controlKeywords + result
    }
}

/// Files in play first, then knowledge base terms, then working memory keywords. An earlier
/// folder's document hides a same-named one in a later folder. Re-read only when a folder or
/// overview changes.
public enum BoardRecognitionTerms {
    private struct Cached { let stamp: [Date?]; let terms: [String] }
    private static let lock = NSLock()
    nonisolated(unsafe) private static var cache: [String: Cached] = [:]

    static let documentFolders = [ArchivistLayout.subsystemsFolder, ArchivistLayout.flowsFolder]

    public static func terms(boardID: UUID, filesInPlay: [String], memory: [String],
                             knowledgeFolders: [URL] = [],
                             directory: URL = SupportDirectories.boardsDirectory) -> [String] {
        let folders = [directory.appendingPathComponent(boardID.uuidString, isDirectory: true)] + knowledgeFolders
        let stamped = folders.flatMap { folder in
            documentFolders.map { folder.appendingPathComponent($0, isDirectory: true) }
                + [folder.appendingPathComponent(ArchivistLayout.overviewFileName)]
        }
        let stamp = stamped.map { (try? $0.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate }
        let key = folders.map(\.path).joined(separator: "\n")
        lock.lock()
        let hit = cache[key].flatMap { $0.stamp == stamp ? $0.terms : nil }
        lock.unlock()
        let boardWide: [String]
        if let hit {
            boardWide = hit
        } else {
            var seenDocuments = Set<String>()
            var texts: [String] = []
            for folder in folders {
                var files: [URL] = []
                for name in documentFolders {
                    let documents = folder.appendingPathComponent(name, isDirectory: true)
                    files += ((try? FileManager.default.contentsOfDirectory(at: documents,
                                                                            includingPropertiesForKeys: nil)) ?? [])
                        .filter { $0.pathExtension == "md" }
                        .sorted { $0.lastPathComponent < $1.lastPathComponent }
                        .filter { seenDocuments.insert(name + "/" + $0.lastPathComponent).inserted }
                }
                let overview = folder.appendingPathComponent(ArchivistLayout.overviewFileName)
                texts += (files + [overview]).compactMap { try? String(contentsOf: $0, encoding: .utf8) }
            }
            boardWide = VoiceTranscriptionVocabulary.boardTerms(documents: texts)
            lock.lock()
            cache[key] = Cached(stamp: stamp, terms: boardWide)
            lock.unlock()
        }
        let control = Set(VoiceTranscriptionVocabulary.controlKeywords)
        var seen = Set<String>()
        return (VoiceTranscriptionVocabulary.filesInPlayTerms(paths: filesInPlay) + boardWide
                + memory.filter { !control.contains($0) })
            .filter { seen.insert($0.lowercased()).inserted }
    }
}
