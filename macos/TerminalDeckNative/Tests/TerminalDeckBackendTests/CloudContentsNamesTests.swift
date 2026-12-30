import Testing
@testable import TerminalDeckBackend

/// [2c53933fb961] An ordinary name was taken for a code and sent to the phones and the web as "File". The same list as the
/// service (`cloud-shelf-s25-c4.test.ts`), the iPhone, Android and the web, so the one rule cannot drift apart.
@Suite("Cloud page: ordinary names are names, keys and codes never show")
struct CloudContentsNamesTests {
    static let names = [
        "QuarterlyFinancialReportSummary2026.xlsx",
        "Invoice 000012345678.pdf",
        "MeetingNotesWithTheWholeTeamInDubai.md",
        "THIS YEAR PLAN DONE",
        "quarterly-financial-report-final-v2.pdf",
        "meeting_notes_with_the_whole_team.md",
    ]
    static let codes = [
        "3f1c2a9b8d7e6f5a4b3c",
        "0b7f2c1e-1111-4222-8333-944445555666",
        "Wq7ZpL2mXc9RtY4vBn8KsJd3FgH6TaQe",
        "QWxhZGRpbjpvcGVuIHNlc2FtZQQWxhZGRpbg==",
        "K7QX 2MPA 9TRD LW4H",
        "ghp_q8Zr1TnVb5Kc0XyLs7Wd2HfJm4Pa9Eu3Rg6",
        // Keys with few or no digits: a two-step secret, all capitals, all small letters, small letters with digits.
        "JBSWYDPEHPKTXPNBVRMQFGHZLKWDCY2T",
        "KQXMZPALTRDWLWHFKQXMZPALTRDWLWHF",
        "qzxvkwjmtrplsdhgfbncyuaoeiqzxvkw",
        "abkdjwpq7trmzxvlskqw9pdnghtyrewq",
        "Two-step JBSWYDPEHPKTXPNBVRMQFGHZLKWDCYT.txt",
    ]

    @Test(arguments: names) func anOrdinaryNameIsShownWhole(_ name: String) {
        #expect(!BackendCloudContentsWords.looksLikeCode(name))
        #expect(BackendCloudContentsWords.plain(name) == name)
    }
    @Test(arguments: codes) func aKeyAnIdOrACodeIsNeverShown(_ code: String) {
        #expect(BackendCloudContentsWords.looksLikeCode(code))
        #expect(BackendCloudContentsWords.plain(code) == nil)
    }
}
