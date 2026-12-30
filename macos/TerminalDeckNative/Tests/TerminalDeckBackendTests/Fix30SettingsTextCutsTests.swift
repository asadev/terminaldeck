import Foundation
import Testing
@testable import TerminalDeckBackend
import TerminalDeckNativeCore

/// 30 Dec, joined test run, row 1: taking a table or a line out of a config.toml takes exactly that. The whole result is
/// compared byte for byte with what must stay.
@Suite("fix30: cuts in a TOML settings text")
struct Fix30SettingsTextCutsTests {
  typealias Fields = BackendArrivalAISettingsFields
  static let table = "[hooks.state.\"/Users/x/hooks.json:stop:0:0\"]\ntrusted_hash = \"sha256:a\""
  static let second = "[hooks.state.\"/Users/x/hooks.json:start:0:0\"]\ntrusted_hash = \"sha256:b\""

  /// The text without Codex's fingerprint tables, as `renamingKeys` leaves it.
  private func dropped(_ text: String) throws -> String {
    let made = try Fields.renamingKeys(Data(text.utf8), format: .toml) { name, _ in name.starts(with: ["hooks", "state"]) ? nil : name }
    return String(decoding: made, as: UTF8.self)
  }
  /// The text without some settings, as `render` leaves it.
  private func without(_ text: String, _ omitted: [String]...) throws -> String {
    let parsed = try Fields.parse(Data(text.utf8), format: .toml)
    return String(decoding: try Fields.render(parsed, values: parsed.values, omitted: Set(omitted.map(Fields.pointer))), as: UTF8.self)
  }

  @Test func theTableLastInTheFile() throws {
    #expect(try dropped("model = \"m\"\n\n" + Self.table + "\n") == "model = \"m\"\n")
    #expect(try dropped("model = \"m\"\n\n" + Self.table) == "model = \"m\"\n")
    #expect(try dropped("model = \"m\"\n" + Self.table + "\n\n") == "model = \"m\"\n\n")
    #expect(try dropped("model = \"m\"\n[hooks.state.x]") == "model = \"m\"\n")
  }
  @Test func theTableInTheMiddleWithTheNextTableRightUnderIt() throws {
    #expect(try dropped("model = \"m\"\n\n" + Self.table + "\n[projects.\"/a\"]\ntrust_level = \"trusted\"\n")
      == "model = \"m\"\n[projects.\"/a\"]\ntrust_level = \"trusted\"\n")
    #expect(try dropped("model = \"m\"\n\n" + Self.table + "\n\n[projects.\"/a\"]\ntrust_level = \"trusted\"\n")
      == "model = \"m\"\n\n[projects.\"/a\"]\ntrust_level = \"trusted\"\n")
    #expect(try dropped("[a]\n" + Self.table + "\n[b]\nc = 1\n") == "[a]\n[b]\nc = 1\n")
  }
  @Test func twoTablesInARow() throws {
    #expect(try dropped("m = 1\n" + Self.table + "\n" + Self.second + "\n[b]\nc = 1\n") == "m = 1\n[b]\nc = 1\n")
    #expect(try dropped("m = 1\n\n" + Self.table + "\n\n" + Self.second) == "m = 1\n")
  }
  @Test func theTableAsTheOnlyContent() throws {
    #expect(try dropped(Self.table + "\n") == "")
    #expect(try dropped(Self.table) == "")
    #expect(try dropped("\n" + Self.table + "\n" + Self.second) == "")
  }
  @Test func windowsLineBreaks() throws {
    func crlf(_ text: String) -> String { text.replacingOccurrences(of: "\n", with: "\r\n") }
    #expect(try dropped(crlf("m = 1\n\n" + Self.table + "\n[b]\nc = 1\n")) == crlf("m = 1\n[b]\nc = 1\n"))
    #expect(try dropped(crlf("m = 1\n" + Self.table)) == crlf("m = 1\n"))
    #expect(try without(crlf("[t] # c\na = 1\nb = 2\n"), ["t", "a"]) == crlf("[t] # c\nb = 2\n"))
  }
  @Test func hisCommentsStay() throws {
    #expect(try dropped("# one\n" + Self.table + " # two\n# three\n[b]\nc = 1\n") == "# one\n# three\n[b]\nc = 1\n")
    #expect(try dropped("[hooks.state.x] # gone\n# stays\nk = 1\n# last") == "# stays\n# last")
  }
  /// The same cut elsewhere: a setting taken out right under its table's line or under a comment.
  @Test func oneSettingRightUnderATableOrACommentLeavesTheLineAboveWhole() throws {
    #expect(try without("[t]\na = 1\nb = 2\n", ["t", "a"]) == "[t]\nb = 2\n")
    #expect(try without("# note\na = 1\nb = 2\n", ["a"]) == "# note\nb = 2\n")
    #expect(try without("[t]\na = 1", ["t", "a"]) == "[t]\n")
    #expect(try without("a = 1\nb = 2\n\nc = 3\n", ["b"], ["c"]) == "a = 1\n")
  }
  /// The same cut for a list of tables ([[...]]), taken out or replaced by another Mac's text without a line break above it.
  @Test func aListOfTablesUnderACommentLeavesTheCommentWhole() throws {
    let text = "# note\n[[list]]\nn = 1\n"
    #expect(try without(text, ["list"]) == "# note\n")
    let parsed = try Fields.parse(Data(text.utf8), format: .toml)
    #expect(try Fields.render(parsed, values: parsed.values) == Data(text.utf8))
    let other = try Fields.parse(Data("[[list]]\nn = 2\n".utf8), format: .toml).values
    #expect(String(decoding: try Fields.render(parsed, values: other), as: UTF8.self) == "# note\n[[list]]\nn = 2\n")
  }
}
