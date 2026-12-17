import Foundation
import TerminalDeckNativeCore

/// Field projection in the retained account's secret custody. This helper owns no store,
/// discovery, subscription, keychain, publisher or placement writer.
public enum BackendArrivalDeclaredFields {
  public typealias Codec = ArrivalPortableDocumentCodec
  public enum Failure: Error, Equatable, Sendable {
    case unavailable, missingOriginalOwner, invalidOriginal, invalidDeclaration, wrongFormat
    case wrongReference, wrongParent, changed, incompleteInventory, invalidReceipt
  }
  public struct Projection: Codable, Equatable, Sendable {
    public let ordinary: Data
    public let protectedFields: [String: BackendArrivalKeys.Sealed]
    public init(ordinary: Data, protectedFields: [String: BackendArrivalKeys.Sealed]) {
      self.ordinary = ordinary
      self.protectedFields = protectedFields
    }
  }
  /// Authentic original metadata supplied by the file/settings keeper. The helper never creates
  /// a version, parent, author, timestamp, delete intent or receipt from a path or local clock.
  public struct Original: Codable, Equatable, Sendable {
    public let subject: String
    public let entry: ArrivalEntry
    public let parents: [String: BackendArrivalKeys.Sealed]
    public init(subject: String, entry: ArrivalEntry, parents: [String: BackendArrivalKeys.Sealed] = [:]) throws {
      try entry.validate()
      guard !subject.isEmpty, entry.removed == nil, Set(entry.parents).count == entry.parents.count,
        Set(entry.parents) == Set(parents.keys),
        !entry.parents.contains(entry.versionId) else { throw Failure.invalidOriginal }
      self.subject = subject
      self.entry = entry
      self.parents = parents
    }
  }
  /// The exact G04 signature has no original-entry argument. Its real keeper installs this
  /// scope; absent original ownership refuses rather than inventing ancestry. The explicit
  /// owner overload below accepts the same dependency directly.
  @TaskLocal public static var original: Original?
  private static let rawKey = "\0td-arrival-original-1"
  private static let manifestKey = "\0td-arrival-field-receipt-1"
  private static let dependencyKey = "\0td-arrival-parent-1/"
  public enum Ownership: Codable, Equatable, Sendable {
    case ordinary
    case path(PortablePath)
    case command(BackendArrivalAISettingsFields.Command)
    case secret(owner: String)
    /// A reference is protected even when it contains no key bytes. This never authorizes
    /// reading, registering, changing or removing an external/login/system keychain.
    case keychainReference(owner: String)
    case instanceHook(owner: String)
  }
  public struct Declaration: Codable, Equatable, Sendable {
    public let pointer: String
    public let expected: Codec.Value
    public let ownership: Ownership
    public let changedAt: Int64
    public let by: String
    public let span: Codec.Span?
    public init(pointer: String, expected: Codec.Value, ownership: Ownership,
      changedAt: Int64, by: String, span: Codec.Span? = nil) {
      self.pointer = pointer
      self.expected = expected
      self.ownership = ownership
      self.changedAt = changedAt
      self.by = by
      self.span = span
    }
  }
  public struct DocumentOwner: Codable, Equatable, Sendable {
    public let id: String
    public let format: Codec.Format
    public let declarations: [Declaration]
    public init(id: String, format: Codec.Format, declarations: [Declaration]) throws {
      guard !id.isEmpty, !id.contains("\0") else { throw Failure.invalidDeclaration }
      self.id = id
      self.format = format
      self.declarations = declarations
      try Self.validate(declarations)
    }
    private static func validate(_ declarations: [Declaration]) throws {
      let pointers = declarations.map(\.pointer)
      guard Set(pointers).count == pointers.count else { throw Failure.invalidDeclaration }
      for declaration in declarations {
        _ = try Codec.components(declaration.pointer)
        guard declaration.changedAt >= 0, declaration.changedAt <= 9_007_199_254_740_991,
          !declaration.by.isEmpty else { throw Failure.invalidDeclaration }
        if let span = declaration.span, span.pointer != declaration.pointer { throw Failure.invalidDeclaration }
        switch declaration.ownership {
        case .secret(let owner), .keychainReference(let owner), .instanceHook(let owner):
          guard !owner.isEmpty, !owner.contains("\0") else { throw Failure.invalidDeclaration }
        case .path(let path):
          guard case .string = declaration.expected else { throw Failure.invalidDeclaration }
          try path.validate()
        case .command(let command):
          guard case .string = declaration.expected, !command.tool.toolId.isEmpty else { throw Failure.invalidDeclaration }
          for argument in command.arguments { if case .path(let path) = argument { try path.validate() } }
        case .ordinary: break
        }
      }
      let projected = declarations.filter { $0.ownership != .ordinary }.map(\.pointer)
      for pointer in projected {
        guard !projected.contains(where: { $0 != pointer && (pointer.isEmpty || $0.hasPrefix(pointer + "/")) }) else {
          throw Codec.Failure.overlappingFields
        }
      }
    }

