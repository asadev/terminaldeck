import CoreGraphics
import Foundation
import ImageIO
import XCTest
import TerminalDeckNativeCore
@testable import TerminalDeckBackend

/// 26 Dec: a connected agent works alone from outside. It gets every file it may read (text, picture, anything else in
/// parts), sends files of any size in parts, and reads a path our own tools just answered to it. Credential files stay
/// refused, whichever folder the caller names.
final class BackendDeckToolsFilesBothWaysTests: XCTestCase {
    private typealias Files = BackendDeckToolsFiles
    private func o(_ pairs: [(String, NativeRPCValue)]) -> NativeRPCValue { BackendDeckToolsSupport.object(pairs) }
    private struct Runtime: BackendDeckToolsFilesRuntime {
        let open: Set<String>, handed: Set<String>
        func rpc(_ caller: BackendMCPCallContext) async throws -> NativeRPCContext { .init(caller: .page, ownerID: "fixture") }
        func knownFolder(_ path: String, caller: BackendMCPCallContext) async throws -> String {
            guard open.contains(path) else { throw BackendDeckToolsArgs.bad("\(path) is not a folder this app has open.") }; return path
        }
        func requireSession(_ id: String, caller: BackendMCPCallContext) async throws -> NativeRPCValue { .object([.init("id", .string(id))]) }
        func startedByCopilot(_ id: String, caller: BackendMCPCallContext) async throws -> Bool { false }
        func answered(_ path: String, caller: BackendMCPCallContext) async throws -> Bool { handed.contains(path) }
        func boundary(_ id: String) async throws -> BackendDeviceBoundary? { nil }
        func authorize(_ caller: BackendMCPCallContext, tool: String, tier: BackendMCPTier, summary: String, arguments: NativeRPCValue) async throws {}
        func completed(_ caller: BackendMCPCallContext, tool: String, summary: NativeRPCValue) async throws {}
    }
    private func folder(_ name: String = "both-ways") throws -> URL {
        let made = FileManager.default.temporaryDirectory.appendingPathComponent(name + "-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: made, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: made) }
        return try BackendFilesystemAuthority.canonical(made)
    }
    /// `readable`: the caller's folders, and the single files handed to it.
    private func call(_ id: String, _ args: [(String, NativeRPCValue)], in root: URL, open: [URL] = [], handed: [URL] = [], readable: [URL]? = nil) async throws -> BackendMCPToolReply {
        let reads = (readable ?? [root]) + handed
        let authority = BackendFilesystemAuthority { _ in .init(readRoots: reads) }
        let service = BackendDeckToolsFilesService(files: .init(authority: authority),
            transfers: .init(authority: authority, uploadsDirectory: { root.appendingPathComponent("uploads") }), uploads: uploads(root))
        let tools = try Files.definitions(service: service, runtime: Runtime(open: Set((open.isEmpty ? [root] : open).map(\.path)), handed: Set(handed.map(\.path))))
        let tool = try XCTUnwrap(tools.first { $0.spec.id == id })
        let caller = BackendMCPCallContext(sessionID: "fixture", machineID: "", projectRoot: nil, attended: true,
            allowedTools: Set(tools.map(\.spec.id)), allowedTiers: [.read, .act, .alter], cancellation: .init())
        let given = o(args)
        return await BackendDeckToolsSupport.reply {
            try BackendDeckCoreCatalogueSchema.check(tool: tool.spec, arguments: given)
            return try await tool.handler(caller, given)
        }
    }
    private var kept: [URL: BackendFileUploadParts] = [:]
    private func uploads(_ root: URL) -> BackendFileUploadParts {
        if let known = kept[root] { return known }
        let made = BackendFileUploadParts(root: root.appendingPathComponent("parts")); kept[root] = made; return made
    }
    private func value(_ reply: BackendMCPToolReply, _ line: UInt = #line) throws -> NativeRPCValue {
        XCTAssertFalse(reply.isError, reply.content.first?["text"].string ?? "", line: line); return try XCTUnwrap(reply.structuredContent, line: line)
    }
    private func same(_ got: NativeRPCValue, _ wanted: NativeRPCValue, _ line: UInt = #line) { XCTAssertEqual(got, wanted, line: line) }
    private func refused(_ reply: BackendMCPToolReply, _ words: String, _ line: UInt = #line) {
        XCTAssertTrue(reply.isError, line: line)
        XCTAssertTrue(reply.content.first?["text"].string?.contains(words) == true, reply.content.first?["text"].string ?? "", line: line)
    }
    private func noise(_ count: Int) -> Data { var seed: UInt32 = 7; return Data((0..<count).map { _ in seed = seed &* 1_664_525 &+ 1_013_904_223; return UInt8(truncatingIfNeeded: seed >> 24) }) }
    private func png(_ width: Int, _ height: Int, at file: URL) throws {
        let space = try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB))
        let context = try XCTUnwrap(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        // Red on top, blue below: a piece shows which end it was cut from.
        context.setFillColor(CGColor(red: 0, green: 0, blue: 1, alpha: 1)); context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        context.setFillColor(CGColor(red: 1, green: 0, blue: 0, alpha: 1)); context.fill(CGRect(x: 0, y: height - height / 8, width: width, height: height / 8))
        let out = try XCTUnwrap(CGImageDestinationCreateWithURL(file as CFURL, "public.png" as CFString, 1, nil))
        CGImageDestinationAddImage(out, try XCTUnwrap(context.makeImage()), nil); XCTAssertTrue(CGImageDestinationFinalize(out))
    }

    // MARK: credential files

    func testACredentialFolderIsRefusedWhicheverFolderIsNamed() async throws {
        let root = try folder(), ssh = root.appendingPathComponent(".ssh"), project = root.appendingPathComponent("project"), link = root.appendingPathComponent("plain")
        for made in [ssh, project] { try FileManager.default.createDirectory(at: made, withIntermediateDirectories: true) }
        try Data("Host a".utf8).write(to: ssh.appendingPathComponent("config"))
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: ssh)
        try Data("KEY=1".utf8).write(to: project.appendingPathComponent(".env"))
        try FileManager.default.createSymbolicLink(at: project.appendingPathComponent("notes.txt"), withDestinationURL: project.appendingPathComponent(".env"))
        let open = [root, ssh, link, project]
        for cwd in [ssh, link] {
            refused(try await call("files.read", [("cwd", .string(cwd.path)), ("path", .string("config"))], in: root, open: open), "credential file")
            refused(try await call("files.read", [("path", .string(cwd.path + "/config"))], in: root, open: open), "credential file")
            refused(try await call("files.read", [("cwd", .string(cwd.path)), ("path", .string("config")), ("part", .number(1))], in: root, open: open), "credential file")
            refused(try await call("files.find", [("cwd", .string(cwd.path)), ("query", .string("config"))], in: root, open: open), "credential file")
            refused(try await call("files.list", [("cwd", .string(cwd.path))], in: root, open: open), "credential file")
        }
        refused(try await call("files.read", [("cwd", .string(project.path)), ("path", .string("notes.txt"))], in: root, open: open), "credential file")
        refused(try await call("files.read", [("path", .string(ssh.appendingPathComponent("config").path))], in: root, open: open, handed: [ssh.appendingPathComponent("config")]), "credential file")
        XCTAssertNil(Files.secretPlace(project.appendingPathComponent("main.swift").path))
    }
    func testTheDiskReaderItselfRefusesTheRealPath() async throws {
        let root = try folder(), ssh = root.appendingPathComponent(".ssh")
        try FileManager.default.createDirectory(at: ssh, withIntermediateDirectories: true); try Data("Host a".utf8).write(to: ssh.appendingPathComponent("config"))
        let files = BackendFilesystemService(authority: .init { _ in .init(readRoots: [root]) }), context = NativeRPCContext(caller: .page, ownerID: "fixture")
        do { _ = try await files.read(root: ssh.path, relative: "config", context: context, refuseCredentials: true); XCTFail("read a credential file") } catch {}
        do { _ = try await files.part(root: ssh.path, path: "config", number: 1, context: context); XCTFail("handed over a credential file") } catch {}
    }
    func testSignInStoresAreRefusedInPartsByFullPathAndThroughALink() async throws {
        let root = try folder(), places = ["Library/WebKit/app/Cookies/Cookies.binarycookies", "Library/Keychains/login.keychain-db", "Library/Keychains/ID/anything.txt",
            "Chrome/Default/Cookies", "Chrome/Default/Login Data", "Chrome/Default/Login Data For Account", "Chrome/Default/Web Data-journal", "Chrome/Local State",
            "Firefox/cookies.sqlite-wal", "Firefox/key4.db", "Firefox/cert9.db", "Firefox/logins.json", "copy/OLD.KEYCHAIN", "app/browser-logins.bin"]
        for (index, place) in places.enumerated() {
            let file = root.appendingPathComponent(place), cwd = file.deletingLastPathComponent(), link = root.appendingPathComponent("plain-\(index).dat")
            try FileManager.default.createDirectory(at: cwd, withIntermediateDirectories: true); try noise(100).write(to: file)
            try FileManager.default.createSymbolicLink(at: link, withDestinationURL: file)
            let open = [root, cwd]
            refused(try await call("files.read", [("path", .string(file.path))], in: root, open: open), "credential file")
            refused(try await call("files.read", [("path", .string(file.path)), ("part", .number(1))], in: root, open: open), "credential file")
            refused(try await call("files.read", [("cwd", .string(cwd.path)), ("path", .string(file.lastPathComponent)), ("part", .number(1))], in: root, open: open), "credential file")
            refused(try await call("files.read", [("path", .string(link.path)), ("part", .number(1))], in: root, open: open), "credential file")
            XCTAssertTrue(BackendFilesystemIgnore.credentialPath(file.path), place)
        }
        // A source folder called "cookies", a file about them and the app's own pictures stay readable.
        let source = root.appendingPathComponent("src/cookies"); try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        try Data("ok".utf8).write(to: source.appendingPathComponent("cookies.ts"))
        same(try value(try await call("files.read", [("cwd", .string(source.path)), ("path", .string("cookies.ts"))], in: root, open: [source]))["text"], .string("ok"))
        _ = try value(try await call("files.list", [("cwd", .string(source.path))], in: root, open: [source]))
        for path in ["src/cookies", source.path, "/Users/me/Library/Application Support/terminaldeck/screenshots/page.png", "src/local-state.json"] {
            XCTAssertNil(Files.secretShape(path), path); XCTAssertFalse(BackendFilesystemIgnore.credentialPath(path), path)
        }
    }
    func testAnUploadFolderThatLeadsIntoACredentialFolderSavesNothing() async throws {
        let root = try folder(), ssh = root.appendingPathComponent(".ssh")
        try FileManager.default.createDirectory(at: ssh, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("uploads"), withDestinationURL: ssh)
        refused(try await call("files.upload", [("name", .string("config")), ("contentBase64", .string("aGVsbG8="))], in: root), "credential folder")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: ssh.path), [])
    }

    // MARK: a key with Full control and no folder limit reads outside the home folder (27 Dec)

    func testOnlyAFullKeyWithoutAFolderLimitReadsAnywhere() {
        typealias Authority = BackendCompositionAuthority
        let full: Set<BackendMCPTier> = [.read, .act, .alter]
        XCTAssertTrue(Authority.readsAnywhere(.init(kind: .key, tiers: full, keyID: "k")))
        for other in [BackendDeckCoreSecurityCaller(kind: .key, tiers: full, keyID: "k", folders: ["/work"]), .init(kind: .key, tiers: full, keyID: "k", folders: []),
                      .init(kind: .key, tiers: [.read, .act], keyID: "k"), .init(kind: .key, tiers: [.read], keyID: "k"),
                      .init(kind: .session, tiers: full, sessionID: "s"), .init(kind: .remote, tiers: full, deviceID: "d"), .local] {
            XCTAssertFalse(Authority.readsAnywhere(other))
        }
        XCTAssertEqual(Authority.readWords(.init(kind: .key, tiers: full, keyID: "k", folders: ["/work", "/more"]), home: "/Users/me"), "this key may read /work, /more")
        XCTAssertEqual(Authority.readWords(.init(kind: .key, tiers: [.read], keyID: "k"), home: "/Users/me"), "this key may read /Users/me and the folders open in Terminal Deck")
        XCTAssertNil(Authority.readWords(.init(kind: .session, tiers: full, sessionID: "s"), home: "/Users/me"))
        XCTAssertNil(Authority.readWords(.init(kind: .remote, tiers: full, deviceID: "d"), home: "/Users/me"))
    }
    func testReadingAnywhereKeepsCredentialFilesDevAndWritingClosed() async throws {
        // The temporary folder is written /var/folders/… and is really /private/var/folders/…: both spellings open.
        let real = try folder("anywhere"), long = URL(fileURLWithPath: "/private" + real.path)
        XCTAssertTrue(real.path.hasPrefix("/var/"), real.path)
        let ssh = real.appendingPathComponent(".ssh")
        try FileManager.default.createDirectory(at: ssh, withIntermediateDirectories: true)
        try Data("Host a".utf8).write(to: ssh.appendingPathComponent("config")); try Data("built".utf8).write(to: real.appendingPathComponent("out.txt"))
        try FileManager.default.createSymbolicLink(at: real.appendingPathComponent("plain"), withDestinationURL: ssh.appendingPathComponent("config"))
        let authority = BackendFilesystemAuthority { _ in .init(readRoots: [], readsAnywhere: true, readWords: "this key may read every folder of this Mac except /dev") }
        let files = BackendFilesystemService(authority: authority), context = NativeRPCContext(caller: .page, ownerID: "fixture")
        for root in [real, long] {
            let read = try await files.read(root: root.path, relative: "out.txt", context: context, refuseCredentials: true)
            XCTAssertEqual(read["text"], .string("built"))
            let found = try await files.projectFiles(root: root.path, context: context)
            XCTAssertTrue(found["files"].elements?.contains(.string("out.txt")) == true)
            for secret in [".ssh/config", "plain"] {
                do { _ = try await files.read(root: root.path, relative: secret, context: context, refuseCredentials: true); XCTFail("read \(secret)") } catch {}
                do { _ = try await files.part(root: root.path, path: secret, number: 1, context: context); XCTFail("handed over \(secret)") } catch {}
            }
            do { _ = try await authority.authorize(root.path, context: context, intent: .write); XCTFail("may write") } catch {}
        }
        do { _ = try await authority.authorize("/dev/null", context: context); XCTFail("opened /dev") }
        catch { XCTAssertTrue(error.localizedDescription.contains("every folder of this Mac except /dev"), error.localizedDescription) }
    }
    func testTheTemporaryFolderItselfOpensInBothSpellings() async throws {
        let name = "td-both-ways-" + UUID().uuidString + ".txt", file = URL(fileURLWithPath: "/private/tmp/" + name)
        try Data("built".utf8).write(to: file); defer { try? FileManager.default.removeItem(at: file) }
        let files = BackendFilesystemService(authority: .init { _ in .init(readRoots: [], readsAnywhere: true) }), context = NativeRPCContext(caller: .page, ownerID: "fixture")
        for (root, path) in [("/private/tmp", name), ("/tmp", name), ("/", "private/tmp/" + name), ("/", "tmp/" + name)] {
            let read = try await files.read(root: root, relative: path, context: context, refuseCredentials: true)
            XCTAssertEqual(read["text"], .string("built"), root + " " + path)
        }
        for path in ["/private/tmp/" + name, "/tmp/" + name] {
            let read = try await files.readFile(path, context: context); XCTAssertEqual(read["text"], .string("built"), path)
        }
        let listed = try await files.list(root: "/private/tmp", context: context)
        XCTAssertNotNil(listed["entries"].elements)
    }
    func testTheRefusalNamesTheFoldersThatAreAllowed() async throws {
        let root = try folder(), other = try folder("other"), context = NativeRPCContext(caller: .page, ownerID: "fixture")
        let key = BackendFilesystemAuthority { _ in .init(readRoots: [root], readWords: "this key may read \(root.path)") }
        do { _ = try await key.authorize(other.path, context: context); XCTFail("left its folder") }
        catch { XCTAssertEqual(error.localizedDescription, "That path is outside this caller's folders: this key may read \(root.path).") }
        let session = BackendFilesystemAuthority { _ in .init(readRoots: [root]) }
        do { _ = try await session.authorize(other.path, context: context); XCTFail("left its folder") }
        catch { XCTAssertTrue(error.localizedDescription.contains("current folder/device-home grant"), error.localizedDescription) }
    }

    // MARK: reading

    func testAnyFileComesBackByteForByteInParts() async throws {
        let root = try folder(), bytes = noise(80_000), file = root.appendingPathComponent("app.bin")
        try bytes.write(to: file)
        var got = Data(), number = 1, parts = 1
        repeat {
            let answer = try value(try await call("files.read", [("cwd", .string(root.path)), ("path", .string("app.bin"))] + (number == 1 ? [] : [("part", .number(Double(number)))]), in: root))
            let text = try XCTUnwrap(answer["contentBase64"].string)
            XCTAssertLessThanOrEqual(text.count, 45_000); XCTAssertEqual(answer["kind"], .string("file")); XCTAssertEqual(answer["bytes"], .number(80_000))
            XCTAssertEqual(answer["sha256"], .string(BackendFileUploadParts.checksum(bytes))); XCTAssertEqual(answer["part"], .number(Double(number)))
            parts = Int(answer["parts"].number ?? 0); got.append(try XCTUnwrap(Data(base64Encoded: text))); number += 1
        } while number <= parts
        XCTAssertEqual(parts, 3); XCTAssertEqual(got, bytes)
        refused(try await call("files.read", [("cwd", .string(root.path)), ("path", .string("app.bin")), ("part", .number(4))], in: root), "has 3 parts")
    }
    func testATextOverTwoMegabytesAndATextAskedForByPartComeAsTheyAre() async throws {
        let root = try folder(), large = Data(String(repeating: "line\n", count: 450_000).utf8)
        try large.write(to: root.appendingPathComponent("large.log")); try Data("a\r\nb".utf8).write(to: root.appendingPathComponent("small.txt"))
        let first = try value(try await call("files.read", [("cwd", .string(root.path)), ("path", .string("large.log"))], in: root))
        XCTAssertEqual(first["kind"], .string("file")); XCTAssertEqual(first["parts"], .number(Double((large.count + 32_999) / 33_000)))
        let small = try value(try await call("files.read", [("cwd", .string(root.path)), ("path", .string("small.txt")), ("part", .number(1))], in: root))
        XCTAssertEqual(Data(base64Encoded: small["contentBase64"].string ?? ""), Data("a\r\nb".utf8)); XCTAssertEqual(small["parts"], .number(1))
    }
    func testTextStopsAtAboutFortyFiveThousandCharactersAndSaysHowToGoOn() async throws {
        let root = try folder(), lines = (1...1_000).map { "\($0) " + String(repeating: "x", count: 95) }
        try Data(lines.joined(separator: "\n").utf8).write(to: root.appendingPathComponent("long.txt"))
        var got: [String] = [], from = 1, answers = 0
        while from <= 1_000, answers < 10 {
            let answer = try value(try await call("files.read", [("cwd", .string(root.path)), ("path", .string("long.txt")), ("fromLine", .number(Double(from))), ("lines", .number(2_000))], in: root))
            let text = try XCTUnwrap(answer["text"].string); XCTAssertLessThanOrEqual(text.utf16.count, 45_000)
            got += text.components(separatedBy: "\n"); let to = Int(answer["toLine"].number ?? 0); answers += 1
            XCTAssertEqual(to, got.count); XCTAssertEqual(answer["more"], .bool(to < 1_000))
            if to < 1_000 { XCTAssertEqual(answer["charsCut"], .bool(true)); XCTAssertTrue(answer["note"].string?.contains("fromLine \(to + 1)") == true) }
            else { XCTAssertEqual(answer["charsCut"], .missing) }
            from = to + 1
        }
        XCTAssertEqual(got, lines); XCTAssertEqual(answers, 3)
        try Data(String(repeating: "\"", count: 60_000).utf8).write(to: root.appendingPathComponent("one.json"))
        let one = try value(try await call("files.read", [("cwd", .string(root.path)), ("path", .string("one.json"))], in: root))
        XCTAssertLessThanOrEqual(one["text"].string?.count ?? .max, 22_500); XCTAssertEqual(one["more"], .bool(true)); XCTAssertTrue(one["note"].string?.contains("part 1") == true)
    }
    func testAFullPathWorksWithoutCwdInAFolderThisCallerMayName() async throws {
        let root = try folder(), other = try folder("other"), handed = other.appendingPathComponent("shot.txt")
        try Data("inside".utf8).write(to: root.appendingPathComponent("a.txt")); try Data("handed".utf8).write(to: handed)
        try Data("beside".utf8).write(to: other.appendingPathComponent("beside.txt"))
        same(try value(try await call("files.read", [("path", .string(root.path + "/a.txt"))], in: root))["text"], .string("inside"))
        // The one file that was handed over opens, with and without cwd; its neighbour does not.
        same(try value(try await call("files.read", [("path", .string(handed.path))], in: root, handed: [handed]))["text"], .string("handed"))
        same(try value(try await call("files.read", [("cwd", .string(root.path)), ("path", .string(handed.path)), ("part", .number(1))], in: root, handed: [handed]))["bytes"], .number(6))
        refused(try await call("files.read", [("path", .string(other.path + "/beside.txt"))], in: root, handed: [handed]), "not a folder this app has open")
        refused(try await call("files.read", [("path", .string("a.txt"))], in: root), "cwd")
    }
    func testOnlyPathsTheAppItselfChoseAreRemembered() throws {
        typealias Paths = BackendDeckCoreAnsweredPaths
        let root = try folder(), file = root.appendingPathComponent("shot.png"), secret = root.appendingPathComponent("private.txt"), store = Paths()
        for made in [file, secret] { try Data("x".utf8).write(to: made) }
        let answer = o([("path", .string(file.path))])
        for tool in ["devices.screenshot", "browser.screenshot", "devices.record", "files.upload"] { XCTAssertEqual(Paths.path(tool: tool, arguments: .null, answer: answer), file.path) }
        let download = answer.setting("done", .bool(true)).setting("state", .string("done")).setting("ownWindow", .bool(true)), wait = o([("action", .string("wait")), ("for", .string("download"))])
        XCTAssertEqual(Paths.path(tool: "browser.page", arguments: wait, answer: download), file.path)
        // The person's own download, which the same wait also reports, and one from a window the key only named.
        for his in [download.setting("ownWindow", .bool(false)), download.removing("ownWindow"), Paths.download(download, onOwnPage: false)] {
            XCTAssertNil(Paths.path(tool: "browser.page", arguments: wait, answer: his))
            store.remember(keyID: "a", tool: "browser.page", arguments: wait, answer: his)
        }
        XCTAssertFalse(store.contains(file.path, keyID: "a"))
        XCTAssertEqual(Paths.download(download, onOwnPage: true), download)
        // A script on a page can answer any words; they never open a file.
        XCTAssertNil(Paths.path(tool: "browser.page", arguments: o([("action", .string("evaluate"))]), answer: download))
        XCTAssertNil(Paths.path(tool: "browser.page", arguments: wait.setting("for", .string("function")), answer: download))
        for tool in ["files.list", "browser.downloads", "sessions.attach", "browser.extract"] { XCTAssertNil(Paths.path(tool: tool, arguments: .null, answer: answer)) }
        store.remember(keyID: "a", tool: "devices.screenshot", arguments: .null, answer: answer)
        XCTAssertTrue(store.contains(file.path, keyID: "a")); XCTAssertFalse(store.contains(file.path, keyID: "b")); XCTAssertFalse(store.contains(secret.path, keyID: "a"))
        try FileManager.default.removeItem(at: file); try FileManager.default.createSymbolicLink(at: file, withDestinationURL: secret)
        XCTAssertFalse(store.contains(file.path, keyID: "a"))
    }

    // MARK: sending

    func testAFileSentInPartsAppearsOnlyWhenAllPartsAreHereAndRight() async throws {
        let root = try folder(), bytes = noise(100_000), sum = BackendFileUploadParts.checksum(bytes)
        let cut = [bytes[0..<45_000], bytes[45_000..<90_000], bytes[90_000...]].map { Data($0).base64EncodedString() }
        func send(_ part: Int, last: Bool = false, sum: String = sum, name: String = "app.zip", content: String? = nil) async throws -> BackendMCPToolReply {
            try await call("files.upload", [("name", .string(name)), ("contentBase64", .string(content ?? cut[part - 1])), ("part", .number(Double(part))), ("last", .bool(last)), ("sha256", .string(sum))], in: root)
        }
        let landed = root.appendingPathComponent("uploads/app.zip")
        let first = try value(try await send(1)); XCTAssertEqual(first["complete"], .bool(false)); XCTAssertEqual(first["missing"], .array([]))
        let third = try value(try await send(3, last: true)); XCTAssertEqual(third["missing"], .array([.number(2)])); XCTAssertEqual(third["path"], .missing)
        XCTAssertFalse(FileManager.default.fileExists(atPath: landed.path))
        _ = try value(try await send(1)) // sent again: nothing changes
        let whole = try value(try await send(2)); XCTAssertEqual(whole["complete"], .bool(true)); XCTAssertEqual(whole["bytes"], .number(100_000))
        let path = try XCTUnwrap(whole["path"].string); XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: path)), bytes)
        // The last answer was lost and the part comes again: the same path, no second file.
        same(try value(try await send(3, last: true))["path"], .string(path))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.appendingPathComponent("uploads").path).filter { !$0.hasPrefix(".") }, ["app.zip"])

        let wrong = String(repeating: "0", count: 64)
        _ = try value(try await send(1, sum: wrong, name: "bad.zip"))
        refused(try await send(2, last: true, sum: wrong, name: "bad.zip"), "nothing was saved")
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("uploads/bad.zip").path))
        let left = try FileManager.default.subpathsOfDirectory(atPath: root.appendingPathComponent("parts").path)
        XCTAssertEqual(left.filter { $0.split(separator: "/").count > 1 }, [])
    }
    func testPartArgumentsAreCheckedAndAWholeFileMayCarryItsChecksum() async throws {
        let root = try folder(), hello = "aGVsbG8=", sum = BackendFileUploadParts.checksum(Data("hello".utf8))
        func send(_ more: [(String, NativeRPCValue)]) async throws -> BackendMCPToolReply { try await call("files.upload", [("name", .string("a.txt")), ("contentBase64", .string(hello))] + more, in: root) }
        refused(try await send([("part", .number(1))]), "sha256 is required"); refused(try await send([("last", .bool(true))]), "last needs part")
        refused(try await send([("sha256", .string("abc"))]), "64 hex"); refused(try await send([("sha256", .string(String(repeating: "0", count: 64)))]), "checksum does not fit")
        same(try value(try await send([("sha256", .string(sum.uppercased()))]))["bytes"], .number(5))
        same(try value(try await send([("part", .number(1)), ("last", .bool(true)), ("sha256", .string(sum))]))["complete"], .bool(true))
    }
    func testPartsOfAnAppThatNoLongerRunsGoAndThoseOfARunningOneStay() throws {
        let root = try folder(), gone = root.appendingPathComponent("999999999-x"), own = root.appendingPathComponent("\(getpid())-x")
        for made in [gone, own] { try FileManager.default.createDirectory(at: made, withIntermediateDirectories: true); try Data("p".utf8).write(to: made.appendingPathComponent("1")) }
        BackendFileUploadParts.clearLeftovers(in: root)
        XCTAssertFalse(FileManager.default.fileExists(atPath: gone.path)); XCTAssertTrue(FileManager.default.fileExists(atPath: own.path))
    }

    // MARK: pictures

    private func answer(_ id: String, value: NativeRPCValue, arguments: NativeRPCValue = .object([]), caller: BackendDeckCoreSecurityCaller, viaRunner: Bool = false) async throws -> NativeRPCValue {
        let side = NativeRPCValue.object([.init("type", .string("object")), .init("properties", .object([.init("maxSide", .object([.init("type", .string("integer"))]))]))])
        let tool = try BackendMCPTool(id: id, wireName: id.replacingOccurrences(of: ".", with: "_"), description: "Fixture", inputSchema: side, tier: .read)
        let policy = BackendDeckCoreSecurityToolPolicy(tool: tool, summary: { _, _ in "Fixture" }, run: { _, _ in .init(value: value, summary: .null) })
        let describe = try BackendDeckCoreCatalogueDescribe.tools(catalogue: { [tool] })
        let control = try BackendDeckCoreSecurityControl(log: .init(directory: try folder("log")), consent: .init(ask: { _ in false }), policies: [policy] + describe.policies)
        let server = BackendDeckCoreSecurityServer(control: control, ownPorts: .init())
        let params = viaRunner ? o([("name", .string("tools_run")), ("arguments", o([("name", .string(tool.wireName)), ("arguments", arguments)]))]) : o([("name", .string(tool.wireName)), ("arguments", arguments)])
        let reply = await server.serve(parsed: o([("jsonrpc", .string("2.0")), ("id", .number(1)), ("method", .string("tools/call")), ("params", params)]),
            headers: ["content-type": "application/json", "accept": "application/json, text/event-stream", "host": "127.0.0.1:40404"],
            grant: .init(attended: true, caller: { caller }), cancellation: .init())
        return try NativeRPCValue.parseJSON(reply.body)["result"]
    }
    private func sizes(_ result: NativeRPCValue) throws -> [(Int, Int)] {
        try (result["content"].elements ?? []).filter { $0["type"].string == "image" }.map {
            let source = try XCTUnwrap(CGImageSourceCreateWithData(try XCTUnwrap(Data(base64Encoded: $0["data"].string ?? "")) as CFData, nil))
            let image = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil)); return (image.width, image.height)
        }
    }
    private func topLeftRed(_ image: CGImage) throws -> UInt8 {
        let context = try XCTUnwrap(CGContext(data: nil, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: 0,
            space: XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB)), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        return try XCTUnwrap(context.data).load(as: UInt8.self)
    }
    private let key = BackendDeckCoreSecurityCaller(kind: .key, tiers: [.read], keyID: "both-ways-key", folders: ["/work"])

    func testMaxSideShapesThePictureDirectlyAndThroughTheRunnerAndThePathIsRemembered() async throws {
        let file = try folder().appendingPathComponent("screen.png"); try png(1_206, 2_622, at: file)
        let shot = o([("path", .string(file.path)), ("width", .number(1_206)), ("height", .number(2_622))])
        for (asked, height) in [(600.0, 600), (20, 200), (9_000, 2_560)] {
            for runner in [false, true] {
                let sent = try sizes(try await answer("devices.screenshot", value: shot, arguments: o([("maxSide", .number(asked))]), caller: key, viaRunner: runner))
                XCTAssertEqual(sent.map(\.1), [height])
            }
        }
        XCTAssertTrue(BackendDeckCoreAnsweredPaths.shared.contains(file.path, keyID: "both-ways-key"))
    }
    func testALongPageComesInReadablePiecesAndTheNoteSaysWhatWasLeftOut() async throws {
        let root = try folder(), page = root.appendingPathComponent("page.png"), short = root.appendingPathComponent("short.png")
        try png(1_250, 10_000, at: page); try png(1_250, 3_000, at: short)
        func shot(_ file: URL) -> NativeRPCValue { o([("path", .string(file.path)), ("fullPage", .bool(true))]) }
        let long = try await answer("browser.screenshot", value: shot(page), caller: key), sent = try sizes(long)
        XCTAssertEqual(sent.map(\.0), [1_000, 1_000, 1_000, 1_000]); XCTAssertEqual(sent.map(\.1), [1_280, 1_280, 1_280, 1_280])
        XCTAssertEqual(long["structuredContent"]["pictureSent"]["pieces"], .number(4)); XCTAssertTrue(long["structuredContent"]["note"].string?.contains("the lowest 3600 of its 10000 pixels") == true)
        // The first piece is the top of the page (red), the second is below it (blue).
        let blocks = (long["content"].elements ?? []).filter { $0["type"].string == "image" }
        let reds = try blocks.prefix(2).map { block -> UInt8 in
            let source = try XCTUnwrap(CGImageSourceCreateWithData(try XCTUnwrap(Data(base64Encoded: block["data"].string ?? "")) as CFData, nil))
            return try topLeftRed(XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil)))
        }
        XCTAssertGreaterThan(reds[0], 200); XCTAssertLessThan(reds[1], 60)
        let all = try await answer("browser.screenshot", value: shot(short), caller: key)
        XCTAssertEqual(try sizes(all).count, 2); XCTAssertTrue(all["structuredContent"]["note"].string?.contains("Nothing is left out") == true)
    }
    func testAPictureReadAsAFileComesAsAPictureForEveryCaller() async throws {
        let root = try folder(), file = root.appendingPathComponent("drawing.png"); try png(300, 200, at: file)
        let read = try value(try await call("files.read", [("cwd", .string(root.path)), ("path", .string("drawing.png"))], in: root))
        XCTAssertEqual(read["kind"], .string("picture")); XCTAssertEqual(read["type"], .string("image/png")); XCTAssertEqual(read["file"], .string(file.path))
        for caller in [key, .init(kind: .session, tiers: [.read], sessionID: "s1")] {
            let result = try await answer("files.read", value: read, caller: caller); let sent = try sizes(result)
            XCTAssertEqual(sent.map(\.0), [300]); XCTAssertTrue(result["structuredContent"]["note"].string?.contains("part 1") == true)
        }
        // The checked file was swapped for a link before the door opened it.
        let moved = root.appendingPathComponent("moved.png"); try FileManager.default.moveItem(at: file, to: moved); try FileManager.default.createSymbolicLink(at: file, withDestinationURL: moved)
        let swapped = try sizes(try await answer("files.read", value: read, caller: key))
        XCTAssertTrue(swapped.isEmpty)
        let raw = try value(try await call("files.read", [("cwd", .string(root.path)), ("path", .string("moved.png")), ("part", .number(1))], in: root))
        XCTAssertEqual(Data(base64Encoded: raw["contentBase64"].string ?? ""), try Data(contentsOf: moved))
    }
    func testTheToolsSayWhatIsTrueNow() throws {
        let row = try XCTUnwrap(try BackendDeckToolsMachinesCatalogue.rows().first { $0["id"].string == "devices.screenshot" })
        XCTAssertFalse(row["description"].string?.contains("never the image") == true); XCTAssertEqual(row["inputSchema"]["properties"]["maxSide"]["type"], .string("integer"))
        XCTAssertEqual(row["inputSchema"]["required"], .array([.string("deviceId")]))
        XCTAssertEqual(try BackendBrowserFactories.schema(for: .screenshot)["properties"]["maxSide"]["type"], .string("integer"))
        let entries = try BackendDeckToolsCatalogue.entries(), read = try XCTUnwrap(entries.first { $0.spec.id == "files.read" })
        XCTAssertEqual(read.spec.inputSchema["required"], .array([.string("path")])); XCTAssertEqual(read.spec.inputSchema["properties"]["part"]["type"], .string("integer"))
    }

    // MARK: a key with folders

    /// Its own folder is readable without being an open project, and so is a file just answered to it. Not to another key.
    func testAKeysOwnFoldersAndItsAnsweredFilesAreReadable() throws {
        typealias Paths = BackendDeckCoreAnsweredPaths
        let shot = try folder().appendingPathComponent("shot.png"), store = Paths(); try Data("x".utf8).write(to: shot)
        store.remember(keyID: "mine", tool: "devices.screenshot", arguments: .null, answer: o([("path", .string(shot.path))]))
        XCTAssertEqual(Paths.keyReads(.init(kind: .key, tiers: [.read], keyID: "mine", folders: ["/work/own"]), answered: store), ["/work/own", shot.path])
        XCTAssertEqual(Paths.keyReads(.init(kind: .key, tiers: [.read], keyID: "other", folders: ["/work/own"]), answered: store), ["/work/own"])
        XCTAssertEqual(Paths.keyReads(.init(kind: .key, tiers: [.read], keyID: "mine"), answered: store), [shot.path])
        for caller in [BackendDeckCoreSecurityCaller.local, .init(kind: .session, tiers: [.read], sessionID: "s"), .init(kind: .remote, tiers: [.read], deviceID: "d")] {
            XCTAssertEqual(Paths.keyReads(caller, answered: store), [])
        }
    }
}
