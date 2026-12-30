import AppKit
import SwiftUI
import TerminalDeckNativeCore

struct NativeChatMarkdown: View {
    let text: String
    var streaming = false

    var body: some View {
        NativeChatBlocks(blocks: ChatMarkdown.parse(text, streaming: streaming))
            .textSelection(.enabled)
    }

    /// Inline markdown, with links made inert (dotted, not clickable) and code in a tint.
    static func inline(_ source: String) -> AttributedString {
        let prepared = ChatMarkdown.inlineSource(source)
        let options = AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace,
                                                              failurePolicy: .returnPartiallyParsedIfPossible)
        guard var out = try? AttributedString(markdown: prepared, options: options) else { return AttributedString(source) }
        var links: [Range<AttributedString.Index>] = []
        var codes: [Range<AttributedString.Index>] = []
        for run in out.runs {
            if run.link != nil { links.append(run.range) }
            if run.inlinePresentationIntent?.contains(.code) == true { codes.append(run.range) }
        }
        for range in links {
            if let url = out[range].link, !["https", "http", "mailto"].contains(url.scheme?.lowercased() ?? "") { out[range].link = nil }
        }
        for range in codes {
            out[range].font = .system(size: bodyFont.pointSize * 0.86, design: .monospaced)
            out[range].backgroundColor = Color.secondary.opacity(0.14)
        }
        return out
    }
}

// MARK: - A line with links in it: their addresses as tooltips

extension NativeChatMarkdown {
    static var bodyFont: NSFont { .systemFont(ofSize: 14) }
    static var bodyType: Font { .system(size: bodyFont.pointSize) }
    static var headlineFont: NSFont { NSFont.systemFont(ofSize: 15, weight: .semibold) }
    static var subheadlineFont: NSFont {
        NSFontManager.shared.convert(NSFont.systemFont(ofSize: 14), toHaveTrait: .boldFontMask)
    }
    static func calloutFont(bold: Bool) -> NSFont {
        let font = bodyFont
        return bold ? NSFontManager.shared.convert(font, toHaveTrait: .boldFontMask) : font
    }

    /// The same inline markdown for a text view, when it has a link: the link
    /// inert and dotted, with its address as the run's tooltip (`.cv-link`'s
    /// `title`). Nil when there is no link, and SwiftUI's Text draws it.
    static func rich(_ source: String, font: NSFont) -> NSAttributedString? {
        let prepared = ChatMarkdown.inlineSource(source)
        guard prepared.contains("](") || prepared.contains("<http") else { return nil }
        let options = AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace,
                                                              failurePolicy: .returnPartiallyParsedIfPossible)
        guard let parsed = try? AttributedString(markdown: prepared, options: options),
              parsed.runs.contains(where: { $0.link != nil }) else { return nil }
        let out = NSMutableAttributedString()
        let style = NSMutableParagraphStyle()
        style.lineSpacing = 3
        let manager = NSFontManager.shared
        for run in parsed.runs {
            let piece = String(parsed[run.range].characters)
            var attributes: [NSAttributedString.Key: Any] = [.foregroundColor: NSColor.labelColor, .paragraphStyle: style]
            var runFont = font
            let intent = run.inlinePresentationIntent ?? []
            if intent.contains(.code) {
                runFont = NSFont.monospacedSystemFont(ofSize: font.pointSize * 0.86, weight: .regular)
                attributes[.backgroundColor] = NSColor.secondaryLabelColor.withAlphaComponent(0.14)
            }
            if intent.contains(.stronglyEmphasized) { runFont = manager.convert(runFont, toHaveTrait: .boldFontMask) }
            if intent.contains(.emphasized) { runFont = manager.convert(runFont, toHaveTrait: .italicFontMask) }
            if intent.contains(.strikethrough) { attributes[.strikethroughStyle] = NSUnderlineStyle.single.rawValue }
            if let link = run.link {
                attributes[.toolTip] = link.absoluteString
                if ["https", "http", "mailto"].contains(link.scheme?.lowercased() ?? "") { attributes[.link] = link }
                attributes[.foregroundColor] = NSColor.linkColor
            }
            attributes[.font] = runFont
            out.append(NSAttributedString(string: piece, attributes: attributes))
        }
        return out
    }
}