    /// These are schema owners, not filename/secret-word classifiers. Unknown fields remain
    /// untouched unless their actual owner supplies a declaration.
    public static func json(id: String, bytes: Data, fields: [String: BackendArrivalAISettings.Field]) throws -> Self {
      try fieldsOwner(id: id, bytes: bytes, format: .json, fields: fields)
    }
    public static func toml(id: String, bytes: Data, fields: [String: BackendArrivalAISettings.Field]) throws -> Self {
      try fieldsOwner(id: id, bytes: bytes, format: .toml, fields: fields)
    }
    public static func plist(id: String, declarations: [Declaration]) throws -> Self {
      try Self(id: id, format: .plist, declarations: declarations)
    }

    /// The saved MCP schema owns env, headers, URL and OAuth configuration. Protect the whole
    /// structural field (including unknown nested members); never expand environment variables.
    /// Commands/cwd/argument paths come from the real launcher/path owner, not shell guessing.
    public static func mcp(id: String, bytes: Data, changedAt: Int64, by: String,
      portable: [Declaration] = []) throws -> Self {
      let document = try Codec.read(bytes, format: .mcp)
      guard case .object(let servers) = try document.value(at: "/mcpServers") else { throw Failure.invalidDeclaration }
      var declarations = portable
      func protect(_ value: Codec.Value, at pointer: String) throws {
        if portable.contains(where: { $0.pointer == pointer }) { return }
        if portable.contains(where: { $0.pointer.hasPrefix(pointer + "/") }) {
          // A path inside a protected schema field still needs to move. Split only where the
          // launcher/path owner explicitly declared that child, protecting every other member.
          switch value {
          case .object(let fields):
            for (key, child) in fields { try protect(child, at: pointer + Codec.pointer([key])) }
          case .array(let values):
            for (index, child) in values.enumerated() { try protect(child, at: pointer + "/" + String(index)) }
          default: throw Failure.invalidDeclaration
          }
          return
        }
        declarations.append(.init(pointer: pointer, expected: value, ownership: .secret(owner: id),
          changedAt: changedAt, by: by, span: document.spans[pointer]))
      }
      for (name, definition) in servers {
        guard case .object(let fields) = definition else { throw Failure.invalidDeclaration }
        for key in ["env", "headers", "url", "oauth"] {
          guard let value = fields[key] else { continue }
          let pointer = Codec.pointer(["mcpServers", name, key])
          try protect(value, at: pointer)
        }
      }
      return try Self(id: id, format: .mcp, declarations: declarations)
    }
    private static func fieldsOwner(id: String, bytes: Data, format: Codec.Format,
      fields: [String: BackendArrivalAISettings.Field]) throws -> Self {
      let document = try Codec.read(bytes, format: format)
      var declarations: [Declaration] = []
      for (pointer, field) in fields.sorted(by: { $0.key < $1.key }) {
        try BackendArrivalAISettingsFields.validate(field)
        // The retained field parser supplies owner values/stamps. Compare them before consuming
        // its bindings; a declaration from an older parse cannot address a newer token span.
        let expected = try document.value(at: pointer)
        if format == .json {
          let encoded = try CloudWire.canonical(field.value)
          let check = try Codec.read(Data("{\"value\":".utf8) + encoded + Data("}".utf8), format: .json)
          guard try check.value(at: "/value") == expected else { throw Failure.changed }
        } else {
          let parsed = try BackendArrivalAISettingsFields.parse(bytes, format: .toml)
          guard parsed.values[pointer] == field.value else { throw Failure.changed }
        }
        for binding in field.bindings {
          let full: String
          if format == .toml, binding.pointer.hasPrefix("/$statement/") {
            full = try document.statementPointer(section: pointer, binding: binding.pointer)
          } else { full = pointer + binding.pointer }
          let value = try document.value(at: full)
          let ownership: Ownership
          switch binding.projection {
          case .path(let path): ownership = .path(path)
          case .command(let command): ownership = .command(command)
          case .secret(let owner): ownership = .secret(owner: owner)
          case .instanceHook(let owner): ownership = .instanceHook(owner: owner)
          }
          declarations.append(.init(pointer: full, expected: value, ownership: ownership,
            changedAt: field.changedAt, by: field.by, span: document.spans[full]))
        }
        if field.bindings.isEmpty {
          declarations.append(.init(pointer: pointer, expected: expected, ownership: .ordinary,
            changedAt: field.changedAt, by: field.by, span: document.spans[pointer]))
        }
      }
      return try Self(id: id, format: format, declarations: declarations)
    }
  }

