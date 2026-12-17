import Foundation
import CryptoKit
import TerminalDeckNativeCore

/// A faithful private transport of a context that remains retained and
/// reauthorized in the actual app. These fields alone confer no authority.
public struct BackendHOSTAccountControlContext: Codable, Equatable, Sendable {
    public let caller: String, ownerID: String, requestID: UUID, origin: String?, capabilities: [String]
    public init(_ original: NativeRPCContext) {
        caller = original.caller.rawValue; ownerID = original.ownerID; requestID = original.requestID
        origin = original.origin?.absoluteString; capabilities = original.capabilities.sorted()
    }
    func transported() throws -> NativeRPCContext {
        guard let caller = NativeRPCContext.Caller(rawValue: caller), !ownerID.isEmpty,
              Set(capabilities).count == capabilities.count,
              capabilities == capabilities.sorted(), origin == nil || URL(string: origin!) != nil else {
            throw BackendHOSTFailure.authentication
        }
        // No fixed caller, newly minted request id or additional capability.
        return .init(caller: caller, ownerID: ownerID, requestID: requestID,
                     origin: origin.flatMap(URL.init(string:)), capabilities: Set(capabilities))
    }
}
public struct BackendHOSTAccountControlRequest: Codable, Equatable, Sendable {
    public let nonce: UUID, hostInstance: UUID, attachment: UUID
    public let context: BackendHOSTAccountControlContext
    public let channel: String, argumentsJSON: Data
    public let issuedAt: Date
    public init(nonce: UUID = UUID(), hostInstance: UUID, attachment: UUID, context: NativeRPCContext,
                channel: String, arguments: [NativeRPCValue]) throws {
        self.nonce = nonce; self.hostInstance = hostInstance; self.attachment = attachment; self.context = .init(context)
        self.channel = channel; argumentsJSON = try NativeRPCValue.array(arguments).encodedJSON(); issuedAt = Date()
        guard argumentsJSON.count <= 2 * 1024 * 1024 else { throw BackendHOSTFailure.invalid("The private account request exceeds its supported size.") }
    }
    public var digest: Data { Data(SHA256.hash(data: argumentsJSON)) }
    func arguments() throws -> [NativeRPCValue] {
        guard argumentsJSON.count <= 2 * 1024 * 1024 else { throw BackendHOSTFailure.invalid("The private account request exceeds its supported size.") }
        return try NativeRPCValue.parseJSON(argumentsJSON, maximumBytes: 2 * 1024 * 1024).requireArray("original account arguments")
    }
    static let profileChannels: Set<String> = ["host.profiles.find", "host.profiles.list", "host.profiles.snapshot", "host.profiles.resolve", "host.profiles.managed"]
    static var channels: Set<String> { BackendAccountRPC.channels.union(BackendAppAccountSignInService.channels).union(BackendSessionHookRPC.channels).union(profileChannels).union(["host.usage.probe", BackendCloudProviderLoginsRPC.channel]) }
    public var mutation: Bool {
        if channel == BackendCloudProviderLoginsRPC.channel {
            let operation = try? arguments().first?.string
            return operation != "capture" && operation != "verify" && operation != "missing" && operation != "path"
        }
        return ["profiles:create", "profiles:rename", "profiles:delete", "profiles:remove-copy", "profiles:set-default", "profiles:set-project-default", "profiles:signout",
         // ACCOUNTS-SPEC: setting a level and the steps of a sign-in the app runs are changes too.
         "profiles:set-level", "profiles:signin-start", "profiles:signin-code", "profiles:signin-cancel", "profiles:add-signin", "profiles:signin-discard", "profiles:vault-recover",
         "profiles:api:add", "profiles:api:update", "profiles:api:check", "profiles:api:remove",
         "hooks:sync", "hooks:install", "hooks:remove", "hooks:offer-accept", "hooks:offer-decline"].contains(channel)
    }
}
public struct BackendHOSTAccountControlApproval: Codable, Equatable, Sendable {
    public let nonce: UUID, hostInstance: UUID, attachment: UUID
    public let context: BackendHOSTAccountControlContext
    public let channel: String, argumentsDigest: Data, mutation: Bool
    public init(_ request: BackendHOSTAccountControlRequest) {
        nonce = request.nonce; hostInstance = request.hostInstance; attachment = request.attachment
        context = request.context; channel = request.channel; argumentsDigest = request.digest; mutation = request.mutation
    }
    func validates(_ request: BackendHOSTAccountControlRequest) -> Bool { self == .init(request) }
}
public struct BackendHOSTAccountControlProviderRequest: Codable, Sendable {
    public enum Kind: String, Codable, Sendable { case path, binary }
    public let operation: BackendHOSTAccountControlRequest
    public let kind: Kind, provider: String?, path: String?, refresh: Bool
    public init(operation: BackendHOSTAccountControlRequest, kind: Kind, provider: String? = nil, path: String? = nil, refresh: Bool = false) {
        self.operation = operation; self.kind = kind; self.provider = provider; self.path = path; self.refresh = refresh
    }
}
public struct BackendHOSTAccountControlProviderAnswer: Codable, Sendable {
    public let path: String?
    public let binary: Binary?
    public init(path: String) { self.path = path; binary = nil }
    public init(binary: BackendNativeProviders.Binary) { path = nil; self.binary = .init(binary) }
    public struct Binary: Codable, Sendable {
        public let id: String, onPath: String?, runnable: String?, version: String?, broken: Bool, said: String?, usedAlternate: Bool, checkedAt: Date
        public init(_ original: BackendNativeProviders.Binary) {
            id = original.id; onPath = original.onPath; runnable = original.runnable; version = original.version
            broken = original.broken; said = original.said; usedAlternate = original.usedAlternate; checkedAt = original.checkedAt
        }
        func original() -> BackendNativeProviders.Binary {
            .init(id: id, onPath: onPath, runnable: runnable, version: version, broken: broken, said: said, usedAlternate: usedAlternate, checkedAt: checkedAt)
        }
    }
}
struct BackendHOSTAccountControlProfiles: Codable, Sendable {
    let profiles: [BackendAccountProfile], defaultProfileID: String?, projectDefaults: [String: String], systemNames: [String: String]
    init(_ original: BackendAccountProfilesSnapshot) {
        profiles = original.profiles; defaultProfileID = original.defaultProfileID; projectDefaults = original.projectDefaults; systemNames = original.systemNames
    }
    var original: BackendAccountProfilesSnapshot { .init(profiles: profiles, defaultProfileID: defaultProfileID, projectDefaults: projectDefaults, systemNames: systemNames) }
}