/// Inline markdown: SwiftUI's Text, or — when there is a link — a text view that
/// can show each link's address on hover.
private struct NativeChatInline: View {
    @Environment(\.nativeChatFindQuery) private var findQuery
    let source: String
    let font: Font
    let nsFont: NSFont
    /// The grey "Header:" in front of a table value.
    var lead = ""

    var body: some View {
        if source.contains("$"), source.filter({ $0 == "$" }).count >= 2 {
            if lead.isEmpty {
                NativeChatSealedWeb(source: source, kind: "math-inline")
            } else {
                VStack(alignment: .leading, spacing: 0) {
                    Text(NativeChatFindText.highlight(leadText, query: findQuery)).font(font)
                    NativeChatSealedWeb(source: source, kind: "math-inline")
                }
            }
        } else if let rich = NativeChatMarkdown.rich(source, font: nsFont) {
            NativeChatLinkText(text: NativeChatFindText.highlight(led(rich), query: findQuery))
        } else {
            Text(NativeChatFindText.highlight(leadText + NativeChatMarkdown.inline(source), query: findQuery)).font(font)
        }
    }
    private var leadWords: String {
        guard !lead.isEmpty else { return "" }
        let words = String(NativeChatMarkdown.inline(lead).characters)
        return words.hasSuffix(":") ? words + " " : words + ": "
    }
    private var leadText: AttributedString {
        var text = AttributedString(leadWords)
        text.foregroundColor = .secondary
        return text
    }
    private func led(_ rich: NSAttributedString) -> NSAttributedString {
        guard !lead.isEmpty, rich.length > 0 else { return rich }
        let out = NSMutableAttributedString(string: leadWords, attributes: [.font: nsFont, .foregroundColor: NSColor.secondaryLabelColor])
        if let style = rich.attribute(.paragraphStyle, at: 0, effectiveRange: nil) {
            out.addAttribute(.paragraphStyle, value: style, range: NSRange(location: 0, length: out.length))
        }
        out.append(rich)
        return out
    }
}

private struct NativeChatLinkText: NSViewRepresentable {
    let text: NSAttributedString

    func makeNSView(context: Context) -> NSTextView {
        let view = NSTextView(usingTextLayoutManager: false)
        view.isEditable = false
        view.isSelectable = true
        view.drawsBackground = false
        view.isRichText = true
        view.textContainerInset = .zero
        view.textContainer?.lineFragmentPadding = 0
        view.textContainer?.widthTracksTextView = true
        view.isVerticallyResizable = false
        view.isHorizontallyResizable = false
        view.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return view
    }

    func updateNSView(_ view: NSTextView, context: Context) {
        if view.textStorage?.isEqual(to: text) != true { view.textStorage?.setAttributedString(text) }
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView view: NSTextView, context: Context) -> CGSize? {
        guard let container = view.textContainer, let layout = view.layoutManager else { return nil }
        let width = proposal.width.map { $0.isFinite ? $0 : 10_000 } ?? 10_000
        container.containerSize = NSSize(width: width, height: .greatestFiniteMagnitude)
        layout.ensureLayout(for: container)
        let used = layout.usedRect(for: container)
        return CGSize(width: proposal.width?.isFinite == true ? width : ceil(used.width), height: ceil(used.height))
    }
}

private struct NativeChatBlocks: View {
    let blocks: [ChatBlock]

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach(Array(blocks.enumerated()), id: \.offset) { _, block in
                NativeChatBlockView(block: block)
            }
        }.font(NativeChatMarkdown.bodyType)
    }
}

