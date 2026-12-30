import CryptoKit
import Darwin
import Foundation
import TerminalDeckNativeCore

/// One part of a file as it is, with the facts of the whole file.
public struct BackendFilePart: Sendable {
    public let path: String
    public let size: Int, part: Int, parts: Int
    public let sha256: String
    public let data: Data
    /// The picture's kind ("image/png"), from the file's own first bytes; nil for any other file.
    public let picture: String?
    /// 44,000 base64 characters: Claude Code puts an answer over 50,000 characters into a file of its own.
    public static let bytes = 33_000
    /// A whole file is read for its checksum on every call.
    public static let largestFile = 512 * 1024 * 1024
}

extension BackendDeckToolsFilesProvider {
    public func readFile(_ path: String, context: NativeRPCContext) async throws -> NativeRPCValue { throw BackendDeckToolsSupport.unavailable("files.read") }
    public func filePart(root: String?, path: String, number: Int, context: NativeRPCContext) async throws -> BackendFilePart { throw BackendDeckToolsSupport.unavailable("files.read") }
    public func stagePart(name: String, sha256: String, part: Int, last: Bool, bytes: Data) async throws -> BackendFileUploadOutcome { throw BackendDeckToolsSupport.unavailable("files.upload") }
}
extension BackendDeckToolsFilesRuntime {
    public func answered(_ path: String, caller: BackendMCPCallContext) async throws -> Bool { false }
    /// The disk reader asks the caller's own scope as well.
    public func keyClosed(_ caller: BackendMCPCallContext) async throws -> BackendKeyClosedFiles? { nil }
}
extension BackendDeckToolsFilesService {
    public func readFile(_ path: String, context: NativeRPCContext) async throws -> NativeRPCValue { try await files.readFile(path, context: context) }
    public func filePart(root: String?, path: String, number: Int, context: NativeRPCContext) async throws -> BackendFilePart {
        try await files.part(root: root, path: path, number: number, context: context)
    }
    public func stagePart(name: String, sha256: String, part: Int, last: Bool, bytes: Data) async throws -> BackendFileUploadOutcome {
        switch try await uploads.add(name: name, sha256: sha256, part: part, last: last, bytes: bytes) {
        case .waiting(let received, let missing): return .waiting(received: received, missing: missing)
        case .already(let path, let size): return .saved(path: path, size: size)
        case .whole(let data):
            let saved = await stage(name: name, bytes: data)
            guard saved["ok"].bool == true, let path = saved["path"].string else {
                throw BackendDeckToolsArgs.bad((saved["message"].string ?? "The upload could not be saved.") + " Send it again from part 1.")
            }
            await uploads.saved(name: name, sha256: sha256, path: path, size: data.count)
            return .saved(path: path, size: data.count)
        }
    }
}

