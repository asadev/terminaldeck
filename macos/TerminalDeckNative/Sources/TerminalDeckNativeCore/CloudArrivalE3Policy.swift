import Foundation

/// Policy validation is shared by the authenticated transport and its injected action owner.
/// No root, canary, wrapped payload or outside error text is included in a failure.
public enum ArrivalE3PolicyValidation {
  public static func request(_ request: ArrivalPolicyRequest) throws {
    try CloudArrivalWire.uuid(request.requestId)
    try CloudArrivalWire.signature(request.signature)
    guard ["account", "devicesOnly"].contains(request.mode),
      request.mode != "devicesOnly" || request.escrow == nil else { throw ArrivalFailure.invalidWire }
    if let nested = request.escrow {
      guard request.mode == "account", nested.expectedPolicyVersion == request.expectedPolicyVersion,
        nested.epoch > 0, !nested.wrappedRoot.isEmpty, nested.wrappedRoot.utf8.count <= 2048
      else { throw ArrivalFailure.invalidWire }
      try CloudArrivalWire.uuid(nested.requestId)
      try CloudArrivalWire.signature(nested.signature)
      try CloudArrivalWire.hash(nested.rootFingerprint)
      try CloudArrivalWire.stableId(nested.wrappingKeyId)
      _ = try CloudSecretsCrypto.decode(nested.wrappedRoot)
    }
  }

  public static func answer(_ answer: ArrivalPolicyAnswer, request: ArrivalPolicyRequest) throws {
    guard answer.v == 2, answer.requestId == request.requestId, answer.mode == request.mode,
      answer.escrowReady == (request.mode == "account"), request.expectedPolicyVersion.value < Int64.max,
      answer.policyVersion.value == request.expectedPolicyVersion.value + 1
    else { throw ArrivalUnlockFailure.invalidAcknowledgement }
  }
}
