import Foundation
import SwiftTreeSitter
import TreeSitterSwift
import TreeSitterTypeScript
import TreeSitterTSX
import TreeSitterJavaScript
import TreeSitterPython
import TreeSitterGo
import TreeSitterRust
import TreeSitterJava
import TreeSitterKotlin
import TreeSitterC
import TreeSitterCPP
import TreeSitterRuby

/// An extension with no grammar here keeps the regex extractor in `CodeSymbols`.
public enum CodeGrammar: String, Sendable, CaseIterable, Codable {
    case swift, typescript, tsx, javascript, python, go, rust, java, kotlin, c, cpp, ruby

    public static func of(path: String) -> CodeGrammar? {
        extensions[(path as NSString).pathExtension.lowercased()]
    }

    static let extensions: [String: CodeGrammar] = [
        "swift": .swift,
        "ts": .typescript, "mts": .typescript, "cts": .typescript,
        "tsx": .tsx,
        "js": .javascript, "jsx": .javascript, "mjs": .javascript, "cjs": .javascript,
        "py": .python, "go": .go, "rs": .rust, "java": .java,
        "kt": .kotlin, "kts": .kotlin,
        "c": .c, "h": .c,
        "cc": .cpp, "cpp": .cpp, "cxx": .cpp, "hpp": .cpp, "hh": .cpp,
        "rb": .ruby,
    ]

    /// Resolution never crosses a family.
    public var family: String {
        switch self {
        case .typescript, .tsx, .javascript: "js"
        case .java, .kotlin: "jvm"
        case .c, .cpp: "c"
        default: rawValue
        }
    }

    var language: Language {
        switch self {
        case .swift: Language(language: tree_sitter_swift())
        case .typescript: Language(language: tree_sitter_typescript())
        case .tsx: Language(language: tree_sitter_tsx())
        case .javascript: Language(language: tree_sitter_javascript())
        case .python: Language(language: tree_sitter_python())
        case .go: Language(language: tree_sitter_go())
        case .rust: Language(language: tree_sitter_rust())
        case .java: Language(language: tree_sitter_java())
        case .kotlin: Language(language: tree_sitter_kotlin())
        case .c: Language(language: tree_sitter_c())
        case .cpp: Language(language: tree_sitter_cpp())
        case .ruby: Language(language: tree_sitter_ruby())
        }
    }
}
