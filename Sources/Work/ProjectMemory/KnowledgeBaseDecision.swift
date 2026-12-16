import KnowledgeBase
import Foundation
import Runtime

public struct KnowledgeBaseChanges: Sendable, Equatable {
    public var added: [String]
    public var modified: [String]
    public var deleted: [String]

    public init(added: [String] = [], modified: [String] = [], deleted: [String] = []) {
        self.added = added.sorted()
        self.modified = modified.sorted()
        self.deleted = deleted.sorted()
    }

    public var all: [String] { added + modified + deleted }
    public var count: Int { added.count + modified.count + deleted.count }
    public var isEmpty: Bool { count == 0 }

    public static func between(old: [String: String], new: [String: String]) -> KnowledgeBaseChanges {
        var added: [String] = []
        var modified: [String] = []
        for (path, hash) in new {
            if let before = old[path] {
                if before != hash { modified.append(path) }
            } else {
                added.append(path)
            }
        }
        let deleted = old.keys.filter { new[$0] == nil }
        return KnowledgeBaseChanges(added: added, modified: modified, deleted: Array(deleted))
    }
}

/// Thresholds are set in docs/plan-one-run-kb-2026-11-23.md §9.4.
public enum KnowledgeBaseDecision {
    /// Full run at this many changed files, or `fullFileShare` of listed files, whichever is larger.
    public static let fullFileFloor = 40
    public static let fullFileShare = 0.25
    /// Full run when changed bytes reach this share of the listed files' bytes.
    public static let fullByteShare = 0.20
    /// Turns git's changed-line counts into bytes, so no file is read to weigh a change.
    public static let bytesPerLine = 40
    /// Full run when a top folder with this many files appears or disappears.
    public static let topFolderFiles = 5
    /// After this many patches in a row the next run is full.
    public static let maxPatchesSinceFull = 10
    /// A full run when more than this share of the documents is affected.
    public static let fullAffectedShare = 0.60
    public static let neighbourLimit = 40
    /// Most changed bytes first.
    public static let overlayFileCap = 60

    /// `changedBytes`: git's changed lines in bytes; outside git, the size of added and modified files.
    public static func fullReason(previous: KnowledgeBaseState?, trigger: String, promptVersion: String,
                                  changes: KnowledgeBaseChanges, listedFiles: Int, changedBytes: Int,
                                  totalBytes: Int, oldPaths: [String], newPaths: [String]) -> String? {
        if trigger == "rebuild" || trigger == "rewrite" { return trigger }
        guard let previous, !previous.files.isEmpty, previous.lastFullAt != nil || previous.head != nil else {
            return "no.state"
        }
        if previous.failed != nil, previous.mode != KnowledgeBaseRunMode.patch.rawValue {
            return "failed.full(\(previous.failed ?? ""))"
        }
        if previous.promptVersion != promptVersion { return "prompt.changed" }
        if previous.patchesSinceFull >= maxPatchesSinceFull {
            return "patches.\(previous.patchesSinceFull)>=\(maxPatchesSinceFull)"
        }
        let fileLimit = max(fullFileFloor, Int((Double(listedFiles) * fullFileShare).rounded(.up)))
        if changes.count >= fileLimit {
            return "files.changed \(changes.count)>=\(fileLimit) of \(listedFiles)"
        }
        let bytes = max(totalBytes, previous.totalBytes ?? 0)
        if bytes > 0, Double(changedBytes) >= Double(bytes) * fullByteShare {
            return "bytes.changed \(changedBytes)>=20% of \(bytes)"
        }
        if let folder = topFolderChange(old: oldPaths, new: newPaths) { return "top.folder \(folder)" }
        return nil
    }

    public static func affectedReason(affected: Int, documents: Int) -> String? {
        guard documents > 0 else { return "no.documents" }
        if Double(affected) > Double(documents) * fullAffectedShare {
            return "affected.documents \(affected)>60% of \(documents)"
        }
        return nil
    }

