import Foundation

extension Data.WritingOptions {
    /// `.atomic` where supported; WASI has no temporary files, so it writes directly.
    public static var atomicWhereSupported: Data.WritingOptions {
        #if os(WASI)
        []
        #else
        .atomic
        #endif
    }
}
