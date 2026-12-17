import Foundation
import Testing
@testable import TerminalDeckBackend
@testable import TerminalDeckNative
@testable import TerminalDeckNativeCore

/// Synthetic accounts and the retained B3 encrypted fixture only. No Keychain, provider,
/// service, application or process is opened. Written for the later joined proof; not run here.
@Suite(.serialized)
@MainActor
final class ArrivalG4Tests {
  private typealias Fields = BackendArrivalDeclaredFields
  typealias Codec = ArrivalPortableDocumentCodec

  private func original(_ bytes: Data, record: String = "g4-document", version: String = UUID().uuidString.lowercased(),
    parents: [String: BackendArrivalKeys.Sealed] = [:]) throws -> Fields.Original {
    let entry = ArrivalEntry(kind: "keys", recordId: record, projectId: nil, rootId: nil,
      versionId: version, parents: parents.keys.sorted(), originDeviceId: B3Fixture.device, modifiedAt: 147,
      storageClass: .secrets, keyEpoch: 1, platforms: [.macos], payloadType: "td-g4-document-1",
      payload: .init(.object([])), rawBytes: try .init(Int64(bytes.count)), rawSha256: Codec.hash(bytes), slices: [])
    return try .init(subject: B3Fixture.subject.sub, entry: entry, parents: parents)
  }
  private func owner(_ bytes: Data, format: Codec.Format = .json, pointer: String = "/credential",
    ownership: Fields.Ownership = .secret(owner: "fixture-credential-owner")) throws -> Fields.DocumentOwner {
    let document = try Codec.read(bytes, format: format)
    return try .init(id: "fixture-format-owner", format: format, declarations: [
      .init(pointer: pointer, expected: document.value(at: pointer), ownership: ownership,
        changedAt: 147, by: B3Fixture.device, span: document.spans[pointer])
    ])
  }
  private func withCustody(_ operation: (B3Fixture) async throws -> Void) async throws {
    let fixture = try await B3Fixture.make()
    do {
      try await BackendArrivalW3Keys.$mutationAuthority.withValue(.init(account: fixture.lifetime, attachment: .init())) {
        try await operation(fixture)
      }
    } catch {
      let failure = error
      await fixture.graph.seal()
      do { try fixture.cleanup() }
      catch { Issue.record("Scratch custody cleanup failed after the test operation") }
      throw failure
    }
    await fixture.graph.seal()
    try fixture.cleanup()
  }
  private let json = Data(#"{ "credential": "synthetic-value", "note": "keep /Users/source prose", "n": 9007199254740993 }"#.utf8)

  @Test(arguments: [Codec.Format.json, .toml, .mcp, .plist])
  func allFormatOwnersSeparateOrdinaryAndExactEncryptedOriginal(format: Codec.Format) async throws {
    try await withCustody { fixture in
      let bytes: Data
      switch format {
      case .json, .mcp: bytes = json
      case .toml: bytes = Data("# preserved\r\ncredential = 'synthetic-value' # owner comment\r\nn = 9_007\r\n".utf8)
      case .plist:
        bytes = try PropertyListSerialization.data(fromPropertyList: ["credential": "synthetic-value", "blob": Data([0, 1, 255])] as [String: Any], format: .xml, options: 0)
      }
      let declaration = try owner(bytes, format: format)
      let projection = try await Fields.project(bytes: bytes, owner: declaration, original: original(bytes), secrets: fixture.access)
      #expect(!String(decoding: projection.ordinary, as: UTF8.self).contains("synthetic-value"))
      #expect(projection.protectedFields.count == 3)
      #expect(try await Fields.restore(projection, documentFormat: format, secrets: fixture.access) == bytes)
      let portable = try Codec.read(projection.ordinary, format: format)
      #expect(try portable.value(at: "/credential") != declaration.declarations[0].expected)
    }
  }

  @Test func binaryPlistKeepsOriginalBytesAndTypedUnknownValues() async throws {
    try await withCustody { fixture in
      let bytes = try PropertyListSerialization.data(fromPropertyList: ["credential": "synthetic-value",
        "date": Date(timeIntervalSince1970: 123), "data": Data([0, 255]), "truth": true,
        "array": ["x", "y"]] as [String: Any], format: .binary, options: 0)
      let declaration = try owner(bytes, format: .plist)
      let projection = try await Fields.project(bytes: bytes, owner: declaration, original: original(bytes), secrets: fixture.access)
      #expect(projection.ordinary.starts(with: Data("bplist00".utf8)))
      #expect(try await Fields.restore(projection, documentFormat: .plist, secrets: fixture.access) == bytes)
      let before = try Codec.read(bytes, format: .plist), after = try Codec.read(projection.ordinary, format: .plist)
      #expect(try before.value(at: "/data") == after.value(at: "/data"))
      #expect(try before.value(at: "/date") == after.value(at: "/date"))
      #expect(try before.value(at: "/truth") == after.value(at: "/truth"))
    }
  }

  @Test func exactG04JSONInterfaceConsumesRetainedFieldsAndOriginalScope() async throws {
    try await withCustody { fixture in
      let fields: [String: BackendArrivalAISettings.Field] = ["/credential": .init(value: .init(.string("synthetic-value")),
        changedAt: 147, by: B3Fixture.device, bindings: [.init(pointer: "", projection: .secret("fixture-credential-owner"))])]
      let input = try original(json)
      let projection = try await Fields.$original.withValue(input) {
        try await Fields.project(bytes: json, format: BackendArrivalAISettings.Format.json, declarations: fields, secrets: fixture.access)
      }
      #expect(try await Fields.restore(projection, format: BackendArrivalAISettings.Format.json, secrets: fixture.access) == json)
    }
  }

  @Test func exactG04TOMLAtomicArraySectionsUseIndependentStatementSpans() async throws {
    try await withCustody { fixture in
      let bytes = Data("[[tools]]\nname = 'one'\ncredential = 'first'\n[[tools]]\nname = 'two'\ncredential = 'second'\n".utf8)
      let parsed = try BackendArrivalAISettingsFields.parse(bytes, format: .toml)
      let value = try #require(parsed.values["/tools"])
      let fields: [String: BackendArrivalAISettings.Field] = ["/tools": .init(value: value, changedAt: 147,
        by: B3Fixture.device, bindings: [
          .init(pointer: "/$statement/1/credential", projection: .secret("first-owner")),
          .init(pointer: "/$statement/3/credential", projection: .secret("second-owner"))
        ])]
      let projection = try await Fields.$original.withValue(original(bytes)) {
        try await Fields.project(bytes: bytes, format: BackendArrivalAISettings.Format.toml, declarations: fields, secrets: fixture.access)
      }
      let projected = try Codec.read(projection.ordinary, format: .toml)
      #expect(try projected.value(at: "/tools/0/name") == .string("one"))
      #expect(try projected.value(at: "/tools/1/name") == .string("two"))
      #expect(try await Fields.restore(projection, format: BackendArrivalAISettings.Format.toml, secrets: fixture.access) == bytes)
    }
  }

  @Test func missingOriginalOwnerDoesNotInventAnIdentity() async throws {
    try await withCustody { fixture in
      await #expect(throws: Fields.Failure.missingOriginalOwner) {
        _ = try await Fields.project(bytes: json, format: BackendArrivalAISettings.Format.json, declarations: [:], secrets: fixture.access)
      }
    }
  }

