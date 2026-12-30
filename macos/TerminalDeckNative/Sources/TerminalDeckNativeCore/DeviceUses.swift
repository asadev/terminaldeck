import CoreGraphics
import Foundation

// The Screens page (Asad, 26 Dec 2026: "if I want to see what cloud session is doing with simulator, I cannot"): what
// it shows, and who uses a device. No window here, so all of it is tested without one.

/// One thing somebody did on a device, from `devices:used`.
public struct DeviceUseStep: Identifiable, Equatable, Sendable {
    /// agent: a connected AI app from outside. hoot. session: a session on this Mac. other: anything else.
    public enum Who: String, Sendable { case agent, hoot, session, other }
    public let id: Int
    public let who: Who
    /// Empty for a session: the side panel knows its name by `sessionID`.
    public let name: String
    public let sessionID: String?
    public let words: String
    public let at: Date
    /// Where a finger went down (fractions of the screen), and where a swipe ended.
    public let from: CGPoint?
    public let to: CGPoint?
    /// The device is being recorded meanwhile.
    public let recording: Bool

    public init(id: Int, who: Who, name: String, sessionID: String? = nil, words: String, at: Date, from: CGPoint? = nil, to: CGPoint? = nil,
                recording: Bool = false) {
        self.id = id; self.who = who; self.name = name; self.sessionID = sessionID
        self.words = words; self.at = at; self.from = from; self.to = to; self.recording = recording
    }
    init?(id: Int, json: Any?) {
        guard let row = json as? [String: Any], let words = row["words"] as? String, !words.isEmpty else { return nil }
        func point(_ value: Any?) -> CGPoint? {
            guard let value = value as? [String: Any], let x = value["x"] as? NSNumber, let y = value["y"] as? NSNumber else { return nil }
            return CGPoint(x: x.doubleValue, y: y.doubleValue)
        }
        self.init(id: id, who: Who(rawValue: row["who"] as? String ?? "") ?? .other, name: row["name"] as? String ?? "",
                  sessionID: row["sessionId"] as? String, words: words,
                  at: Date(timeIntervalSince1970: ((row["at"] as? NSNumber)?.doubleValue ?? 0) / 1000), from: point(row["from"]), to: point(row["to"]),
                  recording: (row["recording"] as? NSNumber)?.boolValue ?? false)
    }

    /// "Claude · tapped “Sign in”", and " · recording" while it is: the one quiet line under a phone.
    public func line(session: (String) -> String?) -> String { person(session: session) + " · " + words + (recording && !words.hasSuffix("recording") ? " · recording" : "") }
    public func person(session: (String) -> String?) -> String {
        let known = who == .session ? sessionID.flatMap(session) ?? "" : name
        return known.isEmpty ? (who == .session ? "A session" : "Someone") : known
    }
    /// A finger's mark is on the picture for about a second; a picture opened later never shows an old one.
    public func marks(at now: Date) -> Bool { from != nil && now.timeIntervalSince(at) < 1 }
}

/// Who uses which device now, and the last steps on each (in memory only, at most 50 a device).
public struct DeviceUses: Equatable, Sendable {
    public static let kept = 50
    private var rows: [String: [DeviceUseStep]] = [:]
    private var using: Set<String> = []
    private var count = 0
    public init() {}

    /// One `devices:used` message: the device's id and the step, or nothing when the use is over.
    public mutating func receive(_ args: [Any]) {
        guard let id = args.first as? String, !id.isEmpty else { return }
        guard args.count > 1, let step = DeviceUseStep(id: count + 1, json: args[1]) else { using.remove(id); return }
        count += 1
        using.insert(id)
        rows[id] = Array(([step] + (rows[id] ?? [])).prefix(Self.kept))
    }
    /// The last step, while somebody uses the device.
    public func current(_ id: String) -> DeviceUseStep? { using.contains(id) ? rows[id]?.first : nil }
    /// Newest first.
    public func steps(_ id: String) -> [DeviceUseStep] { rows[id] ?? [] }
    /// An AI is driving a phone now: a connected agent, Hoot or a session (the side panel's small dot).
    public var aiInUse: Bool { using.contains { (rows[$0]?.first?.who ?? .other) != .other } }
}

/// What the Screens page lists: every simulator, emulator and phone of this Mac, the running ones first.
public enum DeviceScreens {
    /// A device's name; the system version only where another shown device has the same name.
    public static func title(_ entry: DeviceEntry, among rows: [DeviceEntry]) -> String {
        let twin = rows.contains { $0.id != entry.id && $0.name == entry.name }
        return twin && !entry.runtime.isEmpty ? entry.name + " · " + entry.runtime : entry.name
    }
    /// More than this many running: the others play only while they are in view.
    public static let alwaysLive = 6
    public static func isLive(index: Int, count: Int, inView: Bool) -> Bool { count <= alwaysLive || index < alwaysLive || inView }

    public struct Grid: Equatable, Sendable {
        public var columns: Int
        /// The room for one device, and the picture's height without the words under it.
        public var width: CGFloat
        public var height: CGFloat
    }
    public static let gridGap: CGFloat = 48
    /// The name and the quiet line under a tile's picture.
    public static let gridWords: CGFloat = 56
    /// Room for a whole name under a small picture.
    private static let leastWidth: CGFloat = 184
    /// A phone's width over its height, frame included.
    public static let phoneShape: CGFloat = 0.49
    /// The columns that show `count` screens largest in `size`; the same gap everywhere. Never smaller than a
    /// readable phone: then the page scrolls.
    public static func grid(count: Int, in size: CGSize) -> Grid {
        let least: CGFloat = 320, most: CGFloat = 700
        guard count > 0, size.width > 0 else { return Grid(columns: 1, width: least * phoneShape, height: least) }
        var fits: [(grid: Grid, empty: Int)] = []
        for columns in 1...count {
            let rows = CGFloat((count + columns - 1) / columns)
            let wide = (size.width - CGFloat(columns - 1) * gridGap) / CGFloat(columns)
            let high = (size.height - (rows - 1) * gridGap) / rows - gridWords
            let height = min(high, wide / phoneShape, most).rounded(.down)
            fits.append((Grid(columns: columns, width: max((height * phoneShape).rounded(), min(wide, leastWidth)), height: height),
                         columns * Int(rows) - count))
        }
        // Nearly as large counts as large: then the one without a lonely screen in its last row.
        let tallest = fits.map(\.grid.height).max() ?? 0
        if tallest >= least, let best = fits.filter({ $0.grid.height >= max(least, tallest * 0.88) })
            .min(by: { ($0.empty, -$0.grid.columns) < ($1.empty, -$1.grid.columns) }) { return best.grid }
        let width = min(size.width, leastWidth)
        let fit = max(1, Int((size.width + gridGap) / (width + gridGap)))
        return Grid(columns: min(count, fit), width: width, height: least)
    }
}
