import Foundation

/// PreToolUse hook: Bash may run only one `graph` call (port of `internal/evals/kb-oneshot/bash_gate.py`).
public enum BashGate {
    public static let allowJSON = #"{"hookSpecificOutput": {"hookEventName": "PreToolUse", "permissionDecision": "allow", "permissionDecisionReason": "one graph call"}}"#

    public static let blockMessage = "Bash runs only the graph wrapper, one call per command, for example `graph brief src` or "
        + "`graph file 'src/app/[id]/(main)/page.tsx'`. Quote paths that hold spaces, brackets or "
        + "parentheses. To search file contents, use `graph grep <regex> [folder] [-i] [-C N]` (source "
        + "files, with the enclosing definition) or the Grep tool (any file, with -A/-B/-C and a path); "
        + "never grep, cat or sed in Bash. Use Read for a line range."

    static let operators: Set<Character> = [";", "&", "|", "<", ">", "(", ")"]

    public static func allowed(_ raw: String) -> Bool {
        let command = Py.strip(raw)
        if command.isEmpty || command.contains("\n") || command.contains("`") || command.contains("$") { return false }
        guard let words = ShellLexer.split(command), let first = words.first, first == "graph" else { return false }
        // Unquoted operators come out as their own tokens; quoted ones stay inside a word.
        return !words.contains { !$0.isEmpty && $0.allSatisfy(operators.contains) }
    }

    public enum Decision: Equatable {
        case allow
        case pass
        case block
    }

    public static func decide(event data: Data) -> Decision {
        guard let object = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]) else {
            return .pass
        }
        guard let event = object as? [String: Any], event["tool_name"] as? String == "Bash" else { return .pass }
        let input = event["tool_input"] as? [String: Any]
        let command = input?["command"] as? String ?? ""
        return allowed(command) ? .allow : .block
    }
}

/// `shlex.shlex(s, posix=True, punctuation_chars=";&|<>()")` with `whitespace_split = True`.
enum ShellLexer {
    static let whitespace: Set<Character> = [" ", "\t", "\r", "\n"]
    static let quotes: Set<Character> = ["'", "\""]
    static let escape: Character = "\\"
    static let escapedQuotes: Set<Character> = ["\""]
    static let commenters: Set<Character> = ["#"]
    static let punctuation: Set<Character> = [";", "&", "|", "<", ">", "(", ")"]
    static let wordChars: Set<Character> = {
        var set = Set("abcdfeghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_")
        set.formUnion("ßàáâãäåæçèéêëìíîïðñòóôõöøùúûüýþÿÀÁÂÃÄÅÆÇÈÉÊËÌÍÎÏÐÑÒÓÔÕÖØÙÚÛÜÝÞ")
        set.formUnion("~-./*?=")
        return set.subtracting(punctuation)
    }()

    /// Nil where shlex raises ValueError.
    static func split(_ text: String) -> [String]? {
        let chars = Array(text)
        var at = 0
        var pushback: [Character] = []
        var state: Character? = " "
        var words: [String] = []

        func next() -> Character? {
            if let c = pushback.popLast() { return c }
            guard at < chars.count else { return nil }
            defer { at += 1 }
            return chars[at]
        }
        func readline() {
            while at < chars.count {
                let c = chars[at]
                at += 1
                if c == "\n" { break }
            }
        }

        while true {
            var token = ""
            var quoted = false
            var escapedState: Character = " "
            loop: while true {
                let c = next()
                guard let s = state else { token = ""; break loop }
                if s == " " {
                    guard let c else { state = nil; break loop }
                    if whitespace.contains(c) {
                        if !token.isEmpty || quoted { break loop } else { continue }
                    } else if commenters.contains(c) {
                        readline()
                    } else if c == escape {
                        escapedState = "a"
                        state = c
                    } else if wordChars.contains(c) {
                        token = String(c); state = "a"
                    } else if punctuation.contains(c) {
                        token = String(c); state = "c"
                    } else if quotes.contains(c) {
                        state = c
                    } else {
                        token = String(c); state = "a"
                    }
                } else if quotes.contains(s) {
                    quoted = true
                    guard let c else { return nil }  // No closing quotation
                    if c == s {
                        state = "a"
                    } else if c == escape && escapedQuotes.contains(s) {
                        escapedState = s
                        state = c
                    } else {
                        token.append(c)
                    }
                } else if s == escape {
                    guard let c else { return nil }  // No escaped character
                    if quotes.contains(escapedState) && c != s && c != escapedState { token.append(s) }
                    token.append(c)
                    state = escapedState
                } else {
                    guard let c else { state = nil; break loop }
                    if whitespace.contains(c) {
                        state = " "
                        if !token.isEmpty || quoted { break loop } else { continue }
                    } else if commenters.contains(c) {
                        readline()
                        state = " "
                        if !token.isEmpty || quoted { break loop } else { continue }
                    } else if s == "c" {
                        if punctuation.contains(c) {
                            token.append(c)
                        } else {
                            if !whitespace.contains(c) { pushback.append(c) }
                            state = " "
                            break loop
                        }
                    } else if quotes.contains(c) {
                        state = c
                    } else if c == escape {
                        escapedState = "a"
                        state = c
                    } else if wordChars.contains(c) || quotes.contains(c) || !punctuation.contains(c) {
                        token.append(c)
                    } else {
                        pushback.append(c)
                        state = " "
                        if !token.isEmpty || quoted { break loop } else { continue }
                    }
                }
            }
            if !quoted && token.isEmpty { return words }
            words.append(token)
        }
    }
}