    /// "+src/api" (appeared) or "-legacy" (disappeared).
    public static func topFolderChange(old: [String], new: [String]) -> String? {
        func counts(_ paths: [String]) -> [String: Int] {
            var out: [String: Int] = [:]
            for path in paths {
                guard let slash = path.firstIndex(of: "/") else { continue }
                out[String(path[..<slash]), default: 0] += 1
            }
            return out
        }
        let before = counts(old)
        let after = counts(new)
        for (folder, count) in after.sorted(by: { $0.key < $1.key })
        where count >= topFolderFiles && before[folder] == nil {
            return "+\(folder)"
        }
        for (folder, count) in before.sorted(by: { $0.key < $1.key })
        where count >= topFolderFiles && after[folder] == nil {
            return "-\(folder)"
        }
        return nil
    }

    // MARK: - Citations

    /// Agents often cite `cart.ts:12` for `src/lib/data/cart.ts:12`: match by suffix, then by file name,
    /// when exactly one listed file fits.
    public struct Resolver: Sendable {
        let known: Set<String>
        let byName: [String: [String]]

        public init(known: Set<String>) {
            self.known = known
            var byName: [String: [String]] = [:]
            for path in known { byName[(path as NSString).lastPathComponent, default: []].append(path) }
            self.byName = byName
        }

        public func resolve(_ cited: String) -> String? {
            var path = cited
            while path.hasPrefix("./") { path.removeFirst(2) }
            while path.hasPrefix("/") { path.removeFirst() }
            if known.contains(path) { return path }
            let name = (path as NSString).lastPathComponent
            let candidates = byName[name] ?? []
            if path.contains("/") {
                let suffixed = candidates.filter { $0.hasSuffix("/" + path) }
                if suffixed.count == 1 { return suffixed[0] }
            }
            return candidates.count == 1 ? candidates[0] : nil
        }
    }

    /// Excludes the overview: a patch always reads it whole.
    public static func affectedDocuments(citations: [String: [String]], touched: Set<String>,
                                         resolver: Resolver) -> [String] {
        citations.filter { key, cited in
            key != "overview" && cited.contains { resolver.resolve($0).map(touched.contains) ?? false }
        }.map(\.key).sorted()
    }

    public static func uncited(added: [String], citations: [String: [String]], resolver: Resolver) -> [String] {
        var cited = Set<String>()
        for paths in citations.values { for path in paths { if let file = resolver.resolve(path) { cited.insert(file) } } }
        return added.filter { !cited.contains($0) }
    }

    // MARK: - Git

    /// Path → changed bytes between two commits; nil when git cannot tell.
    public static func changedBytes(root: String, from: String, to: String) -> [String: Int]? {
        changedBytes(root: root, diffArguments: ["--no-renames", from, to])
    }

    /// `git diff --numstat` in bytes; a binary file counts as one line.
    static func changedBytes(root: String, diffArguments: [String]) -> [String: Int]? {
        let result = Shell.run(Shell.git, ["-C", root, "diff", "--numstat"] + diffArguments)
        guard result.status == 0 else { return nil }
        var bytes: [String: Int] = [:]
        for row in String(decoding: result.stdout, as: UTF8.self).split(separator: "\n") {
            let fields = row.split(separator: "\t", maxSplits: 2).map(String.init)
            guard fields.count == 3 else { continue }
            bytes[fields[2], default: 0] += ((Int(fields[0]) ?? 1) + (Int(fields[1]) ?? 0)) * bytesPerLine
        }
        return bytes
    }

    /// "" when git cannot tell.
    public static func diffStat(root: String, from: String, to: String) -> String {
        let result = Shell.run(Shell.git, ["-C", root, "diff", "--stat=120", "--no-renames", from, to])
        guard result.status == 0 else { return "" }
        return String(decoding: result.stdout, as: UTF8.self).trimmingCharacters(in: .newlines)
    }

    public static func listedStat(_ changes: KnowledgeBaseChanges, bytes: [String: Int]) -> String {
        var rows: [String] = []
        for path in changes.added { rows.append("\(path) | added\(bytes[path].map { ", \($0) bytes" } ?? "")") }
        for path in changes.modified { rows.append("\(path) | modified\(bytes[path].map { ", \($0) bytes" } ?? "")") }
        for path in changes.deleted { rows.append("\(path) | deleted") }
        return rows.joined(separator: "\n")
    }
}
