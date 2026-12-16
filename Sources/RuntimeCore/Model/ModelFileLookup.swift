import Foundation

/// A miss carries every path tried and why it failed, so a self-referencing `Models` link is named.
public enum ModelFileLookup {
    public struct Miss: Equatable, Sendable {
        public let path: String
        public let reason: String

        public init(path: String, reason: String) {
            self.path = path
            self.reason = reason
        }
    }

    public enum Outcome: Equatable, Sendable {
        case found(URL)
        case missing([Miss])
    }

    public static func locate(
        fileName: String,
        in directories: [URL],
        fileManager: FileManager = .default
    ) -> Outcome {
        var misses: [Miss] = []
        for directory in directories {
            let candidate = directory.appending(path: fileName)
            if fileManager.isReadableFile(atPath: candidate.path) {
                return .found(candidate)
            }
            misses.append(Miss(
                path: candidate.path,
                reason: reason(candidate: candidate, directory: directory, fileManager: fileManager)))
        }
        return .missing(misses)
    }

    private static func reason(candidate: URL, directory: URL, fileManager: FileManager) -> String {
        // `attributesOfItem` sees a terminal link itself; `fileExists` follows it, so a dangling link reads as absent.
        if let attributes = try? fileManager.attributesOfItem(atPath: directory.path),
           attributes[.type] as? FileAttributeType == .typeSymbolicLink,
           !fileManager.fileExists(atPath: directory.path) {
            let target = (try? fileManager.destinationOfSymbolicLink(atPath: directory.path)) ?? "?"
            return "\(directory.lastPathComponent) is a symbolic link to \(target), which does not resolve"
        }
        var isDirectory: ObjCBool = false
        guard fileManager.fileExists(atPath: directory.path, isDirectory: &isDirectory) else {
            return "no such directory"
        }
        guard isDirectory.boolValue else {
            return "\(directory.lastPathComponent) is not a directory"
        }
        guard fileManager.fileExists(atPath: candidate.path) else {
            return "no such file"
        }
        return "not readable"
    }
}