extension BackendFilesystemService {
    /// `root` nil: `path` is the full path of a file this caller may read by itself, without its folder.
    private func place(root: String?, path: String, context: NativeRPCContext) async throws -> BackendFilesystemAuthority.Target {
        let target: BackendFilesystemAuthority.Target
        if let root { target = try await authority.resolve(root: root, relative: path, context: context) }
        else {
            let real = try await authority.authorize(path, context: context)
            target = .init(root: real.deletingLastPathComponent(), path: real, relative: real.lastPathComponent)
        }
        try await authority.refuseClosedToKey([root.map { $0 + "/" + path } ?? path, target.path.path], context: context)
        guard !BackendFilesystemIgnore.credentialPath(path), !BackendFilesystemIgnore.credentialPath(target.path.path) else {
            throw NativeRPCError(code: "access-denied", message: "Credential-shaped files are not returned through tools")
        }
        return target
    }
    func readFile(_ path: String, context: NativeRPCContext) async throws -> NativeRPCValue {
        let target = try await place(root: nil, path: path, context: context)
        let value = try await detached { try Self.read(target, relative: target.relative) }
        _ = try await authority.authorize(target.path.path, context: context)
        return value
    }
    func part(root: String?, path: String, number: Int, context: NativeRPCContext) async throws -> BackendFilePart {
        let target = try await place(root: root, path: path, context: context)
        let part = try await detached { try Self.part(target, number: number) }
        _ = try await authority.authorize(target.path.path, context: context)
        return part
    }
    private static func part(_ target: BackendFilesystemAuthority.Target, number: Int) throws -> BackendFilePart {
        let fd = try BackendFilesystemAuthority.openStable(target)
        defer { Darwin.close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { throw NativeRPCError(code: "filesystem", message: "The requested path is not a regular readable file") }
        guard info.st_size <= BackendFilePart.largestFile else {
            throw NativeRPCError(code: "filesystem", message: "That file is \(info.st_size) bytes; at most \(BackendFilePart.largestFile) can be handed over this way.")
        }
        let from = (number - 1) * BackendFilePart.bytes, to = from + BackendFilePart.bytes
        var hash = SHA256(), head = Data(), wanted = Data(), size = 0, buffer = [UInt8](repeating: 0, count: 1024 * 1024)
        while true {
            try Task.checkCancellation()
            let count = buffer.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress!, $0.count) }
            if count == 0 { break }
            if count < 0 && errno == EINTR { continue }
            guard count > 0 else { throw NativeRPCError(code: "filesystem", message: "The file could not be read (POSIX status \(errno))") }
            buffer.withUnsafeBytes { hash.update(bufferPointer: UnsafeRawBufferPointer(rebasing: $0[0..<count])) }
            if head.count < 16 { head.append(contentsOf: buffer[0..<min(count, 16 - head.count)]) }
            let low = max(from, size), high = min(to, size + count)
            if low < high { wanted.append(contentsOf: buffer[(low - size)..<(high - size)]) }
            size += count
            // A file that is still being written must not keep this call for ever.
            guard size <= BackendFilePart.largestFile else { throw NativeRPCError(code: "filesystem", message: "That file grew beyond what can be handed over this way.") }
        }
        let parts = max(1, (size + BackendFilePart.bytes - 1) / BackendFilePart.bytes)
        guard number <= parts else { throw BackendDeckToolsArgs.bad("that file has \(parts) part\(parts == 1 ? "" : "s"); part \(number) does not exist") }
        return .init(path: target.path.path, size: size, part: number, parts: parts,
                     sha256: hash.finalize().map { String(format: "%02x", $0) }.joined(), data: wanted, picture: BackendDeckToolsFilesRead.picture(head))
    }
}

/// What files.read answers: text by lines, a picture as a picture, any other file in parts.
enum BackendDeckToolsFilesRead {
    static let textLimit = 45_000

    static func answer(_ args: NativeRPCValue, cwd: String, relative: String, direct: String?, service: any BackendDeckToolsFilesProvider,
                       context: NativeRPCContext) async throws -> (NativeRPCValue, NativeRPCValue) {
        let place = [("cwd", NativeRPCValue.string(cwd)), ("path", NativeRPCValue.string(relative))]
        func object(_ more: [(String, NativeRPCValue)]) -> NativeRPCValue { BackendDeckToolsSupport.object(place + more) }
        let asked: Int? = args["part"].isNullish ? nil : try BackendDeckToolsArgs.int(args, "part", 1, 1_000_000)
        if asked == nil {
            let read = if let direct { try await service.readFile(direct, context: context) }
                       else { try await service.read(root: cwd, relative: relative, context: context) }
            if read["kind"].string == "text" { return try text(read, args: args, object: object) }
        }
        let part = try await service.filePart(root: direct == nil ? cwd : nil, path: direct ?? relative, number: asked ?? 1, context: context)
        if asked == nil, let type = part.picture {
            // The MCP door puts the picture itself into the answer and says so (BackendDeckCoreAnswerPicture).
            return (object([("kind", .string("picture")), ("type", .string(type)), ("file", .string(part.path)), ("bytes", .number(Double(part.size))),
                            ("sha256", .string(part.sha256)), ("note", .string("A picture, on this Mac at `file`. Ask again with part 1 to get the file as it is, in parts."))]),
                    object([("kind", .string("picture"))]))
        }
        let next = part.part < part.parts
            ? "Part \(part.part) of \(part.parts). Ask again with part \(part.part + 1) for the next one; decode each part, then join them in order."
            : part.parts == 1 ? "The whole file." : "Part \(part.part) of \(part.parts), the last one. Decode each part, then join them in order."
        return (object([("kind", .string("file")), ("bytes", .number(Double(part.size))), ("part", .number(Double(part.part))), ("parts", .number(Double(part.parts))),
                        ("sha256", .string(part.sha256)), ("encoding", .string("base64")), ("contentBase64", .string(part.data.base64EncodedString())),
                        ("note", .string(next + " sha256 is the checksum of the whole file; if it changes between parts, the file changed: start again."))]),
                object([("kind", .string("file")), ("part", .number(Double(part.part)))]))
    }

