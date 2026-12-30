import AppKit
import SwiftUI
import Testing
import TerminalDeckNativeCore
@testable import TerminalDeckNative

@Suite(.serialized) @MainActor
struct NativePresentationEffectsTests {
    @Test func sidebarPulseStartsOncePerShowingWithItsOriginalValues() {
        // 25 Dec: the breath is its own layer's animation; the values he sees are the same.
        let breath = DeckWorkingBreathView.animation()
        #expect(breath.keyPath == "opacity")
        #expect(breath.fromValue as? Float == 1)
        #expect(breath.toValue as? Float == 0.35)
        #expect(breath.duration == 1.1)
        #expect(breath.autoreverses && breath.repeatCount == .infinity)
        #expect(DeckWorkingBreathView.breathes(on: true, reduceMotion: false, running: true))
        #expect(!DeckWorkingBreathView.breathes(on: false, reduceMotion: false, running: true))
        #expect(!DeckWorkingBreathView.breathes(on: true, reduceMotion: true, running: true))
        #expect(!DeckWorkingBreathView.breathes(on: true, reduceMotion: false, running: false), "still while the window is hidden or covered")
    }

    @Test func usageArcStartsOncePerShowingWithItsOriginalValues() {
        #expect(DeckUsageRing.spin == .linear(duration: 1.1).repeatForever(autoreverses: false))
        checkRepeat(animation: DeckUsageRing.spin, staticValue: -90, targetValue: 270, value: DeckUsageRing.angle)
    }

    @Test func workingTimeResumesOnceFromTheCurrentDate() throws {
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let event = HootChatEvent(conversationID: "scratch", turnID: "turn", sequence: 1,
                                  provider: .codex, record: .text(.user, "work"), at: start.timeIntervalSince1970 * 1000)
        let working = ChatWorkingState.read(.object([.init("busy", .bool(true))]), events: [event])
        let line = NativeChatWorkingLine(state: working)
        #expect(line.label(at: start.addingTimeInterval(134)) == "Working · 2m 14s · thinking")
        let inactive = NativePresentationTimeline(enabled: false, schedule: NativeChatWorkingLine.schedule) { _, _ in Text("") }
        #expect(inactive.schedule(starting: start, running: true) == nil)
        checkPeriod(1, schedule: NativeChatWorkingLine.schedule)
        try checkTimeline(schedule: NativeChatWorkingLine.schedule) { date, _ in line.label(at: date) }
    }

    @Test func thinkingDotsAreSteadyWhilePausedAndUseTheOriginalPhaseOnReturn() throws {
        let label = HootThinkingLabel()
        let dates = [0.1, 0.5, 1.0, 1.4].map(Date.init(timeIntervalSinceReferenceDate:))
        #expect(dates.map { label.label(at: $0, ticking: true) } == ["Thinking.  ", "Thinking.. ", "Thinking...", "Thinking.  "])
        #expect(dates.allSatisfy { label.label(at: $0, ticking: false) == "Thinking..." })
        #expect(HootThinkingLabel(animated: false).label(at: dates[0], ticking: true) == "Thinking...")
        checkPeriod(0.45, schedule: HootThinkingLabel.schedule)
        try checkTimeline(schedule: HootThinkingLabel.schedule, label: label.label)
    }

    @Test func effortShimmerIsSteadyWhilePausedAndUsesItsOriginalCycleOnReturn() throws {
        let dates = [0.0, 0.75, 1.5, 2.25, 3].map(Date.init(timeIntervalSinceReferenceDate:))
        #expect(dates.map { HootEffortSlider.shimmerPhase(at: $0, still: false) } == [0, 0.25, 0.5, 0.75, 0])
        #expect(dates.allSatisfy { HootEffortSlider.shimmerPhase(at: $0, still: true) == 0 })
        try checkTimeline(schedule: { _ in HootEffortSlider.shimmerSchedule(reduceMotion: false) }) { date, ticking in
            String(describing: HootEffortSlider.shimmerPhase(at: date, still: !ticking))
        }
    }