  public static func originalMaterial(_ projection: Projection) throws -> BackendArrivalKeys.Sealed {
    guard let material = projection.protectedFields[manifestKey] else { throw Failure.wrongReference }
    return material
  }
  private struct FieldOriginal: Codable, Equatable, Sendable {
    let version: Int
    let owner: String
    let format: Codec.Format
    let original: Original
    let raw: BackendArrivalKeys.Sealed
    let declaration: Declaration
    let token: Data
  }
  private struct Manifest: Codable, Equatable, Sendable {
    let version: Int
    let owner: DocumentOwner
    let original: Original
    let raw: BackendArrivalKeys.Sealed
    let ordinaryHash: String
    let fields: [String: BackendArrivalKeys.Sealed]
    let dependencies: [String: BackendArrivalKeys.Sealed]
  }
  private struct AcceptedReceipt: Codable, Equatable, Sendable {
    let version: Int
    let original: Original
    let entry: ArrivalEntry
    let publication: ArrivalIndexAnswer
    let material: BackendArrivalKeys.Sealed
    let normalizedHash: String
    let readbackHash: String
  }

  public static func project(bytes: Data, format: BackendArrivalAISettings.Format,
    declarations: [String: BackendArrivalAISettings.Field], secrets: BackendArrivalB3SecretAccess) async throws -> Projection {
    guard let original else { throw Failure.missingOriginalOwner }
    let owner: DocumentOwner
    switch format {
    case .json: owner = try .json(id: original.entry.recordId, bytes: bytes, fields: declarations)
    case .toml: owner = try .toml(id: original.entry.recordId, bytes: bytes, fields: declarations)
    case .asset: throw Failure.wrongFormat
    }
    return try await project(bytes: bytes, owner: owner, original: original, secrets: secrets)
  }

