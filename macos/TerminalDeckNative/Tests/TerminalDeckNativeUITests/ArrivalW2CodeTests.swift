import CryptoKit
import Foundation
import Synchronization
import Testing
@testable import TerminalDeckBackend
@testable import TerminalDeckNativeCore
@testable import TerminalDeckNative

/// Written for the joint proof build. Every filesystem/process/key/service owner below is synthetic.
@Suite("ArrivalW2CodeTests", .serialized, .timeLimit(.minutes(1)))
struct ArrivalW2CodeTests {
  private typealias W = BackendArrivalW2Code

  @Test @MainActor func frozenRuntimeNameFindsTheCodeFactory() {
    let types = NativeArrivalWave.factories { name in
      name == "TDArrivalW2CodeFactory" ? NSClassFromString(name) : nil
    }
    #expect(types.count == 1)
    #expect(types.first.map { ObjectIdentifier($0) } == ObjectIdentifier(NativeArrivalW2CodeFactory.self))
  }

  @Test @MainActor func absentRuntimeClassAddsNoAttachment() {
    #expect(NativeArrivalWave.factories(discover: { _ in nil }).isEmpty)
  }

  @Test(arguments: [0, 1, 2])
  func disabledOrAbsentOwnersHaveNoEffects(_ mode: Int) async throws {
    let fixture = try Fixture.make(repository: false)
    defer { fixture.remove() }
    let attachment = W.make(services: fixture.services(enabled: mode == 1), owners: mode == 0 ? fixture.owners() : nil)
    try await attachment.start()
    try await attachment.event("hello")
    await attachment.stop()
    #expect(attachment.sourceKinds.isEmpty)
    #expect(attachment.placementKinds.isEmpty)
    #expect(attachment.source == nil)
    #expect(attachment.manual == nil)
    #expect(await fixture.recording.count("inventory") == 0)
    #expect(await fixture.recording.count("observe") == 0)
    #expect(await fixture.cloud.sends == 0)
  }

  @Test func activeAttachmentOwnsOnlyCodeAndContributesFourConcreteTools() async throws {
    try await withFixture(repository: false) { fixture, runtime in
      let attachment = W.make(services: fixture.services(), owners: fixture.owners())
      #expect(attachment.id == "w2")
      #expect(attachment.sourceKinds == ["code"])
      #expect(attachment.placementKinds == ["code"])
      #expect(attachment.payloadTypes == [W.payloadType])
      #expect(attachment.source != nil && attachment.placement != nil)
      #expect(attachment.manual != nil)
      let tools = try await attachment.tools(fixture.access())
      #expect(Set(tools.map(\.id)) == BackendArrivalCodeTools.allIDs)
      #expect(tools.allSatisfy { !$0.id.contains("bin") && !$0.id.contains("history") && !$0.id.contains("github") })
      #expect(await fixture.recording.count("manual") == 0)
    }
  }

  @Test func completeEmptyInventoryIsExplicitAndStartsOnlyOneExistingObservation() async throws {
    try await withFixture(repository: false) { fixture, runtime in
      try await runtime.start()
      try await runtime.start()
      let snapshot = try await runtime.snapshot(projectId: nil, kind: "code")
      #expect(snapshot.scanComplete)
      var count = 0
      for try await _ in snapshot.entries { count += 1 }
      #expect(count == 0)
      #expect(await fixture.recording.count("observe") == 1)
      #expect(await fixture.cloud.sends == 0)
    }
  }

  @Test(arguments: [InventoryFailure.incomplete, .missingRoot, .unsafeLink])
  private func failedInventoriesNeverClaimCompleteOrPublish(_ failure: InventoryFailure) async throws {
    try await withFixture(repository: false, failure: failure) { fixture, runtime in
      try await runtime.start()
      await #expect(throws: (any Error).self) { _ = try await runtime.snapshot(projectId: nil, kind: "code") }
      #expect(await fixture.cloud.publications.isEmpty)
      #expect(await fixture.cloud.sends == 0)
    }
  }

  @Test func linkedWorktreeOutsideRegisteredRootsCannotBePromoted() async throws {
    try await withFixture { fixture, runtime in
      let outside = fixture.directory.appendingPathComponent("outside")
      _ = try fixture.process.run(at: fixture.repository, ["worktree", "add", "--detach", outside.path, "HEAD"])
      try await runtime.start()
      await #expect(throws: (any Error).self) { _ = try await runtime.snapshot(projectId: nil, kind: "code") }
      #expect(await fixture.cloud.publications.isEmpty)
    }
  }

  @Test func nativeCapturePublishesFactsAndOrderedFilesAsOneSecretPayload() async throws {
    try await withFixture { fixture, runtime in
      try await runtime.start()
      await fixture.recording.wait("available")
      let entry = try #require(await fixture.cloud.publications.last?.first)
      let capture = try await fixture.decode(entry, runtime: runtime)
      #expect(entry.storageClass == .secrets)
      #expect(capture.facts.repoId == "repository")
      #expect(await fixture.recording.count("preserved-files") == 1)
      #expect(capture.facts.path.anchor == .project)
      #expect(capture.files.allSatisfy { $0.storageClass == .secrets })
      #expect(capture.files.contains { $0.role == .history && $0.full && $0.prerequisites.isEmpty })
      #expect(capture.files.contains { $0.role == .workingFile })
      #expect(W.referencedBundleIds(capture).isSubset(of: Set(await fixture.cloud.bundleIds())))
      #expect(await fixture.cloud.classes.allSatisfy { $0 == .secrets })
    }
  }

  @Test func nativeFactsKeepDetachedStashesIndexOnlyObjectsAndSemanticFlags() async throws {
    try await withFixture { fixture, runtime in
      _ = try fixture.process.run(at: fixture.repository, ["stash", "push", "--include-untracked", "-m", "first"])
      try Data("second change\n".utf8).write(to: fixture.repository.appendingPathComponent("tracked.txt"))
      _ = try fixture.process.run(at: fixture.repository, ["stash", "push", "-m", "second"])
      _ = try fixture.process.run(at: fixture.repository, ["checkout", "--detach"])
      try Data("staged only\n".utf8).write(to: fixture.repository.appendingPathComponent("tracked.txt"))
      _ = try fixture.process.run(at: fixture.repository, ["add", "tracked.txt"])
      try Data("working bytes\n".utf8).write(to: fixture.repository.appendingPathComponent("tracked.txt"))
      try Data("intent\n".utf8).write(to: fixture.repository.appendingPathComponent("intent.txt"))
      _ = try fixture.process.run(at: fixture.repository, ["add", "-N", "intent.txt"])
      try await runtime.start()
      await fixture.recording.wait("available")
      let entry = try #require(await fixture.cloud.publications.last?.first)
      let capture = try await fixture.decode(entry, runtime: runtime)
      let tree = try #require(capture.facts.worktrees.first)
      #expect(capture.facts.head.ref == nil)
      #expect(capture.facts.stashes.count == 2)
      #expect(tree.indexSha256 != nil)
      #expect(tree.indexEntries.contains { $0.path == "intent.txt" && $0.flags & 0x20000000 != 0 })
      let staged = try #require(tree.indexEntries.first { $0.path == "tracked.txt" })
      #expect(capture.facts.requiredObjectIds.contains(staged.oid))
      #expect(tree.files.contains { $0.path.segments.last == "tracked.txt" && $0.staged && $0.unstaged })
    }
  }

