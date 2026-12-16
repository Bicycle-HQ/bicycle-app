import Foundation

/// The model call shape the source answer writer uses.
public enum SourceDeepRead {
    /// One model call: instructions and message in, text out.
    public typealias Call = @Sendable (_ instructions: String, _ message: String) async throws -> String
}