    private static func text(_ read: NativeRPCValue, args: NativeRPCValue, object: ([(String, NativeRPCValue)]) -> NativeRPCValue) throws -> (NativeRPCValue, NativeRPCValue) {
        let from = try BackendDeckToolsArgs.optInt(args, "fromLine", 1, 1, 9_007_199_254_740_991), count = try BackendDeckToolsArgs.optInt(args, "lines", 400, 1, 2000)
        let lines = (read["text"].string ?? "").replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
        let end = min(lines.count, from - 1 + count)
        let page = from - 1 < end ? fitting(Array(lines[(from - 1)..<end])) : (text: "", lines: 0, lineCut: false)
        // Only a page that did not fit ends before the line that was asked for.
        let stopped = page.lines < max(0, end - from + 1), to = stopped || page.lineCut ? from - 1 + page.lines : end
        var value = object([("bytes", read["bytes"]), ("totalLines", read["lines"]), ("fromLine", .number(Double(from))), ("toLine", .number(Double(to))),
                            ("more", .bool(to < lines.count || page.lineCut)), ("text", .string(page.text))])
        if stopped || page.lineCut {
            value = value.setting("charsCut", .bool(true)).setting("note", .string(page.lineCut
                ? "Line \(from) alone is longer than one answer, so only its start is here. Ask again with part 1 to get the file as it is, in parts" + (to < lines.count ? ", or with fromLine \(to + 1) for the next line." : ".")
                : "One answer stops at about 45,000 characters. Ask again with fromLine \(to + 1) for the rest."))
        }
        return (value, object([("fromLine", .number(Double(from))), ("toLine", .number(Double(to)))]))
    }
    /// As many whole lines as fit, counted the way they travel: a quote, a backslash and a line end take two characters.
    private static func fitting(_ lines: [String]) -> (text: String, lines: Int, lineCut: Bool) {
        func cost(_ scalar: Unicode.Scalar) -> Int { scalar == "\"" || scalar == "\\" || scalar == "\t" ? 2 : scalar.value < 32 ? 6 : scalar.value > 0xFFFF ? 2 : 1 }
        var used = 0
        for (index, line) in lines.enumerated() {
            used += line.unicodeScalars.reduce(2) { $0 + cost($1) }
            guard used > textLimit else { continue }
            if index > 0 { return (lines[..<index].joined(separator: "\n"), index, false) }
            var start = String.UnicodeScalarView(), size = 0
            for scalar in line.unicodeScalars { size += cost(scalar); if size > textLimit { break }; start.append(scalar) }
            return (String(start), 1, true)
        }
        return (lines.joined(separator: "\n"), lines.count, false)
    }

    /// The kinds of picture this Mac can show, by a file's first bytes.
    static func picture(_ head: Data) -> String? {
        let bytes = [UInt8](head)
        func starts(_ other: [UInt8], at: Int = 0) -> Bool { bytes.count >= at + other.count && Array(bytes[at..<(at + other.count)]) == other }
        if starts([0x89, 0x50, 0x4E, 0x47]) { return "image/png" }
        if starts([0xFF, 0xD8, 0xFF]) { return "image/jpeg" }
        if starts(Array("GIF8".utf8)) { return "image/gif" }
        if starts(Array("RIFF".utf8)), starts(Array("WEBP".utf8), at: 8) { return "image/webp" }
        if starts([0x49, 0x49, 0x2A, 0x00]) || starts([0x4D, 0x4D, 0x00, 0x2A]) { return "image/tiff" }
        if starts(Array("ftyp".utf8), at: 4), ["heic", "heix", "mif1", "avif"].contains(where: { starts(Array($0.utf8), at: 8) }) { return "image/heic" }
        return nil
    }
}