  @Test func nativeLFSInventoryTravelsThroughTheSameSecretSealer() async throws {
    try await withFixture { fixture, runtime in
      let bytes = Data(repeating: 91, count: 4096)
      let hash = CloudSecretsCrypto.hash(bytes)
      let object = fixture.repository.appendingPathComponent(".git/lfs/objects/" + String(hash.prefix(2)) + "/" + String(hash.dropFirst(2).prefix(2)) + "/" + hash)
      try FileManager.default.createDirectory(at: object.deletingLastPathComponent(), withIntermediateDirectories: true)
      try bytes.write(to: object)
      let pointer = "version https://git-lfs.github.com/spec/v1\noid sha256:" + hash + "\nsize 4096\n"
      try Data(pointer.utf8).write(to: fixture.repository.appendingPathComponent("pointer.txt"))
      _ = try fixture.process.run(at: fixture.repository, ["add", "pointer.txt"])
      try await runtime.start()
      await fixture.recording.wait("available")
      let entry = try #require(await fixture.cloud.publications.last?.first)
      let capture = try await fixture.decode(entry, runtime: runtime)
      #expect(capture.facts.lfs.contains { $0.oid == hash && $0.size == 4096 })
      let file = try #require(capture.files.first { $0.role == .lfs })
      #expect(file.sha256 == hash)
      #expect(file.storageClass == .secrets)
      #expect(!file.slices.isEmpty)
    }
  }