private struct NativeChatBlockView: View {
    let block: ChatBlock

    var body: some View {
        switch block {
        case .paragraph(let text):
            NativeChatInline(source: text, font: NativeChatMarkdown.bodyType, nsFont: NativeChatMarkdown.bodyFont)
                .lineSpacing(3)
                .fixedSize(horizontal: false, vertical: true)
        case .heading(let level, let text):
            NativeChatInline(source: text, font: .system(size: level <= 2 ? 15 : 14, weight: .semibold),
                             nsFont: level <= 2 ? NativeChatMarkdown.headlineFont : NativeChatMarkdown.subheadlineFont)
                .padding(.top, 4)
        case .code(let language, let text):
            NativeChatCode(label: ChatMarkdown.codeLabel(language: language, text: text), text: text)
        case .list(let ordered, let start, let items):
            VStack(alignment: .leading, spacing: 4) {
                ForEach(Array(items.enumerated()), id: \.offset) { index, item in
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Text(ordered ? "\(start + index)." : "•")
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                            .frame(minWidth: 14, alignment: .trailing)
                        NativeChatBlocks(blocks: item)
                    }
                }
            }
            .padding(.leading, 4)
        case .task(let checked, let inner):
            HStack(alignment: .top, spacing: DeckTokens.Spacing.s8) {
                Image(systemName: checked ? "checkmark.square" : "square").foregroundStyle(.secondary)
                    .accessibilityLabel(checked ? "Completed" : "Not completed")
                NativeChatBlocks(blocks: inner)
            }
        case .image(let source, let alt):
            NativeChatMarkdownImage(source: source, alt: alt)
        case .visual(let kind, let source):
            NativeChatSealedWeb(source: source, kind: kind)
        case .math(let source):
            NativeChatSealedWeb(source: source, kind: "math")
        case .quote(let inner):
            HStack(alignment: .top, spacing: 10) {
                RoundedRectangle(cornerRadius: 1.5).fill(.quaternary).frame(width: 3)
                NativeChatBlocks(blocks: inner).foregroundStyle(.secondary)
            }
            .fixedSize(horizontal: false, vertical: true)
        case .rule:
            Divider().padding(.vertical, 4)
        case .table(let header, let rows):
            NativeChatTable(header: header, rows: rows)
        }
    }
}

/// Code is immediately readable, with a separate copy action and local scrolling.
private struct NativeChatCode: View {
    @Environment(\.nativeChatFindQuery) private var findQuery
    let label: String
    let text: String
    @State private var copied = false
    var body: some View {
        VStack(alignment: .leading, spacing: DeckTokens.Spacing.s8) {
            HStack {
                Text(label).font(.caption.monospaced()).foregroundStyle(.secondary)
                Spacer()
                Button(copied ? "Copied" : "Copy", systemImage: copied ? "checkmark" : "doc.on.doc") {
                    NSPasteboard.general.clearContents(); NSPasteboard.general.setString(text, forType: .string)
                    copied = true
                }.buttonStyle(.plain).font(.caption)
            }
            // 6 Nov: the code's own line height and the card's one bottom margin inside the scroll area (scrolled code
            // keeps it), so no empty band grows under the last line (it was 18 pt a line plus 8 pt).
            ScrollView([.horizontal, .vertical]) {
                Text(NativeChatFindText.highlight(NativeChatSyntax.color(text), query: findQuery))
                    .font(.system(size: Self.fontSize, design: .monospaced))
                    .fixedSize(horizontal: true, vertical: true)
                    .padding(.bottom, DeckTokens.Spacing.s12)
            }.frame(height: min(320, CGFloat(text.components(separatedBy: "\n").count) * Self.lineHeight + DeckTokens.Spacing.s12))
        }
        .padding([.top, .horizontal], DeckTokens.Spacing.s12)
        .background(DeckTokens.taskCard, in: .rect(cornerRadius: DeckTokens.Metrics.cardRadius))
    }
    static let fontSize: CGFloat = NativeChatMarkdown.bodyFont.pointSize * 0.92
    static let lineHeight: CGFloat = NSLayoutManager().defaultLineHeight(for: .monospacedSystemFont(ofSize: fontSize, weight: .regular))
}

