import Foundation
import TerminalDeckBackend
import TerminalDeckNativeCore

/// Uses the released every-Mac mechanism. Its device-list policy belongs to app-gates.
enum NativeCloudFileKindsGate {
    static func open() async -> Bool {
        guard let store = await MainActor.run(body: { DeckMemoryCenter.shared.isReady ? DeckMemoryCenter.shared.store as? DeckMemoryStore : nil }) else { return false }
        _ = try? await store.cloudFeatureAnnounce("instruction-assets", format: 2)
        return await store.cloudFeatureEveryMacUnderstands("instruction-assets", format: 2)
    }
    /// 22 Dec (Stage A). Announced only from 0.23.7.9 on; never reuse "instruction-assets" v2 for this: a Mac that ran
    /// 0.23.7.8 for minutes and was rolled back keeps that mark valid for 3 days.
    static let appSourcesFeature = "app-sources"
    static let appSourcesFormat = 1
    /// The new sources in the saved-password domain "app" (instruction-secrets, agent-settings, browser-tabs and the
    /// others) and the "routing" field of AI sign-ins. A 0.23.7 Mac takes the "app" domain, so it does not keep an
    /// unknown source aside: its whole saved-password feed would stop. They go only once every Mac of the account seen
    /// within 3 days announced this mark; until then they wait on this Mac (nothing is lost).
    static func appSourcesOpen() async -> Bool {
        guard let store = await MainActor.run(body: { DeckMemoryCenter.shared.isReady ? DeckMemoryCenter.shared.store as? DeckMemoryStore : nil }) else { return false }
        _ = try? await store.cloudFeatureAnnounce(appSourcesFeature, format: appSourcesFormat)
        guard await open() else { return false }
        return await store.cloudFeatureEveryRecentMacUnderstands(appSourcesFeature, format: appSourcesFormat)
    }
}
