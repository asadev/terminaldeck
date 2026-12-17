import OSLog

/// Name the fields that still change during quiet sessions without logging their contents.
enum NativeStateChanges {
    private static let log = Logger(subsystem: "dev.terminaldeck.app", category: "state-changes")

    static func differs<Value: Equatable>(_ current: Value, _ next: Value, _ field: String) -> Bool {
        let changed = current != next
        log.debug("\(field, privacy: .public) \(changed ? "changed" : "unchanged", privacy: .public)")
        return changed
    }
}
