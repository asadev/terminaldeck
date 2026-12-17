import Foundation

/// A drawing projection only. Never pass this text back to a provider or save it over a conversation.
public enum SavedConversationDisplay {
  public enum Part: Equatable, Sendable {
    case text(String)
    case picture(label: String, path: String)
    case marked
  }

  public static let restart = "Hoot stopped unexpectedly and is starting again."
  private static let marker = #"\[(?:[^\[\]]*?screenshot of\s+[^\[\]]*?|Annotate:[^\[\]]*?):\s+(/[^\[\]]+?)\s*\(\d+\s*[x×]\s*\d+\)\]"#

  public static func parts(_ raw: String) -> [Part] {
    var previousRestart = false
    let text = raw.components(separatedBy: "\n").filter { line in
      if isSystemLine(line) { return false }
      let recovery = line.trimmingCharacters(in: .whitespaces) == restart
      defer { if !line.trimmingCharacters(in: .whitespaces).isEmpty { previousRestart = recovery } }
      return !recovery || !previousRestart
    }.joined(separator: "\n")
    guard let regex = try? NSRegularExpression(pattern: marker, options: [.caseInsensitive]) else { return [.text(text)] }
    let matches = regex.matches(in: text, range: NSRange(text.startIndex..., in: text))
    var result: [Part] = []
    var start = text.startIndex
    for match in matches {
      guard let range = Range(match.range, in: text), range.lowerBound >= start,
            let path = Range(match.range(at: 1), in: text) else { continue }
      appendText(String(text[start..<range.lowerBound]), to: &result)
      let header = String(text[range]).lowercased()
      if header.hasPrefix("[annotate:") {
        result.append(.marked)
        // Selector, coordinates and page context belong to the capture, not to his message.
        let tail = text[range.upperBound...]
        let nextMarker = matches.first { $0.range.location > match.range.location }
          .flatMap { Range($0.range, in: text)?.lowerBound } ?? text.endIndex
        if let words = tail.range(of: "What should change:"), words.lowerBound < nextMarker {
          start = words.upperBound
        } else {
          start = range.upperBound
        }
      } else {
        let label = header.hasPrefix("[browser screenshot") ? "Browser picture"
          : header.hasPrefix("[ios simulator screenshot") ? "Simulator picture" : "Picture"
        result.append(.picture(label: label, path: String(text[path])))
        start = range.upperBound
      }
    }
    appendText(String(text[start...]), to: &result)
    return result
  }

  public static func isSystemLine(_ line: String) -> Bool {
    // Recognise machine envelopes; ordinary prose such as [draft] and array[index] is still prose.
    line.trimmingCharacters(in: .whitespaces).range(
      of: #"^\[(?:[a-z0-9_-]*diagnostic[a-z0-9_-]*|system(?:[-_ ](?:reminder|message|status))?|ede_[a-z0-9_-]+)\](?:\s|$)"#,
      options: [.regularExpression, .caseInsensitive]) != nil
  }

  /// Suppress only repeated recovery notices, with no changes to event identities or source bytes.
  public static func visibleIndices(_ texts: [String]) -> [Int] {
    var previousRestart = false
    return texts.indices.filter { index in
      let shown = parts(texts[index])
      guard !shown.isEmpty else { return false }
      let recovery = shown == [.text(restart)]
      defer { previousRestart = recovery }
      return !recovery || !previousRestart
    }
  }

  private static func appendText(_ text: String, to parts: inout [Part]) {
    let words = text.trimmingCharacters(in: .whitespacesAndNewlines)
    if !words.isEmpty { parts.append(.text(words)) }
  }
}
