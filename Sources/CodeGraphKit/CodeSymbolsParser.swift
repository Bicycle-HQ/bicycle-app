import CodeParse
import Foundation
import KnowledgeBase

/// `KnowledgeBase` is portable and cannot link the parser, so the app sets `CodeSymbols.parsedSymbols` at launch.
public enum CodeSymbolsParser {
    /// Call once, before any index work.
    public static func install() {
        CodeSymbols.parsedSymbols = { path, text in symbols(path: path, text: text) }
    }

    /// Nil for no grammar, an Objective-C header, or a failed parse; the caller then uses the regex finder.
    public static func symbols(path: String, text: String) -> [CodeSymbols.Symbol]? {
        guard let grammar = CodeGrammar.of(path: path), !isObjectiveCHeader(path: path, text: text),
              let parsed = CodeParser.parse(text, grammar: grammar) else { return nil }
        let language = ProjectCode.language(of: path) ?? .pathOnly
        return symbols(parsed, text: text, language: language)
    }

    /// The C grammar does not read Objective-C declarations; the regex patterns do.
    static func isObjectiveCHeader(path: String, text: String) -> Bool {
        (path as NSString).pathExtension.lowercased() == "h"
            && (text.contains("@interface") || text.contains("@protocol") || text.contains("@implementation"))
    }

    /// At most one per line, in line order.
    static func symbols(_ parsed: ParsedCode, text: String, language: CodeSymbols.Language) -> [CodeSymbols.Symbol] {
        let lines = text.components(separatedBy: "\n")
        var byLine: [Int: CodeSymbols.Symbol] = [:]
        for definition in parsed.definitions where byLine[definition.line] == nil {
            let index = definition.line - 1
            guard index >= 0, index < lines.count else { continue }
            var line = lines[index]
            if line.hasSuffix("\r") { line.removeLast() }
            byLine[definition.line] = CodeSymbols.Symbol(
                line: definition.line, name: definition.name,
                declaration: String(line.trimmingCharacters(in: .whitespaces).prefix(160)),
                doc: CodeSymbols.doc(lines: lines, at: index, language: language))
        }
        return byLine.keys.sorted().compactMap { byLine[$0] }
    }
}
