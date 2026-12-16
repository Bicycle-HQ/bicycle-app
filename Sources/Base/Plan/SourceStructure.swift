import Foundation

// Parsers that turn a source into a `SourceRecord`: a document's headings, captions and equations; a diff's
// files and hunks plus what the PR body and CI say was verified.

public enum SourceStructure {

    // MARK: Documents

    /// Offsets are into `text`, the saved text.
    public static func document(id: String, ref: String, title: String?, text: String, textPath: String?,
                                passOne: String) -> SourceRecordData {
        let lines = text.components(separatedBy: "\n")
        var units: [SourceUnit] = []
        var offsets: [Int] = []
        var position = 0
        for line in lines {
            offsets.append(position)
            position += line.count + 1
        }
        let total = position

        struct Heading { var line: Int; var id: String; var label: String; var title: String; var number: String? }
        var headings: [Heading] = []
        var references: Int?
        for (index, raw) in lines.enumerated() {
            let line = raw.trimmingCharacters(in: .whitespaces)
            guard isHeading(line) else { continue }
            let lower = line.lowercased()
            if ["references", "bibliography"].contains(lower) {
                references = index
                headings.append(Heading(line: index, id: "sec-references", label: "References", title: line, number: nil))
                continue
            }
            if let match = line.range(of: #"^(\d+(?:\.\d+)*)\.?\s+"#, options: .regularExpression) {
                let number = String(line[match]).trimmingCharacters(in: CharacterSet(charactersIn: ". "))
                let title = String(line[match.upperBound...])
                headings.append(Heading(line: index, id: "sec-\(number)", label: "§\(number)", title: title, number: number))
            } else if let match = line.range(of: #"^Appendix\s+([A-Z])\b"#, options: .regularExpression) {
                let letter = String(line[match].split(separator: " ").last ?? "")
                headings.append(Heading(line: index, id: "sec-\(letter)", label: "Appendix \(letter)",
                                        title: line, number: letter))
            } else {
                let title = line.trimmingCharacters(in: CharacterSet(charactersIn: "# "))
                let slug = title.lowercased().split(whereSeparator: { !$0.isLetter && !$0.isNumber }).prefix(4)
                    .joined(separator: "-")
                headings.append(Heading(line: index, id: "sec-" + (slug.isEmpty ? "\(index)" : slug),
                                        label: "\"\(title.prefix(48))\"", title: title, number: nil))
            }
        }
        var seenIDs = Set<String>()
        headings = headings.filter { seenIDs.insert($0.id).inserted }
        // No headings: paragraphs in parts of ~4000 characters, so each has a place to name.
        if headings.isEmpty {
            var start = 0
            var part = 1
            while start < lines.count {
                var end = start
                var size = 0
                while end < lines.count, size < 4_000 {
                    size += lines[end].count + 1
                    end += 1
                }
                headings.append(Heading(line: start, id: "part-\(part)", label: "Part \(part)",
                                        title: lines[start..<end].first { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
                                            .map { String($0.prefix(60)) } ?? "Part \(part)", number: nil))
                part += 1
                start = end
            }
        }
        var sectionChunks: [SourceChunk] = []
        for (offset, heading) in headings.enumerated() {
            let endLine = offset + 1 < headings.count ? headings[offset + 1].line : lines.count
            var parent: String?
            if let number = heading.number, number.contains(".") {
                let up = number.split(separator: ".").dropLast().joined(separator: ".")
                parent = headings.contains { $0.id == "sec-\(up)" } ? "sec-\(up)" : nil
            }
            units.append(SourceUnit(id: heading.id, kind: .section, label: heading.label, title: heading.title,
                                    parent: parent, start: offsets[heading.line],
                                    end: endLine < offsets.count ? offsets[endLine] : total))
            // References dropped.
            if heading.id != "sec-references", heading.line < endLine {
                let body = lines[heading.line..<endLine].joined(separator: "\n")
                sectionChunks += SourceRecord.chunk(body, unit: heading.id, offset: offsets[heading.line])
            }
        }
        func section(at line: Int) -> String? {
            headings.last { $0.line <= line }?.id
        }

        var captionLines = Set<Int>()
        for (index, raw) in lines.enumerated() {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if let match = line.range(of: #"^(Figure|Fig\.)\s*(\d+)\s*[:.]"#, options: .regularExpression) {
                let number = String(line[match]).filter(\.isNumber)
                guard !units.contains(where: { $0.id == "fig-\(number)" }) else { continue }
                units.append(SourceUnit(id: "fig-\(number)", kind: .figure, label: "Fig. \(number)",
                                        title: String(line[match.upperBound...].prefix(80)).trimmingCharacters(in: .whitespaces),
                                        parent: section(at: index), start: offsets[index], end: offsets[index] + line.count,
                                        caption: line))
                captionLines.insert(index)
            } else if let match = line.range(of: #"^Table\s*(\d+)\s*[:.]"#, options: .regularExpression) {
                let number = String(line[match]).filter(\.isNumber)
                guard !units.contains(where: { $0.id == "tab-\(number)" }) else { continue }
                units.append(SourceUnit(id: "tab-\(number)", kind: .table, label: "Table \(number)",
                                        title: String(line[match.upperBound...].prefix(80)).trimmingCharacters(in: .whitespaces),
                                        parent: section(at: index), start: offsets[index], end: offsets[index] + line.count,
                                        caption: line))
                captionLines.insert(index)
            } else if let numbered = numberedDisplayMath(line) {
                // "$$…$$ (3)": a display formula and its number on one line.
                let number = numbered.number
                guard !units.contains(where: { $0.id == "eq-\(number)" }) else { continue }
                units.append(SourceUnit(id: "eq-\(number)", kind: .equation, label: "Eq. \(number)",
                                        title: "Equation \(number)", parent: section(at: index),
                                        start: offsets[index], end: offsets[index] + line.count,
                                        caption: "$$" + numbered.latex + "$$", latex: numbered.latex))
            } else if line.range(of: #"^\(\d+\)$"#, options: .regularExpression) != nil {
                let number = line.filter(\.isNumber)
                guard !units.contains(where: { $0.id == "eq-\(number)" }) else { continue }
                var body: [String] = []
                var back = index - 1
                while back >= 0, body.count < 2 {
                    let above = lines[back].trimmingCharacters(in: .whitespaces)
                    if !above.isEmpty { body.insert(String(above.prefix(400)), at: 0) }
                    if !above.isEmpty, body.count == 1, above.count > 40 { break }
                    back -= 1
                }
                // LaTeX kept by `SourceText.mathAsLatex` is the equation, once; a PDF's text stays as read.
                let latex = lines[max(0, back)..<index].reversed().lazy
                    .compactMap { displayMath($0.trimmingCharacters(in: .whitespaces)) }.first
                units.append(SourceUnit(id: "eq-\(number)", kind: .equation, label: "Eq. \(number)",
                                        title: "Equation \(number)", parent: section(at: index),
                                        start: offsets[max(0, back)], end: offsets[index] + line.count,
                                        caption: latex.map { "$$" + $0 + "$$" } ?? body.joined(separator: " "),
                                        latex: latex))
            }
        }

        let chunks = sectionChunks
        _ = references

        // The method: the overview section's subsections and the figures they cite.
        let methodWords = ["method", "approach", "overview", "framework", "design", "architecture", "system", "model"]
        let top = units.filter { $0.kind == .section && $0.parent == nil && $0.id.hasPrefix("sec-") }
        let overview = top.first { unit in
            let lower = unit.title.lowercased()
            return methodWords.contains { lower.contains($0) } && units.contains { $0.parent == unit.id }
        }
        var method: [String] = []
        if let overview {
            let subsections = units.filter { $0.kind == .section && $0.parent == overview.id }
            for sub in subsections.isEmpty ? [overview] : subsections {
                method.append(sub.id)
                for figure in units where (figure.kind == .figure || figure.kind == .equation) && figure.parent == sub.id {
                    method.append(figure.id)
                }
            }
        }

        let authors = documentAuthors(lines: lines, title: title)
        return SourceRecordData(id: id, kind: .document, title: title ?? lines.first ?? ref, authors: authors,
                                date: firstPublished(ref: ref, text: text)?.text,
                                ref: ref, textPath: textPath, passOne: passOne, units: units, chunks: chunks,
                                method: method)
    }

    /// First publication, never last revision: an arXiv id names v1's month (`1706.03762` is June 2017,
    /// `cs/0112017` December 2001), else "Submitted on <date> (v1)". `nil` when neither says.
    public static func firstPublished(ref: String, text: String) -> (year: Int, text: String)? {
        func match(_ pattern: String, in string: String) -> [String]? {
            guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]),
                  let found = regex.firstMatch(in: string, range: NSRange(string.startIndex..., in: string))
            else { return nil }
            return (0..<found.numberOfRanges).map { index in
                Range(found.range(at: index), in: string).map { String(string[$0]) } ?? ""
            }
        }
        if ref.lowercased().contains("arxiv") {
            if let parts = match(#"(\d{2})(\d{2})\.\d{4,5}"#, in: ref), let yy = Int(parts[1]), let mm = Int(parts[2]),
               (1...12).contains(mm), yy >= 7 {
                let year = 2000 + yy
                return (year, "\(year) (arXiv version 1, from the identifier \(parts[0]); later versions are revisions)")
            }
            if let parts = match(#"/(\d{2})(\d{2})\d{3}\b"#, in: ref), let yy = Int(parts[1]), let mm = Int(parts[2]),
               (1...12).contains(mm) {
                let year = yy >= 91 ? 1900 + yy : 2000 + yy
                return (year, "\(year) (arXiv version 1, from the identifier; later versions are revisions)")
            }
        }
        if let parts = match(#"Submitted on\s+\d{1,2}\s+[A-Za-z]{3,9}\.?\s+((?:19|20)\d{2})\s*\(v1\)"#,
                             in: String(text.prefix(20_000))),
           let year = Int(parts[1]) {
            return (year, "\(year) (version 1, as the source's submission line says)")
        }
        return nil
    }

    /// At most 4000 characters are kept.
    static func displayMath(_ line: String) -> String? {
        guard line.hasPrefix("$$"), line.hasSuffix("$$"), line.count > 4 else { return nil }
        let inner = line.dropFirst(2).dropLast(2).trimmingCharacters(in: .whitespaces)
        guard !inner.isEmpty, !inner.contains("$$") else { return nil }
        return String(inner.prefix(4_000))
    }

    static func numberedDisplayMath(_ line: String) -> (latex: String, number: String)? {
        guard line.hasPrefix("$$"),
              let tag = line.range(of: #"\$\$\s*\((\d+)\)$"#, options: .regularExpression) else { return nil }
        guard let latex = displayMath(String(line[..<tag.lowerBound]) + "$$") else { return nil }
        return (latex, String(line[tag].filter(\.isNumber)))
    }

    /// Before the abstract: lines of two to four capitalised words, footnote marks dropped.
    static func documentAuthors(lines: [String], title: String?) -> [String] {
        var authors: [String] = []
        for raw in lines.prefix(60) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            let lower = line.lowercased()
            if lower == "abstract" || lower.hasPrefix("abstract") || lower.hasPrefix("1 introduction") { break }
            if line.isEmpty || lower.hasPrefix("affiliation") || line == title || lower.contains("@") && !line.contains(" † ") {
                continue
            }
            // "Zhanhui Zhou † † thanks: …" → "Zhanhui Zhou".
            let head = line.split(whereSeparator: { "†*‡,;".contains($0) }).first.map(String.init) ?? line
            let words = head.trimmingCharacters(in: .whitespaces).split(separator: " ")
            guard (2...4).contains(words.count),
                  words.allSatisfy({ $0.first?.isUppercase == true && $0.dropFirst().allSatisfy { $0.isLetter || $0 == "-" || $0 == "." } })
            else { continue }
            let name = words.joined(separator: " ")
            if let title, title.contains(name) { continue }
            if !authors.contains(name) { authors.append(name) }
            if authors.count >= 30 { break }
        }
        return authors
    }

    /// Numbered ("3.1 Results"), Markdown, an appendix, or a known section name.
    public static func isHeading(_ line: String) -> Bool {
        guard line.count >= 3, line.count <= 90, !line.hasSuffix("."), !line.hasSuffix(","),
              line.first?.isLetter == true || line.first?.isNumber == true || line.hasPrefix("#") else { return false }
        if line.hasPrefix("#") { return true }
        let named = ["abstract", "introduction", "background", "related work", "method", "methods", "approach",
                     "results", "evaluation", "experiments", "discussion", "conclusion", "conclusions",
                     "limitations", "future work", "summary", "references", "bibliography", "acknowledgements",
                     "acknowledgments"]
        let lower = line.lowercased()
        if named.contains(lower) { return true }
        if line.range(of: #"^Appendix\s+[A-Z]\b"#, options: .regularExpression) != nil { return true }
        if line.range(of: #"^(\d+(\.\d+)*\.?|[IVX]+\.)\s+[A-Za-z][^\s]*"#, options: .regularExpression) != nil,
           line.split(separator: " ").count <= 10, line.first?.isNumber == true || line.first == "I" || line.first == "V" {
            // "3 dLLM Overview", "4.2 Training"; not "2 , 3" or "(1)".
            let afterNumber = line.drop { $0.isNumber || $0 == "." }.trimmingCharacters(in: .whitespaces)
            return afterNumber.first?.isLetter == true
        }
        return false
    }

    // MARK: Diffs

    /// By extension, for a code block.
    public static func language(of path: String) -> String {
        switch (path as NSString).pathExtension.lowercased() {
        case "swift": "swift"
        case "py": "python"
        case "ts", "tsx": "typescript"
        case "js", "jsx", "mjs": "javascript"
        case "go": "go"
        case "rs": "rust"
        case "rb": "ruby"
        case "java": "java"
        case "kt": "kotlin"
        case "c", "h": "c"
        case "cc", "cpp", "hpp", "mm": "cpp"
        case "m": "objectivec"
        case "md": "markdown"
        case "json": "json"
        case "yml", "yaml": "yaml"
        case "sh": "bash"
        case "sql": "sql"
        case "css": "css"
        case "html": "html"
        default: "text"
        }
    }

    /// Hunks are labelled `path:Lstart–Lend` on the new side.
    public static func diff(id: String, ref: String, title: String, diff: String, body: String?,
                            checks: (passed: Int, failed: Int, pending: Int)?, author: String? = nil) -> SourceRecordData {
        var units: [SourceUnit] = []
        var chunks: [SourceChunk] = []
        var path: String?
        var fileID: String?
        var hunk: (start: Int, count: Int, context: String, lines: [String], changed: [Int], offset: Int)?
        var newLine = 0
        var offset = 0
        var hunkCount = 0

        func closeHunk() {
            guard let held = hunk, let path, let fileID else { hunk = nil; return }
            hunkCount += 1
            let end = max(held.start, held.start + held.count - 1)
            let label = "\(path):L\(held.start)–L\(end)"
            let id = "hunk-\(hunkCount)"
            let body = held.lines.joined(separator: "\n")
            units.append(SourceUnit(id: id, kind: .hunk, label: label,
                                    title: held.context.isEmpty ? (path as NSString).lastPathComponent : held.context,
                                    parent: fileID, start: held.offset, end: held.offset + body.count, path: path,
                                    lineStart: held.start, lineEnd: end, changed: held.changed,
                                    lang: language(of: path), body: body))
            let text = "\(label) \(held.context)\n" + body
            if text.count <= 1_600 {
                chunks.append(SourceChunk(unit: id, text: text, offset: held.offset))
            } else {
                chunks += SourceRecord.chunk(text, unit: id, offset: held.offset, size: 1_200)
            }
            hunk = nil
        }

        for line in diff.components(separatedBy: "\n") {
            defer { offset += line.count + 1 }
            if line.hasPrefix("diff --git ") {
                closeHunk()
                let parts = line.split(separator: " ")
                let bPath = parts.last.map { String($0) } ?? ""
                let cleaned = bPath.hasPrefix("b/") ? String(bPath.dropFirst(2)) : bPath
                path = cleaned
                let id = "file-\(units.filter { $0.kind == .file }.count + 1)"
                fileID = id
                units.append(SourceUnit(id: id, kind: .file, label: cleaned, title: (cleaned as NSString).lastPathComponent,
                                        start: offset, end: offset, path: cleaned, lang: language(of: cleaned)))
                continue
            }
            if line.hasPrefix("+++ ") {
                let named = String(line.dropFirst(4))
                if named != "/dev/null" {
                    let cleaned = named.hasPrefix("b/") ? String(named.dropFirst(2)) : named
                    if path == nil {
                        path = cleaned
                        let id = "file-\(units.filter { $0.kind == .file }.count + 1)"
                        fileID = id
                        units.append(SourceUnit(id: id, kind: .file, label: cleaned,
                                                title: (cleaned as NSString).lastPathComponent, start: offset, end: offset,
                                                path: cleaned, lang: language(of: cleaned)))
                    }
                }
                continue
            }
            if line.hasPrefix("--- ") || line.hasPrefix("index ") || line.hasPrefix("new file") || line.hasPrefix("deleted file") {
                continue
            }
            if line.hasPrefix("@@") {
                closeHunk()
                var start = 1
                var count = 1
                var context = ""
                if let plus = line.range(of: #"\+(\d+)(?:,(\d+))?"#, options: .regularExpression) {
                    let spec = line[plus].dropFirst().split(separator: ",")
                    start = Int(spec.first ?? "1") ?? 1
                    count = spec.count > 1 ? Int(spec[1]) ?? 1 : 1
                }
                if let close = line.range(of: "@@", options: .backwards), close.lowerBound > line.startIndex {
                    context = String(line[close.upperBound...]).trimmingCharacters(in: .whitespaces)
                }
                newLine = start
                hunk = (start, count, context, [], [], offset)
                continue
            }
            guard hunk != nil else { continue }
            hunk?.lines.append(line)
            if line.hasPrefix("+") {
                hunk?.changed.append(newLine)
                newLine += 1
            } else if line.hasPrefix("-") {
            } else if !line.hasPrefix("\\") {
                newLine += 1
            }
        }
        closeHunk()
        for index in units.indices where units[index].kind == .file {
            let own = units.filter { $0.parent == units[index].id }
            if let last = own.last { units[index].end = last.end }
        }
        units += verificationUnits(body: body, checks: checks)
        for unit in units where unit.kind == .verified || unit.kind == .notVerified {
            chunks.append(SourceChunk(unit: unit.id, text: "\(unit.label): \(unit.caption ?? unit.title)", offset: 0))
        }
        if let body, !body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let id = "pr-body"
            units.append(SourceUnit(id: id, kind: .section, label: "PR body", title: "The pull request's description",
                                    caption: String(body.prefix(400))))
            chunks += SourceRecord.chunk(body, unit: id, offset: 0)
        }
        return SourceRecordData(id: id, kind: .diff, title: title, authors: author.map { [$0] } ?? [], ref: ref,
                                units: units, chunks: chunks)
    }

    /// The body's verification section items and CI checks. With neither, a `not_verified` unit says so.
    public static func verificationUnits(body: String?, checks: (passed: Int, failed: Int, pending: Int)?) -> [SourceUnit] {
        var units: [SourceUnit] = []
        let label = "PR body: Verification"
        var items: [(String, Bool)] = []
        var inSection = false
        var sectionSaysNot = false
        for raw in (body ?? "").components(separatedBy: "\n") {
            let line = raw.trimmingCharacters(in: .whitespaces)
            let lower = line.lowercased()
            let headingText = lower.trimmingCharacters(in: CharacterSet(charactersIn: "#*_: "))
            let isHeadingLine = line.hasPrefix("#") || (line.hasPrefix("**") && line.hasSuffix("**"))
                || (line.hasSuffix(":") && line.count < 50 && !line.hasPrefix("-") && !line.hasPrefix("*"))
            if isHeadingLine {
                let words = ["verif", "test plan", "testing", "tested", "how to test", "validation", "checks", "qa"]
                inSection = words.contains { headingText.contains($0) }
                sectionSaysNot = inSection && ["not verified", "not tested", "untested", "not run", "unverified"]
                    .contains { headingText.contains($0) }
                continue
            }
            guard inSection, !line.isEmpty else { continue }
            var text = line
            for prefix in ["- [x] ", "- [X] ", "* [x] ", "- [ ] ", "* [ ] ", "- ", "* ", "+ "] where text.hasPrefix(prefix) {
                text = String(text.dropFirst(prefix.count))
                break
            }
            let unchecked = line.hasPrefix("- [ ]") || line.hasPrefix("* [ ]")
            let negative = ["not verified", "not tested", "untested", "not run", "didn't", "did not", "todo", "tbd",
                            "unverified", "not yet", "never run", "no test"].contains { lower.contains($0) }
            items.append((String(text.prefix(300)), !(unchecked || negative || sectionSaysNot)))
        }
        for (offset, item) in items.prefix(20).enumerated() {
            units.append(SourceUnit(id: (item.1 ? "verified-" : "not-verified-") + "\(offset + 1)",
                                    kind: item.1 ? .verified : .notVerified, label: label, title: item.0, caption: item.0))
        }
        if items.isEmpty {
            units.append(SourceUnit(id: "not-verified-body", kind: .notVerified, label: label,
                                    title: "The pull request's description has no verification or testing section.",
                                    caption: "The pull request's description has no verification or testing section."))
        }
        let ciLabel = "CI: checks"
        if let checks {
            let line = "\(checks.passed) passed, \(checks.failed) failed, \(checks.pending) pending"
            if checks.failed == 0, checks.pending == 0, checks.passed > 0 {
                units.append(SourceUnit(id: "verified-ci", kind: .verified, label: ciLabel, title: "CI checks: " + line,
                                        caption: "CI checks: " + line))
            } else {
                units.append(SourceUnit(id: "not-verified-ci", kind: .notVerified, label: ciLabel,
                                        title: "CI checks: " + line,
                                        caption: checks.passed + checks.failed + checks.pending == 0
                                            ? "No CI checks ran on this pull request." : "CI checks: " + line))
            }
        } else {
            units.append(SourceUnit(id: "not-verified-ci", kind: .notVerified, label: ciLabel,
                                    title: "No CI check results were read for this pull request.",
                                    caption: "No CI check results were read for this pull request."))
        }
        return units
    }
}
