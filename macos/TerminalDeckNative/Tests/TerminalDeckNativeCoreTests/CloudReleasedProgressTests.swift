import Foundation
import Testing
@testable import TerminalDeckNativeCore

@Suite("Released Cloud progress — owner measurements, unknowns stay open")
struct CloudReleasedProgressTests {
  @Test func everyArrivingKindIsPresentAndAnAbsentOwnerIsNeverEmptyOrDone() {
    let rows = CloudReleasedProgress.rows([], caughtUp: true)
    #expect(rows.count == 17)
    #expect(Set(rows.map(\.id)).count == 17)
    // No row that can never settle: the Bin, the progress view and the built-in tools are not data that arrives.
    #expect(Set(rows.map(\.id)).isDisjoint(with: ["bin", "progress", "tools"]))
    #expect(rows.allSatisfy { $0.state == .coming && $0.measurement == nil })
    #expect(rows.allSatisfy { $0.wireValue["expected"] == .null && $0.wireValue["here"] == .null })
  }
  @Test func partialOwnerReportsRealLocalSubsetWithoutClaimingTheKindComplete() throws {
    let measured = try CloudReleasedProgress.Measurement(kind: .tasks, here: 5, coming: 2, waiting: 1)
    let row = CloudReleasedProgress.rows([measured], caughtUp: true).first { $0.kind == .tasks }!
    #expect(row.text == "5 here · at least 3 still coming")
    #expect(row.state == .coming)
    #expect(row.wireValue["expected"] == .null)
    #expect(measured.counts.items.value == 8)
  }
  @Test func fullOwnerWithPendingOriginalsStillWaits() throws {
    let m = try CloudReleasedProgress.Measurement(kind: .seats, here: 4, waiting: 1, complete: true)
    let row = CloudReleasedProgress.rows([m], caughtUp: true)[1]
    #expect(row.state == .coming)
    #expect(row.wireValue["expected"] == .string("5"))
  }
  @Test func onlyOwnerCompleteAndCaughtUpIsHere() throws {
    let m = try CloudReleasedProgress.Measurement(kind: .seats, here: 4, complete: true)
    #expect(CloudReleasedProgress.rows([m], caughtUp: false)[1].state == .coming)
    #expect(CloudReleasedProgress.rows([m], caughtUp: false)[1].wireValue["expected"] == .null)
    #expect(CloudReleasedProgress.rows([m], caughtUp: true)[1].state == .here)
  }
  @Test func explicitFullEmptyOwnerCanSayNothingToBring() throws {
    let m = try CloudReleasedProgress.Measurement(kind: .seats, here: 0, complete: true)
    #expect(CloudReleasedProgress.rows([m], caughtUp: true)[1].text == "Nothing to bring")
    let partial = try CloudReleasedProgress.Measurement(kind: .seats, here: 0)
    #expect(CloudReleasedProgress.rows([partial], caughtUp: true)[1].state == .coming)
  }
  @Test func aNoteIsSaidBesideTheNumberAndHoldsNothing() throws {
    let m = try CloudReleasedProgress.Measurement(kind: .code, here: 4, complete: true, note: "1 folder saved without its history")
    let row = try #require(CloudReleasedProgress.rows([m], caughtUp: true).first { $0.kind == .code })
    #expect(row.state == .here)
    #expect(row.text == "4 here · 1 folder saved without its history")
    #expect(row.wireValue["line"] == .string(row.text))
  }
  @Test func switchOffIsNotArrivalAndDoesNotExposeStaleCounts() throws {
    let m = try CloudReleasedProgress.Measurement(kind: .seats, here: 4, complete: true)
    let row = CloudReleasedProgress.rows([m], caughtUp: true, disabled: [.seats])[1]
    #expect(row.state == .off)
    #expect(row.text == "Sync is off")
    #expect(row.measurement == nil)
  }
  @Test func ambiguousOwnersCannotAuthorACompletionClaim() throws {
    let m = try CloudReleasedProgress.Measurement(kind: .seats, here: 4, complete: true)
    #expect(CloudReleasedProgress.rows([m, m], caughtUp: true)[1].measurement == nil)
  }
  @Test func invalidAndOverflowingCountsAreRefused() throws {
    #expect(throws: (any Error).self) { try CloudReleasedProgress.Measurement(kind: .code, here: -1) }
    #expect(throws: (any Error).self) { try CloudReleasedProgress.Measurement(kind: .code, here: Int64.max, coming: 1) }
    #expect(throws: (any Error).self) { try CloudReleasedProgress.Measurement(kind: .code, here: 1, bytesHere: -1) }
  }
  @Test func snapshotCarriesMeasurementsAndLocalRefreshReplacesThem() throws {
    var snapshot = CloudAccountSnapshot(phase: .signedIn, gate: .init(features: ["cloud"], storageEntitled: true))
    snapshot.placement = [try .init(kind: .seats, here: 1, complete: true)]
    #expect(snapshot.carried(phase: .paused, problem: nil).placement == snapshot.placement)
    #expect(snapshot.named("Person").placement == snapshot.placement)
    #expect(snapshot.withLocalProgress(coverage: [], waitingRecords: 0, blockedRecords: 0,
      baseline: nil, fetched: .zero, placement: []).placement == [])
    #expect(CloudAccountSnapshot.signedOut.placement == nil)
  }
  @Test func wireCountersRemainExactAboveJavascriptIntegerRange() throws {
    let m = try CloudReleasedProgress.Measurement(kind: .seats, here: 9_007_199_254_740_993, complete: true)
    #expect(CloudReleasedProgress.rows([m], caughtUp: true)[1].wireValue["here"] == .string("9007199254740993"))
  }
}
