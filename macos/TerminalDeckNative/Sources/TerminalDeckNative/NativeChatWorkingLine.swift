import SwiftUI
import TerminalDeckNativeCore

extension NativeHootChatModel {
    /// Capture the session owner, not a reusable view's State location. Delayed editor callbacks stay here.
    var ownedComposerBinding: Binding<HootComposerDraft> {
        let owner = self
        return Binding(get: { owner.composerDraft }, set: { owner.composerDraft = $0 })
    }
}

/// Outside the transcript's scroll view, so a long command never hides its status.
struct NativeChatWorkingLine: View {
    let state: ChatWorkingState
    var active = true
    static func schedule(from date: Date) -> PeriodicTimelineSchedule { .periodic(from: date, by: 1) }

    func label(at date: Date) -> String {
        ["Working", state.elapsed(at: date.timeIntervalSince1970 * 1000), state.detail]
            .compactMap { $0 }.joined(separator: " · ")
    }

    var body: some View {
        if state.active {
            HStack(spacing: 8) {
                SessionStatusDot(status: "working", size: 6)
                NativePresentationTimeline(enabled: active, schedule: Self.schedule) { date, _ in
                    Text(label(at: date))
                        .font(.callout.monospacedDigit()).foregroundStyle(.secondary).lineLimit(2)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 12).padding(.vertical, 6)
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("chat-working-status")
        }
    }
}
