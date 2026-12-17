import Foundation
import CryptoKit
import Darwin
import TerminalDeckNativeCore

/// Provider syntax belongs here; folder identities and safety remain with L4a. No ambient home,
/// provider configuration, process, session or network is accessed by this writer.
public enum BackendArrivalChatPaths {
  public typealias Read = (_ offset: Int64, _ maximumBytes: Int) throws -> Data
  public typealias Write = (_ bytes: Data) throws -> Void
  public enum Format: String, Codable, Sendable {
    case claudeJSONL, claudeHistoryJSONL, claudeIndexJSON, codexJSONL, codexIndexJSONL, geminiJSON, geminiJSONL, opaque
  }
  public enum Failure: Error, Equatable, Sendable {
    case invalidLayout, unsupportedMetadata, incompleteRead, invalidJSON
  }
  public struct Digest: Equatable, Sendable {
    public let bytes: Int64
    public let sha256: String
    public init(bytes: Int64, sha256: String) {
      self.bytes = bytes
      self.sha256 = sha256
    }
  }
  public static let bufferBytes = CloudArrivalBundle.readBufferBytes

  /// Layouts omit source-machine encodings/hashes. Opaque support files keep their relative tail.
  /// The home owner supplies the correct provider configuration root (including Gemini's runtime root).
  public static func destination(provider: CloudConversationProvider, format: Format, layout: String,
                                 conversationId: String, workingDirectory: PortablePath,
                                 home: PortablePath, paths: BackendArrivalPaths) throws -> PortablePath {
    guard CloudConversationEnumerator.safeRelative(layout), safeConversation(conversationId) else { throw Failure.invalidLayout }
    let cwd = try paths.project(workingDirectory)
    let relative: String
    switch provider {
    case .claude:
      guard [.claudeJSONL, .claudeHistoryJSONL, .claudeIndexJSON, .opaque].contains(format) else { throw Failure.invalidLayout }
      relative = format == .claudeHistoryJSONL ? "history.jsonl" : "projects/" + NativeTranscriptPaths.encodeProjectPath(cwd) + "/" + layout
    case .codex:
      guard [.codexJSONL, .codexIndexJSONL, .opaque].contains(format),
            layout.hasPrefix("sessions/") || layout.hasPrefix("archived_sessions/") ||
            ["history.jsonl", "session_index.jsonl"].contains(layout) else { throw Failure.invalidLayout }
      relative = layout
    case .gemini:
      guard format == .geminiJSON || format == .geminiJSONL || format == .opaque else { throw Failure.invalidLayout }
      relative = CloudSyncBytes.hash(Data(cwd.utf8)) + "/" + layout
    }
    let result = try PortablePath(anchor: home.anchor, projectId: home.projectId, rootId: home.rootId,
                                  segments: home.segments + relative.split(separator: "/").map(String.init))
    _ = try paths.project(result)
    return result
  }

  public static func requiresResumeLookup(_ format: Format) -> Bool {
    [.claudeJSONL, .codexJSONL, .geminiJSON, .geminiJSONL].contains(format)
  }
  /// Archived rollouts are re-filed as resumable sessions. The date comes from session_meta,
  /// never a guessed filename date. The provider's original rollout basename remains intact.
  public static func codexArchiveLayout(fileName: String, conversationId: String, startedAt: Int64) throws -> String {
    guard safeConversation(conversationId), fileName.hasPrefix("rollout-"), fileName.hasSuffix(".jsonl"),
          fileName.contains(conversationId), !fileName.contains("/"), !fileName.contains("\\"), startedAt >= 0,
          let utc = TimeZone(secondsFromGMT: 0) else { throw Failure.invalidLayout }
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = utc
    let fields = calendar.dateComponents([.year, .month, .day], from: Date(timeIntervalSince1970: Double(startedAt) / 1000))
    guard let year = fields.year, let month = fields.month, let day = fields.day, (1...9999).contains(year) else { throw Failure.invalidLayout }
    return String(format: "sessions/%04d/%02d/%02d/", year, month, day) + fileName
  }

  public static func safeConversation(_ value: String) -> Bool {
    value.range(of: "^[A-Za-z0-9_-]{1,128}$", options: .regularExpression) != nil
  }

