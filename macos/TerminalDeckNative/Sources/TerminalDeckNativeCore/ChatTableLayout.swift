import Foundation

/// A chat table always stands at the width of the text column: short columns keep their natural width, long ones
/// share the rest and wrap. Too many columns for that: every row becomes a block. Nothing scrolls sideways.
public enum ChatTableLayout {
    public static let gap = 16.0
    public static let minimumColumn = 72.0

    /// How many columns fit side by side, none narrower than the minimum.
    public static func columnsThatFit(_ available: Double) -> Int {
        guard available.isFinite, available > 0 else { return 0 }
        return Int((available + gap) / (minimumColumn + gap))
    }

    /// `natural`: each column's widest cell on one line. `words`: its longest unbroken word.
    /// The widths and the gaps together are exactly `available`. Nil: draw the rows as blocks.
    public static func widths(natural: [Double], words: [Double], available: Double) -> [Double]? {
        let count = natural.count
        guard count > 0, words.count == count, count <= columnsThatFit(available) else { return nil }
        let content = available - Double(count - 1) * gap
        let base = [Double](repeating: minimumColumn, count: count)
        // First every column gets its longest word (a very long path may break inside), then its whole text.
        let whole = fill(base, to: zip(natural, words).map { min($0, $1, content * 0.4) }, total: content)
        let widths = fill(whole, to: natural, total: content)
        let left = content - widths.reduce(0, +)
        guard left > 0 else { return widths }
        let sum = widths.reduce(0, +)
        return widths.map { $0 + left * $0 / sum }
    }

    /// Shares `total` by the weight of the text (its square root, so one long column does not starve the others),
    /// each column between its lower width and its target.
    private static func fill(_ lower: [Double], to targets: [Double], total: Double) -> [Double] {
        let upper = zip(lower, targets).map { max($0, $1) }
        guard upper.reduce(0, +) > total else { return upper }
        func widths(_ scale: Double) -> [Double] {
            lower.indices.map { min(upper[$0], max(lower[$0], scale * upper[$0].squareRoot())) }
        }
        var low = 0.0, high = (upper.max() ?? 0).squareRoot()
        for _ in 0..<60 {
            let middle = (low + high) / 2
            if widths(middle).reduce(0, +) > total { high = middle } else { low = middle }
        }
        return widths(low)
    }

    public struct Block: Equatable, Sendable {
        public struct Line: Equatable, Sendable {
            public let header: String
            public let value: String
        }
        public let title: String
        public let lines: [Line]
    }

    /// Every row as its first cell and "Header: value" lines. A row longer than the header keeps its extra cells.
    public static func blocks(header: [String], rows: [[String]]) -> [Block] {
        func filled(_ text: String) -> Bool { !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        guard !rows.isEmpty else {
            return header.isEmpty ? [] : [Block(title: header[0], lines: header.dropFirst().filter(filled).map { .init(header: "", value: $0) })]
        }
        return rows.compactMap { row in
            let lines = row.indices.dropFirst().filter { filled(row[$0]) }
                .map { Block.Line(header: $0 < header.count ? header[$0] : "", value: row[$0]) }
            let title = row.first ?? ""
            return filled(title) || !lines.isEmpty ? Block(title: title, lines: lines) : nil
        }
    }
}