  /// Explicit owner entry is also used for MCP/plist, without pretending the legacy enum has
  /// format cases it does not contain. No source/configuration lookup occurs in an initializer.
  public static func project(bytes: Data, owner: DocumentOwner, original: Original,
    secrets: BackendArrivalB3SecretAccess) async throws -> Projection {
    try Task.checkCancellation()
    try checkWriteScope()
    try validate(original, bytes: bytes)
    try validateOwner(owner)
    let document = try Codec.read(bytes, format: owner.format)
    for declaration in owner.declarations {
      guard try document.value(at: declaration.pointer) == declaration.expected else { throw Failure.changed }
      if let span = declaration.span { _ = try document.checkedToken(span) }
    }
    let dependencies = try await validateParents(original, owner: owner, secrets: secrets)
    // Encrypt the entire original once: punctuation, spelling, comments, binary object sharing
    // and parent associations survive. Per-field envelopes bind each split value to that parent.
    try checkWriteScope()
    let raw = try await secrets.seal(bytes)
    var protected: [String: BackendArrivalKeys.Sealed] = [:]
    var replacements: [String: Codec.Value] = [:]
    for declaration in owner.declarations where declaration.ownership != .ordinary {
      try Task.checkCancellation()
      let field = FieldOriginal(version: 1, owner: owner.id, format: owner.format, original: original,
        raw: raw, declaration: declaration, token: try document.originalToken(at: declaration.pointer))
      try checkWriteScope()
      let sealed = try await secrets.seal(encode(field))
      protected[declaration.pointer] = sealed
      let replacement: String
      switch declaration.ownership {
      case .path(let path): replacement = path.template
      case .command: replacement = "${TD_COMMAND:" + sealed.reference + "}"
      case .secret, .keychainReference: replacement = "${TD_SECRET:" + sealed.reference + "}"
      case .instanceHook: replacement = "${TD_INSTANCE_HOOK:" + sealed.reference + "}"
      case .ordinary: throw Failure.invalidDeclaration
      }
      if owner.format == .toml, document.spans[declaration.pointer] == nil {
        replacements[declaration.pointer] = mask(declaration.expected, token: replacement)
      } else { replacements[declaration.pointer] = .string(replacement) }
    }
    let ordinary = try Codec.replacing(document, values: replacements)
    let manifest = Manifest(version: 1, owner: owner, original: original, raw: raw,
      ordinaryHash: Codec.hash(ordinary), fields: protected, dependencies: dependencies)
    try checkWriteScope()
    let receipt = try await secrets.seal(encode(manifest))
    protected[rawKey] = raw
    protected[manifestKey] = receipt
    for (reference, material) in dependencies { protected[dependencyKey + reference] = material }
    try Task.checkCancellation()
    try checkWriteScope()
    return Projection(ordinary: ordinary, protectedFields: protected)
  }

  public static func restore(_ projection: Projection, format: BackendArrivalAISettings.Format,
    secrets: BackendArrivalB3SecretAccess) async throws -> Data {
    let requested: Codec.Format
    switch format {
    case .json: requested = .json
    case .toml: requested = .toml
    case .asset: throw Failure.wrongFormat
    }
    return try await restore(projection, documentFormat: requested, secrets: secrets)
  }
  /// Returns raw custody bytes for recovery/version viewing. Portable placement uses ordinary
  /// plus its actual path/command/hook owner and verifies the destination with verifyReadback.
  public static func restore(_ projection: Projection, documentFormat format: Codec.Format,
    secrets: BackendArrivalB3SecretAccess) async throws -> Data {
    let manifest = try await verifiedManifest(projection, format: format, secrets: secrets)
    let bytes = try await secrets.open(manifest.raw)
    try validate(manifest.original, bytes: bytes)
    let document = try Codec.read(bytes, format: format)
    for declaration in manifest.owner.declarations where declaration.ownership != .ordinary {
      guard let material = manifest.fields[declaration.pointer] else { throw Failure.wrongReference }
      let field = try decode(FieldOriginal.self, await secrets.open(material))
      guard field.version == 1, field.owner == manifest.owner.id, field.format == format,
        field.original == manifest.original, field.raw == manifest.raw, field.declaration == declaration,
        field.token == (try document.originalToken(at: declaration.pointer)),
        declaration.expected == (try document.value(at: declaration.pointer)) else { throw Failure.wrongReference }
    }
    try Task.checkCancellation()
    return bytes
  }

