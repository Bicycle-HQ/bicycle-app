import Base
import KnowledgeBase
import Foundation

/// A new board's folder with no `.canvasignore` gets one listing only the test, `.env` and dependency/build paths present.
/// An existing file is never touched; nothing on disk is deleted.
public enum CanvasIgnoreDefaults {
    /// A name that merely ends in `test` (`latest`, `contest`) is not a test folder.
    public static func testFolderPattern(_ name: String) -> String? {
        if ["test", "tests", "__tests__", "__test__", "spec", "specs"].contains(name.lowercased()) {
            return name + "/"
        }
        for suffix in ["Tests", "Test"] where name.count > suffix.count && name.hasSuffix(suffix) {
            let before = name[name.index(name.endIndex, offsetBy: -suffix.count - 1)]
            if before.isLowercase || before.isNumber { return "*\(suffix)/" }
        }
        for suffix in ["_tests", "-tests", "_test", "-test", "tests"]
            where name.count > suffix.count && name.hasSuffix(suffix) {
            return "*\(suffix)/"
        }
        return nil
    }

    /// `Test` must start a new word in `FooTests.swift` or `FooTest.java`.
    public static func testFilePattern(_ name: String) -> String? {
        let ext = (name as NSString).pathExtension
        guard !ext.isEmpty else { return nil }
        let stem = String(name.dropLast(ext.count + 1))
        for marker in ["_test", ".test", ".spec", "_spec"] where stem.count > marker.count && stem.hasSuffix(marker) {
            return "*\(marker).*"
        }
        if ext == "py", stem.hasPrefix("test_"), stem.count > 5 { return "test_*.py" }
        for suffix in ["Tests", "Test"] where stem.count > suffix.count && stem.hasSuffix(suffix) {
            let before = stem[stem.index(stem.endIndex, offsetBy: -suffix.count - 1)]
            if before.isLowercase || before.isNumber { return "*\(suffix).*" }
        }
        return nil
    }

    public enum Outcome: Sendable, Equatable {
        case written(patterns: Int)
        case kept
        case nothingToIgnore
        case failed(String)
    }

    public static let fileName = ".canvasignore"

    public static let dependencyFolders: Set<String> = [
        "node_modules", "bower_components", "vendor", "Vendor", "third_party", "Pods", "Carthage",
        "DerivedData", ".build", "build", "dist", ".venv", "venv", "__pycache__", ".gradle", ".next", ".tox",
    ]

    static let walkLimit = 50_000

    /// A test folder is listed only when it holds a source file. Matched and hidden folders are not entered.
    public static func patterns(in folder: URL) -> [String] {
        var testFolders: Set<String> = []
        var testFiles: Set<String> = []
        var env: Set<String> = []
        var dependencies: Set<String> = []
        guard let enumerator = FileManager.default.enumerator(
            at: folder, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsPackageDescendants]) else {
            return []
        }
        var visited = 0
        while let url = enumerator.nextObject() as? URL {
            visited += 1
            if visited > walkLimit { break }
            let name = url.lastPathComponent
            let isDirectory = (try? url.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory ?? false
            if isDirectory {
                if dependencyFolders.contains(name) {
                    dependencies.insert(name + "/")
                    enumerator.skipDescendants()
                } else if name.hasPrefix(".") {
                    enumerator.skipDescendants()
                } else if let pattern = testFolderPattern(name) {
                    // A folder of documents named `specs` is not tests.
                    if holdsSource(url) { testFolders.insert(pattern) }
                    enumerator.skipDescendants()
                }
                continue
            }
            if name == ".env" {
                env.insert(".env")
            } else if name.hasPrefix(".env.") {
                env.insert(".env.*")
            } else if !name.hasPrefix("."), let pattern = testFilePattern(name) {
                testFiles.insert(pattern)
            }
        }
        return testFolders.sorted() + testFiles.sorted() + env.sorted() + dependencies.sorted()
    }

    static func holdsSource(_ folder: URL) -> Bool {
        guard let enumerator = FileManager.default.enumerator(
            at: folder, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles, .skipsPackageDescendants]) else {
            return false
        }
        var visited = 0
        while let url = enumerator.nextObject() as? URL, visited < walkLimit {
            visited += 1
            if ProjectCode.hasSourceExtension(url.lastPathComponent) { return true }
        }
        return false
    }

    public static func text(patterns: [String]) -> String {
        """
        # Canvas created this file. Canvas does not index the paths it lists:
        # tests, environment files, dependencies and build output found in this
        # folder. Nothing is deleted. Edit it as you like (the syntax is
        # .gitignore's); Canvas does not write it again.

        """ + patterns.joined(separator: "\n") + "\n"
    }

    public static func ensure(folder: String) -> Outcome {
        guard !folder.trimmingCharacters(in: .whitespaces).isEmpty else { return .nothingToIgnore }
        let root = URL(fileURLWithPath: folder).standardizedFileURL
        let file = root.appendingPathComponent(fileName)
        if FileManager.default.fileExists(atPath: file.path) { return .kept }
        let found = patterns(in: root)
        guard !found.isEmpty else { return .nothingToIgnore }
        do {
            try text(patterns: found).write(to: file, atomically: true, encoding: .utf8)
            return .written(patterns: found.count)
        } catch {
            return .failed(error.localizedDescription)
        }
    }
}
