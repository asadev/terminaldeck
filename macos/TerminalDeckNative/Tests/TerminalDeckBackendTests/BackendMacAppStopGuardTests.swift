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
        try disk.write(shim + "/sudo", text: BackendMacAppStopGuardScript.sudo(shim: shim, real: real), mode: 0o755)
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
    /// sudo gives its command an environment without the marks: the guard looks before sudo starts, and sudo gets it all unchanged.
    func testSudoIsAskedForFirst() throws {
        let hit = "-f \"$TD_ROOT/other-cat\""
        for way in ["sudo pkill", "sudo -n pkill -9", "sudo -u root /usr/bin/pkill", "sudo -nu root pkill", "sudo -uroot -- pkill", "sudo --user root A=1 pkill"] {
            assertRefused(try run("\(way) \(hit)"), "pkill")
        }
        assertRefused(try run("sudo killall other-cat"), "killall")
        XCTAssertEqual(try run("sudo -n killall td-nothing-has-this-name").handedOver, ["-n", "killall", "td-nothing-has-this-name"])
        XCTAssertEqual(try run("sudo -p 'a  b' ls pkill").handedOver, ["-p", "a  b", "ls", "pkill"])
        XCTAssertEqual(try run("sudo pkill \(hit)", marks: [:]).status, 7, "a person's own")
        for order in ["TD_ORDERED='stop them, 31 Dec' sudo", "sudo TD_ORDERED=yes"] { XCTAssertEqual(try run("\(order) killall other-cat").status, 7, order) }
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
        XCTAssertTrue(try String(contentsOfFile: folder + "sudo", encoding: .utf8).contains("REAL='/usr/bin/sudo'"))
        for tool in ["pkill", "killall", "sudo"] {
            XCTAssertTrue(FileManager.default.isExecutableFile(atPath: folder + tool))
            guard tool != "sudo" else { continue }
            XCTAssertTrue(try String(contentsOfFile: folder + tool, encoding: .utf8).contains("REAL='/usr/bin/\(tool)'"))
        }
    }

    // MARK: Login shells (30 Dec): macOS puts /usr/bin first there, before the shim folder.

    /// A made-up home whose start-up files leave a trace, and the environment of a session of the app.
    private func session(_ extra: [String: String] = [:], startup: [String: String]? = nil, tab: String? = nil) async throws -> (environment: [String: String], shim: String) {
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
        BackendMacAppLoginShellScript.apply(to: &environment, shim: folder, tab: tab)
        return (environment, folder)
    }
    private func shell(_ arguments: [String], _ environment: [String: String], input: FileHandle = .nullDevice) throws -> (out: String, error: String, status: Int32) {
        let process = Process(), out = Pipe(), error = Pipe()
        process.executableURL = URL(fileURLWithPath: arguments[0]); process.arguments = Array(arguments.dropFirst())
        process.environment = environment; process.standardOutput = out; process.standardError = error; process.standardInput = input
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
            var plain = environment; plain["ZDOTDIR"] = nil; plain["BASH_ENV"] = nil; plain["PATH_HELPER_ROOT"] = nil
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
    /// Claude Code hands its commands a socket as input; bash as the first shell then reads ~/.bashrc in place of BASH_ENV.
    func testABashCommandWithASocketAsInputHasThePersonsStartUpFolder() async throws {
        let show = "echo \"${ZDOTDIR-none}\"; sh -c 'echo \"${ZDOTDIR-none}\"'; zsh -lc 'command -v pkill'"
        func answer(_ environment: [String: String]) throws -> String {
            var ends: [Int32] = [0, 0]
            XCTAssertEqual(socketpair(AF_UNIX, SOCK_STREAM, 0, &ends), 0); defer { close(ends[1]) }
            return try shell(["/bin/bash", "-c", show], environment.merging(["CLAUDECODE": "1"]) { $1 }, input: FileHandle(fileDescriptor: ends[0], closeOnDealloc: true)).out
        }
        let (environment, shim) = try await session(), own = root.path + "/home/own zsh"
        XCTAssertEqual(environment["SHLVL"], "1"); XCTAssertEqual(try answer(environment), "none\nnone\n\(shim)/pkill")
        var first = environment; first["SHLVL"] = nil
        XCTAssertEqual(try answer(first), "\(shim)/shell\n\(shim)/shell\n\(shim)/pkill", "the fault this repairs")
        let kept = try await session(["ZDOTDIR": own]).environment
        XCTAssertEqual(try answer(kept), "\(own)\n\(own)\n\(shim)/pkill")
        let counted = try await session(["SHLVL": "3"]).environment; XCTAssertEqual(counted["SHLVL"], "3")
    }
    func testAPersonsBashTabKeepsItsOwnStartUpFolder() async throws {
        let bash = try await session(tab: "/bin/bash").environment
        XCTAssertNil(bash["ZDOTDIR"]); XCTAssertNil(bash["TERMINALDECK_USER_ZDOTDIR"]); XCTAssertNil(bash["SHLVL"]); XCTAssertNotNil(bash["BASH_ENV"])
        let own = try await session(["ZDOTDIR": "/own"], tab: "/opt/homebrew/bin/bash").environment; XCTAssertEqual(own["ZDOTDIR"], "/own")
        let zsh = try await session(tab: "/bin/zsh"); XCTAssertEqual(zsh.environment["ZDOTDIR"], zsh.shim + "/shell"); XCTAssertNil(zsh.environment["SHLVL"])
    }
    func testInAnAIsCommandZshIsAPathAndEveryLoginShellFindsTheGuard() async throws {
        let (base, shim) = try await session(), environment = base.merging(["CLAUDECODE": "1"]) { $1 }
        XCTAssertEqual(environment["PATH_HELPER_ROOT"], shim + "/paths")
        _ = try shell(["/bin/zsh", "-lc", "true"], environment) // Claude Code starts one before its first command, Codex always.
        for flag in ["-c", "-lc"] {
            XCTAssertEqual(try shell(["/bin/zsh", flag, "which zsh; command -v zsh; which /bin/zsh"], environment).out, "/bin/zsh\n/bin/zsh\n/bin/zsh", flag)
        }
        XCTAssertEqual(try shell(["/bin/bash", "-c", "which zsh"], environment).out, "/bin/zsh")
        for outer in ["/bin/zsh", "/bin/bash"] {
            for inner in ["zsh -lc", "/bin/zsh -lc", "env zsh -lc", "nohup zsh -lc", "exec zsh -lc", "zsh -lic", "bash -lc", "bash -lic", "sh -lc"] {
                XCTAssertEqual(try shell([outer, "-c", inner + " 'command -v pkill'"], environment).out, shim + "/pkill", "\(outer) \(inner)")
            }
        }
        // Straight from the AI, with no shell of ours in between.
        XCTAssertEqual(try shell(["/bin/sh", "-lc", "command -v pkill"], environment).out, shim + "/pkill")
    }
    /// A profile that puts another pkill in front again after path_helper: there the guard keeps its function, `which zsh` or not.
    func testAProfileThatUndoesTheOrderKeepsTheFunction() async throws {
        let kind = ["/bin/zsh", "-c", "whence -w zsh"], profile = root.path + "/home/.zprofile", later = root.path + "/home/later", disk = BackendMacAppHandoffShimDisk()
        let (base, shim) = try await session(startup: [".zprofile": "[ -s \"$HOME/later\" ] && . \"$HOME/later\"", "later": "T=1"])
        let environment = base.merging(["CLAUDECODE": "1"]) { $1 }, login = ["/bin/zsh", "-lc", "whence -w zsh"]
        XCTAssertEqual(try shell(kind, environment).out, "zsh: function", "nothing was measured yet")
        XCTAssertEqual(try shell(login, environment).out, "zsh: command"); XCTAssertEqual(try shell(kind, environment).out, "zsh: command")
        // The person's file changed: the function is back until a login shell has looked again.
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: 5)], ofItemAtPath: profile)
        XCTAssertEqual(try shell(kind, environment).out, "zsh: function")
        for line in ["export PATH=\"/usr/bin:/bin:$PATH\"", "PATH=\"$(getconf PATH):$PATH\""] {
            try disk.write(later, text: line + "\n", mode: 0o644)
            XCTAssertEqual(try shell(login, environment).out, "zsh: function", line); XCTAssertEqual(try shell(kind, environment).out, "zsh: function", line)
            for name in ["zsh", "/bin/zsh"] { XCTAssertEqual(try shell(["/bin/zsh", "-c", name + " -lc 'command -v pkill'"], environment).out, shim + "/pkill", line) }
        }
    }
    /// zsh then reads its later files from the home folder and never from ZDOTDIR.
    func testAStartUpFileThatEmulatesAnotherShellKeepsItsFolderAndTheGuard() async throws {
        for (first, second) in [("emulate sh", ":"), ("emulate ksh", ":"), (":", "emulate sh")] {
            let other = first + second
            let (base, shim) = try await session(startup: [".zshenv": "T=env; \(first)", ".zprofile": "T=\"$T profile\"; \(second)", ".zlogin": "T=\"$T login\""])
            let show = "command -v pkill; echo \"$T|${ZDOTDIR-none}\""
            for environment in [base, base.merging(["CODEX_THREAD_ID": "1"]) { $1 }] {
                XCTAssertEqual(try shell(["/bin/zsh", "-lc", show], environment).out, shim + "/pkill\nenv profile login|none", other)
            }
            XCTAssertEqual(try shell(["/bin/zsh", "-c", "zsh -lc '\(show)'"], base.merging(["CLAUDECODE": "1"]) { $1 }).out, shim + "/pkill\nenv profile login|none", other)
        }
    }
    /// Started without the app: the tab's own shell gives it what a session of the app has, and is as before at the next prompt.
    func testAnAITypedByHandInAZshTabHasTheGuard() async throws {
        let home = root.path + "/home", disk = BackendMacAppHandoffShimDisk(), show = "echo \"tab:$(command -v pkill):${ZDOTDIR-none}:${PATH_HELPER_ROOT-none}:${TERMINALDECK_USER_ZDOTDIR-none}\""
        for own in [nil, home + "/own zsh"] {
            let (environment, shim) = try await session(own.map { ["ZDOTDIR": $0] } ?? [:], startup: [".zshrc": "alias c=claude", "own zsh/.zshrc": "alias c=claude"], tab: "/bin/zsh")
            XCTAssertNil(environment["PATH_HELPER_ROOT"])
            try disk.makeDirectory(home + "/bin")
            try disk.write(home + "/bin/claude", text: "#!/bin/sh\nexport CLAUDECODE=1\nfor way in -c -lc; do /bin/zsh $way 'echo \"ai:$(command -v pkill):${ZDOTDIR-none}\"'; done\n", mode: 0o755)
            for typed in ["claude", "c --continue", "X=1 '\(home)/bin/claude'", "\(home)/bin/claude -p x | cat"] {
                try disk.write(home + "/typed", text: "PATH=\"$PATH:$HOME/bin\"\n\(show)\n\(typed)\n\(show)\n", mode: 0o644)
                let lines = try shell(["/bin/zsh", "-lis"], environment, input: XCTUnwrap(FileHandle(forReadingAtPath: home + "/typed"))).out.components(separatedBy: "\n")
                let folder = own ?? "none", tab = "tab:/usr/bin/pkill:\(folder):none:none", ai = "ai:\(shim)/pkill:\(folder)"
                // The prompt stands in front of a line's first words.
                let said = lines.compactMap { line in line.range(of: "(tab|ai):/.*", options: .regularExpression).map { String(line[$0]) } }
                XCTAssertEqual(said, [tab, ai, ai, tab], typed)
            }
        }
    }
    func testThePathCopiesFollowTheSystemsOwn() async throws {
        let (base, shim) = try await session(), etc = shim + "/paths/etc", system = try String(contentsOfFile: "/etc/paths", encoding: .utf8)
        XCTAssertEqual(try String(contentsOfFile: etc + "/paths", encoding: .utf8), shim + "\n" + system)
        func order(_ root: String?) throws -> String { try shell(["/usr/libexec/path_helper", "-s"], ["PATH": "/x", "MANPATH": "/m"].merging(root.map { ["PATH_HELPER_ROOT": $0] } ?? [:]) { $1 }).out }
        XCTAssertEqual(try order(shim + "/paths"), try order(nil).replacingOccurrences(of: "PATH=\"/usr/local/bin", with: "PATH=\"\(shim):/usr/local/bin"))
        // Installed since the app started: macOS's own are newer, and the next command takes them over.
        try BackendMacAppHandoffShimDisk().write(etc + "/paths", text: "old\n", mode: 0o644)
        for name in ["/paths", "/paths.d"] { try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 0)], ofItemAtPath: etc + name) }
        _ = try shell(["/bin/zsh", "-c", "true"], base.merging(["CLAUDECODE": "1"]) { $1 })
        XCTAssertEqual(try String(contentsOfFile: etc + "/paths", encoding: .utf8), shim + "\n" + system)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: etc).filter { $0.hasPrefix("paths.") }, ["paths.d"])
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
    /// A command that names the system's own file by its full path meets the guard too, in every shell an AI's command runs in.
    func testTheFullPathMeetsTheGuard() async throws {
        let environment = try await session().environment
        let ways = ["HOME", "ZDOTDIR", "BASH_ENV", "SHLVL"].reduce(into: [String: String]()) { $0[$1] = environment[$1] }
        let ai = ways.merging(["CLAUDECODE": "1"]) { $1 }
        for shell in ["/bin/zsh -c", "/bin/zsh -lc", "/bin/bash -c", "/bin/bash -lc"] {
            for name in ["/usr/bin/pkill", "/usr/bin/sudo pkill", "/usr/bin/sudo -n /usr/bin/pkill"] {
                assertRefused(try run("\(shell) '\(name) -f \"$TD_ROOT/other-cat\"'", marks: ai), "pkill")
            }
            assertRefused(try run("\(shell) 'true && /usr/bin/killall other-cat'", marks: ai), "killall")
            XCTAssertEqual(try run("\(shell) '/usr/bin/killall td-nothing-has-this-name'", marks: ai).handedOver, ["td-nothing-has-this-name"], shell)
            XCTAssertEqual(try run("\(shell) 'TD_ORDERED=\"stop them, 31 Dec\" /usr/bin/killall other-cat'", marks: ai).handedOver, ["other-cat"], shell)
        }
        for program in ["/bin/zsh", "/bin/bash"] {
            XCTAssertEqual(try shell([program, "-c", "which sudo; command -v /usr/bin/pkill; which /usr/bin/pkill"], environment.merging(["CLAUDECODE": "1"]) { $1 }).status, 0, program)
        }
    }
}