  @Test func sourceReadsAreBoundedAndRejectOffsetsPastTheManifest() async throws {
    try await withFixture { fixture, runtime in
      try await runtime.start()
      await fixture.recording.wait("available")
      let entry = try #require(await fixture.cloud.publications.last?.first)
      let bytes = try await runtime.read(entry: entry, offset: .zero, maximumBytes: 7)
      #expect(bytes.count == 7)
      #expect(try await runtime.read(entry: entry, offset: entry.rawBytes, maximumBytes: 7).isEmpty)
      await #expect(throws: (any Error).self) {
        _ = try await runtime.read(entry: entry, offset: .init(entry.rawBytes.value + 1), maximumBytes: 7)
      }
    }
  }

  @Test(arguments: [ArrivalLocalDisposition.notOnThisDevice, .syncOff, .onlyOnThisDevice])
  func localMarksPreventCaptureWithoutCreatingDeleteAuthority(_ disposition: ArrivalLocalDisposition) async throws {
    try await withFixture { fixture, runtime in
      await fixture.recording.setDisposition(disposition)
      try await runtime.start()
      let snapshot = try await runtime.snapshot(projectId: "project", kind: "code")
      #expect(snapshot.scanComplete)
      var rows: [ArrivalEntry] = []
      for try await row in snapshot.entries { rows.append(row) }
      #expect(rows.isEmpty)
      #expect(await fixture.cloud.publications.isEmpty)
      #expect(await fixture.cloud.sends == 0)
    }
  }

  @Test func pendingPublicationReplaysTheSameCiphertextAfterDetach() async throws {
    let fixture = try Fixture.make()
    defer { fixture.remove() }
    await fixture.cloud.setRefusePublication(true)
    let first = fixture.runtime()
    try await first.start()
    await fixture.recording.wait("waiting")
    let sent = await fixture.cloud.bundleIds()
    #expect(!sent.isEmpty)
    await first.stop()
    await fixture.cloud.setRefusePublication(false)
    let second = fixture.runtime()
    do {
      try await second.start()
      #expect(await fixture.cloud.publications.count == 1)
      #expect(await fixture.cloud.bundleIds() == sent)
      await second.stop()
    } catch { await second.stop(); throw error }
  }

  @Test func durableParentsSurviveAChangedSourceAndNewAttachment() async throws {
    let fixture = try Fixture.make()
    defer { fixture.remove() }
    let first = fixture.runtime()
    try await first.start()
    await fixture.recording.wait("available")
    let prior = try #require(await fixture.cloud.publications.last?.first)
    await first.stop()
    try Data("newer local bytes\n".utf8).write(to: fixture.repository.appendingPathComponent("tracked.txt"))
    let second = fixture.runtime()
    do {
      try await second.start()
      await fixture.recording.wait("available", count: 2)
      let next = try #require(await fixture.cloud.publications.last?.first)
      #expect(next.parents == [prior.versionId])
      #expect(next.versionId != prior.versionId)
      await second.stop()
    } catch { await second.stop(); throw error }
  }

  @Test func unchangedReconnectDoesNotReauthorOrPoll() async throws {
    try await withFixture { fixture, runtime in
      try await runtime.start()
      await fixture.recording.wait("available")
      let ids = await fixture.cloud.bundleIds()
      try await runtime.event("hello")
      try await runtime.event("unrelated-event")
      #expect(await fixture.cloud.bundleIds() == ids)
      #expect(await fixture.cloud.publications.count == 1)
      #expect(await fixture.recording.count("observe") == 1)
    }
  }

  @Test func stopDetachesObserversAndLeavesTheSharedLifetimeForOtherKinds() async throws {
    try await withFixture(repository: false) { fixture, runtime in
      try await runtime.start()
      await runtime.stop()
      await runtime.stop()
      #expect(await fixture.recording.count("detach") == 1)
      #expect(throws: Never.self) { try fixture.lifetime.check() }
      await #expect(throws: CancellationError.self) { _ = try await runtime.snapshot(projectId: nil, kind: "code") }
    }
  }

  @Test(arguments: [false, true])
  func actualLeaseRechecksAccountOrAttachmentAfterSuspension(_ stopAttachment: Bool) async throws {
    let fixture = try Fixture.make()
    defer { fixture.remove() }
    let gate = Gate()
    let runtime = fixture.runtime(leaseGate: gate)
    do {
      try await runtime.start()
      await fixture.recording.wait("available")
      let entry = try #require(await fixture.cloud.publications.last?.first)
      let index = try await fixture.verifiedIndex(entries: [entry])
      try await runtime.attachment().catalog(index, nil)
      try await runtime.stage(entry: entry)
      let bytes = try await runtime.read(entry: entry, offset: .zero, maximumBytes: Int(entry.rawBytes.value))
      try await runtime.write(entry: entry, offset: .zero, bytes: bytes)
      let work = Task { try await runtime.verifyAndCommit(entry: entry) }
      await gate.entered()
      if stopAttachment { await runtime.stop() } else { fixture.lifetime.invalidate() }
      await gate.release()
      await #expect(throws: (any Error).self) { _ = try await work.value }
      #expect(await fixture.recording.count("writer-work") == 0)
      #expect(await fixture.recording.count("lease") == 1)
      #expect(await fixture.recording.offers.isEmpty)
      await runtime.stop()
    } catch { await runtime.stop(); await gate.release(); throw error }
  }

  @Test func unknownEntryRequiresAVerifiedCurrentCatalog() async throws {
    try await withFixture { fixture, runtime in
      try await runtime.start()
      await fixture.recording.wait("available")
      let entry = try #require(await fixture.cloud.publications.last?.first)
      await #expect(throws: ArrivalReceiveFailure.unknownIndex) { try await runtime.stage(entry: entry) }
      #expect(await fixture.recording.count("lease") == 0)
    }
  }

  @Test func unsignedInnerMemberIsRefusedBeforeAnyDownload() async throws {
    try await withFixture { fixture, runtime in
      try await runtime.start()
      await fixture.recording.wait("available")
      let entry = try #require(await fixture.cloud.publications.last?.first)
      let capture = try await fixture.decode(entry, runtime: runtime)
      let file = try #require(capture.files.first { $0.bytes.value > 0 })
      await #expect(throws: ArrivalFailure.checksumMismatch) {
        _ = try await W.read(file: file, offset: 0, maximum: 4, account: Fixture.subject,
          projectId: "project", epoch: 1, members: [], parts: fixture.cloud,
          root: { _ in Fixture.root }, check: {})
      }
      #expect(await fixture.cloud.downloads == 0)
    }
  }

  @Test func authenticatedInnerReadUsesItsOwnRetainedEpochAndExactSlice() async throws {
    let fixture = try Fixture.make(repository: false)
    defer { fixture.remove() }
    let bytes = Data("protected history payload".utf8)
    let file = try await fixture.sealFile(bytes, epoch: 1)
    let members = try await fixture.cloud.members()
    let read = try await W.read(file: file, offset: 3, maximum: 5, account: Fixture.subject,
      projectId: "project", epoch: 2, members: members, parts: fixture.cloud,
      root: { epoch in #expect(epoch == 1); return Fixture.root }, check: {})
    #expect(read == bytes.subdata(in: 3..<8))
  }

  @Test(arguments: [Corruption.ciphertext, .descriptorHash, .sliceHash, .wrongVersion])
  private func tamperedInnerDataCannotReachTheGitWriter(_ corruption: Corruption) async throws {
    let fixture = try Fixture.make(repository: false)
    defer { fixture.remove() }
    let original = try await fixture.sealFile(Data("sealed fixture".utf8))
    let file: ArrivalGitCaptureFile
    if corruption == .sliceHash {
      let slice = try #require(original.slices.first)
      file = .init(entryId: original.entryId, versionId: original.versionId, role: original.role,
        bytes: original.bytes, sha256: original.sha256, prerequisites: [], full: true, storageClass: .secrets,
        slices: [.init(bundleId: slice.bundleId, partNumber: slice.partNumber, offset: slice.offset,
          length: slice.length, sha256: String(repeating: "f", count: 64))])
    } else if corruption == .wrongVersion {
      file = .init(entryId: original.entryId, versionId: UUID().uuidString.lowercased(), role: original.role,
        bytes: original.bytes, sha256: original.sha256, prerequisites: [], full: true, storageClass: .secrets, slices: original.slices)
    } else { file = original }
    let members = try await fixture.cloud.members()
    await fixture.cloud.corrupt(corruption)
    await #expect(throws: (any Error).self) {
      _ = try await W.read(file: file, offset: 0, maximum: 9, account: Fixture.subject,
        projectId: "project", epoch: 1, members: members, parts: fixture.cloud, root: { _ in Fixture.root }, check: {})
    }
    #expect(await fixture.recording.count("lease") == 0)
  }

  @Test func accountSwitchAfterDownloadRefusesPlaintextReturn() async throws {
    let fixture = try Fixture.make(repository: false)
    defer { fixture.remove() }
    let file = try await fixture.sealFile(Data("never returned".utf8))
    let members = try await fixture.cloud.members()
    await fixture.cloud.afterDownload { fixture.lifetime.invalidate() }
    await #expect(throws: CancellationError.self) {
      _ = try await W.read(file: file, offset: 0, maximum: 9, account: Fixture.subject,
        projectId: "project", epoch: 1, members: members, parts: fixture.cloud,
        root: { _ in Fixture.root }, check: { try fixture.lifetime.check() })
    }
  }

  @Test func currentReadyUsesArrivingAuthorWithoutTheSourceFilesOrJournal() async throws {
    try await withFixture { fixture, source in
      try await source.start()
      await fixture.recording.wait("available")
      let entry = try #require(await fixture.cloud.publications.last?.first)
      let index = try await fixture.verifiedIndex(entries: [entry])
      await source.stop()
      fixture.remove()
      // A second synthetic Mac has its own occupied folder, keys, journal and writer owner.
      let destination = try Fixture.make()
      defer { destination.remove() }
      try FileManager.default.removeItem(at: destination.repository.appendingPathComponent(".git"))
      let deviceId = "44444444-4444-4444-8444-444444444444"
      let receiver = W.Runtime(services: destination.services(deviceId: deviceId, parts: fixture.cloud),
        owners: destination.owners(), sleep: { _ in })
      do {
        try await receiver.start()
        try await receiver.attachment().catalog(index, nil)
        let transport = CloudArrivalReceiver(subject: Fixture.subject, parts: fixture.cloud,
          trust: NoRoster(), unlock: SyntheticUnlock(), placement: receiver)
        let result = try await transport.receive(index)
        #expect(result.receipts.count == 1)
        #expect(result.retained.isEmpty)
        #expect(await destination.recording.count("lease") == 1)
        #expect(await destination.recording.count("offer") == 1)
        #expect(await destination.recording.authorIds == [Fixture.device])
        #expect(Fixture.device != deviceId)
        let offered = try #require(await destination.recording.offers.first)
        #expect(offered.usedSibling)
        #expect(offered.destinations.allSatisfy { $0 != destination.repository && $0.lastPathComponent.contains("arriving-workstation") })
        #expect(try String(contentsOf: destination.repository.appendingPathComponent("tracked.txt"), encoding: .utf8) == "uncommitted\n")
        let journals = try FileManager.default.contentsOfDirectory(atPath: destination.arrival.appendingPathComponent("w2-code/restore").path)
        #expect(journals.contains { $0.hasSuffix(".json") })
        await receiver.stop()
      } catch { await receiver.stop(); throw error }
    }
  }

  @Test func safeRemoteCredentialsAreAutomaticAndFullFallbackBypassesProviderWait() async throws {
    try await withFixture { fixture, runtime in
      _ = try fixture.process.run(at: fixture.repository, ["remote", "add", "origin", "https://synthetic-user:synthetic-secret@example.invalid/owner/repository.git"])
      try await runtime.start()
      await fixture.recording.wait("available")
      let entry = try #require(await fixture.cloud.publications.last?.first)
      let capture = try await fixture.decode(entry, runtime: runtime)
      let remote = try #require(capture.facts.remotes.first)
      #expect(remote.url == "https://example.invalid/owner/repository.git")
      #expect(remote.credentialRef == "synthetic-sealed-credential")
      #expect(remote.reachableAtCapture)
      let index = try await fixture.verifiedIndex(entries: [entry])
      try await runtime.attachment().catalog(index, nil)
      try await runtime.stage(entry: entry)
      let data = try await runtime.read(entry: entry, offset: .zero, maximumBytes: Int(entry.rawBytes.value))
      try await runtime.write(entry: entry, offset: .zero, bytes: data)
      _ = try await runtime.verifyAndCommit(entry: entry)
      #expect(await fixture.recording.count("automatic-credential-clone") == 1)
      #expect(await fixture.recording.count("offer") == 1)
      #expect(await fixture.recording.count("provider-prompt") == 0)
    }
  }

  @Test func submoduleNeedsTheVerifiedChildOwnerAndCannotExecuteItsSourceURL() async throws {
    try await withFixture { fixture, runtime in
      _ = try fixture.process.run(at: fixture.repository,
        ["-c", "protocol.file.allow=always", "submodule", "add", fixture.repository.path, "child"])
      try await runtime.start()
      await fixture.recording.wait("available")
      let entry = try #require(await fixture.cloud.publications.flatMap { $0 }.first { $0.payload.raw["repoId"].string == "repository" })
      let capture = try await fixture.decode(entry, runtime: runtime)
      #expect(capture.facts.submodules.count == 1)
      let index = try await fixture.verifiedIndex(entries: [entry])
      try await runtime.attachment().catalog(index, nil)
      await #expect(throws: (any Error).self) { _ = try await fixture.place(entry, runtime: runtime) }
      #expect(await fixture.recording.count("verified-child-request") == 1)
      #expect(await fixture.recording.count("offer") == 0)
      #expect(await fixture.recording.count("automatic-credential-clone") == 0)
    }
  }

  @Test func normalizedConcurrentLoserIsRetainedDurablyBeforeTheSessionOffer() async throws {
    try await withFixture { fixture, runtime in
      try await runtime.start()
      await fixture.recording.wait("available")
      let entry = try #require(await fixture.cloud.publications.last?.first)
      try Data("local concurrent edit\n".utf8).write(to: fixture.repository.appendingPathComponent("tracked.txt"))
      await fixture.recording.setLocalVersion(.init(modifiedNanoseconds: 1, originDeviceId: "33333333-3333-4333-8333-333333333333", versionId: UUID().uuidString.lowercased()))
      let index = try await fixture.verifiedIndex(entries: [entry])
      try await runtime.attachment().catalog(index, nil)
      let receipt = try await fixture.place(entry, runtime: runtime)
      #expect(receipt.versionId == entry.versionId)
      #expect(await fixture.recording.count("normalized-time") == 1)
      #expect(await fixture.recording.count("retained-manual-only") == 1)
      #expect(await fixture.recording.count("offer") == 1)
      let sealed = try Data(contentsOf: fixture.directory.appendingPathComponent("retained-loser.sealed"))
      let reopened = try AES.GCM.open(.init(combined: sealed), using: SymmetricKey(data: Fixture.root))
      #expect(reopened == Data("local concurrent edit\n".utf8))
      #expect(await fixture.recording.count("manual") == 0)
    }
  }

  @Test func duplicateCurrentPlacementKeepsOneSiblingAndOneOffer() async throws {
    try await withFixture { fixture, runtime in
      try await runtime.start()
      await fixture.recording.wait("available")
      let entry = try #require(await fixture.cloud.publications.last?.first)
      let index = try await fixture.verifiedIndex(entries: [entry])
      try await runtime.attachment().catalog(index, nil)
      let first = try await fixture.place(entry, runtime: runtime)
      let second = try await fixture.place(entry, runtime: runtime)
      #expect(first == second)
      #expect(await fixture.recording.count("offer") == 1)
      #expect(await fixture.recording.count("lease") == 1)
    }
  }

  @Test func manualOwnerIsOnlyCalledThroughThePersonContributionAndRefusesAfterStop() async throws {
    try await withFixture(repository: false) { fixture, runtime in
      try await runtime.start()
      let manual = try #require(runtime.attachment().manual)
      _ = try await manual.contents()
      #expect(await fixture.recording.count("manual") == 1)
      _ = try await runtime.attachment().tools(fixture.access())
      #expect(await fixture.recording.count("manual") == 1)
      await runtime.stop()
      await #expect(throws: CancellationError.self) { _ = try await manual.contents() }
      #expect(await fixture.recording.count("manual") == 1)
    }
  }

  @Test func suspendedManualReadCannotReturnBytesAfterAccountSwitch() async throws {
    let fixture = try Fixture.make(repository: false)
    defer { fixture.remove() }
    let gate = Gate()
    let runtime = W.Runtime(services: fixture.services(), owners: fixture.owners(manualGate: gate))
    do {
      try await runtime.start()
      let manual = try #require(runtime.attachment().manual)
      let read = Task { try await manual.open("synthetic-current-item", nil) }
      await gate.entered()
      fixture.lifetime.invalidate()
      await gate.release()
      await #expect(throws: CancellationError.self) { _ = try await read.value }
      await runtime.stop()
    } catch { await gate.release(); await runtime.stop(); throw error }
  }

  @Test func grantRevisionChangingDuringApprovalPreventsTheAction() async throws {
    try await withFixture { fixture, runtime in
      try await runtime.start()
      await fixture.recording.wait("available")
      let access = fixture.access(changeGrantOnApproval: true)
      let definitions = try await runtime.attachment().tools(access)
      let definition = try #require(definitions.first { $0.id == "cloud.arrival.code.restore" })
      await #expect(throws: NativeRPCError.self) {
        _ = try await definition.handler(fixture.call(), .object([.init("repository", .string("Project / repository"))]))
      }
      #expect(await fixture.recording.count("approved") == 1)
      #expect(await fixture.recording.count("lease") == 0)
      #expect(await fixture.recording.count("manual") == 0)
    }
  }

  @Test func scopesAreCheckedAgainInsideReadAndActionPorts() async throws {
    try await withFixture { fixture, runtime in
      try await runtime.start()
      await fixture.recording.wait("available")
      let ports = runtime.toolPorts(access: fixture.access())
      let scope = try await ports.scope(fixture.call(), .object([]))
      #expect(scope.keys.count == 1)
      await fixture.recording.bumpGrant()
      await #expect(throws: NativeRPCError.self) { _ = try await ports.read(fixture.call(), scope) }
      await #expect(throws: NativeRPCError.self) { try await ports.action(fixture.call(), scope, .restore) }
      #expect(await fixture.recording.count("lease") == 0)
    }
  }

  @Test func toolArgumentsNeverSelectAnAccountPathGenerationOrBinItem() async throws {
    try await withFixture(repository: false) { fixture, runtime in
      let definitions = try await runtime.attachment().tools(fixture.access())
      let definition = try #require(definitions.first { $0.id == "cloud.arrival.code.status" })
      await #expect(throws: NativeRPCError.self) {
        _ = try await definition.handler(fixture.call(), .object([.init("generation", .string("1")), .init("bin", .bool(true))]))
      }
      #expect(await fixture.recording.count("manual") == 0)
      #expect(await fixture.cloud.downloads == 0)
    }
  }

  @Test func sourceEventUsesTheExistingObserverAndStopsAtDetach() async throws {
    try await withFixture(repository: false) { fixture, runtime in
      try await runtime.start()
      let before = await fixture.recording.count("inventory")
      await fixture.events.send()
      await fixture.recording.wait("source-changed", count: 2)
      #expect(await fixture.recording.count("inventory") > before)
      await runtime.stop()
      let after = await fixture.recording.count("inventory")
      await fixture.events.send()
      #expect(await fixture.recording.count("inventory") == after)
    }
  }

  @Test func malformedManifestAndBrainFilesCannotBeRepublishedAsCode() async throws {
    try await withFixture { fixture, runtime in
      try await runtime.start()
      await fixture.recording.wait("available")
      let entry = try #require(await fixture.cloud.publications.last?.first)
      var bytes = try await runtime.read(entry: entry, offset: .zero, maximumBytes: Int(entry.rawBytes.value))
      bytes.append(0)
      #expect(throws: BackendArrivalCodeFailure.invalidSnapshot) { _ = try W.decode(bytes, entry: entry) }
      let capture = try await fixture.decode(entry, runtime: runtime)
      let file = try #require(capture.files.first)
      let brain = ArrivalGitCaptureFile(entryId: file.entryId, versionId: file.versionId, role: file.role,
        bytes: file.bytes, sha256: file.sha256, prerequisites: file.prerequisites, full: file.full,
        storageClass: .brain, slices: file.slices)
      #expect(throws: BackendArrivalCodeFailure.invalidSnapshot) {
        _ = try W.manifest(.init(facts: capture.facts, files: [brain]))
      }
    }
  }

  @Test func inventoryDoesNotClaimAChangedSourceIsTheCapturedVersion() async throws {
    try await withFixture { fixture, runtime in
      try await runtime.start()
      await fixture.recording.wait("available")
      try Data("changed again\n".utf8).write(to: fixture.repository.appendingPathComponent("tracked.txt"))
      let snapshot = try await runtime.snapshot(projectId: "project", kind: "code")
      #expect(!snapshot.scanComplete)
      var entries = 0
      for try await _ in snapshot.entries { entries += 1 }
      #expect(entries == 0)
    }
  }

  private enum InventoryFailure: Sendable, Equatable { case incomplete, missingRoot, unsafeLink }
  private enum Corruption: Sendable, Equatable { case ciphertext, descriptorHash, sliceHash, wrongVersion }

  private func withFixture(repository: Bool = true, failure: InventoryFailure? = nil,
    _ body: @Sendable (Fixture, W.Runtime) async throws -> Void) async throws {
    let fixture = try Fixture.make(repository: repository)
    let runtime = fixture.runtime(failure: failure)
    do {
      try await body(fixture, runtime)
      await runtime.stop()
      fixture.remove()
    } catch {
      await runtime.stop()
      fixture.remove()
      throw error
    }
  }

  private struct Fixture: Sendable {
    static let subject = "11111111-1111-4111-8111-111111111111"
    static let device = "22222222-2222-4222-8222-222222222222"
    static let root = Data(repeating: 73, count: 32)
    let directory: URL
    let arrival: URL
    let repository: URL
    let hasRepository: Bool
    let signing: P256.Signing.PrivateKey
    let journal: CloudArrivalJournal
    let cloud: Cloud
    let recording: Recording
    let process: ScratchProcess
    let lifetime: CloudArrivalWriteLifetime
    let events: EventHub

    static func make(repository: Bool = true) throws -> Self {
      let directory = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("arrival-w2-" + UUID().uuidString)
      try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
        attributes: [.posixPermissions: 0o700])
      let arrival = directory.appendingPathComponent("arrival")
      let root = directory.appendingPathComponent("repository")
      try FileManager.default.createDirectory(at: arrival, withIntermediateDirectories: false)
      try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
      let process = ScratchProcess(scratch: directory)
      if repository {
        _ = try process.run(at: root, ["init", "--template=", "--initial-branch=main"])
        try Data("committed\n".utf8).write(to: root.appendingPathComponent("tracked.txt"))
        _ = try process.run(at: root, ["add", "tracked.txt"])
        _ = try process.run(at: root, ["-c", "user.name=Synthetic", "-c", "user.email=fixture@invalid", "commit", "-m", "fixture"])
        try Data("uncommitted\n".utf8).write(to: root.appendingPathComponent("tracked.txt"))
      }
      let signing = P256.Signing.PrivateKey()
      let journal = CloudArrivalJournal(directory: arrival.appendingPathComponent("send"))
      let recording = Recording()
      let cloud = Cloud(journal: journal, signing: signing)
      return .init(directory: directory, arrival: arrival, repository: root, hasRepository: repository,
        signing: signing, journal: journal, cloud: cloud, recording: recording, process: process,
        lifetime: CloudArrivalWriteLifetime(), events: EventHub())
    }

    func remove() { try? FileManager.default.removeItem(at: directory) }
    var signer: CloudSyncSigner {
      { bytes in CloudSecretsCrypto.encode(try signing.signature(for: bytes).rawRepresentation) }
    }
    func services(enabled: Bool = true, deviceId: String = Self.device, parts: (any ArrivalReceivePartPort)? = nil) -> W.Services {
      .init(enabled: enabled, account: .init(subject: Self.subject, deviceId: deviceId, deviceName: "Receiving Mac"),
        directory: arrival, lifetime: lifetime, check: { try lifetime.check() }, epoch: { 1 }, root: { _ in Self.root },
        signer: signer, journal: journal, sender: cloud, parts: parts ?? cloud,
        publish: { entries in try await cloud.publish(entries) },
        sourceChanged: { await recording.note("source-changed") }, now: { 1000 })
    }
    func runtime(failure: InventoryFailure? = nil, leaseGate: Gate? = nil) -> W.Runtime {
      .init(services: services(), owners: owners(failure: failure, leaseGate: leaseGate), sleep: { _ in })
    }
    func owners(failure: InventoryFailure? = nil, leaseGate: Gate? = nil, manualGate: Gate? = nil) -> W.Owners {
      .init(inventory: {
        await recording.note("inventory")
        if failure == .incomplete { return .init(roots: [], complete: false) }
        let root: URL
        if failure == .missingRoot { root = directory.appendingPathComponent("missing") }
        else if failure == .unsafeLink {
          root = directory.appendingPathComponent("link")
          if !FileManager.default.fileExists(atPath: root.path) {
            try FileManager.default.createSymbolicLink(at: root, withDestinationURL: repository)
          }
        } else { root = repository }
        return .init(roots: hasRepository || failure != nil ? [.init(projectId: "project", rootId: "root", projectName: "Project", directory: root)] : [], complete: true)
      }, exportPath: { url in
        guard url.path == repository.path || url.path.hasPrefix(repository.path + "/") else { throw ArrivalPathFailure.unknownRoot }
        let suffix = url.path == repository.path ? [] : url.path.dropFirst(repository.path.count + 1).split(separator: "/").map(String.init)
        return try .init(anchor: .project, projectId: "project", rootId: "root", segments: suffix)
      }, projectPath: { path in
        guard path.anchor == .project, path.projectId == "project", path.rootId == "root" else { throw ArrivalPathFailure.unknownRoot }
        return path.segments.reduce(repository) { $0.appendingPathComponent($1) }
      }, identity: { url in
        let root = ArrivalNativeSystemPath.path(repository.path)
        let path = ArrivalNativeSystemPath.path(url.path)
        switch path {
        case root + "/.git": return "repository"
        case root: return "worktree"
        case root + "/.git/modules/child": return "child-repository"
        case root + "/child": return "child-worktree"
        default: throw ArrivalPathFailure.unknownRoot
        }
      },
      credentialRef: { _ in await recording.note("credential-sealed"); return "synthetic-sealed-credential" },
      remoteReachable: { _, _ in true }, incrementalBase: { _ in nil },
      disposition: { _ in await recording.disposition }, preserveFiles: { raw, _, authority in
        try authority.check()
        await recording.note("preserved-files")
        return raw
      }, writer: writer(gate: leaseGate),
      cloneObjects: { _, _, _ in
        await recording.note("automatic-credential-clone")
        throw ArrivalGitRestoreAuthentication(providerId: "synthetic-machine-auth", remoteName: "origin")
      }, submodule: { _, _ in
        await recording.note("verified-child-request")
        throw ArrivalGitRestoreFailure.waiting(.submodule)
      },
      normalizedTime: { time, _ in await recording.note("normalized-time"); return time },
      localVersion: { _ in await recording.localVersion }, retainConflict: { conflict in
        let loser = conflict.incomingWins ? conflict.existing : conflict.arriving
        let bytes = try Data(contentsOf: loser)
        let box = try AES.GCM.seal(bytes, using: SymmetricKey(data: Self.root))
        guard let sealed = box.combined else { throw ArrivalFailure.unavailable }
        try CloudArrivalWriteLifetime.withCurrentMutation {
          try sealed.write(to: directory.appendingPathComponent("retained-loser.sealed"), options: .atomic)
        }
        await recording.note("retained-manual-only")
      },
      offer: { result in await recording.offer(result) },
      authorName: { id in await recording.author(id); return "Arriving workstation" },
      changes: {
        await recording.note("observe")
        let observed = await events.observe()
        return .init(events: observed.stream, cancel: { await events.detach(observed.id); await recording.note("detach") })
      }, grantRevision: { _ in String(await recording.grant) }, progress: { await recording.progress($0) },
      manual: .init(contents: { await recording.note("manual"); return [] }, open: { _, _ in
        if let manualGate { await manualGate.pause() }
        return Data("synthetic manual bytes".utf8)
      }))
    }
    func writer(gate: Gate? = nil) -> W.WriterLease {
      { _, paths, authority, work in
        #expect(!paths.isEmpty && paths.allSatisfy { $0.anchor == .project })
        await recording.note("lease")
        if let gate { await gate.pause() }
        // This is the stand-in's actual lease boundary, after any suspended acquisition.
        try authority.check()
        await recording.note("writer-work")
        let result = try await work()
        try authority.withMutation { try lifetime.check() }
        return result
      }
    }
    func place(_ entry: ArrivalEntry, runtime: W.Runtime) async throws -> ArrivalPlacementReceipt {
      try await runtime.stage(entry: entry)
      var offset: Int64 = 0
      while offset < entry.rawBytes.value {
        let bytes = try await runtime.read(entry: entry, offset: .init(offset), maximumBytes: 113)
        try await runtime.write(entry: entry, offset: .init(offset), bytes: bytes)
        offset += Int64(bytes.count)
      }
      return try await runtime.verifyAndCommit(entry: entry)
    }
    func decode(_ entry: ArrivalEntry, runtime: W.Runtime) async throws -> ArrivalGitCaptureResult {
      var data = Data()
      while Int64(data.count) < entry.rawBytes.value {
        data.append(try await runtime.read(entry: entry, offset: .init(Int64(data.count)), maximumBytes: 137))
      }
      return try W.decode(data, entry: entry)
    }
    func sealFile(_ data: Data, epoch: Int = 1) async throws -> ArrivalGitCaptureFile {
      let entry = "synthetic-history"
      let version = UUID().uuidString.lowercased()
      let sealer = try ArrivalGitCaptureBundleSealer(context: .init(subject: Self.subject, projectId: "project", kind: "code",
        storageClass: .secrets, keyEpoch: epoch, createdBy: Self.device, createdAt: 1000),
        rootKey: Self.root, signer: signer, journal: journal, sender: cloud)
      let slices = try await sealer.seal(entryId: entry, versionId: version, bytes: .init(Int64(data.count)), read: reader(data))
      return .init(entryId: entry, versionId: version, role: .history, bytes: try .init(Int64(data.count)),
        sha256: CloudSecretsCrypto.hash(data), prerequisites: [], full: true, storageClass: .secrets, slices: slices)
    }
    func access(changeGrantOnApproval: Bool = false) -> BackendDeckToolsAppAccess {
      .init(caller: { _ in .init(kind: .local) }, knownFolder: { _, path in path }, session: { _, _ in .null },
        runnableProject: { _, name in name }, rpc: { _ in .init(caller: .nativeApp, ownerID: BackendCompositionRoot.appOwnerID) },
        authorize: { _, _, _, _, _, _ in
          await recording.note("approved")
          if changeGrantOnApproval { await recording.bumpGrant() }
        }, record: { _, _, _, _ in await recording.note("audit") })
    }
    func call() -> BackendMCPCallContext {
      .init(sessionID: "synthetic-session", machineID: "synthetic-machine", projectRoot: repository.path,
        attended: true, allowedTools: BackendArrivalCodeTools.allIDs, allowedTiers: [.read, .act], cancellation: .init())
    }
    func verifiedIndex(entries: [ArrivalEntry]) async throws -> ArrivalVerifiedIndex {
      let summary = try ArrivalWholeSetProof.records(entries)
      let leaf = ArrivalInventoryLeaf(id: "code", summary: summary)
      let inventory = ArrivalInventory(complete: true, items: try .init(summary.count), bytes: try .init(summary.bytes),
        root: try ArrivalWholeSetProof.branches([leaf]).root,
        kinds: [.init(kind: "code", items: try .init(summary.count), bytes: try .init(summary.bytes), root: summary.root)])
      let header = ArrivalIndexHeader(projectId: nil, generation: try .init(1), parentGenerations: [.zero], scanComplete: true,
        kindRoots: CloudValue(.object([])), counts: CloudValue(.object([])), bytes: try .init(summary.bytes))
      var lines = try CloudArrivalWire.encode(header) + Data([10])
      for entry in entries { lines += try CloudArrivalWire.encode(entry); lines.append(10) }
      let context = ArrivalBundleContext(subject: Self.subject, projectId: nil, kind: "code", storageClass: .secrets,
        keyEpoch: 1, createdBy: Self.device, createdAt: 1000, format: CloudArrivalWire.indexFormat)
      let descriptor = try await CloudArrivalBundle(context: context).sealIndex(rootKey: Self.root, signer: signer,
        read: reader(lines), validateLine: CloudArrivalReceiver.validateAccountCatalogLine,
        emit: { part, bytes in await cloud.stageIndex(context.bundleId, part: part, bytes: bytes) })
      await cloud.addIndex(descriptor)
      let hash = try CloudArrivalWire.descriptorHash(descriptor)
      let members = try await cloud.members()
      let request = ArrivalPublishIndexRequest(requestId: UUID().uuidString.lowercased(), scope: "account", projectId: nil,
        parentGeneration: .zero, descriptorHash: hash, indexBundleIds: [descriptor.bundleId], inventory: inventory,
        signature: CloudSecretsCrypto.encode(Data(repeating: 0, count: 64)), members: members)
      let signature = try await signer(CloudArrivalWire.indexSignatureMessage(subject: Self.subject, request: request))
      let answer = ArrivalIndexAnswer(requestId: request.requestId, generation: try .init(1), descriptorHash: hash,
        indexBundleIds: [descriptor.bundleId], inventory: inventory, createdBy: Self.device, signature: signature,
        members: members, publisherSignPublicJwk: try CloudSecretsCrypto.publicJWK(signing.publicKey.x963Representation), committedAt: 1000)
      let receiver = CloudArrivalReceiver(subject: Self.subject, parts: cloud, trust: NoRoster(), unlock: SyntheticUnlock(), placement: NoPlacement())
      return try await receiver.readAccountCatalog(answer)
    }
    private func reader(_ data: Data) -> CloudArrivalBundle.Read {
      { offset, maximum in
        guard offset >= 0, offset <= Int64(data.count), maximum > 0 else { throw ArrivalFailure.invalidLayout }
        let start = Int(offset)
        return data.subdata(in: start..<start + min(maximum, data.count - start))
      }
    }
  }

  private actor Recording {
    private var counts: [String: Int] = [:]
    private var waiting: [(String, Int, CheckedContinuation<Void, Never>)] = []
    var disposition: ArrivalLocalDisposition = .required
    var localVersion: ArrivalGitRestoreWorkingVersion?
    var grant = 1
    var authorIds: [String] = []
    var offers: [ArrivalGitRestoreResult] = []
    func count(_ name: String) -> Int { counts[name, default: 0] }
    func note(_ name: String) {
      counts[name, default: 0] += 1
      let done = waiting.filter { counts[$0.0, default: 0] >= $0.1 }
      waiting.removeAll { counts[$0.0, default: 0] >= $0.1 }
      for value in done { value.2.resume() }
    }
    /// fix9 join: bounded (60 s), so a phase that never comes fails with what did come, never hangs.
    func wait(_ name: String, count: Int = 1) async {
      let deadline = Date().addingTimeInterval(60)
      while counts[name, default: 0] < count, Date() < deadline { try? await Task.sleep(nanoseconds: 10_000_000) }
      if counts[name, default: 0] < count { Issue.record("never reached \(name) x\(count); seen: \(counts.sorted { $0.key < $1.key })") }
    }
    func setDisposition(_ value: ArrivalLocalDisposition) { disposition = value }
    func bumpGrant() { grant += 1 }
    func setLocalVersion(_ version: ArrivalGitRestoreWorkingVersion) { localVersion = version }
    func progress(_ status: BackendArrivalCode.Status) { note(status.phase.rawValue) }
    func author(_ id: String) { authorIds.append(id) }
    func offer(_ result: ArrivalGitRestoreResult) {
      guard !offers.contains(where: { $0.snapshotId == result.snapshotId && $0.destinations == result.destinations }) else { return }
      offers.append(result)
      note("offer")
    }
  }

  private actor EventHub {
    private var continuations: [UUID: AsyncStream<Void>.Continuation] = [:]
    func observe() -> (id: UUID, stream: AsyncStream<Void>) {
      let id = UUID()
      let pair = AsyncStream<Void>.makeStream()
      continuations[id] = pair.continuation
      return (id, pair.stream)
    }
    func send() { for continuation in continuations.values { continuation.yield(()) } }
    func detach(_ id: UUID) { continuations.removeValue(forKey: id)?.finish() }
  }

  private actor Gate {
    private var arrived = false
    private var released = false
    private var arrival: CheckedContinuation<Void, Never>?
    private var releaseWaiter: CheckedContinuation<Void, Never>?
    func pause() async {
      arrived = true
      arrival?.resume(); arrival = nil
      if !released { await withCheckedContinuation { releaseWaiter = $0 } }
    }
    func entered() async { if !arrived { await withCheckedContinuation { arrival = $0 } } }
    func release() { released = true; releaseWaiter?.resume(); releaseWaiter = nil }
  }

  private actor Cloud: ArrivalSenderPort, ArrivalReceivePartPort {
    let journal: CloudArrivalJournal
    let signing: P256.Signing.PrivateKey
    private var descriptors: [String: ArrivalDescriptor] = [:]
    private var ciphertext: [String: Data] = [:]
    private var receipts: [String: ArrivalBundleReceipt] = [:]
    private var refusal = false
    private var corruption: Corruption?
    private var downloadHook: (@Sendable () -> Void)?
    var publications: [[ArrivalEntry]] = []
    var sends = 0
    var downloads = 0
    var classes: [CloudStorageClass] = []
    init(journal: CloudArrivalJournal, signing: P256.Signing.PrivateKey) { self.journal = journal; self.signing = signing }
    func setRefusePublication(_ value: Bool) { refusal = value }
    func corrupt(_ value: Corruption) { corruption = value }
    func afterDownload(_ hook: @escaping @Sendable () -> Void) { downloadHook = hook }
    func bundleIds() -> [String] { descriptors.keys.sorted() }
    func send(descriptor: ArrivalDescriptor, priority: ArrivalPriority) async throws -> ArrivalBundleReceipt {
      _ = try await journal.save(account: Fixture.subject, descriptor: descriptor, priority: priority)
      for part in descriptor.parts { ciphertext[descriptor.bundleId + ":" + String(part.n)] = try await journal.read(bundleId: descriptor.bundleId, part: part) }
      descriptors[descriptor.bundleId] = descriptor
      classes.append(descriptor.storageClass)
      sends += 1
      let receipt = ArrivalBundleReceipt(bundleId: descriptor.bundleId, descriptorHash: try CloudArrivalWire.descriptorHash(descriptor),
        cipherBytes: descriptor.cipherBytes, partsRoot: String(repeating: "a", count: 64), committedAt: 1000, sequence: try .init(Int64(sends)))
      receipts[descriptor.bundleId] = receipt
      return receipt
    }
    func resume(bundleId: String) throws -> ArrivalBundleReceipt {
      guard let receipt = receipts[bundleId] else { throw ArrivalFailure.unavailable }
      return receipt
    }
    func publish(_ entries: [ArrivalEntry]) throws -> BackendArrivalCode.Published {
      if refusal { throw ArrivalFailure.unavailable }
      publications.append(entries)
      return .init(generation: try .init(Int64(publications.count)), targetRoot: String(repeating: "b", count: 64))
    }
    func members() throws -> [ArrivalIndexMember] {
      try descriptors.values.sorted { $0.bundleId < $1.bundleId }.map {
        .init(bundleId: $0.bundleId, descriptorHash: try CloudArrivalWire.descriptorHash($0))
      }
    }
    func descriptor(bundleId: String) throws -> ArrivalDescriptorAnswer {
      guard let descriptor = descriptors[bundleId] else { throw ArrivalFailure.unavailable }
      return .init(requestId: UUID().uuidString.lowercased(),
        descriptorHash: corruption == .descriptorHash ? String(repeating: "f", count: 64) : try CloudArrivalWire.descriptorHash(descriptor),
        descriptor: descriptor, authorSignPublicJwk: try CloudSecretsCrypto.publicJWK(signing.publicKey.x963Representation))
    }
    func download(descriptor: ArrivalDescriptor, partNumber: Int) throws -> Data {
      guard var bytes = ciphertext[descriptor.bundleId + ":" + String(partNumber)] else { throw ArrivalFailure.unavailable }
      downloads += 1
      if corruption == .ciphertext, !bytes.isEmpty { bytes[bytes.startIndex] ^= 1 }
      downloadHook?()
      return bytes
    }
    func stageIndex(_ id: String, part: ArrivalPart, bytes: Data) { ciphertext[id + ":" + String(part.n)] = bytes }
    func addIndex(_ descriptor: ArrivalDescriptor) { descriptors[descriptor.bundleId] = descriptor }
  }

  /// Records only processes explicitly created by this fixture; every command is inside its scratch root.
  private final class ScratchProcess: Sendable {
    let scratch: URL
    let arguments = Mutex<[[String]]>([])
    init(scratch: URL) { self.scratch = scratch }
    func run(at root: URL, _ arguments: [String]) throws -> Data {
      guard root.path.hasPrefix(scratch.path + "/") else { throw ArrivalRepositoryFailure.unsafePath }
      self.arguments.withLock { $0.append(arguments) }
      let process = Process()
      let output = Pipe()
      process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
      process.arguments = ["-c", "core.hooksPath=/dev/null", "-c", "core.fsmonitor=false", "-c", "maintenance.auto=false"] + arguments
      process.currentDirectoryURL = root
      process.environment = ["HOME": scratch.path, "PATH": "/usr/bin:/bin", "GIT_CONFIG_NOSYSTEM": "1", "GIT_CONFIG_GLOBAL": "/dev/null", "GIT_TERMINAL_PROMPT": "0"]
      process.standardInput = FileHandle.nullDevice
      process.standardOutput = output
      process.standardError = FileHandle.nullDevice
      try process.run()
      let bytes = output.fileHandleForReading.readDataToEndOfFile()
      process.waitUntilExit()
      guard process.terminationStatus == 0 else { throw ArrivalRepositoryFailure.unavailable }
      return bytes
    }
  }
  private struct NoRoster: ArrivalReceiveTrustPort {
    func authorKey(deviceId: String) async throws -> CloudPublicJWK { throw ArrivalFailure.invalidSignature }
  }
  private struct SyntheticUnlock: ArrivalUnlockPort {
    func rootKey(storageClass: CloudStorageClass, keyEpoch: Int) async throws -> Data { Fixture.root }
  }
  private struct NoPlacement: ArrivalPlacementPort {
    func stage(entry: ArrivalEntry) async throws { throw ArrivalReceiveFailure.unsupportedPlacement }
    func write(entry: ArrivalEntry, offset: ArrivalCounter, bytes: Data) async throws { throw ArrivalReceiveFailure.unsupportedPlacement }
    func verifyAndCommit(entry: ArrivalEntry) async throws -> ArrivalPlacementReceipt { throw ArrivalReceiveFailure.unsupportedPlacement }
    func abandon(entry: ArrivalEntry) async throws {}
  }
}
