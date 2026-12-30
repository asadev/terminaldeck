import Foundation

/// s54 (26 Dec 2026, measured on the Mac mini: 84 % of a core on the main thread for 10 seconds): making the shelf's rows.
/// For each item whose text is not known (most of the 11,857 instruction files listed there have none on this Mac) the
/// whole page (18,000 items) was searched, and every item passed on the way was copied. An item is found by its id now, and the
/// rows are made off the main thread; only reading a text that is not known goes to its owner.
extension BackendCloudShelf {
    /// The page's items by id. Of two with the same id the first counts, as in the page.
    public final class ItemsById: Sendable {
        private let items: [BackendCloudContents.Item]
        private let places: [String: Int]
        public init(_ items: [BackendCloudContents.Item]) {
            self.items = items
            places = Dictionary(zip(items.lazy.map(\.id), items.indices), uniquingKeysWith: { first, _ in first })
        }
        public subscript(id: String) -> BackendCloudContents.Item? { places[id].map { items[$0] } }
    }
    /// One kind's list as it can go up: its rows (`fitting`), how many there were, and the view's fingerprint.
    public struct ReadyList: Sendable {
        public let rows: [Row]
        public let whole: Int
        public let fingerprint: String
    }
    public struct Ready: Sendable {
        public var lists: [BackendCloudContents.Kind: ReadyList] = [:]
        /// The texts that are listed, by stamp (`remember`), and which item each hash is read from.
        public var facts: [String: TextFact] = [:]
        public var sources: [String: (kind: BackendCloudContents.Kind, item: String)] = [:]
        /// The items whose file goes with a row.
        public var files: [(kind: BackendCloudContents.Kind, hash: String, item: String)] = []
    }
    /// The rows of every served kind. `known`: the facts kept from the last look (`knownTexts`); `read` is asked only for
    /// an item that changed since, once each. An item whose text cannot be read is listed without one, and asked again
    /// at the next look: its file may be here by then.
    public static func ready(entries: [BackendCloudContents.Kind: [Entry]], known: [String: TextFact], files: [String: FileFact],
                             read: @Sendable (String) async -> String?) async -> Ready {
        var made = Ready()
        for kind in servedKinds {
            var rows: [Row] = []
            rows.reserveCapacity(entries[kind]?.count ?? 0)
            for entry in entries[kind] ?? [] {
                var row = entry.row
                if let item = entry.textItem, let stamp = entry.textStamp {
                    var fact = known[stamp]
                    if fact == nil, let text = await read(item) { fact = Self.fact(text) }
                    if let fact, fact.bytes <= textMaxBytes {
                        row.textHash = fact.hash; row.textBytes = fact.bytes; row.textPieces = fact.pieces
                        made.facts[stamp] = fact
                        made.sources[fact.hash] = (kind, item)
                    }
                }
                if let id = entry.fileItem, let fact = files[id] {
                    row = withFile(row, fact)
                    if let hash = row.fileHash { made.files.append((kind, hash, id)) }
                }
                rows.append(row)
            }
            let list = fitting(rows)
            made.lists[kind] = ReadyList(rows: list, whole: rows.count, fingerprint: fingerprint(list))
        }
        return made
    }
}
