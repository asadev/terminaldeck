import SwiftUI

/// Only a UI action is gated here. Calling the underlying model or MCP operation
/// remains an explicitly addressed action, including while its screen is hidden.
///
/// The button never puts its owner's id on its own outside: every button of a screen has the same
/// owner, so in a lazy grid or stack all cards then had one identity and only one was laid out
/// (the Agents page's cards, 31 Dec 2026). An owner change needs no new button: the input rule
/// moves to the new owner, and each action asks the owner it was made for.
struct NativeSessionButton<Content: View>: View {
    @Environment(\.nativeScreenActive) private var active
    @Environment(\.nativeSessionInputScope) private var scope
    @Environment(\.isEnabled) private var enabled
    @State private var inputRule = NativeSessionInputRule()
    private let role: ButtonRole?
    private let action: () -> Void
    private let label: Content

    init(role: ButtonRole? = nil, action: @escaping () -> Void, @ViewBuilder label: () -> Content) {
        self.role = role
        self.action = action
        self.label = label()
    }

    var body: some View {
        inputRule.bind(to: scope)
        inputRule.update(active: scope == nil ? active : true, enabled: enabled)
        return Button(role: role, action: { [inputRule, scope, action] in
            // Asked when the action runs: is this button's OWNER on screen right now? With a
            // scope, `acceptsFocus` reads the owner scope's live state. It never depends on this
            // button's own view: a menu or a confirmation dialog closes, and may report its items
            // gone, before AppKit runs the picked item, which must still run for a visible owner.
            // `scope` is the owner this action was made for: a press kept from an earlier owner
            // is refused, that scope closed when the owner changed.
            guard inputRule.acceptsFocus, scope?.active != false else { return }
            action()
        }, label: { label })
        .disabled(!inputRule.acceptsFocus)
    }
}

extension NativeSessionButton where Content == Text {
    init(_ title: String, role: ButtonRole? = nil, action: @escaping () -> Void) {
        self.init(role: role, action: action) { Text(title) }
    }
}

extension NativeSessionButton where Content == Label<Text, Image> {
    init(_ title: String, systemImage: String, role: ButtonRole? = nil, action: @escaping () -> Void) {
        self.init(role: role, action: action) { Label(title, systemImage: systemImage) }
    }
}