  /// Independent destination parse. Values are reversed only at the format owner's exact
  /// declaration paths, and all unprojected fields remain part of the comparison.
  public static func verifyReadback(_ bytes: Data, projection: Projection, owner: DocumentOwner,
    resolved: [String: Codec.Value]) throws {
    try validateOwner(owner)
    let declared = Set(owner.declarations.filter { $0.ownership != .ordinary }.map(\.pointer))
    guard declared == Set(resolved.keys) else { throw Failure.invalidDeclaration }
    for declaration in owner.declarations {
      switch declaration.ownership {
      case .secret, .keychainReference:
        guard resolved[declaration.pointer] == declaration.expected else { throw Failure.changed }
      case .ordinary, .path, .command, .instanceHook: break
      }
    }
    let portable = try Codec.read(projection.ordinary, format: owner.format)
    let expected = try Codec.replacing(portable, values: resolved)
    // Neither incoming raw hash nor the writer's returned hash can stand in for this parse.
    try Codec.verifyReadback(bytes, expected: expected, format: owner.format)
  }

  public struct Adoption: Sendable {
    public let original: Original
    public let entry: ArrivalEntry
    public let publication: ArrivalIndexAnswer
    public let material: BackendArrivalKeys.Sealed
    public let normalizedHash: String
    /// Persist this in the actual encrypted keeper transaction before acknowledging publication.
    public let sealedReceipt: BackendArrivalKeys.Sealed
    fileprivate let expectedReadbackHash: String
  }
  /// The file owner selects its actual transport encoding, separately from exact raw custody.
  public enum CatalogBytes: Sendable { case original, portableProjection }
  /// catalog adoption requires the receiver's capability, matching original/parents and an
  /// independently reopened normalized document. No raw-file custody verifier is called.
  public static func adoption(_ projection: Projection, format: Codec.Format, original: Original,
    index: ArrivalVerifiedIndex, readback: Data, resolved: [String: Codec.Value],
    catalogBytes: CatalogBytes = .original,
    secrets: BackendArrivalB3SecretAccess) async throws -> Adoption {
    let entries = index.entries.filter { sameIdentity($0, original.entry) }
    guard index.isForAccount(original.subject), index.scanComplete, entries.count == 1,
      let entry = entries.first, let publication = index.publication,
      publication.generation == index.generation, let committedAt = publication.committedAt,
      committedAt >= 0 else { throw Failure.invalidReceipt }
    let manifest = try await verifiedManifest(projection, format: format, secrets: secrets)
    guard sameCustody(manifest.original, original) else { throw Failure.invalidOriginal }
    _ = try await restore(projection, documentFormat: format, secrets: secrets)
    try verifyReadback(readback, projection: projection, owner: manifest.owner, resolved: resolved)
    let material = try originalMaterial(projection)
    let normalized = try Codec.normalizedHash(projection.ordinary, format: format)
    let expectedBytes: Int64
    let expectedHash: String
    switch catalogBytes {
    case .original: expectedBytes = original.entry.rawBytes.value
      expectedHash = original.entry.rawSha256
    case .portableProjection: expectedBytes = Int64(projection.ordinary.count)
      expectedHash = Codec.hash(projection.ordinary)
    }
    guard entry.rawBytes.value == expectedBytes, entry.rawSha256 == expectedHash,
      entry.normalizedSha256 == nil || entry.normalizedSha256 == normalized else { throw Failure.changed }
    let hash = Codec.hash(readback)
    try checkWriteScope()
    let receipt = try await secrets.seal(encode(AcceptedReceipt(version: 1, original: manifest.original, entry: entry,
      publication: publication, material: material, normalizedHash: normalized, readbackHash: hash)))
    try Task.checkCancellation()
    try checkWriteScope()
    return Adoption(original: manifest.original, entry: entry, publication: publication, material: material,
      normalizedHash: normalized, sealedReceipt: receipt, expectedReadbackHash: hash)
  }
  /// Restart reopens an encrypted receipt through the same custody, then rebinds it to the
  /// receiver's authenticated publication. No decoded public descriptor is a receipt capability.
  public static func reopenAdoption(_ receipt: BackendArrivalKeys.Sealed, original: Original,
    index: ArrivalVerifiedIndex, secrets: BackendArrivalB3SecretAccess) async throws -> Adoption {
    let entries = index.entries.filter { sameIdentity($0, original.entry) }
    guard index.isForAccount(original.subject), index.scanComplete, entries.count == 1, let entry = entries.first,
      let publication = index.publication, publication.generation == index.generation,
      let committedAt = publication.committedAt, committedAt >= 0 else { throw Failure.invalidReceipt }
    guard try await secrets.material(reference: receipt.reference) == receipt else { throw Failure.wrongReference }
    let accepted = try decode(AcceptedReceipt.self, await secrets.open(receipt))
    guard accepted.version == 1, sameCustody(accepted.original, original), accepted.entry == entry,
      accepted.publication == publication else { throw Failure.invalidReceipt }
    guard try await secrets.material(reference: accepted.material.reference) == accepted.material else { throw Failure.wrongReference }
    return Adoption(original: accepted.original, entry: entry, publication: publication, material: accepted.material,
      normalizedHash: accepted.normalizedHash, sealedReceipt: receipt, expectedReadbackHash: accepted.readbackHash)
  }
  /// Invoke inside the retained owner's synchronous transaction, after it rereads its exact
  /// expected original, marks and choice. This adds no parallel receipt/keeper database.
  public static func commit<T>(_ adoption: Adoption, readback: Data,
    ownerCommit: (Adoption) throws -> T) throws -> T {
    guard BackendArrivalW3Keys.mutationAuthority != nil else { throw Failure.unavailable }
    return try BackendArrivalW3Keys.withCurrentOwnerMutation {
      guard Codec.hash(readback) == adoption.expectedReadbackHash else { throw Failure.changed }
      return try ownerCommit(adoption)
    }
  }