/// A retained reference to the existing writers' authority, never a wire grant.
/// Only the real owner can supply its mark/original check and its keeper lease.
/// Reinstalling those references after an await does not acquire the owner: the
/// synchronous final writer must enter withCommit under its own edit exclusion.
struct BackendHOSTAccountArrivalMutation: Sendable {
  let keys: BackendArrivalW3Keys.MutationAuthority?
  let ai: BackendArrivalW4AI.Authority?
  let keeper: BackendArrivalW8Delete.Lease?
  let additional: [CloudArrivalWriteLifetime]
  let expected: (@Sendable () throws -> Void)?

  static var current: Self? {
    guard BackendArrivalW3Keys.mutationAuthority != nil || BackendArrivalW4AI.mutationAuthority != nil ||
      BackendArrivalW3Keys.keeperLease != nil else { return nil }
    return Self(keys: BackendArrivalW3Keys.mutationAuthority, ai: BackendArrivalW4AI.mutationAuthority,
      keeper: BackendArrivalW3Keys.keeperLease, additional: BackendArrivalW3Keys.additionalOwnerFences,
      expected: BackendArrivalW3Keys.ownerMutationCheck)
  }

  func withCommit<T>(_ operation: () throws -> T) throws -> T {
    // A legacy account-only lifetime cannot stand for an attachment fence.
    guard keys != nil || ai != nil || keeper != nil else { throw BackendHOSTAccountArrivalFailure.pairedAuthorityUnavailable }
    return try BackendArrivalW3Keys.$mutationAuthority.withValue(keys) {
      try BackendArrivalW3Keys.$keeperLease.withValue(keeper) {
        try BackendArrivalW3Keys.$additionalOwnerFences.withValue(additional) {
          try BackendArrivalW3Keys.$ownerMutationCheck.withValue(expected) {
            try BackendArrivalW4AI.$mutationAuthority.withValue(ai) {
              if let keys {
                if let ai, ai.lifetime !== keys.account { throw BackendHOSTAccountArrivalFailure.pairedAuthorityUnavailable }
                return try BackendArrivalW3Keys.withCurrentOwnerMutation {
                  if let ai { return try ai.withMutation(operation) }
                  return try operation()
                }
              }
              if let keeper {
                if let ai, ai.lifetime !== keeper.account { throw BackendHOSTAccountArrivalFailure.pairedAuthorityUnavailable }
                return try BackendArrivalW3Keys.withCurrentOwnerMutation {
                  if let ai { return try ai.withAttachmentMutation(under: keeper.account, operation) }
                  return try operation()
                }
              }
              guard let ai else { throw BackendHOSTAccountArrivalFailure.pairedAuthorityUnavailable }
              return try ai.withMutation {
                try CloudArrivalWriteLifetime.$current.withValue(ai.lifetime) {
                  try BackendArrivalW3Keys.withCurrentOwnerMutationInsideAccount(operation)
                }
              }
            }
          }
        }
      }
    }
  }
}

/// A missing final primitive is unavailable, never a successful empty operation.
public enum BackendHOSTAccountArrivalFailure: Error, Equatable, LocalizedError, Sendable {
  case pairedAuthorityUnavailable, finalProfileWriterUnavailable, hostFinalWriterUnavailable
  case externalCredentialWriterUnavailable

  public var errorDescription: String? {
    switch self {
    case .pairedAuthorityUnavailable:
      "This account operation is unavailable for this Cloud connection."
    case .finalProfileWriterUnavailable:
      "API account creation and removal are unavailable for this Arrival connection."
    case .hostFinalWriterUnavailable:
      "This session host cannot safely apply this arriving account or hook change."
    case .externalCredentialWriterUnavailable:
      "This provider's credential change is unavailable during Arrival."
    }
  }
}