  /// These names come from the archive/home owner. A local directory is only a projection,
  /// and must never become a replacement source or home identity on the receiving computer.
  public struct HomeIdentity: Codable, Equatable, Sendable {
    public let sourceId: String
    public let homeId: String
    public let provider: CloudConversationProvider
    public let profileId: String
    public let profileIds: [String]
    public init(record: BackendArrivalChats.Record) throws {
      try record.validate()
      sourceId = record.sourceId
      homeId = record.homeId
      provider = record.provider
      profileId = record.profileId
      profileIds = record.profileIds
    }
    public func check(_ record: BackendArrivalChats.Record) throws {
      guard self == (try Self(record: record)) else { throw BackendArrivalChats.Failure.ownerConflict }
    }
  }

  /// Durable native association, not a launch request. No prompt, send or process callback is
  /// available to Arrival placement. The native owner stores this alongside its placement intent.
  public struct ResumeAssociation: Codable, Equatable, Sendable {
    public let identity: HomeIdentity
    public let recordId: String
    public let versionId: String
    public let conversationId: String
    public let home: PortablePath
    public let destination: PortablePath
    public let branchId: String?
    public let original: BackendArrivalChats.Original?
    public let sourceBranch: CloudConversationBranch?
    public let rawSha256: String
    public let normalizedSha256: String
    public let inertDraft: Bool
    public init(record: BackendArrivalChats.Record, home: PortablePath,
      destination: PortablePath, branchId: String?) throws {
      identity = try .init(record: record)
      try home.validate()
      try destination.validate()
      guard home.anchor == destination.anchor, home.projectId == destination.projectId,
        home.rootId == destination.rootId, destination.segments.starts(with: home.segments),
        destination.segments.count > home.segments.count else { throw Failure.invalidLayout }
      if let branchId { try CloudArrivalWire.uuid(branchId) }
      recordId = record.recordId
      versionId = record.versionId
      conversationId = record.conversationId
      self.home = home
      self.destination = destination
      self.branchId = branchId
      original = record.original
      if let operation = record.original?.archiveOperation, operation.payload.raw.has("branch") {
        let branch = try CloudConversationBranch.parse(operation.payload.raw["branch"])
        guard branch.conversationId == record.conversationId else { throw Failure.unsupportedMetadata }
        sourceBranch = branch
      } else { sourceBranch = nil }
      rawSha256 = record.rawSha256
      normalizedSha256 = record.normalizedSha256
      inertDraft = true
    }
  }

  /// Reopen by the native destination, never by the transfer's raw handle. Reopen again after
  /// hashing: a still-open descriptor alone would accept an unlinked/replaced provider file.
  public static func nativeReadBack(record: BackendArrivalChats.Record, home: PortablePath,
    destination: PortablePath, paths: BackendArrivalPaths) throws -> Digest {
    try record.validate()
    let expected = try Self.destination(provider: record.provider, format: record.sourceFormat,
      layout: record.layout, conversationId: record.conversationId, workingDirectory: record.workingDirectory,
      home: home, paths: paths)
    guard expected == destination else { throw Failure.invalidLayout }
    let root = URL(fileURLWithPath: try paths.project(home))
    let relative = destination.segments.dropFirst(home.segments.count).joined(separator: "/")
    let descriptor = try CloudConversationFileAccess.open(root: root, relativePath: relative)
    defer { Darwin.close(descriptor) }
    let stamp = try CloudConversationFileAccess.stamp(descriptor)
    var info = stat()
    guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
      info.st_mode & 0o777 == 0o600, info.st_nlink == 1 else { throw BackendArrivalChats.Failure.ownerVerification }
    let read: Read = { try CloudConversationFileAccess.read(descriptor, at: $0, count: $1) }
    let digest = try rewrite(format: record.sourceFormat, conversationId: record.conversationId,
      map: record.pathMap, paths: paths, normalized: true, read: read, write: { _ in })
    guard digest.sha256 == record.normalizedSha256 else { throw BackendArrivalChats.Failure.ownerVerification }
    if requiresResumeLookup(record.sourceFormat) { try nativeResumeIdentity(record: record, read: read) }
    let reopened = try CloudConversationFileAccess.open(root: root, relativePath: relative)
    defer { Darwin.close(reopened) }
    guard try CloudConversationFileAccess.stamp(descriptor) == stamp,
      try CloudConversationFileAccess.stamp(reopened) == stamp else { throw BackendArrivalChats.Failure.changedSource }
    return digest
  }

