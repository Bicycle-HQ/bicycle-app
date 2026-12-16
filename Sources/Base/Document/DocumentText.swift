import Foundation

/// Pure text rules for reading a document, shared by the Mac `DocumentReader` and the web core (no networking or PDFKit).
public enum DocumentText {

    /// The least text an article's `<article>` or `<main>` holds.
    public static let minArticleCharacters = 1_500

    /// App sites, not documents. Hosting domains are left out: articles live there.
    public static let appHosts = ["linear.app", "figma.com", "notion.so", "notion.site", "youtube.com", "youtu.be",
                           "loom.com", "docs.google.com", "drive.google.com", "slack.com", "atlassian.net",
                           "x.com", "twitter.com"]

    /// The first `<article>`, else `<main>`, when it holds a fair share of the text.
    public static func mainElement(of html: String) -> String? {
        for tag in ["article", "main"] {
            guard let regex = try? NSRegularExpression(pattern: "<\(tag)\\b[^>]*>(.*)</\(tag)\\s*>",
                                                       options: [.caseInsensitive, .dotMatchesLineSeparators]),
                  let match = regex.firstMatch(in: html, range: NSRange(html.startIndex..., in: html)),
                  let range = Range(match.range(at: 1), in: html) else { continue }
            let inner = String(html[range])
            if inner.count >= 500 { return inner }
        }
        return nil
    }

    public static func kept(_ text: String) -> String {
        text.count > DocumentSource.keptLimit ? String(text.prefix(DocumentSource.keptLimit)) : text
    }

    /// Title, opening (abstract or first page), headings and conclusion, cut at `DocumentSource.passOneLimit`.
    public static func passOne(title: String?, text: String) -> String {
        let lines = text.components(separatedBy: .newlines).map { $0.trimmingCharacters(in: .whitespaces) }
        let headings = lines.filter(isHeading)
        var seen = Set<String>()
        let uniqueHeadings = headings.filter { seen.insert($0.lowercased()).inserted }.prefix(40)
        let opening = String(text.prefix(2_400))
        var conclusion = ""
        if let index = lines.lastIndex(where: { line in
            isHeading(line) && ["conclusion", "discussion", "summary", "concluding"].contains { line.lowercased().contains($0) }
        }) {
            conclusion = lines[(index + 1)...].joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
            conclusion = String(conclusion.prefix(1_500))
        }
        var parts: [String] = []
        if let title, !title.isEmpty { parts.append("Title: " + title) }
        parts.append("Opening (the abstract or the first page):\n" + opening)
        if !uniqueHeadings.isEmpty { parts.append("Headings:\n" + uniqueHeadings.map { "- " + $0 }.joined(separator: "\n")) }
        if !conclusion.isEmpty { parts.append("Conclusion:\n" + conclusion) }
        let joined = parts.joined(separator: "\n\n")
        return joined.count > DocumentSource.passOneLimit
            ? String(joined.prefix(DocumentSource.passOneLimit)) + "\n…" : joined
    }

    /// Numbered ("3.1 Results"), a Markdown heading, or a known section name.
    public static func isHeading(_ line: String) -> Bool {
        guard line.count >= 3, line.count <= 80, !line.hasSuffix("."), !line.hasSuffix(","),
              line.first?.isLetter == true || line.first?.isNumber == true || line.hasPrefix("#") else { return false }
        if line.hasPrefix("#") { return true }
        let named = ["abstract", "introduction", "background", "related work", "method", "methods", "approach",
                     "results", "evaluation", "experiments", "discussion", "conclusion", "conclusions",
                     "limitations", "future work", "summary"]
        let lower = line.lowercased()
        if named.contains(lower) { return true }
        // "3 Model Architecture", "4.2 Training", "IV. RESULTS".
        if let regex = try? NSRegularExpression(pattern: #"^(\d+(\.\d+)*\.?|[IVX]+\.)\s+[A-Z][^\s]*"#),
           regex.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)) != nil,
           line.split(separator: " ").count <= 10 {
            return true
        }
        return false
    }

    /// How long a turn waits for a pasted link still being read, so the quick answer has pass 1.
    public static let pasteTurnWait: Duration = .seconds(4)

    /// `elapsed` in ms. One builder for the Mac and the web core.
    public static func record(ref: String, title: String?, text: String, textPath: String?,
                              passOne: String) -> (SourceRecord, Int) {
        let started = Date()
        let data = SourceStructure.document(id: PresentationSkill.subjectKey(document: ref), ref: ref, title: title,
                                            text: text, textPath: textPath, passOne: passOne)
        return (SourceRecord(data), Int(Date().timeIntervalSince(started) * 1000))
    }
}
