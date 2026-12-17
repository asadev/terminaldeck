import Foundation
import TerminalDeckBackend
import TerminalDeckNativeCore

/// Adapters to the retained account graph. There is no resolver, store, lock or reader here.
@MainActor
enum NativeArrivalAppChatOwners {
  typealias Chats = BackendArrivalAppChats
  enum Missing: Error, Equatable, Sendable {
    case inertOwnerTransaction, wrongAccount, sourceBinding
  }

  static func admitted<T>(enabled: Bool, entitled: Bool, hasOwners: Bool,
    make: () async throws -> T) async throws -> T {
    guard enabled, entitled, hasOwners else { throw ArrivalFailure.unavailable }
    return try await make()
  }

  static func placement(_ context: NativeArrivalWaveContext,
    authority: BackendArrivalW4AI.Authority,
    secrets: BackendArrivalB3SecretAccess) async throws -> Chats.PlacePorts {
    try await admitted(enabled: context.shared.capabilities.enabled,
      entitled: context.shared.capabilities.storageEntitled, hasOwners: context.owners != nil) {
      try await context.shared.check()
      try await authority.check()
      try requireAccount(authority, subject: context.shared.subject, deviceId: context.shared.device.deviceId,
        lifetime: context.shared.lifetime)
      guard let production = context.owners?.production, production.sessionChats != nil else {
        throw Missing.inertOwnerTransaction
      }
      _ = try production.arrivalHootChatStore(context)
      // G19 provides capture, not a reserved imported-file/link adoption capability. The
      // retained Hoot owner exposes a raw pin, but no final transaction for app/knowledge roots.
      // Opening another store or constructing an Exclusion beside its actor would not fix that.
      throw Missing.inertOwnerTransaction
    }
  }

  /// Required handoff from the actual writers, with no permissive defaults. `binding` contains
  /// their ordinary-writer exclusion and every linked root. `check` re-reads selected original,
  /// current head/ancestry, marks, kind choice and owner revision inside the final commit.
  /// `commit` retains losers, fsyncs/renames and durably adopts the exact identity without enqueue.
  struct Owners: Sendable {
    let raw: @Sendable (Chats.Record) async throws -> Chats.ReceivePorts
    let pin: @Sendable (Chats.Record) async throws -> Chats.Raw
    let current: @Sendable (Chats.Record) async throws -> Chats.Record?
    let descends: @Sendable (String, String) async throws -> Bool
    let disposition: @Sendable (Chats.Record) throws -> ArrivalLocalDisposition
    let target: @Sendable (Chats.Record) async throws -> Chats.Target
    let binding: @Sendable (Chats.Record) async throws -> BackendArrivalB1FileAuthority.Binding
    let check: @Sendable (Chats.Placement) throws -> Void
    /// Invoke verification after writing/adopting and before persisting the durable receipt.
    let commit: @Sendable (Chats.Placement, () throws -> Void) throws -> ArrivalPlacementReceipt
    let reopen: @Sendable (Chats.Placement) throws -> ReadBack
  }

  struct ReadBack: Sendable {
    let inventory: Chats.LinkInventory
    let file: Chats.Reopened
    let links: [Chats.Reopened]
  }

  static func placement(_ context: NativeArrivalWaveContext,
    authority: BackendArrivalW4AI.Authority, secrets: BackendArrivalB3SecretAccess,
    owners: Owners, deleteOwner: BackendCloudChatsDeleteOwner) async throws -> Chats.PlacePorts {
    try await admitted(enabled: context.shared.capabilities.enabled,
      entitled: context.shared.capabilities.storageEntitled, hasOwners: context.owners != nil) {
      try await context.shared.check()
      try await authority.check()
      try requireAccount(authority, subject: context.shared.subject, deviceId: context.shared.device.deviceId,
        lifetime: context.shared.lifetime)
      guard let production = context.owners?.production else { throw Missing.inertOwnerTransaction }
      let content = try await context.shared.engine.arrivalContent()
      let hoot = try production.arrivalHootChatStore(context)
      let capture = try await BackendCloudBrainAppChats.arrivalCapture(context: context.shared,
        hoot: hoot, content: content)
      let paths = try await NativeArrivalB1Files.paths(context)
      let files = try await NativeArrivalB1Files.fileAuthority(context)
      let keeper = try await deleteOwner.arrivalRawKeeper(content: content, lifetime: authority.lifetime)
      try await context.shared.check()
      try await authority.check()
      return try placement(paths: paths, sourceIds: capture.sourceIds, authority: authority,
        files: files, content: content, keeper: keeper, owners: owners)
    }
  }