  private static func nativeResumeIdentity(record: BackendArrivalChats.Record, read: Read) throws {
    try withoutActuallyEscaping(read) { read in
      let parser = Parser(read: read)
      var found = false
      while try parser.peekSkippingSpace() != nil {
        let tokens = try parser.document()
        switch record.sourceFormat {
        case .claudeJSONL, .geminiJSON, .geminiJSONL:
          if let id = tokens["/sessionId"] {
            guard id.text == record.conversationId else { throw Failure.unsupportedMetadata }
            found = true
          }
        case .codexJSONL:
          if tokens["/type"]?.text == "session_meta" {
            guard tokens["/payload/id"]?.text == record.conversationId else { throw Failure.unsupportedMetadata }
            found = true
          }
        case .claudeHistoryJSONL, .claudeIndexJSON, .codexIndexJSONL, .opaque:
          throw Failure.unsupportedMetadata
        }
      }
      guard found else { throw BackendArrivalChats.Failure.ownerVerification }
    }
  }

  /// Map only declared provider fields. Hash keys recognise original sealed metadata without
  /// exporting source absolute paths in the catalog. Literal message text is never a lookup key.
  public static func pathMap(format: Format, conversationId: String, workingDirectory: PortablePath,
                             paths: BackendArrivalPaths, read: Read) throws -> [String: PortablePath] {
    var result: [String: PortablePath] = [:]
    try documents(format: format, conversationId: conversationId, read: read) { fields in
      for field in fields {
        let path: PortablePath
        if field.file { path = workingDirectory }
        else if field.hash {
          var spellings = [try paths.project(workingDirectory)]
          for anchor in paths.anchors where anchor.identity.anchor == workingDirectory.anchor &&
            anchor.identity.projectId == workingDirectory.projectId && anchor.identity.rootId == workingDirectory.rootId {
            spellings += anchor.legacyAliases.map { $0 + (workingDirectory.segments.isEmpty ? "" : "/" + workingDirectory.segments.joined(separator: "/")) }
          }
          guard spellings.contains(where: { CloudSyncBytes.hash(Data($0.utf8)) == field.text }) else { throw Failure.unsupportedMetadata }
          path = workingDirectory
        } else { path = try paths.export(field.text, legacy: true) }
        result[CloudSyncBytes.hash(Data(field.text.utf8))] = path
      }
    }
    return result
  }

  /// Rewrites just string-token spans, preserving every other byte, including escapes, whitespace,
  /// message/tool bodies and huge JSON strings. A Gemini JSON document has no whole-file cap.
  /// Normalization uses portable templates; the two devices therefore prove the same content.
  @discardableResult
  public static func rewrite(format: Format, conversationId: String, map: [String: PortablePath],
                             paths: BackendArrivalPaths, normalized: Bool = false, providerHome: String? = nil,
                             read: Read, write: Write) throws -> Digest {
    var digest = SHA256()
    var total: Int64 = 0
    var copied: Int64 = 0
    func emit(_ bytes: Data) throws {
      let sum = total.addingReportingOverflow(Int64(bytes.count))
      guard !sum.overflow else { throw Failure.incompleteRead }
      try write(bytes)
      digest.update(data: bytes)
      total = sum.partialValue
    }
    func copy(to end: Int64) throws {
      while copied < end {
        try Task.checkCancellation()
        let count = Int(min(Int64(bufferBytes), end - copied))
        let bytes = try read(copied, count)
        guard bytes.count == count else { throw Failure.incompleteRead }
        try emit(bytes)
        copied += Int64(count)
      }
    }
    try documents(format: format, conversationId: conversationId, read: read) { fields in
      for field in fields.sorted(by: { $0.start < $1.start }) {
        let portable: PortablePath
        if let stored = map[CloudSyncBytes.hash(Data(field.text.utf8))] { portable = stored }
        else if field.file {
          let matches = try Set(map.values).filter { path in
            let cwd = try paths.project(path)
            return URL(fileURLWithPath: field.text).deletingLastPathComponent().lastPathComponent == NativeTranscriptPaths.encodeProjectPath(cwd)
          }
          guard matches.count == 1, let match = matches.first else { throw Failure.unsupportedMetadata }
          portable = match
        } else if field.hash {
          // On read-back the hash is for THIS device's path, not the source's spelling.
          let matches = try Set(map.values).filter { path in
            CloudSyncBytes.hash(Data(try paths.project(path).utf8)) == field.text
          }
          guard matches.count == 1, let match = matches.first else { throw Failure.unsupportedMetadata }
          portable = match
        } else {
          portable = try paths.export(field.text)
          guard map.values.contains(portable) else { throw Failure.unsupportedMetadata }
        }
        let text: String
        if field.file {
          let name = URL(fileURLWithPath: field.text).lastPathComponent
          guard name.hasSuffix(".jsonl"), safeConversation(String(name.dropLast(6))) else { throw Failure.unsupportedMetadata }
          if normalized { text = portable.template + "/" + name }
          else {
            guard let providerHome else { throw Failure.unsupportedMetadata }
            text = providerHome + "/projects/" + NativeTranscriptPaths.encodeProjectPath(try paths.project(portable)) + "/" + name
          }
        } else if normalized { text = portable.template }
        else {
          let projected = try paths.project(portable)
          text = field.hash ? CloudSyncBytes.hash(Data(projected.utf8)) : projected
        }
        try copy(to: field.start)
        // Keep the source spelling when no projection is necessary (including JSON escaping).
        if text == field.text { try copy(to: field.end) }
        else {
          try emit(CloudWire.canonical(CloudValue(.string(text))))
          copied = field.end
        }
      }
    }
    // Opaque support files and trailing whitespace use the same bounded copy path.
    while true {
      try Task.checkCancellation()
      let bytes = try read(copied, bufferBytes)
      guard bytes.count <= bufferBytes else { throw Failure.incompleteRead }
      if bytes.isEmpty { break }
      try emit(bytes)
      copied += Int64(bytes.count)
    }
    return Digest(bytes: total, sha256: hex(digest.finalize()))
  }

