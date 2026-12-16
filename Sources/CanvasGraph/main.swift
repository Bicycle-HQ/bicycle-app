import CodeGraphQuery
import Foundation

// The knowledge base agent's `graph` tool and, as `CanvasGraph gate`, the PreToolUse hook that lets Bash run only it.

let usage = """
Read-only queries over a CodeGraphKit graph.sqlite, for the one-shot knowledge base agent.

Environment: GRAPH_DB (the graph file), GRAPH_REPO (the repository root),
GRAPH_MODULES (optional: the probe's `--modules --modules-files` output, saved before the run).

  graph overview              languages, folders, most called definitions, most connected files
  graph modules [slug]        the probe's module grouping; with a slug, that module's files
  graph entry-points          likely entry points: mains, CLIs, routes, pages, roots of the call graph
  graph brief <folder>        one folder in one call: files (language, lines, definitions), key symbols per
                              file with one-line signatures, cross-folder links in and out, likely entry
                              points; about 7k tokens at most, and it says what it cut
  graph def <name> [...]      definitions named <name> (Type.name, or a SQL LIKE pattern with %); several names
  graph callers <name>        who calls / inherits <name>, resolved, then by name only
  graph callees <name>        what <name> calls, resolved, then unresolved names
  graph file <path> [...]     a file's definitions, imports, importers and file edges; several paths
  graph ls [folder]           a folder's subfolders and files, with language and definition counts
  graph search <text>         definitions whose name contains <text>
  graph grep <regex> [path] [-i] [-C N]
                              lines in the graph's source files matching <regex> (Python syntax), under a
                              folder or file, each with path:line and the definition it sits in

Every command prints at most --limit rows (default 40). Nothing is written.
Quote a path that holds spaces, brackets or parentheses: graph file 'src/app/[id]/(main)/page.tsx'.
Paths that need quoting are printed quoted where you would copy them into another command.
A call to a member (Type.method) counts only when the receiver is that type, or self/cls/Self
inside the type or a subclass; a match by method name alone is dropped.

"""

func fail(_ message: String, _ code: Int32 = 1) -> Never {
    FileHandle.standardError.write(Data((message + "\n").utf8))
    exit(code)
}

func runGate() -> Never {
    let data = FileHandle.standardInput.readDataToEndOfFile()
    switch BashGate.decide(event: data) {
    case .allow:
        print(BashGate.allowJSON)
        exit(0)
    case .pass:
        exit(0)
    case .block:
        fail(BashGate.blockMessage, 2)
    }
}

var argv = Array(CommandLine.arguments.dropFirst())
let environment = ProcessInfo.processInfo.environment
var dbPath = environment["GRAPH_DB"] ?? ""
var repo = environment["GRAPH_REPO"] ?? ""
var targetsFile: String?

while let flag = argv.first, ["--db", "--repo", "--targets"].contains(flag) {
    guard argv.count >= 2 else { fail("\(flag) needs a value", 2) }
    switch flag {
    case "--db": dbPath = argv[1]
    case "--repo": repo = argv[1]
    default: targetsFile = argv[1]
    }
    argv.removeFirst(2)
}

if argv.first == "gate" { runGate() }

var limit = GraphQuery.defaultLimit
if let i = argv.firstIndex(of: "--limit") {
    guard i + 1 < argv.count, let n = Int(argv[i + 1].trimmingCharacters(in: .whitespaces)) else {
        fail("--limit needs a number", 2)
    }
    limit = n
    argv.removeSubrange(i...(i + 1))
}

guard let command = argv.first, GraphQuery.commands.contains(command) else {
    print(usage)
    exit(2)
}

var isDirectory: ObjCBool = false
guard !dbPath.isEmpty, FileManager.default.fileExists(atPath: dbPath, isDirectory: &isDirectory),
      !isDirectory.boolValue else {
    fail("GRAPH_DB is not set to a graph file")
}

do {
    let query = GraphQuery(database: try GraphDatabase(path: dbPath), repo: repo, targetsFile: targetsFile)
    try query.run(command, Array(argv.dropFirst()), limit: limit)
} catch let exit as GraphExit {
    fail(exit.message, exit.code)
} catch {
    fail("\(error)")
}
