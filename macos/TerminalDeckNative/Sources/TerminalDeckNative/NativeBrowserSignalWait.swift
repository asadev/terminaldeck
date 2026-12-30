import Foundation
import Observation
import AppKit

/// One observation registration and, when requested, one deadline. State
/// changes re-arm observation; there is no repeating timer or polling task.
@MainActor
final class NativeBrowserSignalWait {
    private var condition: (() -> Bool)?
    private var continuation: CheckedContinuation<Bool, Never>?
    private var deadline: Task<Void, Never>?

    static func until(timeout: Duration? = nil, _ condition: @escaping @MainActor () -> Bool) async -> Bool {
        let waiter = NativeBrowserSignalWait()
        waiter.condition = condition
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                waiter.continuation = continuation
                if Task.isCancelled { waiter.finish(false); return }
                waiter.check()
                if waiter.continuation != nil, let timeout {
                    waiter.deadline = Task { [weak waiter] in
                        do { try await Task.sleep(for: timeout) } catch { return }
                        waiter?.finish(false)
                    }
                }
            }
        } onCancel: {
            Task { @MainActor in waiter.finish(false) }
        }
    }

    private func check() {
        guard continuation != nil, let condition else { return }
        let ready = withObservationTracking { condition() } onChange: { [weak self] in
            Task { @MainActor in self?.check() }
        }
        if ready { finish(true) }
    }
    private func finish(_ value: Bool) {
        let waiting = continuation
        continuation = nil; condition = nil
        deadline?.cancel(); deadline = nil
        waiting?.resume(returning: value)
    }
}

/// Where the app keeps a window nobody may see. When a display is unplugged, plugged in or wakes, AppKit moves every
/// window that is on no display onto the main one (24 Dec: a background page came to stand on his desktop at 480, 30).
enum NativeOffScreenPlace {
    static let origin = CGPoint(x: -32_000, y: -32_000)
    /// The frame unchanged while it is far left of any arrangement of displays, else the same size back at `origin`.
    /// It asks no screen list: during a display change that list is not settled.
    static func parked(_ frame: NSRect) -> NSRect {
        frame.maxX > -20_000 ? NSRect(origin: origin, size: frame.size) : frame
    }
}

/// A rendering host is never evidence that a page is visible to the person.
/// It cannot be brought onto a display (every frame AppKit proposes goes through `parked`), and it is fully
/// transparent, so nothing shows even if macOS itself moved it. WebKit draws, pictures and runs the page all the same.
@MainActor
final class NativeBrowserCaptureWindow: NSWindow {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
    override init(contentRect: NSRect, styleMask style: NSWindow.StyleMask, backing: NSWindow.BackingStoreType, defer flag: Bool) {
        super.init(contentRect: NativeOffScreenPlace.parked(contentRect), styleMask: style, backing: backing, defer: flag)
        alphaValue = 0
        hasShadow = false
        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(stayOffScreen), name: NSWindow.didMoveNotification, object: self)
        center.addObserver(self, selector: #selector(stayOffScreen), name: NSApplication.didChangeScreenParametersNotification, object: nil)
    }
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect { NativeOffScreenPlace.parked(frameRect) }
    override func setFrame(_ frameRect: NSRect, display flag: Bool) { super.setFrame(NativeOffScreenPlace.parked(frameRect), display: flag) }
    override func setFrameOrigin(_ point: NSPoint) {
        super.setFrameOrigin(NativeOffScreenPlace.parked(NSRect(origin: point, size: frame.size)).origin)
    }
    @objc private func stayOffScreen(_ note: Notification) {
        let wanted = NativeOffScreenPlace.parked(frame)
        if wanted != frame { super.setFrame(wanted, display: false) }
    }
    func releasePage(_ view: NSView, previousSuperview: NSView?, previousFrame: NSRect) {
        // A visible host may adopt the page while snapshot awaits WebKit.
        if contentView === view, view.window === self {
            contentView = nil
            previousSuperview?.addSubview(view)
            view.frame = previousFrame
        }
        close()
    }
}