  public static func digest(length: Int64, read: Read) throws -> Digest {
    guard length >= 0 else { throw Failure.incompleteRead }
    var offset: Int64 = 0
    var digest = SHA256()
    while offset < length {
      try Task.checkCancellation()
      let count = Int(min(Int64(bufferBytes), length - offset))
      let bytes = try read(offset, count)
      guard bytes.count == count else { throw Failure.incompleteRead }
      digest.update(data: bytes)
      offset += Int64(count)
    }
    return .init(bytes: length, sha256: hex(digest.finalize()))
  }

  private static func hex(_ digest: SHA256.Digest) -> String {
    digest.map { String(format: "%02x", $0) }.joined()
  }
  private struct Field {
    let start: Int64
    let end: Int64
    let text: String
    let hash: Bool
    let file: Bool
    init(start: Int64, end: Int64, text: String, hash: Bool, file: Bool = false) {
      self.start = start
      self.end = end
      self.text = text
      self.hash = hash
      self.file = file
    }
  }
  private static func documents(format: Format, conversationId: String, read: Read,
                                visit: ([Field]) throws -> Void) throws {
    guard format != .opaque else { return }
    guard safeConversation(conversationId) else { throw Failure.unsupportedMetadata }
    try withoutActuallyEscaping(read) { read in
      let parser = Parser(read: read)
      var count = 0
      while try parser.peekSkippingSpace() != nil {
        let tokens = try parser.document()
        let fields: [Field]
        switch format {
        case .claudeJSONL:
          if let id = tokens["/sessionId"] { guard id.text == conversationId else { throw Failure.unsupportedMetadata } }
          fields = tokens["/cwd"].map { [$0] } ?? []
        case .claudeHistoryJSONL:
          fields = tokens["/project"].map { [$0] } ?? []
        case .claudeIndexJSON:
          fields = tokens.filter { $0.key == "/originalPath" || $0.key.hasSuffix("/projectPath") || $0.key.hasSuffix("/fullPath") }.map { .init(start: $0.value.start, end: $0.value.end, text: $0.value.text, hash: false, file: $0.key.hasSuffix("/fullPath")) }
        case .codexIndexJSONL:
          fields = tokens["/cwd"].map { [$0] } ?? []
        case .codexJSONL:
          let type = tokens["/type"]?.text
          if type == "session_meta" {
            guard tokens["/payload/id"]?.text == conversationId, tokens["/payload/cwd"] != nil else { throw Failure.unsupportedMetadata }
          }
          fields = type == "session_meta" || type == "turn_context" ? tokens["/payload/cwd"].map { [$0] } ?? [] : []
        case .geminiJSON, .geminiJSONL:
          if let id = tokens["/sessionId"] { guard id.text == conversationId else { throw Failure.unsupportedMetadata } }
          fields = tokens["/projectHash"].map { [.init(start: $0.start, end: $0.end, text: $0.text, hash: true)] } ?? []
        case .opaque: fields = []
        }
        try visit(fields)
        count += 1
        if [.geminiJSON, .claudeIndexJSON].contains(format), count > 1 { throw Failure.invalidJSON }
      }
    }
  }