/// The table stands at the width of the text column: cells wrap, nothing is cut, nothing scrolls sideways (4 Nov).
struct NativeChatTable: View {
    let header: [String]
    let rows: [[String]]
    /// How many columns the chat has room for. A new table starts with the last answer, so it opens in its final form.
    @State private var fitting = NativeChatTable.lastFitting
    private static var lastFitting = ChatTableLayout.columnsThatFit(650)
    private var count: Int { max(header.count, rows.map(\.count).max() ?? 0) }
    private func cell(_ row: [String], _ index: Int) -> String { index < row.count ? row[index] : "" }

    /// Empty when the rows are drawn as blocks.
    static func columnWidths(header: [String], rows: [[String]], available: CGFloat) -> [CGFloat] {
        let measured = measure(header: header, rows: rows)
        return (ChatTableLayout.widths(natural: measured.natural, words: measured.words, available: Double(available)) ?? []).map { CGFloat($0) }
    }

    /// The drawn width of each column's widest cell and of its longest word, without the markdown signs.
    private static func measure(header: [String], rows: [[String]]) -> (natural: [Double], words: [Double]) {
        let count = max(header.count, rows.map(\.count).max() ?? 0)
        var natural = [Double](repeating: 0, count: count), words = natural
        for (line, row) in ([header] + rows).enumerated() {
            for (index, source) in row.enumerated() where !source.isEmpty {
                let text = drawn(source, font: NativeChatMarkdown.calloutFont(bold: line == 0))
                natural[index] = max(natural[index], ceil(text.size().width) + 2)
                let plain = text.string as NSString
                var start = 0
                while start < plain.length {
                    let space = plain.rangeOfCharacter(from: .whitespacesAndNewlines, range: NSRange(location: start, length: plain.length - start))
                    let end = space.location == NSNotFound ? plain.length : space.location
                    if end > start {
                        words[index] = max(words[index], ceil(text.attributedSubstring(from: NSRange(location: start, length: end - start)).size().width) + 2)
                    }
                    start = space.location == NSNotFound ? plain.length : NSMaxRange(space)
                }
            }
        }
        return (natural, words)
    }
    private static func drawn(_ source: String, font: NSFont) -> NSAttributedString {
        let parsed = NativeChatMarkdown.inline(source)
        let out = NSMutableAttributedString()
        for run in parsed.runs {
            let intent = run.inlinePresentationIntent ?? []
            var runFont = intent.contains(.code) ? NSFont.monospacedSystemFont(ofSize: font.pointSize * 0.86, weight: .regular) : font
            if intent.contains(.stronglyEmphasized) { runFont = NSFontManager.shared.convert(runFont, toHaveTrait: .boldFontMask) }
            out.append(NSAttributedString(string: String(parsed[run.range].characters), attributes: [.font: runFont]))
        }
        return out
    }

