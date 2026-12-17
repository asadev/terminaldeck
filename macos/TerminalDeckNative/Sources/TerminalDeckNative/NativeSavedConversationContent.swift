import SwiftUI
import TerminalDeckNativeCore

/// Shared by Cloud history and the normal chat (including Hoot). Source messages stay untouched.
struct NativeSavedConversationContent: View {
  let text: String
  var streaming = false
  var localCapture = false
  var suppliedPicture: NSImage?
  var body: some View {
    VStack(alignment: .leading, spacing: 8) {
      ForEach(Array(SavedConversationDisplay.parts(text).enumerated()), id: \.offset) { _, part in
        switch part {
        case .text(let words):
          NativeChatMarkdown(text: words, streaming: streaming)
        case .marked:
          chip("Marked on the page", symbol: "hand.point.up.left")
        case .picture(let label, let path):
          chip(label, symbol: "photo")
          if let image = suppliedPicture ?? HootSavedPicture.thumbnail(path: path, localCapture: localCapture) {
            Image(nsImage: image).resizable().scaledToFit()
              .frame(maxWidth: 240, maxHeight: 150, alignment: .leading)
              .clipShape(RoundedRectangle(cornerRadius: 8))
              .accessibilityLabel(label)
          }
        }
      }
    }
  }

  private func chip(_ title: String, symbol: String) -> some View {
    Label(title, systemImage: symbol).font(.caption).foregroundStyle(.secondary)
      .padding(.horizontal, 8).padding(.vertical, 4)
      .background(.quaternary, in: Capsule())
  }
}
