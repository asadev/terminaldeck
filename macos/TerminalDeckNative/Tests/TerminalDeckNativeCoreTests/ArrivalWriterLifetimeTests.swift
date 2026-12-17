import Foundation
import Testing
import TerminalDeckNativeCore

@Suite(.serialized)
struct ArrivalWriterLifetimeTests {
  @Test func actualWriterCanRecheckItsHeldAuthority() throws {
    let lifetime = CloudArrivalWriteLifetime()
    var writes = 0
    try CloudArrivalWriteLifetime.$current.withValue(lifetime) {
      try lifetime.withMutation {
        try lifetime.check()
        try CloudArrivalWriteLifetime.withCurrentMutation {
          try lifetime.check()
          writes += 1
        }
      }
    }
    #expect(writes == 1)
  }

  @Test func revocationStillPreventsEveryNestedWriter() {
    let lifetime = CloudArrivalWriteLifetime()
    lifetime.invalidate()
    var wrote = false
    #expect(throws: CancellationError.self) {
      try lifetime.withMutation { wrote = true }
    }
    #expect(!wrote)
    #expect(!lifetime.isActive)
  }

  @Test func revocationInsideAnOwnerIsVisibleToItsNextCheck() throws {
    let lifetime = CloudArrivalWriteLifetime()
    try lifetime.withMutation {
      lifetime.invalidate()
      #expect(throws: CancellationError.self) { try lifetime.check() }
      #expect(throws: CancellationError.self) {
        try lifetime.withMutation { Issue.record("Revoked nested writer ran") }
      }
    }
  }
}