  /// A streaming JSON recognizer, retaining only a few top-level metadata tokens per document.
  /// Nested objects with keys called cwd, id, or projectHash remain ordinary conversation content.
  private final class Parser {
    let read: Read
    var buffer = Data()
    var index = 0
    var position: Int64 = 0
    var ended = false
    var tokens: [String: Field] = [:]
    let wanted: Set<String> = ["/type", "/sessionId", "/cwd", "/payload/id", "/payload/cwd", "/projectHash", "/project", "/originalPath"]
    init(read: @escaping Read) { self.read = read }
    func peek() throws -> UInt8? {
      if index == buffer.endIndex {
        try Task.checkCancellation()
        if ended { return nil }
        buffer = try read(position, bufferBytes)
        guard buffer.count <= bufferBytes else { throw Failure.incompleteRead }
        index = buffer.startIndex
        if buffer.isEmpty {
          ended = true
          return nil
        }
      }
      return buffer[index]
    }
    @discardableResult func take() throws -> UInt8 {
      guard let byte = try peek() else { throw Failure.invalidJSON }
      index += 1
      position += 1
      return byte
    }
    func peekSkippingSpace() throws -> UInt8? {
      while let byte = try peek(), [9, 10, 13, 32].contains(byte) { try take() }
      return try peek()
    }
    func expect(_ byte: UInt8) throws { guard try take() == byte else { throw Failure.invalidJSON } }
    func document() throws -> [String: Field] {
      tokens = [:]
      guard try peekSkippingSpace() == 123 else { throw Failure.invalidJSON }
      try value(path: "", depth: 0)
      return tokens
    }
    func string(capture: Bool) throws -> String {
      try expect(34)
      var bytes = Data([34])
      var escaped = false
      while true {
        let byte = try take()
        if capture {
          guard bytes.count < CloudArrivalWire.maximumManifestBytes else { throw Failure.unsupportedMetadata }
          bytes.append(byte)
        }
        if !escaped, byte == 34 { break }
        guard byte >= 32 else { throw Failure.invalidJSON }
        if escaped { escaped = false }
        else if byte == 92 { escaped = true }
      }
      if !capture { return "" }
      guard let text = try CloudWire.decode(CloudValue.self, from: bytes).raw.string else { throw Failure.invalidJSON }
      return text
    }
    func value(path: String, depth: Int) throws {
      guard depth <= 256, let byte = try peekSkippingSpace() else { throw Failure.invalidJSON }
      if byte == 34 {
        let start = position
        let keep = wanted.contains(path) || (path.hasPrefix("/entries/") && path.split(separator: "/").count == 3 && (path.hasSuffix("/projectPath") || path.hasSuffix("/fullPath")))
        let text = try string(capture: keep)
        if keep { tokens[path] = .init(start: start, end: position, text: text, hash: false) }
      } else if byte == 123 {
        try take()
        if try peekSkippingSpace() == 125 {
          try take()
          return
        }
        var seen = Set<String>()
        while true {
          _ = try peekSkippingSpace()
          // Keys outside metadata subtrees need no retained spelling.
          let relevant = path == "" || path == "/payload" || (path.hasPrefix("/entries/") && path.split(separator: "/").count == 2)
          let key = try string(capture: relevant)
          if relevant { guard seen.insert(key).inserted else { throw Failure.invalidJSON } }
          _ = try peekSkippingSpace()
          try expect(58)
          let child = relevant && !key.contains("/") ? path + "/" + key : "#"
          try value(path: child, depth: depth + 1)
          let separator = try peekSkippingSpace()
          if separator == 125 {
            try take()
            break
          }
          try expect(44)
        }
      } else if byte == 91 {
        try take()
        if try peekSkippingSpace() == 93 {
          try take()
          return
        }
        var element = 0
        while true {
          try value(path: path == "/entries" ? path + "/" + String(element) : "#", depth: depth + 1)
          element += 1
          if try peekSkippingSpace() == 93 {
            try take()
            break
          }
          try expect(44)
        }
      } else {
        var bytes = Data()
        while let next = try peek(), ![9, 10, 13, 32, 44, 93, 125].contains(next) {
          guard bytes.count < 128 else { throw Failure.invalidJSON }
          bytes.append(try take())
        }
        guard !bytes.isEmpty else { throw Failure.invalidJSON }
        _ = try CloudWire.decode(CloudValue.self, from: bytes)
      }
    }
  }
}