    @Test func layerDotIsSteadyAndRestartsOneOriginalFade() throws {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 40, height: 40),
                              styleMask: [.borderless], backing: .buffered, defer: true)
        let dot = SessionStatusDotLayer.DotView(frame: .init(x: 0, y: 0, width: 8, height: 8))
        window.contentView?.addSubview(dot)
        let source = TestWindowVisibilitySource()
        let value = NativeWindowPresentation()
        value.attach(source)

        func updateDot() {
            dot.set(colour: .controlAccentColor,
                    pulsing: SessionStatusDot.pulses(.working, reduceMotion: false, running: value.running))
        }
        updateDot()
        #expect(dot.isAnimatingPulse)

        source.visibility?.hasVisibleArea = false
        source.notify()
        updateDot()
        #expect(!dot.isAnimatingPulse)
        #expect(dot.layer?.opacity == 1)

        source.visibility?.hasVisibleArea = true
        source.notify()
        updateDot()
        let key = SessionStatusDotLayer.DotView.pulseKey
        let fade = try #require(dot.layer?.animation(forKey: key) as? CABasicAnimation)
        #expect(fade.fromValue as? Double == 1)
        #expect(fade.toValue as? Double == 0.3)
        #expect(fade.duration == 0.9)
        #expect(fade.autoreverses)
        #expect(fade.repeatCount == .infinity)
        let timing = try #require(fade.timingFunction)
        let originalTiming = CAMediaTimingFunction(name: .easeInEaseOut)
        for index in 0..<4 {
            var point: [Float] = [0, 0]
            var original: [Float] = [0, 0]
            timing.getControlPoint(at: index, values: &point)
            originalTiming.getControlPoint(at: index, values: &original)
            #expect(point == original)
        }
        #expect(dot.layer?.animationKeys() == [key])

        // A repeated update must leave the existing animation alone, even if its layer time has advanced.
        let sentinel = CABasicAnimation(keyPath: "opacity")
        sentinel.beginTime = 123
        dot.layer?.add(sentinel, forKey: key)
        source.notify()
        updateDot()
        #expect(dot.layer?.animation(forKey: key)?.beginTime == 123)
    }

    private func checkPeriod(_ period: TimeInterval, schedule: (Date) -> PeriodicTimelineSchedule) {
        let start = Date(timeIntervalSinceReferenceDate: 100)
        let entries = Array(schedule(start).entries(from: start, mode: .normal).prefix(3))
        #expect(entries.count == 3)
        for (index, entry) in entries.enumerated() {
            #expect(abs(entry.timeIntervalSince(start) - Double(index) * period) < 0.000_001)
        }
    }

    private func checkRepeat(animation: Animation, staticValue: Double, targetValue: Double, value: @escaping (Bool) -> Double) {
        let source = TestWindowVisibilitySource()
        let window = NativeWindowPresentation()
        let samples = RepeatSamples()
        window.attach(source)
        let host = hostEffect(window: window) {
            NativePresentationRepeat(animation: animation) { target in
                Text(String(value(target)))
                    .onAppear { samples.appeared.append(value(target)) }
                    .onChange(of: target) { _, next in samples.targets.append(value(next)) }
            }
        }
        settle(host)
        #expect(samples.targets == [targetValue])

        source.visibility?.appHidden = true
        source.notify()
        settle(host)
        #expect(samples.appeared.last == staticValue)
        #expect(samples.targets == [targetValue])

        source.visibility?.appHidden = false
        source.notify()
        settle(host)
        source.notify()
        settle(host)
        #expect(samples.targets == [targetValue, targetValue])
    }

    private func checkTimeline<Schedule: TimelineSchedule>(schedule: @escaping (Date) -> Schedule,
                                                          label: @escaping (Date, Bool) -> String) throws {
        let source = TestWindowVisibilitySource()
        let window = NativeWindowPresentation()
        let samples = ClockSamples()
        window.attach(source)
        let host = hostEffect(window: window) {
            NativePresentationTimeline(schedule: schedule) { date, ticking in
                Text(label(date, ticking))
                    .onAppear {
                        if ticking { samples.armed.append(date) }
                        else { samples.still.append(date) }
                    }
            }
        }
        settle(host)
        #expect(samples.armed.count == 1)

        source.visibility?.appHidden = true
        source.notify()
        settle(host)
        #expect(samples.armed.count == 1)
        let pausedAt = try #require(samples.still.last)

        source.visibility?.appHidden = false
        let beforeResume = Date.now
        source.notify()
        settle(host)
        source.notify()
        settle(host)
        #expect(samples.armed.count == 2)
        let resumedAt = try #require(samples.armed.last)
        #expect(resumedAt > pausedAt)
        #expect(resumedAt >= beforeResume)
    }

    private struct Fixture<Content: View>: View {
        let window: NativeWindowPresentation
        let content: Content
        var body: some View { content.environment(\.nativePresentationRunning, window.running) }
    }

    private func hostEffect<Content: View>(window: NativeWindowPresentation, @ViewBuilder effect: () -> Content) -> NSView {
        _ = NSApplication.shared
        let host = NSHostingView(rootView: Fixture(window: window, content: effect()))
        host.frame = .init(x: 0, y: 0, width: 200, height: 50)
        return host
    }

    private func settle(_ host: NSView) {
        for _ in 0..<4 {
            host.layoutSubtreeIfNeeded()
            _ = host.fittingSize
            RunLoop.main.run(until: Date().addingTimeInterval(0.025))
        }
    }

    private final class ClockSamples {
        var armed: [Date] = []
        var still: [Date] = []
    }

    private final class RepeatSamples {
        var appeared: [Double] = []
        var targets: [Double] = []
    }
}
