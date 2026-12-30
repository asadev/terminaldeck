import XCTest
@testable import TerminalDeckBackend

/// Runs the written scripts against a made-up host with two sessions. The "real tool" here only notes its arguments and
/// ends with 7: no pkill or killall runs, so nothing on the Mac can be stopped by these tests.
final class BackendMacAppStopGuardTests: XCTestCase {
    private struct Answer { let status: Int32, error: String, handedOver: [String]?, other: String }
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("td-stop-u-n-" + UUID().uuidString.prefix(8))
        try FileManager.default.createDirectory(at: root.appendingPathComponent("Other Project"), withIntermediateDirectories: true)
    }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: root) }

    /// Host -> the other session ($TD_OTHER, a `sleep` named other-cat) and the caller's session, which runs `command`.
    private func run(_ command: String, marks: [String: String] = ["CLAUDECODE": "1"], lister: String? = nil) throws -> Answer {
        let shim = root.appendingPathComponent("shim").path, log = root.appendingPathComponent("handed").path
        let disk = BackendMacAppHandoffShimDisk()
        try disk.makeDirectory(shim); try disk.remove(log)
        let real = root.appendingPathComponent("real").path
        try disk.write(real, text: "#!/bin/sh\nfor a in \"$@\"; do printf '%s\\n' \"$a\"; done > '\(log)'\nexit 7\n", mode: 0o755)
        for tool in BackendMacAppStopGuardScript.Tool.allCases {
            try disk.write(shim + "/" + tool.rawValue, text: BackendMacAppStopGuardScript.make(tool, dataRoots: [root.path], real: real, lister: lister), mode: 0o755)
        }
        try disk.write(root.path + "/caller.sh", text: command + "\n", mode: 0o755)
        // A session is a direct child of the host; the host is known by its path, which `ps` reads from argv[0].
        try disk.write(root.path + "/host.sh", text: """
        (cd "$TD_ROOT/Other Project" && exec -a "$TD_ROOT/other-cat" /bin/sleep 30) &
        export TD_OTHER=$!
        /bin/sleep 0.2
        /bin/bash "$TD_ROOT/caller.sh" &
        wait $!
        code=$?
        kill -0 $TD_OTHER 2>/dev/null && echo "$TD_OTHER" > "$TD_ROOT/alive"
        kill $TD_OTHER
        exit $code
        """, mode: 0o755)
        let process = Process(), pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: "/bin/bash")
        process.arguments = ["-c", "exec -a \"$TD_ROOT/host/agents/t/Terminal Deck\" /bin/bash \"$TD_ROOT/host.sh\""]
        process.environment = ["PATH": shim + ":/usr/bin:/bin", "TD_ROOT": root.path].merging(marks) { $1 }
        process.standardError = pipe; process.standardOutput = FileHandle.nullDevice
        try process.run()
        let error = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()
        let handed = (try? String(contentsOfFile: log, encoding: .utf8)).map { Array($0.components(separatedBy: "\n").dropLast()) }
        let alive = try String(contentsOfFile: root.path + "/alive", encoding: .utf8).trimmingCharacters(in: .newlines)
        return Answer(status: process.terminationStatus, error: error, handedOver: handed, other: alive)
    }
    private func assertRefused(_ answer: Answer, _ tool: String, line: UInt = #line) {
        XCTAssertEqual(answer.status, 1, line: line); XCTAssertNil(answer.handedOver, line: line)
        XCTAssertTrue(answer.error.hasPrefix("Nothing was stopped: this \(tool) matched "), answer.error, line: line)
        XCTAssertTrue(answer.error.contains("session in \"Other Project\" (process \(answer.other))"), answer.error, line: line)
        XCTAssertTrue(answer.error.contains("options must stand before the pattern"), line: line)
        XCTAssertTrue(answer.error.contains("kill <pid>"), line: line)
        XCTAssertEqual(answer.error.components(separatedBy: "\n").count, 2, "one line", line: line)
    }

    func testTheCommandOfTheIncidentStopsNothing() throws {
        // 27 Dec 04:25:43. "-u" and "-n" are patterns there, and the other session's arguments hold them (the folder's name).
        assertRefused(try run("pkill -f \"cat$\" -u $(id -u) -n"), "pkill")
    }
    func testTheSameCommandWrittenRightGoesThrough() throws {
        let answer = try run("cat <(sleep 3) >/dev/null & CAT=$!\nsleep 0.2\npkill -u $(id -u) -n -f \"^cat /dev/fd\"\ncode=$?\nkill $CAT\nexit $code")
        XCTAssertEqual(answer.status, 7); XCTAssertEqual(answer.error, "")
        XCTAssertEqual(answer.handedOver, ["-u", String(getuid()), "-n", "-f", "^cat /dev/fd"])
    }
    func testAnOwnChildIsStoppedWithTheArgumentsUntouched() throws {
        let answer = try run("(exec -a \"td own  child\" sleep 5) & C=$!\nsleep 0.2\npkill -TERM -f 'td own  child'\ncode=$?\nkill $C\nexit $code")
        XCTAssertEqual(answer.status, 7); XCTAssertEqual(answer.error, ""); XCTAssertEqual(answer.handedOver, ["-TERM", "-f", "td own  child"])
    }
    func testASignalInFrontDoesNotHideTheMatch() throws {
        for signal in ["-9", "-KILL", "-sigterm"] { assertRefused(try run("pkill \(signal) -f \"$TD_ROOT/other-cat\""), "pkill") }
        XCTAssertEqual(try run("pkill -0 -f \"$TD_ROOT/other-cat\"").handedOver?.first, "-0")
    }
    func testTheHostItselfIsHeldEvenAboveTheCaller() throws {
        let answer = try run("pkill -a -f \"$TD_ROOT/host/agents\"")
        XCTAssertEqual(answer.status, 1); XCTAssertNil(answer.handedOver); XCTAssertTrue(answer.error.contains("session host"), answer.error)
    }
    func testKillallByNameWithASessionAmongTheMatches() throws {
        assertRefused(try run("killall other-cat"), "killall"); assertRefused(try run("killall -9 other-cat"), "killall")
        XCTAssertEqual(try run("killall td-nothing-has-this-name").handedOver, ["td-nothing-has-this-name"])
    }
    func testAPersonsShellIsNeverHeld() throws {
        let answer = try run("pkill -f \"$TD_ROOT/other-cat\"", marks: [:])
        XCTAssertEqual(answer.status, 7); XCTAssertEqual(answer.error, ""); XCTAssertEqual(answer.handedOver, ["-f", root.path + "/other-cat"])
        XCTAssertEqual(try run("killall other-cat", marks: [:]).handedOver, ["other-cat"])
    }
    func testEveryAIsMarkIsKnown() throws {
        for mark in ["CLAUDECODE", "CODEX_THREAD_ID", "CODEX_CI", "GEMINI_CLI"] {
            assertRefused(try run("pkill -f \"$TD_ROOT/other-cat\"", marks: [mark: "1"]), "pkill")
        }
    }
    func testAnOrderOfThePersonGoesThrough() throws {
        XCTAssertEqual(try run("TD_ORDERED='stop them, 27 Dec' pkill -f \"$TD_ROOT/other-cat\"").status, 7)
        XCTAssertEqual(try run("TD_ORDERED='stop them, 27 Dec' killall other-cat").handedOver, ["other-cat"])
    }
    func testAMissingOrStrangeListerHandsOver() throws {
        for lister in ["/nowhere/pgrep", "/bin/echo", "/usr/bin/false"] {
            let answer = try run("pkill -f \"$TD_ROOT/other-cat\"", lister: lister)
            XCTAssertEqual(answer.status, 7, lister); XCTAssertEqual(answer.error, "", lister); XCTAssertEqual(answer.handedOver?.count, 2, lister)
        }
    }
    /// Claude Code wraps pkill in a shell function that ends in `command pkill`.
    func testClaudeCodesOwnFunctionFindsTheGuard() throws {
        assertRefused(try run("pkill() { command pkill ${1+\"$@\"}; }\npkill -f \"$TD_ROOT/other-cat\""), "pkill")
    }
    func testTheTwoFilesStayWhenTheAppQuits() async throws {
        let shim = BackendMacAppHandoffOpenShim(files: BackendMacAppHandoffShimDisk()), folder = root.path + "/shim/"
        _ = try await shim.write(dataRoot: root.path, configPath: "/fixture/endpoint.conf")
        let problem = await shim.stopGuardProblem; XCTAssertNil(problem)
        try await shim.remove(dataRoot: root.path)
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder + "open"))
        for tool in ["pkill", "killall"] {
            XCTAssertTrue(FileManager.default.isExecutableFile(atPath: folder + tool))
            XCTAssertTrue(try String(contentsOfFile: folder + tool, encoding: .utf8).contains("REAL='/usr/bin/\(tool)'"))
        }
    }

    // MARK: Login shells (30 Dec): macOS puts /usr/bin first there, before the shim folder.

    /// A made-up home whose start-up files leave a trace, and the environment of a session of the app.
    private func session(_ extra: [String: String] = [:], startup: [String: String]? = nil) async throws -> (environment: [String: String], shim: String) {
        let home = root.appendingPathComponent("home").path, disk = BackendMacAppHandoffShimDisk()
        try disk.makeDirectory(home + "/own zsh")
        let files = startup ?? [".zshenv": "T=\"$T env:${ZDOTDIR-none}\"", ".zprofile": "T=\"$T profile:${ZDOTDIR-none}\"\nexport PATH=\"/own/bin:$PATH\"",
            ".zlogin": "T=\"$T login:${ZDOTDIR-none}\"", ".zshrc": "T=\"$T rc:${ZDOTDIR-none}\"", ".bash_profile": "T=\"$T bash\"\nexport PATH=\"/own/bin:$PATH\""]
        for (name, text) in files { try disk.write(home + "/" + name, text: text + "\n", mode: 0o644) }
        let shim = BackendMacAppHandoffOpenShim(files: disk)
        let written = try await shim.write(dataRoot: root.path, configPath: "/fixture/endpoint.conf")
        let problem = await shim.stopGuardProblem; XCTAssertNil(problem)
        let folder = try XCTUnwrap(written).directory
        var environment = ["HOME": home, "PATH": folder + ":/usr/bin:/bin"].merging(extra) { $1 }
        BackendMacAppLoginShellScript.apply(to: &environment, shim: folder)
        return (environment, folder)
    }
    private func shell(_ arguments: [String], _ environment: [String: String]) throws -> (out: String, error: String, status: Int32) {
        let process = Process(), out = Pipe(), error = Pipe()
        process.executableURL = URL(fileURLWithPath: arguments[0]); process.arguments = Array(arguments.dropFirst())
        process.environment = environment; process.standardOutput = out; process.standardError = error; process.standardInput = FileHandle.nullDevice
        try process.run()
        let text = String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        let said = String(decoding: error.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()
        return (text.trimmingCharacters(in: .newlines), said, process.terminationStatus)
    }

    func testALoginShellFindsTheThreeFilesFirst() async throws {
        let (environment, shim) = try await session()
        let ours = ["pkill", "killall", "open"].map { shim + "/" + $0 }.joined(separator: "\n")
        for program in ["/bin/zsh", "/bin/bash"] {
            for flags in [["-lc"], ["-l", "-c"], ["-c"]] {
                let answer = try shell([program] + flags + ["command -v pkill; command -v killall; command -v open"], environment)
                XCTAssertEqual(answer.out, ours, program); XCTAssertEqual(answer.error, "", program)
            }
            // Without the app's files: the fault this repairs.
            var plain = environment; plain["ZDOTDIR"] = nil; plain["BASH_ENV"] = nil
            XCTAssertEqual(try shell([program, "-lc", "command -v pkill"], plain).out, "/usr/bin/pkill", program)
        }
    }
    func testThePersonsOwnStartUpFilesRunAsBefore() async throws {
        let environment = try await session().environment, show = "echo \"$T|${ZDOTDIR-none}|${TERMINALDECK_USER_ZDOTDIR-none}\""
        XCTAssertEqual(try shell(["/bin/zsh", "-lc", show], environment).out, " env:none profile:none login:none|none|none")
        XCTAssertEqual(try shell(["/bin/zsh", "-c", show], environment).out, " env:none|none|none")
        XCTAssertEqual(try shell(["/bin/zsh", "-lic", show], environment).out, " env:none profile:none rc:none login:none|none|none")
        XCTAssertEqual(try shell(["/bin/bash", "-lc", "echo \"$T\""], environment).out, " bash")
        for program in ["/bin/zsh", "/bin/bash"] {
            XCTAssertTrue(try shell([program, "-lc", "echo \"$PATH\""], environment).out.contains("/shim:/own/bin:"), program)
            XCTAssertEqual(try shell([program, "-lc", "exit 5"], environment).status, 5, program)
            let traced = try shell([program, "-x", "-lc", "true"], environment).error
            XCTAssertFalse(traced.contains("_terminaldeck") || traced.contains("USER_ZDOTDIR"), traced)
        }
    }
    func testAPersonsOwnZdotdirAndBashEnvAreKept() async throws {
        let own = root.appendingPathComponent("home/own zsh").path, disk = BackendMacAppHandoffShimDisk()
        let environment = try await session(["ZDOTDIR": own, "BASH_ENV": "$HOME/own zsh/bashenv"]).environment
        try disk.write(own + "/.zshenv", text: "T=own\n", mode: 0o644); try disk.write(own + "/.zprofile", text: "T=\"$T profile\"\n", mode: 0o644)
        try disk.write(own + "/bashenv", text: "T=\"$T own\"\n", mode: 0o644)
        XCTAssertEqual(try shell(["/bin/zsh", "-lc", "echo \"$T|$ZDOTDIR\"; printenv ZDOTDIR"], environment).out, "own profile|\(own)\n\(own)")
        XCTAssertEqual(try shell(["/bin/bash", "-lc", "echo \"$T\""], environment).out, " bash own")
        // Set in ~/.zshenv, not exported: the later files come from there, and it stays unexported.
        let moved = try await session(startup: [".zshenv": "ZDOTDIR=\"$HOME/own zsh\"", ".zprofile": "T=wrong"]).environment
        XCTAssertEqual(try shell(["/bin/zsh", "-lc", "echo \"$T|$ZDOTDIR\"; printenv ZDOTDIR || echo unexported"], moved).out, " profile|\(own)\nunexported")
        // A Terminal Deck started from another one's session does not take that one's files for the person's.
        var again = environment; BackendMacAppLoginShellScript.apply(to: &again, shim: root.path + "/shim")
        XCTAssertEqual(again, environment)
    }
    func testALoginShellInsideAnAIsCommandIsLedThroughTheFilesToo() async throws {
        let (base, shim) = try await session(), inner = "-lc 'command -v pkill; echo ${ZDOTDIR-none}'"
        for mark in ["CLAUDECODE", "CODEX_THREAD_ID", "GEMINI_CLI"] {
            let environment = base.merging([mark: "1"]) { $1 }
            for outer in ["/bin/zsh", "/bin/bash"] {
                for name in ["zsh", "/bin/zsh"] {
                    XCTAssertEqual(try shell([outer, "-c", "\(name) \(inner); echo ${ZDOTDIR-none}"], environment).out, shim + "/pkill\nnone\nnone", "\(outer) \(name)")
                }
                XCTAssertEqual(try shell([outer, "-c", "bash -lc 'command -v pkill'"], environment).out, shim + "/pkill", outer)
            }
        }
        XCTAssertEqual(try shell(["/bin/zsh", "-c", "whence -w zsh"], base).out, "zsh: command", "a person's shell gets no function")
    }
    func testAMissingFileLeavesTheEnvironmentAlone() async throws {
        let shim = try await session().shim, before = ["PATH": "/usr/bin", "ZDOTDIR": "/own"]
        try BackendMacAppHandoffShimDisk().remove(shim + "/shell/.zlogin")
        var environment = before
        BackendMacAppLoginShellScript.apply(to: &environment, shim: shim); XCTAssertEqual(environment, before)
        BackendMacAppLoginShellScript.apply(to: &environment, shim: nil); XCTAssertEqual(environment, before)
    }
    /// The whole chain: the refusal, the person's own command and TD_ORDERED, all through a login shell.
    func testTheGuardDecidesTheSameInALoginShell() async throws {
        let environment = try await session().environment
        let ways = ["HOME", "ZDOTDIR", "BASH_ENV"].reduce(into: [String: String]()) { $0[$1] = environment[$1] }
        let ai = ways.merging(["CODEX_THREAD_ID": "1"]) { $1 }
        for program in ["/bin/zsh", "/bin/bash"] {
            assertRefused(try run("\(program) -lc 'pkill -f \"$TD_ROOT/other-cat\"'", marks: ai), "pkill")
            assertRefused(try run("\(program) -lc 'killall other-cat'", marks: ai), "killall")
            XCTAssertEqual(try run("\(program) -lc 'pkill -f \"$TD_ROOT/other-cat\"'", marks: ways).status, 7, program)
            XCTAssertEqual(try run("\(program) -lc 'TD_ORDERED=\"stop them, 30 Dec\" killall other-cat'", marks: ai).handedOver, ["other-cat"], program)
        }
    }
}