    var body: some View {
        Group {
            // One column always fits: it only wraps.
            if count > 1, count > fitting { blocks } else { table }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        // The outer width does not depend on the form drawn inside it, so this settles in one step.
        .onGeometryChange(for: Int.self) { ChatTableLayout.columnsThatFit(Double($0.size.width)) } action: { fits in
            guard fits > 0 else { return }
            Self.lastFitting = fits
            if fitting != fits { fitting = fits }
        }
    }

    private var table: some View {
        let measured = Self.measure(header: header, rows: rows)
        let columns = NativeChatTableRow(natural: measured.natural, words: measured.words)
        return VStack(alignment: .leading, spacing: DeckTokens.Spacing.s8) {
            tableRow(header, columns: columns, bold: true)
            ForEach(Array(rows.enumerated()), id: \.offset) { _, row in tableRow(row, columns: columns, bold: false) }
        }
    }
    private func tableRow(_ cells: [String], columns: NativeChatTableRow, bold: Bool) -> some View {
        columns {
            ForEach(0..<count, id: \.self) { index in line(cell(cells, index), bold: bold) }
        }
    }

    private var blocks: some View {
        VStack(alignment: .leading, spacing: DeckTokens.Spacing.s8) {
            ForEach(Array(ChatTableLayout.blocks(header: header, rows: rows).enumerated()), id: \.offset) { index, block in
                if index > 0 { Divider() }
                VStack(alignment: .leading, spacing: DeckTokens.Spacing.s4) {
                    if !block.title.isEmpty { line(block.title, bold: true) }
                    ForEach(Array(block.lines.enumerated()), id: \.offset) { _, item in
                        line(item.value, lead: item.header, bold: false)
                    }
                }
            }
        }
    }
    private func line(_ source: String, lead: String = "", bold: Bool) -> some View {
        NativeChatInline(source: source, font: bold ? NativeChatMarkdown.bodyType.weight(.semibold) : NativeChatMarkdown.bodyType,
                         nsFont: NativeChatMarkdown.calloutFont(bold: bold), lead: lead)
            .fixedSize(horizontal: false, vertical: true)
    }
}

/// One table row. It works its columns out from the width it is offered, so it is right in its first frame.
private struct NativeChatTableRow: Layout {
    let natural: [Double]
    let words: [Double]

    private func widths(_ available: CGFloat) -> [CGFloat] {
        if let widths = ChatTableLayout.widths(natural: natural, words: words, available: Double(available)) { return widths.map { CGFloat($0) } }
        let count = CGFloat(max(1, natural.count))
        return natural.map { _ in max(1, (available - (count - 1) * CGFloat(ChatTableLayout.gap)) / count) }
    }
    private func width(_ proposal: ProposedViewSize) -> CGFloat {
        if let width = proposal.width, width.isFinite { return max(0, width) }
        return CGFloat(natural.reduce(0) { $0 + max($1, ChatTableLayout.minimumColumn) } + Double(max(0, natural.count - 1)) * ChatTableLayout.gap)
    }
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = width(proposal)
        guard width >= 1 else { return .zero }
        let height = zip(subviews, widths(width)).map { $0.sizeThatFits(ProposedViewSize(width: $1, height: nil)).height }.max() ?? 0
        return CGSize(width: width, height: height)
    }
    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = bounds.minX
        for (view, width) in zip(subviews, widths(bounds.width)) {
            view.place(at: CGPoint(x: x, y: bounds.minY), anchor: .topLeading, proposal: ProposedViewSize(width: width, height: nil))
            x += width + CGFloat(ChatTableLayout.gap)
        }
    }
}

private enum NativeChatSyntax {
    static func color(_ text: String) -> AttributedString {
        var result = AttributedString(text)
        let patterns: [(String, Color)] = [
            (#"\b(?:let|var|func|class|struct|enum|import|return|if|else|for|while|in|public|private|static|async|await|throw|try|const|function|def|from|true|false|null|nil)\b"#, .purple),
            (#"\b[0-9]+(?:\.[0-9]+)?\b"#, .orange),
            (#""(?:[^"\\]|\\.)*"|'(?:[^'\\]|\\.)*'"#, .green),
            (#"(?m)//[^\n]*|#[^\n]*"#, .secondary)
        ]
        for (pattern, color) in patterns {
            guard let regex = try? NSRegularExpression(pattern: pattern) else { continue }
            for match in regex.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
                guard let range = Range(match.range, in: text), let converted = Range(range, in: result) else { continue }
                result[converted].foregroundColor = color
            }
        }
        return result
    }
}