  private static func verifiedManifest(_ projection: Projection, format: Codec.Format,
    secrets: BackendArrivalB3SecretAccess) async throws -> Manifest {
    try Task.checkCancellation()
    let material = try originalMaterial(projection)
    // G08 reopens the same account's authenticated Raw manifest/alias, not a descriptor map.
    guard try await secrets.material(reference: material.reference) == material else { throw Failure.wrongReference }
    let manifest = try decode(Manifest.self, await secrets.open(material))
    guard manifest.version == 1, manifest.owner.format == format else { throw Failure.wrongFormat }
    try validateOwner(manifest.owner)
    guard Codec.hash(projection.ordinary) == manifest.ordinaryHash,
      projection.protectedFields[rawKey] == manifest.raw else { throw Failure.changed }
    var expected = manifest.fields
    expected[rawKey] = manifest.raw
    expected[manifestKey] = material
    for (reference, dependency) in manifest.dependencies { expected[dependencyKey + reference] = dependency }
    guard expected == projection.protectedFields,
      Set(manifest.fields.keys) == Set(manifest.owner.declarations.filter { $0.ownership != .ordinary }.map(\.pointer)) else { throw Failure.wrongReference }
    if let bound = original, !sameCustody(bound, manifest.original) { throw Failure.invalidOriginal }
    guard try await validateParents(manifest.original, owner: manifest.owner, secrets: secrets) == manifest.dependencies else { throw Failure.wrongParent }
    return manifest
  }
  private static func validateParents(_ original: Original, owner: DocumentOwner,
    secrets: BackendArrivalB3SecretAccess) async throws -> [String: BackendArrivalKeys.Sealed] {
    guard Set(original.entry.parents) == Set(original.parents.keys) else { throw Failure.wrongParent }
    var dependencies: [String: BackendArrivalKeys.Sealed] = [:]
    func include(_ material: BackendArrivalKeys.Sealed) throws {
      if let old = dependencies[material.reference], old != material { throw Failure.wrongReference }
      dependencies[material.reference] = material
    }
    for (version, material) in original.parents {
      guard try await secrets.material(reference: material.reference) == material else { throw Failure.wrongReference }
      let parent = try decode(Manifest.self, await secrets.open(material))
      guard parent.version == 1, parent.original.subject == original.subject,
        parent.owner.id == owner.id, parent.owner.format == owner.format,
        parent.original.entry.recordId == original.entry.recordId,
        parent.original.entry.versionId == version,
        parent.original.entry.kind == original.entry.kind,
        parent.original.entry.projectId == original.entry.projectId,
        parent.original.entry.rootId == original.entry.rootId else { throw Failure.wrongParent }
      try include(material)
      try include(parent.raw)
      for field in parent.fields.values { try include(field) }
      for dependency in parent.dependencies.values { try include(dependency) }
    }
    for material in dependencies.values {
      guard try await secrets.material(reference: material.reference) == material else { throw Failure.wrongReference }
    }
    return dependencies
  }
  private static func validate(_ original: Original, bytes: Data) throws {
    _ = try Original(subject: original.subject, entry: original.entry, parents: original.parents)
    guard original.entry.rawBytes.value == Int64(bytes.count), original.entry.rawSha256 == Codec.hash(bytes) else { throw Failure.invalidOriginal }
  }
  private static func validateOwner(_ owner: DocumentOwner) throws {
    _ = try DocumentOwner(id: owner.id, format: owner.format, declarations: owner.declarations)
  }
  private static func checkWriteScope() throws {
    guard BackendArrivalW3Keys.mutationAuthority != nil else { throw Failure.unavailable }
    // The same TaskLocal reaches the real sealing writer (S15); this check holds no lock
    // across await and cannot substitute for that writer's final synchronous fence.
    try BackendArrivalW3Keys.withCurrentOwnerMutation {}
  }
  private static func sameCustody(_ lhs: Original, _ rhs: Original) -> Bool {
    lhs.subject == rhs.subject && lhs.parents == rhs.parents && sameOriginal(lhs.entry, rhs.entry)
  }
  /// Slice locators, projected payload and normalized hash are authored after projection. They
  /// do not create another original. Keep every original identity/raw fact fixed, then retain
  /// the exact receiver-authenticated final Entry separately in the encrypted accepted receipt.
  private static func sameOriginal(_ lhs: ArrivalEntry, _ rhs: ArrivalEntry) -> Bool {
    sameIdentity(lhs, rhs) && lhs.rawBytes == rhs.rawBytes && lhs.rawSha256 == rhs.rawSha256
  }
  private static func sameIdentity(_ lhs: ArrivalEntry, _ rhs: ArrivalEntry) -> Bool {
    lhs.v == rhs.v && lhs.kind == rhs.kind && lhs.recordId == rhs.recordId && lhs.projectId == rhs.projectId
      && lhs.rootId == rhs.rootId && lhs.versionId == rhs.versionId && lhs.parents == rhs.parents
      && lhs.originDeviceId == rhs.originDeviceId && lhs.modifiedAt == rhs.modifiedAt
      && lhs.storageClass == rhs.storageClass && lhs.keyEpoch == rhs.keyEpoch && lhs.platforms == rhs.platforms
      && lhs.path == rhs.path && lhs.payloadType == rhs.payloadType && lhs.removed == nil && rhs.removed == nil
  }
  private static func mask(_ value: Codec.Value, token: String) -> Codec.Value {
    switch value {
    case .object(let fields): return .object(fields.mapValues { mask($0, token: token) })
    case .array(let values): return .array(values.map { mask($0, token: token) })
    default: return .string(token)
    }
  }
  private static func encode<T: Encodable>(_ value: T) throws -> Data {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
    return try encoder.encode(value)
  }
  private static func decode<T: Decodable>(_ type: T.Type, _ bytes: Data) throws -> T {
    do { return try JSONDecoder().decode(type, from: bytes) }
    catch { throw Failure.wrongReference }
  }
}
