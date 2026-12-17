import SwiftUI

/// Only the decorative subtree owns a repeat. Removing its running branch tears down the
/// interpolator and its target together, so the next mount starts one fresh repeat.
struct NativePresentationRepeat<Content: View>: View {
    @Environment(\.nativePresentationRunning) private var running
    var active = true
    let animation: Animation
    @ViewBuilder let content: (Bool) -> Content

    var body: some View {
        if running {
            Repeating(active: active, animation: animation, content: content)
        } else {
            content(false)
        }
    }

    private struct Repeating: View {
        let active: Bool
        let animation: Animation
        let content: (Bool) -> Content
        @State private var target = false

        var body: some View {
            content(target)
                .animation(animation, value: target)
                .onAppear { target = active }
                .onChange(of: active) { _, next in target = next }
        }
    }
}

/// The static branch owns no timeline. On return the original schedule starts from a new date.
struct NativePresentationTimeline<Schedule: TimelineSchedule, Content: View>: View {
    @Environment(\.nativePresentationRunning) private var running
    var enabled = true
    let schedule: (Date) -> Schedule
    @ViewBuilder let content: (Date, Bool) -> Content

    var body: some View {
        let now = Date.now
        if let schedule = schedule(starting: now, running: running) {
            TimelineView(schedule) { content($0.date, true) }
        } else {
            content(now, false)
        }
    }

    func schedule(starting now: Date, running: Bool) -> Schedule? {
        running && enabled ? schedule(now) : nil
    }
}
