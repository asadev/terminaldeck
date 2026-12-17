import AppKit
import Combine
import SwiftUI

struct NativeWindowVisibility {
    var appHidden: Bool
    var orderedIn: Bool
    var miniaturized: Bool
    var onActiveSpace: Bool
    var hasVisibleArea: Bool

    var presents: Bool {
        !appHidden && orderedIn && !miniaturized && onActiveSpace && hasVisibleArea
    }
}

@MainActor
protocol NativeWindowVisibilitySource: AnyObject {
    var visibility: NativeWindowVisibility? { get }
    func observe(_ changed: @escaping @MainActor @Sendable () -> Void)
}

@MainActor @Observable
final class NativeWindowPresentation {
    private(set) var running = false
    @ObservationIgnored private var source: (any NativeWindowVisibilitySource)?

    func attach(_ source: (any NativeWindowVisibilitySource)?) {
        self.source = source
        source?.observe { [weak self] in self?.refresh() }
        refresh()
    }

    private func refresh() {
        let next = source?.visibility?.presents ?? false
        if running != next { running = next }
    }
}

@MainActor
private final class AppKitWindowVisibilitySource: NativeWindowVisibilitySource {
    private weak var window: NSWindow?
    private var observations: Set<AnyCancellable> = []

    init(_ window: NSWindow) {
        self.window = window
    }

    var visibility: NativeWindowVisibility? {
        guard let window else { return nil }
        return NativeWindowVisibility(
            appHidden: NSApp?.isHidden ?? false,
            orderedIn: window.isVisible,
            miniaturized: window.isMiniaturized,
            onActiveSpace: window.isOnActiveSpace,
            hasVisibleArea: window.occlusionState.contains(.visible)
        )
    }

    func observe(_ changed: @escaping @MainActor @Sendable () -> Void) {
        guard let window else { return }
        let appKit = NotificationCenter.default
        let workspace = NSWorkspace.shared.notificationCenter
        let windowID = ObjectIdentifier(window)
        let windowChanges = Publishers.MergeMany([
            appKit.publisher(for: NSWindow.didMiniaturizeNotification),
            appKit.publisher(for: NSWindow.didDeminiaturizeNotification),
            appKit.publisher(for: NSWindow.didChangeOcclusionStateNotification)
        ]).filter { ($0.object as? NSWindow).map(ObjectIdentifier.init) == windowID }
        let appAndSpaceChanges = Publishers.MergeMany([
            appKit.publisher(for: NSApplication.didHideNotification),
            appKit.publisher(for: NSApplication.didUnhideNotification),
            workspace.publisher(for: NSWorkspace.activeSpaceDidChangeNotification)
        ])
        appAndSpaceChanges.merge(with: windowChanges).sink { _ in
            // Re-read after AppKit has finished the change. Several notifications can describe the same state.
            Task { @MainActor in changed() }
        }.store(in: &observations)
    }
}

private struct NativePresentationRunningKey: EnvironmentKey {
    static let defaultValue = true
}

extension EnvironmentValues {
    var nativePresentationRunning: Bool {
        get { self[NativePresentationRunningKey.self] }
        set { self[NativePresentationRunningKey.self] = newValue }
    }
}

private struct NativeWindowPresentationRoot: ViewModifier {
    @State private var presentation = NativeWindowPresentation()

    func body(content: Content) -> some View {
        content
            .environment(\.nativePresentationRunning, presentation.running)
            .background(NativeWindowReader { window in
                // The reader can attach during a SwiftUI update.
                DispatchQueue.main.async {
                    presentation.attach(window.map(AppKitWindowVisibilitySource.init))
                }
            })
    }
}

extension View {
    func nativeWindowPresentation() -> some View {
        modifier(NativeWindowPresentationRoot())
    }
}
