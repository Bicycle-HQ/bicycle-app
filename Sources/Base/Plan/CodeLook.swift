import Foundation

// A look at code in the board's folder. The board snapshot resolves the words to a file or the uncommitted changes;
// the plan opens px0 and dispatches nothing.

extension Decide {

    /// Files Canvas already knows, for a look at code whose words named no file. This turn only.
    public struct SubjectCode: Sendable, Equatable, Codable {
        /// An entry file per preview island's project folder, absolute.
        public var previewFiles: [SurfaceID: String]
        /// From the board's retrieval, best first, absolute.
        public var retrieved: [String]

        public init(previewFiles: [SurfaceID: String] = [:], retrieved: [String] = []) {
            self.previewFiles = previewFiles
            self.retrieved = retrieved
        }
    }

    public enum CodeLook: Sendable, Equatable, Codable {
        /// Absolute path.
        case file(String)
        /// `folder` is absolute.
        case changes(folder: String)

        /// For changes, `Address.file` with the folder's path.
        public var address: Address {
            switch self {
            case let .file(path): Address.file(path)
            case let .changes(folder): Address.file(folder)
            }
        }

        // MARK: - The words

        /// A look verb plus a file name, a code word ("code", "file", "source"), or the changes.
        public static func asksToLookAtCode(_ text: String) -> Bool {
            let words = spaced(text)
            let looks = [" show me ", " bring up ", " pull up ", " let me see ", " can i see "].contains(where: words.contains)
                || [" open ", " show "].contains(where: words.hasPrefix)
                || [" open the ", " open up "].contains(where: words.contains)
            guard looks else { return false }
            let answers = [" show me how ", " show me why ", " show me what "].contains(where: words.contains)
            guard !answers else { return false }
            return asksForChanges(text) || namesCode(text) || !fileTokens(text).isEmpty
        }

        /// "The diff", "the changes", "what changed", "uncommitted changes".
        public static func asksForChanges(_ text: String) -> Bool {
            let words = spaced(text)
            return [" the diff ", " the diffs ", " a diff ", " diff of the ", " git diff ", " the changes ",
                    " what changed ", " what's changed ", " uncommitted ", " working tree "].contains(where: words.contains)
        }

        public static func namesCode(_ text: String) -> Bool {
            let words = spaced(text)
            return [" code ", " file ", " source ", " implementation ", " source file "].contains(where: words.contains)
        }

        /// A dot plus a short extension, or a slash. Spoken "dot" between words counts.
        public static func fileTokens(_ text: String) -> [String] {
            let joined = text.lowercased().replacingOccurrences(of: " dot ", with: ".")
            return joined.split(whereSeparator: \.isWhitespace).compactMap { raw in
                let token = raw.trimmingCharacters(in: CharacterSet(charactersIn: "\"'`“”‘’,;:!?()[]{}<>"))
                    .trimmingCharacters(in: CharacterSet(charactersIn: "."))
                guard token.count >= 3 else { return nil }
                if token.contains("/") { return token }
                guard let dot = token.lastIndex(of: "."), dot != token.startIndex else { return nil }
                let ext = token[token.index(after: dot)...]
                guard (1...5).contains(ext.count), ext.allSatisfy({ $0.isLetter || $0.isNumber }) else { return nil }
                return token
            }
        }

        /// `ReportDelivery` finds the request by this line and opens the report's first cited file in px0.
        public static let findFilesBrief = "Bicycle asks: find the project files this request is about. Change "
            + "nothing. In your report, list each file as a claim whose source is the file's path, the most "
            + "relevant first; Bicycle opens the first one on the board."

        static func spaced(_ text: String) -> String {
            " " + text.lowercased().map { $0.isLetter || $0.isNumber || $0 == "'" ? $0 : " " }.map(String.init).joined()
                .split(whereSeparator: \.isWhitespace).joined(separator: " ") + " "
        }
    }
}
