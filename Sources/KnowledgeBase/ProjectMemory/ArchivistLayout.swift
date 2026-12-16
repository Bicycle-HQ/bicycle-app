import Foundation

/// Lives here so the reader (`BoardRecognitionTerms`) does not need the writer (`Archivist`).
public enum ArchivistLayout {
    /// Legacy module notes; only the cleanup reads it.
    public static let modulesFolder = "modules"
    public static let subsystemsFolder = "subsystems"
    public static let flowsFolder = "flows"
    public static let overviewFileName = "project-overview.md"
}
