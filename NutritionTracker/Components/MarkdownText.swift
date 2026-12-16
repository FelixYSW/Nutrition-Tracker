import SwiftUI

/// Renders the Markdown an LLM replies with - bold, italics, code, links,
/// headings, bullet and numbered lists - instead of showing the raw symbols.
///
/// SwiftUI's `Text` only formats Markdown in string literals, and
/// `AttributedString(markdown:)` with full syntax drops line breaks between
/// paragraphs and list items when displayed. So the text is split into lines
/// here, each line's block type (heading, bullet, number, paragraph) is laid
/// out explicitly, and only the inline styling is left to Foundation.
struct MarkdownText: View {
    let source: String

    init(_ source: String) {
        self.source = source
    }

    var body: some View {
        let blocks = Self.blocks(from: source)
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(blocks.enumerated()), id: \.offset) { index, block in
                view(for: block)
                    .padding(.top, index == 0 ? 0 : Self.gap(before: block, after: blocks[index - 1]))
            }
        }
        .lineSpacing(3)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private func view(for block: Block) -> some View {
        switch block {
        case .heading(let text):
            Text(Self.inline(text))
                .fontWeight(.semibold)
        case .bullet(let text, let level):
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(level == 0 ? "\u{2022}" : "\u{25E6}")
                    .foregroundStyle(.secondary)
                Text(Self.inline(text))
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.leading, CGFloat(level) * 14)
        case .numbered(let marker, let text):
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(marker)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                Text(Self.inline(text))
                    .fixedSize(horizontal: false, vertical: true)
            }
        case .table(let headers, let rows):
            tableView(headers: headers, rows: rows)
        case .paragraph(let text):
            Text(Self.inline(text))
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func tableView(headers: [String], rows: [[String]]) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 6) {
                GridRow {
                    ForEach(Array(headers.enumerated()), id: \.offset) { _, cell in
                        Text(Self.inline(cell))
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                    }
                }
                Divider()
                ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
                    GridRow {
                        ForEach(0..<headers.count, id: \.self) { col in
                            Text(Self.inline(col < row.count ? row[col] : ""))
                                .font(.footnote)
                                .monospacedDigit()
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
            }
            .padding(10)
        }
        .background(AppTheme.subtleFill, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    /// Room between blocks: a clear break around headings and between a
    /// paragraph and a list, a smaller one between items of the same list.
    static func gap(before block: Block, after previous: Block) -> CGFloat {
        switch (previous, block) {
        case (_, .heading): 16
        case (.heading, _): 6
        case (.bullet, .bullet), (.numbered, .numbered): 8
        // A place's dishes sit close under it.
        case (.numbered, .bullet): 6
        default: 12
        }
    }

    // MARK: Parsing

    enum Block: Equatable {
        case heading(String)
        case bullet(String, level: Int)
        case numbered(marker: String, text: String)
        case table(headers: [String], rows: [[String]])
        case paragraph(String)
    }

    /// Splits the reply into display blocks. Blank lines just separate blocks;
    /// consecutive plain lines stay separate lines, as the model wrote them.
    static func blocks(from source: String) -> [Block] {
        // Bullets straight after a numbered item belong to it (dishes under
        // a place), so they sit indented under it however they were written.
        var underNumbered = false
        return parsedBlocks(from: source).map { block in
            switch block {
            case .numbered:
                underNumbered = true
                return block
            case .bullet(let text, let level):
                return underNumbered ? .bullet(text, level: max(level, 1)) : block
            case .heading, .table:
                underNumbered = false
                return block
            case .paragraph:
                // A line under the place (why it fits) keeps its dishes with it.
                return block
            }
        }
    }

    private static func parsedBlocks(from source: String) -> [Block] {
        let lines = source.components(separatedBy: .newlines)
        var blocks: [Block] = []
        var index = 0

        while index < lines.count {
            let rawLine = lines[index]
            let indent = rawLine.prefix { $0 == " " || $0 == "\t" }.count
            let line = rawLine.trimmingCharacters(in: .whitespaces)

            if line.isEmpty || line == "---" || line == "***" {
                index += 1
                continue
            }

            // Markdown pipe table: header row followed by a "---" divider row.
            if index + 1 < lines.count,
               let headers = tableCells(from: line),
               isTableSeparator(lines[index + 1].trimmingCharacters(in: .whitespaces),
                                columnCount: headers.count) {
                var rows: [[String]] = []
                index += 2
                while index < lines.count {
                    let rowLine = lines[index].trimmingCharacters(in: .whitespaces)
                    guard !rowLine.isEmpty, let cells = tableCells(from: rowLine) else { break }
                    rows.append(cells)
                    index += 1
                }
                blocks.append(.table(headers: headers, rows: rows))
                continue
            }

            if line.hasPrefix("#") {
                let text = line.drop { $0 == "#" }.trimmingCharacters(in: .whitespaces)
                if !text.isEmpty { blocks.append(.heading(text)) }
                index += 1
                continue
            }
            if let bullet = parseBullet(line, indent: indent) {
                blocks.append(bullet)
                index += 1
                continue
            }
            // "1. item" or "1) item"
            let digits = line.prefix { $0.isNumber }
            if !digits.isEmpty, digits.count <= 3 {
                let rest = line.dropFirst(digits.count)
                if rest.hasPrefix(". ") || rest.hasPrefix(") ") {
                    blocks.append(.numbered(marker: "\(digits).", text: String(rest.dropFirst(2))))
                    index += 1
                    continue
                }
            }
            blocks.append(.paragraph(line))
            index += 1
        }
        return blocks
    }

    private static func parseBullet(_ line: String, indent: Int) -> Block? {
        for marker in ["- ", "* ", "\u{2022} ", "+ "] where line.hasPrefix(marker) {
            return .bullet(String(line.dropFirst(marker.count)), level: indent >= 2 ? 1 : 0)
        }
        return nil
    }

    private static func tableCells(from line: String) -> [String]? {
        guard line.contains("|") else { return nil }
        var trimmed = line
        if trimmed.hasPrefix("|") { trimmed.removeFirst() }
        if trimmed.hasSuffix("|") { trimmed.removeLast() }
        let cells = trimmed.split(separator: "|", omittingEmptySubsequences: false)
            .map { $0.trimmingCharacters(in: .whitespaces) }
        return cells.count >= 2 ? cells : nil
    }

    private static func isTableSeparator(_ line: String, columnCount: Int) -> Bool {
        guard let cells = tableCells(from: line), cells.count == columnCount else { return false }
        return cells.allSatisfy { cell in
            let stripped = cell.replacingOccurrences(of: ":", with: "")
                .replacingOccurrences(of: "-", with: "")
                .trimmingCharacters(in: .whitespaces)
            return stripped.isEmpty && cell.contains("-")
        }
    }

    /// Bold, italics, inline code and links within one line. Falls back to the
    /// plain text if the line isn't valid Markdown, so nothing is ever lost.
    static func inline(_ text: String) -> AttributedString {
        let options = AttributedString.MarkdownParsingOptions(
            interpretedSyntax: .inlineOnlyPreservingWhitespace,
            failurePolicy: .returnPartiallyParsedIfPossible)
        return (try? AttributedString(markdown: text, options: options)) ?? AttributedString(text)
    }
}

#Preview {
    MarkdownText("""
    **Best fit:** 2 sticks of satay and a *small* bowl of fried rice.

    ## Why
    - About **450 kcal**, 25 g protein
    - Leaves ~200 kcal for dinner
    1. Order the satay
    2. Share the rice
    """)
    .padding()
}
