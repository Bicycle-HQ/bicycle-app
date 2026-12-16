import CodeGraphKit
import CodeParse
import Foundation
import KnowledgeBase

// Builds or updates a folder's code graph and prints its stats, without the app or its data.

func usage() -> Never {
    FileHandle.standardError.write(Data("""
        usage: CodeGraphProbe <folder> [--db <file>] [--stats] [--edges <n>] [--kind call|inherit]
               CodeGraphProbe --symbols <file>

        """.utf8))
    exit(2)
}

var arguments = Array(CommandLine.arguments.dropFirst())
@MainActor func option(_ name: String) -> String? {
    guard let index = arguments.firstIndex(of: name), index + 1 < arguments.count else { return nil }
    let value = arguments[index + 1]
    arguments.removeSubrange(index...(index + 1))
    return value
}
@MainActor func flag(_ name: String) -> Bool {
    guard let index = arguments.firstIndex(of: name) else { return false }
    arguments.remove(at: index)
    return true
}

// The parsed symbol finder, as the app sets it at launch.
CodeSymbolsParser.install()

for grammar in CodeGrammar.allCases {
    if let error = CodeParser.queryError(grammar) { print("query error \(grammar.rawValue): \(error)") }
}

if let file = option("--symbols") {
    guard let text = try? String(contentsOfFile: file, encoding: .utf8) else { usage() }
    print(ProjectCode.indexText(path: file, text: text))
    exit(0)
}

let dbOption = option("--db")
let edges = option("--edges").flatMap(Int.init) ?? 0
let kind = option("--kind") ?? "call"
let statsOnly = flag("--stats")
guard let folder = arguments.first else { usage() }
let root = URL(fileURLWithPath: folder).standardizedFileURL
let database = dbOption.map { URL(fileURLWithPath: $0) } ?? FileManager.default.temporaryDirectory
    .appendingPathComponent("codegraph", isDirectory: true)
    .appendingPathComponent("\(root.lastPathComponent)-\(CodeGraph.sha256(Data(root.path.utf8)).prefix(8)).sqlite")
print("folder: \(root.path)")
print("graph:  \(database.path)")

func percent(_ part: Int, _ whole: Int) -> String {
    whole == 0 ? "0.0%" : String(format: "%.1f%%", Double(part) * 100 / Double(whole))
}

func show(_ stats: CodeGraphStats) {
    if stats.durationMs > 0 || stats.parsedFiles > 0 {
        print("wall time: \(stats.durationMs) ms")
        print("parsed \(stats.parsedFiles) files, removed \(stats.removedFiles), parse failures \(stats.parseFailures)")
        for (language, count) in stats.parsedLanguages.sorted(by: { $0.value > $1.value }) {
            print("  parsed \(language): \(count)")
        }
        if stats.parsedFiles <= 20 { for path in stats.parsedPaths { print("  parsed file: \(path)") } }
    }
    print("files in graph: \(stats.files)")
    for (language, count) in stats.languages.sorted(by: { $0.value > $1.value }) { print("  \(language): \(count)") }
    print("symbols: \(stats.symbols)")
    print("references (call + inherit): \(stats.references)")
    print("  resolved: \(stats.resolved) (\(percent(stats.resolved, stats.references)))")
    print("  ambiguous: \(stats.ambiguous) (\(percent(stats.ambiguous, stats.references)))")
    print("  external: \(stats.external) (\(percent(stats.external, stats.references)))")
    print("  unresolved: \(stats.unresolved) (\(percent(stats.unresolved, stats.references)))")
    print("imports: \(stats.imports), resolved \(stats.resolvedImports) (\(percent(stats.resolvedImports, stats.imports)))")
    print("symbol edges: \(stats.symbolEdges)")
    print("file edges: \(stats.fileEdges)")
}

do {
    if statsOnly {
        show(try CodeGraph.stats(database: database))
    } else {
        let listed = Date()
        let paths = ProjectCode.paths(repoPath: root.path)
        let hashes = CodeGraph.hashes(paths, root: root)
        print("listed and hashed \(paths.count) source files in \(Int(Date().timeIntervalSince(listed) * 1_000)) ms")
        show(try CodeGraph.update(root: root, hashes: hashes, database: database))
    }
    if edges > 0 {
        print("\n\(edges) random resolved \(kind) references:")
        for (index, sample) in try CodeGraph.sampleEdges(database: database, kind: kind, count: edges).enumerated() {
            let target = (sample.targetContainer.map { "\($0)." } ?? "") + sample.targetName
            print("\(index + 1). \(sample.sourcePath):\(sample.sourceLine) in \(sample.sourceSymbol ?? "<top level>") "
                  + "-> \(target) [\(sample.targetKind)] \(sample.targetPath):\(sample.targetLine)")
        }
    }
} catch {
    print("failed: \(error)")
    exit(1)
}