  /// The dependency-complete adapter is separate from acquisition so a missing owner cannot
  /// turn into a test supplier in production. G81 still calls the exact three-argument G20.
  nonisolated static func placement(paths: BackendArrivalPaths, sourceIds: Set<String>,
    authority: BackendArrivalW4AI.Authority, files: BackendArrivalB1FileAuthority,
    content: BackendArrivalOriginalContent, keeper: any BackendArrivalRawChatKeeping,
    owners: Owners) throws -> Chats.PlacePorts {
    guard !sourceIds.isEmpty else { throw Missing.sourceBinding }
    try authority.checkSynchronous()
    return .init(paths: paths, disposition: { record in
      try await authority.check()
      guard sourceIds.contains(record.sourceId) else { throw Missing.sourceBinding }
      return try owners.disposition(record)
    }, raw: { record in
      try await authority.call { try await owners.raw(record) }
    }, retain: { record in
      let reservation = try await reserve(record, sourceIds: sourceIds, authority: authority,
        files: files, owners: owners)
      do {
        try await authority.call {
          let current = try await owners.current(record)
          let raw = try await owners.pin(record)
          try await Chats.admitImported(record, current: current, raw: raw, descends: owners.descends) { entry, raw in
            let original = try await content.retain(entry: entry) { offset, maximum in
              try authority.checkSynchronous()
              return try raw.read(offset, maximum)
            }
            // retain(entry:) binds the complete immutable entry, including owner source identity.
            // Do not derive another Original ID from a destination or a local transfer handle.
            guard original.rawBytes == entry.rawBytes.value, original.rawSha256 == entry.rawSha256,
              original.storageClass == entry.storageClass, original.keyEpoch == entry.keyEpoch else {
              throw Chats.Failure.ownerVerification
            }
            try await authority.check()
            try await keeper.retainOriginal(entry, original: original)
            try await authority.check()
          }
        }
        await reservation.release()
      } catch {
        await reservation.release()
        throw error
      }
    }, target: { record in
      try await authority.call { try await owners.target(record) }
    }, commit: { plan in
      let reservation = try await reserve(plan.record, sourceIds: sourceIds, authority: authority,
        files: files, owners: owners)
      do {
        try reservation.withCommit {
          try authority.withAttachmentMutation(under: authority.lifetime) {
            try owners.check(plan)
            guard try owners.disposition(plan.record) == .required else { throw Chats.Failure.ownerConflict }
            var verified = false
            let receipt = try owners.commit(plan) {
              _ = try readBack(plan, paths: paths, owners: owners)
              verified = true
            }
            guard verified else { throw Chats.Failure.ownerVerification }
            try validate(receipt, entry: plan.entry)
            // Read independently while the same real writer/root reservation still excludes
            // changes. A supplied receipt never stands in for reopened file/link verification.
            _ = try readBack(plan, paths: paths, owners: owners)
          }
        }
        await reservation.release()
      } catch {
        await reservation.release()
        throw error
      }
    }, readBack: { plan in
      let reservation = try await reserve(plan.record, sourceIds: sourceIds, authority: authority,
        files: files, owners: owners)
      do {
        let result = try reservation.withCommit {
          try authority.withAttachmentMutation(under: authority.lifetime) {
            try owners.check(plan)
            guard try owners.disposition(plan.record) == .required else { throw Chats.Failure.ownerConflict }
            return try readBack(plan, paths: paths, owners: owners)
          }
        }
        await reservation.release()
        return result
      } catch {
        await reservation.release()
        throw error
      }
    })
  }

  private nonisolated static func reserve(_ record: Chats.Record, sourceIds: Set<String>,
    authority: BackendArrivalW4AI.Authority, files: BackendArrivalB1FileAuthority,
    owners: Owners) async throws -> BackendArrivalB1FileAuthority.ArrivalOwnerReservation {
    try await authority.check()
    try record.validate()
    guard sourceIds.contains(record.sourceId) else { throw Missing.sourceBinding }
    let binding = try await owners.binding(record)
    guard binding.account === authority.lifetime, binding.attachment != nil, !binding.roots.isEmpty else {
      throw Missing.wrongAccount
    }
    try authority.checkSynchronous()
    try files.registerArrivalOwner(sourceId: record.sourceId, binding: binding)
    return try await files.reserveArrivalOwner(sourceId: record.sourceId, entry: record.entry(), lifetime: authority.lifetime)
  }

  private nonisolated static func readBack(_ plan: Chats.Placement, paths: BackendArrivalPaths,
    owners: Owners) throws -> Chats.ReadBack {
    let reopened = try owners.reopen(plan)
    return try Chats.verifiedReadBack(plan, inventory: reopened.inventory,
      reopened: reopened.file, links: reopened.links, paths: paths)
  }

  nonisolated static func validate(_ receipt: ArrivalPlacementReceipt, entry: ArrivalEntry) throws {
    guard receipt.recordId == entry.recordId, receipt.versionId == entry.versionId,
      receipt.rawSha256 == entry.rawSha256, receipt.normalizedSha256 == entry.normalizedSha256 else {
      throw Chats.Failure.ownerVerification
    }
  }

  nonisolated static func requireAccount(_ authority: BackendArrivalW4AI.Authority, subject: String,
    deviceId: String, lifetime: CloudArrivalWriteLifetime) throws {
    try authority.checkSynchronous()
    guard authority.subject == subject, authority.deviceId == deviceId, authority.lifetime === lifetime else {
      throw Missing.wrongAccount
    }
  }
}
