import Foundation

/// The saved tabs travel sealed because a page address can contain a private link.
public struct CloudBrowserTabsDocument: Codable, Equatable, Sendable {
    public let at: Double
    public let saved: Data
    private struct Saved: Encodable {
        let version: Int
        let tabs: [BrowserTabRecord]
        let selected: String?
        /// fix9 C40: when each tab's address or profile last changed (ms). Absent in documents
        /// from older Macs; those never replace a tab this Mac already has.
        let dates: [String: Double]?
    }
    private struct SavedDates: Decodable { let dates: [String: Double]? }
    public init(list: BrowserTabList, at: Double, dates: [String: Double] = [:]) {
        self.at = at
        let portable = BrowserTabList(tabs: list.tabs.filter(Self.travels), selectedID: list.selectedID)
        let ids = Set(portable.tabs.map(\.id))
        let kept = dates.filter { ids.contains($0.key) && $0.value.isFinite && $0.value > 0 }
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        saved = (try? encoder.encode(Saved(version: 1, tabs: portable.tabs, selected: portable.selectedID,
            dates: kept.isEmpty ? nil : kept))) ?? Data()
    }
    public var list: BrowserTabList { BrowserTabsStore.decode(saved) }
    /// Each tab's own change date; 0 when the sender did not date it.
    public var dates: [String: Double] {
        ((try? JSONDecoder().decode(SavedDates.self, from: saved))?.dates ?? [:]).filter { $0.value.isFinite && $0.value > 0 }
    }
    /// fix9 C44: one address rule for both tab carriers. An Isolated tab stays here, and a page with
    /// no web address (a blank pop-up, a data: or blob: page) is not carried and is not a save problem.
    public static func travels(_ tab: BrowserTabRecord) -> Bool {
        !tab.isolated && (tab.url.isEmpty || BrowserTabsStore.isWebAddress(tab.url))
    }
    public static func decode(_ bytes: Data) throws -> Self {
        let value = try JSONDecoder().decode(Self.self, from: bytes)
        guard value.at.isFinite, value.at >= 0 else { throw CloudFailure.invalidRequest }
        // Older documents can have the same tabs with a different JSON key order.
        // Normalize their nested bytes too, so replay is genuinely unchanged.
        return Self(list: value.list, at: value.at, dates: value.dates)
    }
    public func encoded() throws -> Data { let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]; return try encoder.encode(self) }
    public func mayReplace(_ local: Self) -> Bool {
        (local.list.tabs.isEmpty && local.at == 0) || at > local.at || self == local
    }
}
