import Observation
import SwiftUI
import Testing
@testable import TerminalDeckNative

@MainActor
final class TestWindowVisibilitySource: NativeWindowVisibilitySource {
    var visibility: NativeWindowVisibility? = NativeWindowVisibility(
        appHidden: false, orderedIn: true, miniaturized: false, onActiveSpace: true, hasVisibleArea: true
    )
    private var changed: (@MainActor @Sendable () -> Void)?

    func observe(_ changed: @escaping @MainActor @Sendable () -> Void) { self.changed = changed }
    func notify() { changed?() }
}

@Suite @MainActor
struct NativeWindowPresentationTests {
    enum Condition: CaseIterable {
        case appHidden, minimized, otherSpace, fullyCovered, orderedOut

        var field: WritableKeyPath<NativeWindowVisibility, Bool> {
            switch self {
            case .appHidden: \.appHidden
            case .minimized: \.miniaturized
            case .otherSpace: \.onActiveSpace
            case .fullyCovered: \.hasVisibleArea
            case .orderedOut: \.orderedIn
            }
        }
    }

    @Test(arguments: Condition.allCases)
    func eachWindowConditionPausesAndResumes(_ condition: Condition) throws {
        let source = TestWindowVisibilitySource()
        let value = NativeWindowPresentation()
        value.attach(source)
        #expect(value.running)

        var hidden = try #require(source.visibility)
        hidden[keyPath: condition.field].toggle()
        source.visibility = hidden
        source.notify()
        #expect(!value.running)

        hidden[keyPath: condition.field].toggle()
        source.visibility = hidden
        source.notify()
        #expect(value.running)
    }

    @Test func oneFullyCoveredWindowDoesNotPauseTheOther() {
        let frontSource = TestWindowVisibilitySource()
        let backSource = TestWindowVisibilitySource()
        let front = NativeWindowPresentation()
        let back = NativeWindowPresentation()
        front.attach(frontSource)
        back.attach(backSource)

        backSource.visibility?.hasVisibleArea = false
        backSource.notify()
        #expect(front.running)
        #expect(!back.running)

        // A background window with an exposed portion is visible. Focus is not an input.
        backSource.visibility?.hasVisibleArea = true
        backSource.notify()
        #expect(front.running)
        #expect(back.running)
    }

    @Test func attachedAndDetachedWindowsUseTheirOwnCurrentState() {
        let covered = TestWindowVisibilitySource()
        covered.visibility?.hasVisibleArea = false
        let visible = TestWindowVisibilitySource()
        let value = NativeWindowPresentation()
        #expect(!value.running)

        value.attach(covered)
        #expect(!value.running)
        value.attach(visible)
        #expect(value.running)
        covered.notify()
        #expect(value.running)
        value.attach(nil)
        #expect(!value.running)
        visible.notify()
        #expect(!value.running)
    }

    @Test func publishesOnlyWhenTheResultChanges() {
        let source = TestWindowVisibilitySource()
        let value = NativeWindowPresentation()
        let calls = ChangeCount()
        value.attach(source)

        func observe() {
            withObservationTracking { _ = value.running } onChange: {
                MainActor.assumeIsolated { calls.count += 1 }
            }
        }

        observe()
        source.notify()
        #expect(calls.count == 0)

        source.visibility?.appHidden = true
        source.notify()
        #expect(calls.count == 1)
        observe()

        source.visibility?.miniaturized = true
        source.visibility?.appHidden = false
        source.notify()
        #expect(calls.count == 1)
        source.visibility?.miniaturized = false
        source.notify()
        #expect(calls.count == 2)
        observe()
        source.notify()
        #expect(calls.count == 2)
    }

    @Test func outsideAWindowRootPresentationDefaultsToRunning() {
        #expect(EnvironmentValues().nativePresentationRunning)
    }

    @MainActor private final class ChangeCount { var count = 0 }
}
