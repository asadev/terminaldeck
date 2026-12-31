import SwiftUI

/// Which sides of wide chat content (code, a file change, a command's output) have more behind the edge.
struct NativeChatCutEdges: Equatable, Sendable {
    var leading = false
    var trailing = false

    /// `visible`: the part on screen, in the content's own coordinates. A point of rounding is not "more".
    static func of(visible: CGRect?, width: CGFloat) -> Self {
        guard let visible, visible.width > 0 else { return .init() }
        return .init(leading: visible.minX > 1, trailing: visible.maxX < width - 1)
    }
}

/// Wide chat content that scrolls inside its card. Where a line goes on behind the edge its letters fade softly, as in the
/// phone apps' chat; at the end of the line nothing fades. Without it a long line looked cut off (31 Dec, row 42).
struct NativeChatSideScroll<Content: View>: View {
    @ViewBuilder let content: Content
    @State private var cut = NativeChatCutEdges()

    var body: some View {
        ScrollView([.horizontal, .vertical]) {
            // Read from the content, so it is right before the first scroll and after every change of the width.
            content.onGeometryChange(for: NativeChatCutEdges.self) {
                NativeChatCutEdges.of(visible: $0.bounds(of: .scrollView), width: $0.size.width)
            } action: { cut = $0 }
        }
        // Only the letters fade, so what shows through is the card's own colour, light and dark.
        .mask {
            HStack(spacing: 0) {
                edge(cut.leading, from: .trailing, to: .leading)
                Color.black
                edge(cut.trailing, from: .leading, to: .trailing)
            }
            .animation(.easeOut(duration: 0.15), value: cut)
        }
    }

    private func edge(_ fades: Bool, from start: UnitPoint, to end: UnitPoint) -> some View {
        LinearGradient(colors: [.black, .black.opacity(fades ? 0 : 1)], startPoint: start, endPoint: end).frame(width: 28)
    }
}
