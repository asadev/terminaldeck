import Foundation

/// 25 Dec (the newest lines shown twice in a tab opened on a session that is printing): which output is in the history
/// that this Mac's own terminal reads. The history comes with the number of the last output in it, as a phone's always
/// did; the output on its way to that terminal meanwhile carries its own number, from the moment the history is asked for
/// until one newer than the history has gone out. The numbers are the ones the session's keeper gives every piece of
/// output (each event and each snapshot since the first keeper), so an older keeper needs nothing new.
///
/// Inside the app the number travels in front of the text, as a new size does (`BackendTerminalRedraw.mark`), and is
/// taken off again before anyone reads the text: `session:data` carries it as its third argument.
/// Used on the manager's queue only.
struct BackendTerminalNumbering {
    private struct Joining { var open = 0; var through: UInt64 = 0 }
    private var joining: [String: Joining] = [:]

    /// The history of this session is about to be read.
    mutating func begin(_ id: String) { joining[id, default: .init()].open += 1 }
    /// It was read; it holds everything up to `through` (nil: there is none).
    mutating func end(_ id: String, through: UInt64?) {
        guard var value = joining[id] else { return }
        value.open -= 1; value.through = max(value.through, through ?? 0)
        joining[id] = value.open <= 0 && value.through == 0 ? nil : value
    }
    /// An event as it goes out to this app.
    mutating func out(_ event: BackendSessionEvent, sequence: UInt64) -> BackendSessionEvent {
        guard !joining.isEmpty else { return event }
        switch event {
        case .data(let id, let text):
            guard let value = joining[id] else { return event }
            // Newer than every history that was read: a terminal knows by this one that all that follows is new too.
            if value.open <= 0, sequence > value.through { joining[id] = nil }
            return .data(id: id, text: "\(Self.head)\(sequence)\u{07}" + text)
        case .removed(let id, _): joining[id] = nil; return event
        case .exit, .status: return event
        }
    }

    private static let head = "\u{1b}]7724;td-number;"
    /// The number in front of a text, and the text.
    static func read(_ text: String) -> (sequence: UInt64, text: String)? {
        guard text.hasPrefix(head), let end = text.utf8.firstIndex(of: 0x07),
              let sequence = UInt64(text[text.index(text.startIndex, offsetBy: head.count)..<end]) else { return nil }
        return (sequence, String(text[text.utf8.index(after: end)...]))
    }
    /// The event as its session made it.
    static func plain(_ event: BackendSessionEvent) -> BackendSessionEvent {
        guard case .data(let id, let text) = event, let found = read(text) else { return event }
        return .data(id: id, text: found.text)
    }
}