  @Test func staleOwnerValueRefusesBeforeSealing() async throws {
    try await withCustody { fixture in
      let changed = Data(#"{"credential":"different","note":"keep"}"#.utf8)
      await #expect(throws: Fields.Failure.changed) {
        _ = try await Fields.project(bytes: changed, owner: owner(json), original: original(changed), secrets: fixture.access)
      }
    }
  }

  @Test func staleTOMLSpanRefusesEvenWhenTheValueIsUnchanged() async throws {
    try await withCustody { fixture in
      let first = Data("credential = 'synthetic-value'\n".utf8)
      let moved = Data("# a concurrent edit\ncredential = 'synthetic-value'\n".utf8)
      await #expect(throws: Codec.Failure.staleSpan) {
        _ = try await Fields.project(bytes: moved, owner: owner(first, format: .toml), original: original(moved), secrets: fixture.access)
      }
    }
  }

  @Test func unknownNamesAreNotSecretOrPathHeuristics() async throws {
    try await withCustody { fixture in
      let bytes = Data(#"{"credential":"synthetic-value","password_help":"literal prose","path_description":"/Users/source is prose"}"#.utf8)
      let projection = try await Fields.project(bytes: bytes, owner: owner(bytes), original: original(bytes), secrets: fixture.access)
      let value = try Codec.read(projection.ordinary, format: .json)
      #expect(try value.value(at: "/password_help") == .string("literal prose"))
      #expect(try value.value(at: "/path_description") == .string("/Users/source is prose"))
    }
  }

  @Test func mcpSchemaProtectsStructuredEnvironmentHeadersAndURLsWithEscapedNames() async throws {
    try await withCustody { fixture in
      let bytes = Data(#"{"mcpServers":{"odd/name~":{"command":"tool","env":{"UNUSUAL_NAME":"synthetic-value"},"headers":{"X-Special":"synthetic-header"},"url":"https://example.test/?key=synthetic-query","description":"password is a word"}}}"#.utf8)
      let declaration = try Fields.DocumentOwner.mcp(id: "mcp-owner", bytes: bytes, changedAt: 147, by: B3Fixture.device)
      #expect(Set(declaration.declarations.map(\.pointer)) == ["/mcpServers/odd~1name~0/env", "/mcpServers/odd~1name~0/headers", "/mcpServers/odd~1name~0/url"])
      let projection = try await Fields.project(bytes: bytes, owner: declaration, original: original(bytes), secrets: fixture.access)
      let text = String(decoding: projection.ordinary, as: UTF8.self)
      #expect(!text.contains("synthetic-value") && !text.contains("synthetic-header") && !text.contains("synthetic-query"))
      #expect(text.contains("password is a word"))
      #expect(try await Fields.restore(projection, documentFormat: .mcp, secrets: fixture.access) == bytes)
    }
  }

  @Test func keychainReferenceStaysProtectedWithoutAnyKeychainOperation() async throws {
    try await withCustody { fixture in
      let declaration = try owner(json, ownership: .keychainReference(owner: "app-managed-identity-owner"))
      let projection = try await Fields.project(bytes: json, owner: declaration, original: original(json), secrets: fixture.access)
      #expect(!String(decoding: projection.ordinary, as: UTF8.self).contains("synthetic-value"))
      #expect(try await Fields.restore(projection, format: .json, secrets: fixture.access) == json)
    }
  }

  @Test func portablePathsOnlyChangeDeclaredValuesAndKeepTheRawOriginal() async throws {
    try await withCustody { fixture in
      let bytes = Data(#"{"cwd":"/Users/source/project","description":"/Users/source/project"}"#.utf8)
      let path = try PortablePath(anchor: .project, projectId: "project", rootId: "root", segments: ["child"])
      let declaration = try owner(bytes, pointer: "/cwd", ownership: .path(path))
      let projection = try await Fields.project(bytes: bytes, owner: declaration, original: original(bytes), secrets: fixture.access)
      let value = try Codec.read(projection.ordinary, format: .json)
      #expect(try value.value(at: "/cwd") == .string(path.template))
      #expect(try value.value(at: "/description") == .string("/Users/source/project"))
      #expect(try await Fields.restore(projection, format: .json, secrets: fixture.access) == bytes)
    }
  }

  @Test func independentReadbackAllowsKeyOrderWhitespaceAndEquivalentNumbers() throws {
    let before = Data(#"{"x": 1.00, "large":9007199254740993,"s":"x"}"#.utf8)
    let after = Data(#"{ "s":"x", "large":9007199254740993, "x":1e0 }"#.utf8)
    try Codec.verifyReadback(after, expected: before, format: .json)
    #expect(try Codec.normalizedHash(before, format: .json) == Codec.normalizedHash(after, format: .json))
  }

  @Test func independentReadbackDetectsPrecisionLossBeyondDouble() throws {
    #expect(throws: Codec.Failure.readbackMismatch) {
      try Codec.verifyReadback(Data(#"{"n":9007199254740992}"#.utf8), expected: Data(#"{"n":9007199254740993}"#.utf8), format: .json)
    }
  }

  @Test func independentReadbackRejectsAChangedUnprojectedField() async throws {
    try await withCustody { fixture in
      let declaration = try owner(json)
      let projection = try await Fields.project(bytes: json, owner: declaration, original: original(json), secrets: fixture.access)
      let bytes = try Codec.replacing(Codec.read(json, format: .json), values: ["/note": .string("changed")])
      #expect(throws: Codec.Failure.readbackMismatch) {
        try Fields.verifyReadback(bytes, projection: projection, owner: declaration, resolved: ["/credential": .string("synthetic-value")])
      }
    }
  }

  @Test func independentReadbackRejectsAWriterEchoingRawPortableBytes() async throws {
    try await withCustody { fixture in
      let declaration = try owner(json)
      let projection = try await Fields.project(bytes: json, owner: declaration, original: original(json), secrets: fixture.access)
      #expect(throws: Codec.Failure.readbackMismatch) {
        try Fields.verifyReadback(projection.ordinary, projection: projection, owner: declaration, resolved: ["/credential": .string("synthetic-value")])
      }
    }
  }

  @Test func readbackCannotAuthorizeItsOwnChangedSecret() async throws {
    try await withCustody { fixture in
      let declaration = try owner(json)
      let projection = try await Fields.project(bytes: json, owner: declaration, original: original(json), secrets: fixture.access)
      #expect(throws: Fields.Failure.changed) {
        try Fields.verifyReadback(json, projection: projection, owner: declaration, resolved: ["/credential": .string("different")])
      }
    }
  }

  @Test func omittedOrExtraResolvedFieldsNeverShortenVerification() async throws {
    try await withCustody { fixture in
      let declaration = try owner(json)
      let projection = try await Fields.project(bytes: json, owner: declaration, original: original(json), secrets: fixture.access)
      #expect(throws: Fields.Failure.invalidDeclaration) {
        try Fields.verifyReadback(json, projection: projection, owner: declaration, resolved: [:])
      }
      #expect(throws: Fields.Failure.invalidDeclaration) {
        try Fields.verifyReadback(json, projection: projection, owner: declaration,
          resolved: ["/credential": .string("synthetic-value"), "/note": .string("hide a change")])
      }
    }
  }

  @Test func wrongFormatCannotOpenTheSameProtectedProjection() async throws {
    try await withCustody { fixture in
      let projection = try await Fields.project(bytes: json, owner: owner(json), original: original(json), secrets: fixture.access)
      await #expect(throws: Fields.Failure.wrongFormat) { _ = try await Fields.restore(projection, format: .toml, secrets: fixture.access) }
    }
  }

  @Test func swappingFieldMaterialFromAnotherOriginalRefuses() async throws {
    try await withCustody { fixture in
      let first = try await Fields.project(bytes: json, owner: owner(json), original: original(json), secrets: fixture.access)
      let second = try await Fields.project(bytes: json, owner: owner(json), original: original(json), secrets: fixture.access)
      var fields = first.protectedFields
      fields["/credential"] = second.protectedFields["/credential"]
      let changed = Fields.Projection(ordinary: first.ordinary, protectedFields: fields)
      await #expect(throws: Fields.Failure.wrongReference) { _ = try await Fields.restore(changed, format: .json, secrets: fixture.access) }
    }
  }

  @Test func removingEncryptedCustodyNeverBecomesAnOrdinaryOnlySuccess() async throws {
    try await withCustody { fixture in
      let projection = try await Fields.project(bytes: json, owner: owner(json), original: original(json), secrets: fixture.access)
      let stripped = Fields.Projection(ordinary: projection.ordinary, protectedFields: [:])
      await #expect(throws: Fields.Failure.wrongReference) { _ = try await Fields.restore(stripped, format: .json, secrets: fixture.access) }
    }
  }

  @Test func ordinaryProjectionTamperIsBoundByTheEncryptedManifest() async throws {
    try await withCustody { fixture in
      let projection = try await Fields.project(bytes: json, owner: owner(json), original: original(json), secrets: fixture.access)
      let changed = Fields.Projection(ordinary: projection.ordinary + Data(" ".utf8), protectedFields: projection.protectedFields)
      await #expect(throws: Fields.Failure.changed) { _ = try await Fields.restore(changed, format: .json, secrets: fixture.access) }
    }
  }

  @Test func encryptedParentCustodySurvivesRoundTrip() async throws {
    try await withCustody { fixture in
      let parentOriginal = try original(json)
      let parent = try await Fields.project(bytes: json, owner: owner(json), original: parentOriginal, secrets: fixture.access)
      let childOriginal = try original(json, parents: [parentOriginal.entry.versionId: Fields.originalMaterial(parent)])
      let child = try await Fields.project(bytes: json, owner: owner(json), original: childOriginal, secrets: fixture.access)
      #expect(try await Fields.restore(child, format: .json, secrets: fixture.access) == json)
      #expect(childOriginal.entry.parents == [parentOriginal.entry.versionId])
    }
  }

  @Test func authenticButWrongParentVersionRefuses() async throws {
    try await withCustody { fixture in
      let parent = try await Fields.project(bytes: json, owner: owner(json), original: original(json), secrets: fixture.access)
      let child = try original(json, parents: [UUID().uuidString.lowercased(): Fields.originalMaterial(parent)])
      await #expect(throws: Fields.Failure.wrongParent) {
        _ = try await Fields.project(bytes: json, owner: owner(json), original: child, secrets: fixture.access)
      }
    }
  }

  @Test func authenticParentFromAnotherRecordRefuses() async throws {
    try await withCustody { fixture in
      let parentOriginal = try original(json, record: "other-record")
      let parent = try await Fields.project(bytes: json, owner: owner(json), original: parentOriginal, secrets: fixture.access)
      let child = try original(json, parents: [parentOriginal.entry.versionId: Fields.originalMaterial(parent)])
      await #expect(throws: Fields.Failure.wrongParent) {
        _ = try await Fields.project(bytes: json, owner: owner(json), original: child, secrets: fixture.access)
      }
    }
  }

  @Test func missingParentDescriptorRefusesInsteadOfCreatingNewAncestry() async throws {
    let entry = try original(json).entry
    let changed = ArrivalEntry(kind: entry.kind, recordId: entry.recordId, projectId: nil, rootId: nil,
      versionId: entry.versionId, parents: [UUID().uuidString.lowercased()], originDeviceId: entry.originDeviceId,
      modifiedAt: entry.modifiedAt, storageClass: entry.storageClass, keyEpoch: 1, platforms: [.macos],
      payloadType: entry.payloadType, payload: entry.payload, rawBytes: entry.rawBytes, rawSha256: entry.rawSha256, slices: [])
    #expect(throws: Fields.Failure.invalidOriginal) { _ = try Fields.Original(subject: B3Fixture.subject.sub, entry: changed) }
  }

  @Test func wrongOriginalTaskScopeRefusesRestore() async throws {
    try await withCustody { fixture in
      let projection = try await Fields.project(bytes: json, owner: owner(json), original: original(json), secrets: fixture.access)
      try await Fields.$original.withValue(original(json)) {
        await #expect(throws: Fields.Failure.invalidOriginal) { _ = try await Fields.restore(projection, format: .json, secrets: fixture.access) }
      }
    }
  }

  @Test func aChangedAccountCannotReadPriorFieldCustody() async throws {
    try await withCustody { fixture in
      let projection = try await Fields.project(bytes: json, owner: owner(json), original: original(json), secrets: fixture.access)
      let old = try #require(await fixture.local.read())
      await fixture.local.saveVerified(.init(subject: .init(issuer: B3Fixture.subject.issuer, sub: "foreign-account"),
        deviceId: old.deviceId, epoch: old.epoch, version: old.version, root: old.root,
        recoveryPublicKey: old.recoveryPublicKey, acknowledged: true, recoveryWords: false))
      await #expect(throws: CloudFailure.secretsLocked) { _ = try await Fields.restore(projection, format: .json, secrets: fixture.access) }
    }
  }

  @Test func sourceDigestMustMatchTheActualOriginal() async throws {
    try await withCustody { fixture in
      await #expect(throws: Fields.Failure.invalidOriginal) {
        _ = try await Fields.project(bytes: json, owner: owner(json), original: original(Data("other bytes".utf8)), secrets: fixture.access)
      }
    }
  }

  @Test func verifiedCatalogAdoptionUsesReopenedFormatReadbackAndRetainsReceipt() async throws {
    try await withCustody { fixture in
      let input = try original(json)
      let projection = try await Fields.project(bytes: json, owner: owner(json), original: input, secrets: fixture.access)
      let index = try await B3SignedIndex.make(fixture, entries: [input.entry])
      let destination = fixture.directory.appendingPathComponent("normalized-settings.json")
      try json.write(to: destination)
      let reopened = try Data(contentsOf: destination)
      let adoption = try await Fields.adoption(projection, format: .json, original: input, index: index,
        readback: reopened, resolved: ["/credential": .string("synthetic-value")], secrets: fixture.access)
      let account = fixture.lifetime, attachment = CloudArrivalWriteLifetime()
      var accepted = false
      try BackendArrivalW3Keys.$mutationAuthority.withValue(.init(account: account, attachment: attachment)) {
        try Fields.commit(adoption, readback: reopened) { receipt in
          #expect(receipt.original == input)
          #expect(receipt.publication == index.publication)
          accepted = true
        }
      }
      #expect(accepted)
    }
  }

  @Test func authenticReceiptForADifferentOriginalDoesNotAuthorizeAdoption() async throws {
    try await withCustody { fixture in
      let input = try original(json)
      let projection = try await Fields.project(bytes: json, owner: owner(json), original: input, secrets: fixture.access)
      let index = try await B3SignedIndex.make(fixture, entries: [original(json, record: "another").entry])
      await #expect(throws: Fields.Failure.invalidReceipt) {
        _ = try await Fields.adoption(projection, format: .json, original: input, index: index,
          readback: json, resolved: ["/credential": .string("synthetic-value")], secrets: fixture.access)
      }
    }
  }

  @Test(arguments: [false, true])
  func bothAccountAndAttachmentCancellationFenceTheFinalOwnerCommit(cancelAttachment: Bool) async throws {
    try await withCustody { fixture in
      let input = try original(json)
      let projection = try await Fields.project(bytes: json, owner: owner(json), original: input, secrets: fixture.access)
      let index = try await B3SignedIndex.make(fixture, entries: [input.entry])
      let adoption = try await Fields.adoption(projection, format: .json, original: input, index: index,
        readback: json, resolved: ["/credential": .string("synthetic-value")], secrets: fixture.access)
      let account = fixture.lifetime, attachment = CloudArrivalWriteLifetime()
      var writes = 0
      try BackendArrivalW3Keys.$mutationAuthority.withValue(.init(account: account, attachment: attachment)) {
        if cancelAttachment { attachment.invalidate() } else { account.invalidate() }
        #expect(throws: CancellationError.self) { try Fields.commit(adoption, readback: json) { _ in writes += 1 } }
      }
      #expect(writes == 0)
    }
  }

  @Test func adoptionCannotCommitWithoutThePairedAuthority() async throws {
    try await withCustody { fixture in
      let input = try original(json)
      let projection = try await Fields.project(bytes: json, owner: owner(json), original: input, secrets: fixture.access)
      let index = try await B3SignedIndex.make(fixture, entries: [input.entry])
      let adoption = try await Fields.adoption(projection, format: .json, original: input, index: index,
        readback: json, resolved: ["/credential": .string("synthetic-value")], secrets: fixture.access)
      BackendArrivalW3Keys.$mutationAuthority.withValue(nil) {
        #expect(throws: Fields.Failure.unavailable) { try Fields.commit(adoption, readback: json) { _ in Issue.record("unfenced commit") } }
      }
    }
  }

  @Test func changedReadbackAtFinalCommitCannotBeAcknowledged() async throws {
    try await withCustody { fixture in
      let input = try original(json)
      let projection = try await Fields.project(bytes: json, owner: owner(json), original: input, secrets: fixture.access)
      let index = try await B3SignedIndex.make(fixture, entries: [input.entry])
      let adoption = try await Fields.adoption(projection, format: .json, original: input, index: index,
        readback: json, resolved: ["/credential": .string("synthetic-value")], secrets: fixture.access)
      try BackendArrivalW3Keys.$mutationAuthority.withValue(.init(account: fixture.lifetime, attachment: .init())) {
        #expect(throws: Fields.Failure.changed) {
          try Fields.commit(adoption, readback: json + Data(" ".utf8)) { _ in Issue.record("changed destination acknowledged") }
        }
      }
    }
  }

  @Test(arguments: ["off", "legacy", "free", "absent-owner"])
  func retainedFactoryGateKeepsProjectionAndKeyAccessInert(state: String) async throws {
    let attachment = try await NativeArrivalW3KeysFactory.make(enabled: state != "off" && state != "legacy",
      entitled: state != "free", ownersAvailable: state != "absent-owner", resolve: {
        Issue.record("A refused factory reached field projection and encrypted owners")
        throw Fields.Failure.unavailable
      }, lifetime: .init(), check: { Issue.record("inactive owner checked") },
      unlock: { Issue.record("inactive key unlocked")
        throw Fields.Failure.unavailable }, changed: {})
    #expect(attachment.source == nil && attachment.placement == nil && attachment.manual == nil)
    await attachment.stop()
  }

  @Test func trueZeroDocumentIsDistinctFromFailedOrMissingInventory() async throws {
    try await withCustody { fixture in
      let bytes = Data("{}".utf8)
      let empty = try Fields.DocumentOwner(id: "zero-owner", format: .json, declarations: [])
      let projection = try await Fields.project(bytes: bytes, owner: empty, original: original(bytes), secrets: fixture.access)
      #expect(try await Fields.restore(projection, format: .json, secrets: fixture.access) == bytes)
      #expect(throws: Codec.Failure.malformed) { _ = try Codec.read(Data(), format: .json) }
      await #expect(throws: Codec.Failure.malformed) {
        _ = try await Fields.project(bytes: Data(), owner: empty, original: original(Data()), secrets: fixture.access)
      }
      let paths = try BackendArrivalPaths(anchors: [.init(identity: .init(anchor: .home), localPath: fixture.directory.path)])
      func ports(complete: Bool) -> BackendArrivalAISettings.CapturePorts {
        .init(inventory: { .init(sources: [], complete: complete) },
          read: { _ in Issue.record("zero/failed inventory read a source")
            throw Fields.Failure.unavailable },
          disposition: { _ in throw Fields.Failure.unavailable },
          lock: { _ in Issue.record("zero/failed inventory sealed a value")
            throw Fields.Failure.unavailable },
          asset: { _ in throw Fields.Failure.unavailable }, paths: paths)
      }
      await #expect(throws: BackendArrivalAISettings.Failure.incompleteInventory) {
        _ = try await BackendArrivalAISettings.capture(by: B3Fixture.device, at: 147, ports: ports(complete: false))
      }
      let zero = try await BackendArrivalAISettings.capture(by: B3Fixture.device, at: 147, ports: ports(complete: true))
      #expect(zero.complete && zero.records.isEmpty)
      await fixture.graph.seal()
      await #expect(throws: BackendArrivalB3SecretAccess.Failure.self) {
        _ = try await Fields.project(bytes: bytes, owner: empty, original: original(bytes), secrets: fixture.access)
      }
    }
  }

  @Test func largeDeclaredValuesDoNotUseTheOldEightMiBHelperCap() async throws {
    try await withCustody { fixture in
      let value = String(repeating: "x", count: 8 * 1024 * 1024 + 65)
      let bytes = Data(("{\"credential\":\"" + value + "\"}").utf8)
      let projection = try await Fields.project(bytes: bytes, owner: owner(bytes), original: original(bytes), secrets: fixture.access)
      #expect(projection.ordinary.count < bytes.count)
      #expect(try await Fields.restore(projection, format: .json, secrets: fixture.access) == bytes)
    }
  }

  @Test(arguments: [Codec.Format.json, .toml, .mcp, .plist])
  func duplicateKeysRefuseBeforeAnOwnerCanLoseAValue(format: Codec.Format) throws {
    let bytes: Data
    switch format {
    case .json, .mcp: bytes = Data(#"{"credential":"one","credential":"two"}"#.utf8)
    case .toml: bytes = Data("credential='one'\ncredential='two'\n".utf8)
    case .plist: bytes = Data("<?xml version=\"1.0\"?><plist version=\"1.0\"><dict><key>credential</key><string>one</string><key>credential</key><string>two</string></dict></plist>".utf8)
    }
    #expect(throws: Codec.Failure.duplicateField) { _ = try Codec.read(bytes, format: format) }
  }

  @Test func overlappingDeclarationsNeverExposePartOfAProtectedContainer() throws {
    let bytes = Data(#"{"credential":{"nested":"synthetic"}}"#.utf8)
    let document = try Codec.read(bytes, format: .json)
    #expect(throws: Codec.Failure.overlappingFields) {
      _ = try Fields.DocumentOwner(id: "owner", format: .json, declarations: [
        .init(pointer: "/credential", expected: document.value(at: "/credential"), ownership: .secret(owner: "a"), changedAt: 1, by: "a"),
        .init(pointer: "/credential/nested", expected: .string("synthetic"), ownership: .secret(owner: "b"), changedAt: 1, by: "a")
      ])
    }
  }

  @Test func taskCancellationBeforeProjectionDoesNotReturnAReceipt() async throws {
    try await withCustody { fixture in
      let task = Task {
        withUnsafeCurrentTask { $0?.cancel() }
        return try await Fields.project(bytes: json, owner: owner(json), original: original(json), secrets: fixture.access)
      }
      await #expect(throws: CancellationError.self) { _ = try await task.value }
    }
  }

  @Test func retainedMCPDoorCannotReadBinWhileResolvingProtectedProjection() async throws {
    try await withCustody { fixture in
      let bound = try await B3SessionFixture.make(fixture)
      let access = BackendDeckToolsAppAccess(caller: { _ in .init(kind: .local) }, knownFolder: { _, _ in "fixture" },
        session: { _, _ in .object([]) }, runnableProject: { _, _ in "fixture" }, rpc: { _ in throw CloudFailure.unavailable },
        authorize: { _, _, _, _, _, _ in }, record: { _, _, _, _ in })
      let tools = try await bound.session.tools(access: access)
      #expect(!tools.contains { $0.id.lowercased().contains("bin") || $0.id.lowercased().contains("purge") })
      _ = try await Fields.project(bytes: json, owner: owner(json), original: original(json), secrets: fixture.access)
      #expect(await bound.calls.binReads == 0)
      await bound.session.stop()
      #expect(fixture.lifetime.isActive)
    }
  }

  @Test(arguments: [false, true])
  func protectedTOMLContainersRedactEveryLeafWithoutDiscardingTables(arrayTable: Bool) async throws {
    try await withCustody { fixture in
      let text = arrayTable
        ? "note = 'ordinary'\n[[credentials]]\nx = 'first'\n[[credentials]]\nx = 'second'\n"
        : "note = 'ordinary'\n[credentials]\nx = 'first'\ny = { nested = 'second' }\n"
      let bytes = Data(text.utf8)
      let declaration = try owner(bytes, format: .toml, pointer: "/credentials")
      let projection = try await Fields.project(bytes: bytes, owner: declaration, original: original(bytes), secrets: fixture.access)
      let portable = String(decoding: projection.ordinary, as: UTF8.self)
      #expect(!portable.contains("'first'") && !portable.contains("'second'"))
      #expect(try Codec.read(projection.ordinary, format: .toml).value(at: "/note") == .string("ordinary"))
      #expect(try await Fields.restore(projection, documentFormat: .toml, secrets: fixture.access) == bytes)
      try Fields.verifyReadback(bytes, projection: projection, owner: declaration,
        resolved: ["/credentials": declaration.declarations[0].expected])
    }
  }

  @Test func acceptedReceiptReopensThroughTheSameEncryptedCustody() async throws {
    try await withCustody { fixture in
      let input = try original(json)
      let projection = try await Fields.project(bytes: json, owner: owner(json), original: input, secrets: fixture.access)
      let index = try await B3SignedIndex.make(fixture, entries: [input.entry])
      let accepted = try await Fields.adoption(projection, format: .json, original: input, index: index,
        readback: json, resolved: ["/credential": .string("synthetic-value")], secrets: fixture.access)
      let reopened = try await Fields.reopenAdoption(accepted.sealedReceipt, original: input, index: index, secrets: fixture.access)
      #expect(reopened.original == accepted.original)
      #expect(reopened.publication == accepted.publication)
      #expect(reopened.material == accepted.material)
      #expect(reopened.normalizedHash == accepted.normalizedHash)
    }
  }

  @Test func acceptedReceiptCannotBeReboundToANewerAuthenticPublication() async throws {
    try await withCustody { fixture in
      let input = try original(json)
      let projection = try await Fields.project(bytes: json, owner: owner(json), original: input, secrets: fixture.access)
      let first = try await B3SignedIndex.make(fixture, entries: [input.entry])
      let accepted = try await Fields.adoption(projection, format: .json, original: input, index: first,
        readback: json, resolved: ["/credential": .string("synthetic-value")], secrets: fixture.access)
      let newer = try await B3SignedIndex.make(fixture, entries: [input.entry], generation: 2)
      await #expect(throws: Fields.Failure.invalidReceipt) {
        _ = try await Fields.reopenAdoption(accepted.sealedReceipt, original: input, index: newer, secrets: fixture.access)
      }
    }
  }

  @Test func everyEncryptedParentDependencyIsExposedForTheCommonPublisher() async throws {
    try await withCustody { fixture in
      let parentInput = try original(json)
      let parent = try await Fields.project(bytes: json, owner: owner(json), original: parentInput, secrets: fixture.access)
      let childInput = try original(json, parents: [parentInput.entry.versionId: Fields.originalMaterial(parent)])
      let child = try await Fields.project(bytes: json, owner: owner(json), original: childInput, secrets: fixture.access)
      for material in parent.protectedFields.values { #expect(child.protectedFields.values.contains(material)) }
      let missing = try #require(child.protectedFields.first { $0.value == parent.protectedFields["/credential"] })
      var incomplete = child.protectedFields
      incomplete.removeValue(forKey: missing.key)
      await #expect(throws: Fields.Failure.wrongReference) {
        _ = try await Fields.restore(.init(ordinary: child.ordinary, protectedFields: incomplete), format: .json, secrets: fixture.access)
      }
    }
  }

  @Test func stoppedAttachmentDrainsOnlyItsStageAndLeavesANewGenerationUsable() async throws {
    try await withCustody { fixture in
      let projection = try await Fields.project(bytes: json, owner: owner(json), original: original(json), secrets: fixture.access)
      let record = B3Fixture.record(String(decoding: try JSONEncoder().encode(projection), as: UTF8.self))
      let logical = try B3Fixture.logical(record)
      let package = BackendArrivalW3Keys.Package(value: .logical(logical), materials: [])
      let body = try CloudWire.canonical(package)
      let entry = try BackendArrivalW3Keys.Session.entry(package, body: body)
      let old = try await B3SessionFixture.make(fixture)
      try await old.session.start()
      try await old.session.stage(entry: entry)
      try await old.session.write(entry: entry, offset: .zero, bytes: body)
      await old.session.stop()
      await #expect(throws: CancellationError.self) { _ = try await old.session.verifyAndCommit(entry: entry) }
      let next = try await B3SessionFixture.make(fixture)
      try await next.session.start()
      try await next.session.stage(entry: entry)
      try await next.session.write(entry: entry, offset: .zero, bytes: body)
      await old.session.stop()
      let receipt = try await next.session.verifyAndCommit(entry: entry)
      #expect(receipt.rawSha256 == entry.rawSha256)
      #expect(await fixture.records.merges == 1)
      #expect(fixture.lifetime.isActive)
      await next.session.stop()
    }
  }

  @Test(arguments: ["2026-02-30", "25:01:00", "x = 1\n[x]\ny = 2", "x = { a = {} , a.b = 1 }", "x = 1\rnext = 2"])
  func malformedTOMLDoesNotObtainANormalizedReadback(invalid: String) {
    let document = invalid.contains("=") ? invalid : "x = " + invalid
    #expect(throws: (any Error).self) { _ = try Codec.read(Data(document.utf8), format: .toml) }
  }

  @Test(arguments: ["\"synthetic-value\"", "[1, {\"credential\":\"synthetic-value\"}]"])
  func genericJSONRootsAreNotRestrictedToSettingsObjects(text: String) async throws {
    try await withCustody { fixture in
      let bytes = Data(text.utf8)
      let pointer = text.hasPrefix("[") ? "/1/credential" : ""
      let declaration = try owner(bytes, pointer: pointer)
      let projection = try await Fields.project(bytes: bytes, owner: declaration, original: original(bytes), secrets: fixture.access)
      #expect(!String(decoding: projection.ordinary, as: UTF8.self).contains("synthetic-value"))
      #expect(try await Fields.restore(projection, format: .json, secrets: fixture.access) == bytes)
    }
  }

  @Test func mcpPathsInsideProtectedEnvironmentStillProjectWithoutUnsealingOtherMembers() async throws {
    try await withCustody { fixture in
      let bytes = Data(#"{"mcpServers":{"tool":{"command":"tool","env":{"RESOURCE":"/Users/source/resource","UNUSUAL":"synthetic-value"}}}}"#.utf8)
      let pointer = "/mcpServers/tool/env/RESOURCE"
      let path = try PortablePath(anchor: .home, segments: ["resource"])
      let portable = Fields.Declaration(pointer: pointer, expected: .string("/Users/source/resource"),
        ownership: .path(path), changedAt: 147, by: B3Fixture.device)
      let declaration = try Fields.DocumentOwner.mcp(id: "mcp-owner", bytes: bytes, changedAt: 147,
        by: B3Fixture.device, portable: [portable])
      let projection = try await Fields.project(bytes: bytes, owner: declaration, original: original(bytes), secrets: fixture.access)
      #expect(try Codec.read(projection.ordinary, format: .mcp).value(at: pointer) == .string(path.template))
      #expect(!String(decoding: projection.ordinary, as: UTF8.self).contains("synthetic-value"))
      #expect(try await Fields.restore(projection, documentFormat: .mcp, secrets: fixture.access) == bytes)
      let local = try Codec.replacing(Codec.read(bytes, format: .mcp), values: [pointer: .string("/Users/destination/resource")])
      try Fields.verifyReadback(local, projection: projection, owner: declaration,
        resolved: [pointer: .string("/Users/destination/resource"), "/mcpServers/tool/env/UNUSUAL": .string("synthetic-value")])
    }
  }

  @Test(arguments: [false, true])
  func catalogTransportProjectionIsDistinctFromRawOriginalCustody(forgedNormalizedHash: Bool) async throws {
    try await withCustody { fixture in
      let input = try original(json)
      let projection = try await Fields.project(bytes: json, owner: owner(json), original: input, secrets: fixture.access)
      let raw = input.entry
      let normalized = try (forgedNormalizedHash ? String(repeating: "0", count: 64) : Codec.normalizedHash(projection.ordinary, format: .json))
      let entry = ArrivalEntry(kind: raw.kind, recordId: raw.recordId, projectId: raw.projectId, rootId: raw.rootId,
        versionId: raw.versionId, parents: raw.parents, originDeviceId: raw.originDeviceId, modifiedAt: raw.modifiedAt,
        storageClass: raw.storageClass, keyEpoch: raw.keyEpoch, platforms: raw.platforms, path: raw.path,
        payloadType: raw.payloadType, payload: .init(.object([.init("projected", .bool(true))])),
        rawBytes: try .init(Int64(projection.ordinary.count)), rawSha256: Codec.hash(projection.ordinary),
        normalizedSha256: normalized, slices: [])
      let index = try await B3SignedIndex.make(fixture, entries: [entry])
      if forgedNormalizedHash {
        await #expect(throws: Fields.Failure.changed) {
          _ = try await Fields.adoption(projection, format: .json, original: input, index: index, readback: json,
            resolved: ["/credential": .string("synthetic-value")], catalogBytes: .portableProjection, secrets: fixture.access)
        }
      } else {
        let adoption = try await Fields.adoption(projection, format: .json, original: input, index: index, readback: json,
          resolved: ["/credential": .string("synthetic-value")], catalogBytes: .portableProjection, secrets: fixture.access)
        #expect(adoption.original.entry == input.entry)
        #expect(adoption.entry == entry)
        #expect(adoption.entry.rawSha256 != adoption.original.entry.rawSha256)
        let reopened = try await Fields.reopenAdoption(adoption.sealedReceipt, original: input, index: index, secrets: fixture.access)
        #expect(reopened.entry == entry)
      }
    }
  }

  @Test func plistCDATAKeysCannotHideADuplicateFromTheFormatReadback() {
    let bytes = Data("<?xml version=\"1.0\"?><plist version=\"1.0\"><dict><key><![CDATA[credential]]></key><string>one</string><key>credential</key><string>two</string></dict></plist>".utf8)
    #expect(throws: Codec.Failure.duplicateField) { _ = try Codec.read(bytes, format: .plist) }
  }

  @Test(arguments: [false, true])
  func captureAndReceiptSealingRequireThePairedMutationAuthority(receipt: Bool) async throws {
    try await withCustody { fixture in
      let input = try original(json)
      let declaration = try owner(json)
      let projection = try await Fields.project(bytes: json, owner: declaration, original: input, secrets: fixture.access)
      let index = try await B3SignedIndex.make(fixture, entries: [input.entry])
      await BackendArrivalW3Keys.$mutationAuthority.withValue(nil) {
        await #expect(throws: Fields.Failure.unavailable) {
          if receipt {
            _ = try await Fields.adoption(projection, format: .json, original: input, index: index,
              readback: json, resolved: ["/credential": .string("synthetic-value")], secrets: fixture.access)
          } else {
            _ = try await Fields.project(bytes: json, owner: declaration, original: input, secrets: fixture.access)
          }
        }
      }
    }
  }
}
