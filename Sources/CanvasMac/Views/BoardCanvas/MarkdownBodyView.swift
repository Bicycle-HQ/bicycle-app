import SwiftUI

/// The one Markdown renderer for islands and the chat.
struct MarkdownBodyView: View {
    let markdown: String

    var body: some View {
        VStack(alignment: .leading, spacing: Space.xs) {
            ForEach(Array(Self.blocks(markdown).enumerated()), id: \.offset) { _, block in
                view(block)
            }
        }
        .textSelection(.enabled)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    enum Block: Equatable {
        case heading(level: Int, text: String)
        case paragraph(String)
        case bullet(indent: Int, marker: String, text: String)
        case quote(String)
        case code(String)
        case rule
        case table(header: [String], rows: [[String]])
    }

    @ViewBuilder
    private func view(_ block: Block) -> some View {
        switch block {
        case let .heading(level, text):
            Self.inline(text)
                .font(level <= 2 ? Typography.label : Typography.prose)
                .fontWeight(.semibold)
                .padding(.top, Space.xs)
        case let .paragraph(text):
            Self.inline(text).font(Typography.prose)
        case let .bullet(indent, marker, text):
            HStack(alignment: .firstTextBaseline, spacing: Space.xs) {
                Text(marker).foregroundStyle(.secondary)
                Self.inline(text)
            }
            .font(Typography.prose)
            .padding(.leading, CGFloat(indent) * 14)
        case let .quote(text):
            Self.inline(text)
                .font(Typography.prose)
                .foregroundStyle(.secondary)
                .padding(.leading, Space.sm)
                .overlay(alignment: .leading) {
                    Rectangle().fill(.secondary.opacity(0.4)).frame(width: 2)
                }
        case let .code(text):
            Text(text)
                .font(.system(.callout, design: .monospaced))
                .padding(Space.xs)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(.secondary.opacity(0.12), in: RoundedRectangle(cornerRadius: 6))
        case .rule:
            Divider()
        case let .table(header, rows):
            Grid(alignment: .leading, horizontalSpacing: Space.md, verticalSpacing: Space.xs) {
                GridRow {
                    ForEach(header.indices, id: \.self) { Self.inline(header[$0]).fontWeight(.semibold) }
                }
                Divider()
                ForEach(rows.indices, id: \.self) { row in
                    GridRow {
                        ForEach(header.indices, id: \.self) { column in
                            Self.inline(column < rows[row].count ? rows[row][column] : "")
                        }
                    }
                }
            }
            .font(Typography.prose)
            .padding(.vertical, Space.xs)
        }
    }

    static func inline(_ text: String) -> Text {
        let options = AttributedString.MarkdownParsingOptions(
            interpretedSyntax: .inlineOnlyPreservingWhitespace)
        guard var attributed = try? AttributedString(markdown: text, options: options) else { return Text(text) }
        linkBareURLs(&attributed)
        return Text(attributed)
    }

    private static let linkDetector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue)

    /// Only written-out web addresses: the detector would also link file names such as README.md.
    static func linkBareURLs(_ attributed: inout AttributedString) {
        let plain = String(attributed.characters)
        guard let linkDetector, plain.contains("http") else { return }
        for match in linkDetector.matches(in: plain, range: NSRange(plain.startIndex..., in: plain)) {
            guard let url = match.url, ["http", "https"].contains(url.scheme?.lowercased() ?? ""),
                  let range = Range(match.range, in: plain), plain[range].lowercased().hasPrefix("http"),
                  let found = attributed.range(of: plain[range]), attributed[found].link == nil else { continue }
            attributed[found].link = url
        }
    }

    /// A GitHub table row's cells, without the outer pipes.
    static func cells(_ row: String) -> [String] {
        var body = Substring(row.trimmingCharacters(in: .whitespaces))
        if body.hasPrefix("|") { body = body.dropFirst() }
        if body.hasSuffix("|") { body = body.dropLast() }
        return body.split(separator: "|", omittingEmptySubsequences: false)
            .map { $0.trimmingCharacters(in: .whitespaces) }
    }

    static func isTableSeparator(_ row: String) -> Bool {
        let cells = cells(row)
        return !cells.isEmpty && cells.allSatisfy { cell in
            let dashes = cell.trimmingCharacters(in: CharacterSet(charactersIn: ":"))
            return !dashes.isEmpty && dashes.allSatisfy { $0 == "-" }
        }
    }

    static func blocks(_ markdown: String) -> [Block] {
        var blocks: [Block] = []
        var paragraph: [String] = []
        var code: [String]? = nil
        var table: [String] = []

        // Pipe lines without a separator row under the first are ordinary text.
        func flush() {
            if table.count >= 2, isTableSeparator(table[1]) {
                blocks.append(.table(header: cells(table[0]), rows: table.dropFirst(2).map { cells($0) }))
            } else {
                paragraph += table
            }
            table = []
            if !paragraph.isEmpty {
                blocks.append(.paragraph(paragraph.joined(separator: " ")))
                paragraph = []
            }
        }

        for raw in markdown.replacingOccurrences(of: "\r\n", with: "\n")
            .components(separatedBy: "\n") {
            let trimmed = raw.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("```") {
                if let lines = code {
                    blocks.append(.code(lines.joined(separator: "\n")))
                    code = nil
                } else {
                    flush()
                    code = []
                }
                continue
            }
            if code != nil { code?.append(raw); continue }
            if trimmed.isEmpty { flush(); continue }
            if trimmed.hasPrefix("|") {
                if table.isEmpty { flush() }
                table.append(trimmed)
                continue
            }
            if !table.isEmpty { flush() }

            let indent = (raw.prefix { $0 == " " }.count) / 2
            if let hashes = trimmed.firstIndex(where: { $0 != "#" }),
               trimmed.hasPrefix("#"),
               trimmed[hashes] == " " {
                flush()
                let level = trimmed.distance(from: trimmed.startIndex, to: hashes)
                blocks.append(.heading(level: level,
                                       text: String(trimmed[hashes...]).trimmingCharacters(in: .whitespaces)))
            } else if ["---", "***", "___"].contains(trimmed) {
                flush(); blocks.append(.rule)
            } else if let rest = strip(trimmed, prefixes: ["- [ ] ", "* [ ] "]) {
                flush(); blocks.append(.bullet(indent: indent, marker: "☐", text: rest))
            } else if let rest = strip(trimmed, prefixes: ["- [x] ", "- [X] ", "* [x] "]) {
                flush(); blocks.append(.bullet(indent: indent, marker: "☑", text: rest))
            } else if let rest = strip(trimmed, prefixes: ["- ", "* ", "+ "]) {
                flush(); blocks.append(.bullet(indent: indent, marker: "•", text: rest))
            } else if let dot = trimmed.firstIndex(where: { !$0.isNumber }),
                      dot != trimmed.startIndex,
                      trimmed[dot...].hasPrefix(". ") {
                flush()
                blocks.append(.bullet(indent: indent,
                                      marker: String(trimmed[..<dot]) + ".",
                                      text: String(trimmed[trimmed.index(dot, offsetBy: 2)...])))
            } else if let rest = strip(trimmed, prefixes: ["> ", ">"]) {
                flush(); blocks.append(.quote(rest))
            } else {
                paragraph.append(trimmed)
            }
        }
        if let lines = code { blocks.append(.code(lines.joined(separator: "\n"))) }
        flush()
        return blocks
    }

    private static func strip(_ s: String, prefixes: [String]) -> String? {
        for p in prefixes where s.hasPrefix(p) { return String(s.dropFirst(p.count)) }
        return nil
    }
}
