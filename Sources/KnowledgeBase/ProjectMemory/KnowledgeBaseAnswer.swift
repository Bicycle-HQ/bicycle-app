import Foundation

/// What a one-run knowledge base agent is asked to write: a code project's whole knowledge base, an
/// update of it, or a document folder's.
public enum KnowledgeBaseRunMode: String, Sendable, Codable, CaseIterable {
    case full
    case patch
    case documents
}

/// The one JSON answer a knowledge base run returns (`KnowledgeBasePrompt.schema`). In a patch run
/// a `nil` overview section or `l1` means "unchanged".
public struct KnowledgeBaseAnswer: Codable, Sendable, Equatable {
    public struct Overview: Codable, Sendable, Equatable {
        public var overview: String?
        public var whereStateLives: String?
        public var outsideWorld: String?
        public var configurationAndDefaults: String?
        public var backgroundWork: String?

        enum CodingKeys: String, CodingKey {
            case overview
            case whereStateLives = "where_state_lives"
            case outsideWorld = "outside_world"
            case configurationAndDefaults = "configuration_and_defaults"
            case backgroundWork = "background_work"
        }

        public init(overview: String? = nil, whereStateLives: String? = nil, outsideWorld: String? = nil,
                    configurationAndDefaults: String? = nil, backgroundWork: String? = nil) {
            self.overview = overview
            self.whereStateLives = whereStateLives
            self.outsideWorld = outsideWorld
            self.configurationAndDefaults = configurationAndDefaults
            self.backgroundWork = backgroundWork
        }

        /// The five sections in the fixed order Canvas writes them, each as
        /// (JSON key, `##` heading, body).
        public var sections: [(key: String, title: String, body: String?)] {
            [("overview", "Overview", overview),
             ("where_state_lives", "Where state lives", whereStateLives),
             ("outside_world", "Outside world", outsideWorld),
             ("configuration_and_defaults", "Configuration and defaults", configurationAndDefaults),
             ("background_work", "Background work", backgroundWork)]
        }
    }

    /// A subsystem (or, in a document folder, a topic) or a flow.
    public struct Document: Codable, Sendable, Equatable {
        public var slug: String
        public var title: String
        public var markdown: String

        public init(slug: String, title: String, markdown: String) {
            self.slug = slug
            self.title = title
            self.markdown = markdown
        }

        /// The file text: the markdown under a `# title` line, unless the
        /// agent already wrote one.
        public var fileText: String {
            let body = markdown.trimmingCharacters(in: .whitespacesAndNewlines)
            if body.hasPrefix("# ") { return body + "\n" }
            return "# \(title.trimmingCharacters(in: .whitespacesAndNewlines))\n\n\(body)\n"
        }
    }

    public struct Removed: Codable, Sendable, Equatable {
        public var subsystems: [String]
        public var flows: [String]

        public init(subsystems: [String] = [], flows: [String] = []) {
            self.subsystems = subsystems
            self.flows = flows
        }
    }

    public var overview: Overview
    public var subsystems: [Document]
    public var flows: [Document]
    public var removed: Removed
    public var l1: String?

    public init(overview: Overview, subsystems: [Document], flows: [Document], removed: Removed = Removed(),
                l1: String?) {
        self.overview = overview
        self.subsystems = subsystems
        self.flows = flows
        self.removed = removed
        self.l1 = l1
    }

    // `l1` may be null but its key is required.
    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(overview, forKey: .overview)
        try container.encode(subsystems, forKey: .subsystems)
        try container.encode(flows, forKey: .flows)
        try container.encode(removed, forKey: .removed)
        try container.encode(l1, forKey: .l1)
    }
}

// MARK: - Overview file

extension KnowledgeBaseAnswer.Overview {
    /// The overview file's title line.
    public static let titleLine = "# Project overview"

