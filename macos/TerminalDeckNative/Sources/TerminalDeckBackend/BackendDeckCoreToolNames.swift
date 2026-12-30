import Foundation

/// A tool name nobody has is answered with the three closest ones, so an AI goes on instead of asking its person.
enum BackendDeckCoreToolNames {
    static func hint(_ asked: String, among names: [String]) -> String {
        let found = closest(asked, among: names)
        guard let last = found.last else { return "" }
        return ". Did you mean " + (found.count == 1 ? last : found.dropLast().joined(separator: ", ") + " or " + last) + "?"
    }
    static func closest(_ asked: String, among names: [String], count: Int = 3) -> [String] {
        let wanted = plain(asked), words = Set(wanted.split(separator: "_"))
        guard !wanted.isEmpty else { return [] }
        let letters = Array(wanted)
        var found: [(name: String, away: Int)] = []
        for name in Set(names) {
            // A word in common counts more than a few letters: "simulator_tap" is devices_tap, not a tool of its length.
            let shared = words.intersection(name.split(separator: "_")).count
            found.append((name: name, away: distance(letters, Array(name)) - 4 * shared))
        }
        found.sort { (a, b) -> Bool in a.away == b.away ? a.name < b.name : a.away < b.away }
        return found.prefix(count).map { $0.name }
    }
    /// "mcp__deck__Devices.tap" is devices_tap.
    private static func plain(_ name: String) -> String {
        let bare = name.range(of: "__", options: .backwards).map { String(name[$0.upperBound...]) } ?? name
        return String(bare.lowercased().map { $0.isLetter || $0.isNumber ? $0 : "_" }.prefix(80))
    }
    private static func distance(_ a: [Character], _ b: [Character]) -> Int {
        guard !a.isEmpty else { return b.count }
        guard !b.isEmpty else { return a.count }
        var row = Array(0...b.count)
        for i in 1...a.count {
            var corner = row[0]; row[0] = i
            for j in 1...b.count {
                let next = min(row[j] + 1, row[j - 1] + 1, corner + (a[i - 1] == b[j - 1] ? 0 : 1))
                corner = row[j]; row[j] = next
            }
        }
        return row[b.count]
    }
}