    /// The overview file: the title, then the five sections in the fixed order. A `nil` section
    /// keeps its body from `previous`, or reads "none found".
    public func fileText(keeping previous: String? = nil) -> String {
        let kept = previous.map(Self.sections(of:)) ?? [:]
        var lines = [Self.titleLine, ""]
        for section in sections {
            let body = section.body ?? kept[section.title.lowercased()] ?? "none found"
            lines += ["## \(section.title)", "", body.trimmingCharacters(in: .whitespacesAndNewlines), ""]
        }
        return lines.joined(separator: "\n")
    }

    /// Puts back to `nil` each patch section that differs from the current one only in its numbers.
    /// Returns the keys put back.
    public func droppingNumberOnlyChanges(current: String) -> (overview: Self, dropped: [String]) {
        let kept = Self.sections(of: current)
        func shape(_ text: String) -> String {
            String(text.unicodeScalars.filter { !CharacterSet.decimalDigits.contains($0) }
                .filter { !CharacterSet.whitespacesAndNewlines.contains($0) })
        }
        var out = self
        var dropped: [String] = []
        for section in sections {
            guard let body = section.body, let old = kept[section.title.lowercased()],
                  shape(body) == shape(old) else { continue }
            dropped.append(section.key)
            switch section.key {
            case "overview": out.overview = nil
            case "where_state_lives": out.whereStateLives = nil
            case "outside_world": out.outsideWorld = nil
            case "configuration_and_defaults": out.configurationAndDefaults = nil
            default: out.backgroundWork = nil
            }
        }
        return (out, dropped)
    }

    /// Whether every section is `nil`: a patch that leaves the overview as it is.
    public var isUnchanged: Bool { sections.allSatisfy { $0.body == nil } }

    /// {section heading, lower-cased: body} of an overview file.
    public static func sections(of text: String) -> [String: String] {
        var found: [String: String] = [:]
        var title: String?
        var body: [String] = []
        func close() {
            if let title { found[title] = body.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines) }
        }
        for line in text.components(separatedBy: "\n") {
            if line.hasPrefix("## ") {
                close()
                title = String(line.dropFirst(3)).trimmingCharacters(in: .whitespaces).lowercased()
                body = []
            } else if title != nil {
                body.append(line)
            }
        }
        close()
        return found
    }
}

// MARK: - Documents (a full run, as the Mac's writer saves it)

extension KnowledgeBaseAnswer {
    /// The overview's document id, the Mac's `Archivist.overviewDocID`.
    public static let overviewDocID = "project-overview"

    /// Lower case, `[a-z0-9-]`, no repeated or edge hyphens, at most 60 characters (as `run.py`
    /// `normalize_slug`).
    public static func normalizeSlug(_ slug: String) -> String {
        var out = ""
        var lastHyphen = false
        for scalar in slug.lowercased().unicodeScalars {
            let keep = ("a"..."z").contains(scalar) || ("0"..."9").contains(scalar)
            if keep {
                out.unicodeScalars.append(scalar)
                lastHyphen = false
            } else if !lastHyphen {
                out.append("-")
                lastHyphen = true
            }
        }
        out = out.trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        return String(out.prefix(60)).trimmingCharacters(in: CharacterSet(charactersIn: "-"))
    }

    /// The documents a full run saves under `ownerID`: the overview, then every subsystem and flow
    /// with a usable slug.
    public func documents(ownerID: UUID, at now: Date) -> [BoardDocument] {
        var out = [BoardDocument(boardID: ownerID, docID: Self.overviewDocID, kind: .overview,
                                 title: "Project overview", markdown: overview.fileText(), jobID: nil,
                                 createdAt: now, updatedAt: now)]
        for (kind, documents) in [(BoardDocumentKind.subsystem, subsystems), (.flow, flows)] {
            for document in documents {
                let slug = Self.normalizeSlug(document.slug)
                guard !slug.isEmpty else { continue }
                let title = document.title.trimmingCharacters(in: .whitespacesAndNewlines)
                out.append(BoardDocument(boardID: ownerID, docID: slug, kind: kind,
                                         title: title.isEmpty ? slug : title, markdown: document.fileText,
                                         jobID: nil, createdAt: now, updatedAt: now))
            }
        }
        return out
    }
}
