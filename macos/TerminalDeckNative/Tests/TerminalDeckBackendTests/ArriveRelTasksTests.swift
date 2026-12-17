import Foundation
import Testing
import TerminalDeckNativeCore
@testable import TerminalDeckBackend

/// Sign in and everything comes (27 Nov), the released Cloud path only (no Arrival V2): Mac A holds a task with a file
/// uploaded into it and a finished run of it, and syncs; a clean Mac B signs in; B's disk then has the task row with its
/// file list, the file's bytes exactly where the row points, and the run in the task's history. The task rows travel on
/// the record rule (row I12, the `CloudKindsTests` sides), the bytes as task files (row I27, the Cloud folder's owner),
/// records passed as the sync core passes them. Scratch stores only, fixture clocks only.
@Suite("Arrive on the released path — a task's uploaded files and run history come with it", .serialized)
struct ArriveRelTasksTests {
    typealias Side = CloudKindsTests.Side

    /// The task files owner of one Mac, over that Mac's own task list folder.
    static func files(_ side: Side, device: String, folder f: CloudFolderFixture) async throws -> BackendCloudFolder {
        let clock = f.clock
        let owner = try BackendCloudFolder(deviceId: device, folder: side.tasks.cloudFilesFolder,
            stateRoot: side.mac.root.appendingPathComponent("cloud/task-files", isDirectory: true), kind: .taskFiles,
            everyMacUnderstands: { true }, freeDisk: { 500_000_000_000 }, now: { clock.ms })
        await owner.setDeleteRuleAnnounced { _ in false }
        try await owner.markCloudRead()
        return owner
    }
    static func finishedRun(_ id: String, task: String) throws -> NativeRPCValue {
        let started = NativeRPCValue.object([.init("id", .string(id)), .init("agent_id", .string("worker")), .init("task_id", .string(task)),
            .init("session_id", .string("session-run")), .init("conversation_id", .null), .init("session_name", .string("Report run")),
            .init("provider", .string("claude")), .init("account_id", .string("account-on-a")), .init("cwd", .string("/Users/a/work")),
            .init("project_id", .null), .init("started_at", .number(1_000)), .init("ended_at", .null), .init("outcome", .string("working")),
            .init("tokens", .number(1_234)), .init("cost_usd", .null), .init("billing_kind", .string("subscription")), .init("cost_source", .null),
            .init("needed_help", .bool(false)), .init("verified", .null), .init("summary", .null), .init("requested_model", .null),
            .init("requested_effort", .null), .init("usage_days", .object([]))])
        return try BackendAGOPTRunHistory.finish(started, outcome: "completed", at: 61_000, summary: "Wrote the report.", verified: true)
    }

    @Test func aTasksUploadedFileAndFinishedRunArriveOnACleanMac() async throws {
        let clock = CloudLeanFixture.Clock()
        let f = try CloudFolderFixture(); defer { f.close() }
        let a = try await TasksEverywhereTests.side(CloudLeanFixture.deviceA, clock)
        let b = try await TasksEverywhereTests.side(CloudLeanFixture.deviceB, clock)
        defer { CloudKindsTests.cleanup(a, b) }

        // Mac A: a task of this app, a file uploaded into it by the task page's own writer, a link, and a finished run.
        let external = UUID().uuidString.lowercased()
        let made = try await a.tasks.put(CloudKindsTests.task(external, title: "Ship the report")
            .setting("sessionId", .null).setting("process", .string("idle")), now: true)
        let attachments = BackendTaskAttachments(persistence: try .init(directory: a.tasks.cloudFilesFolder, ownership: .exclusive),
            authorizeSource: { _ in throw CancellationError() })
        let bytes = Data((0..<70_000).map { UInt8($0 % 253) })
        let upload = try attachments.upload(made, name: "report.pdf", mime: "application/pdf", bytes: bytes, actor: "riley")
        let link = NativeRPCValue.object([.init("id", .string(UUID().uuidString.lowercased())), .init("kind", .string("link")),
            .init("fileName", .string("Spec")), .init("url", .string("https://example.invalid/spec"))])
        _ = try await a.tasks.put(made.value.setting("detail", .object([.init("attachments", .array([upload, link])),
            .init("comments", .array([]))])), now: true)
        let runID = UUID().uuidString.lowercased()
        try await a.tasks.putAgentRun(try Self.finishedRun(runID, task: made.id))
        let relative = try #require(upload["file"].string)
        #expect(FileManager.default.fileExists(atPath: a.tasks.cloudFilesFolder.appendingPathComponent(relative).path))

        // Mac B is clean: nothing of this task, its file or its run is there before it signs in.
        #expect(try await b.tasks.byID(made.id) == nil)
        #expect(!FileManager.default.fileExists(atPath: b.tasks.cloudFilesFolder.appendingPathComponent(relative).path))

        // Both Macs sync on the released path: task rows and run history on the record rule, the bytes as task files.
        let startedA = try await CloudLeanFixture.start(a.adapters, on: a.mac)
        let startedB = try await CloudLeanFixture.start(b.adapters, on: b.mac)
        try await CloudKindsTests.settle(a, startedA.activation, b, startedB.activation, first: (startedA.sent, startedB.sent))
        let filesA = try await Self.files(a, device: f.deviceA, folder: f), filesB = try await Self.files(b, device: f.deviceB, folder: f)
        try await f.settle(filesA)
        var cursor: String?
        let sent = try await f.send(filesA, device: f.deviceA, to: filesB, cursor: &cursor)
        #expect(sent.allSatisfy { $0.domain == "task-files" })
        // Only the uploaded file travels from the task list's folder, never tasks.json or the other files beside it.
        let paths = Set(sent.compactMap { op -> String? in
            let id = op.source.recordId
            return id.hasPrefix("file/taskfiles/") ? String(id.dropFirst("file/taskfiles/".count)) : nil
        })
        #expect(paths == [relative])
        try await filesB.look()

        // B's disk: the task row with its whole file list, ...
        let arrived = try #require(try await b.tasks.byID(made.id)?.value)
        let list = arrived["detail"]["attachments"].elements ?? []
        #expect(list.map { $0["id"].string ?? "" } == [upload["id"].string ?? "", link["id"].string ?? ""])
        #expect(list.first?["file"].string == relative && list.first?["kind"].string == "upload")
        #expect(arrived["detail"][BackendCloudKindsTasks.uploadsTravelKey].isNullish, "The travel mark is not stored in the row")
        #expect(arrived["process"].string == "stopped" && arrived["sessionId"] == .null, "An arrived task starts nothing")
        let tasksFile = try Data(contentsOf: b.tasks.cloudFilesFolder.appendingPathComponent("tasks.json"))
        #expect(String(decoding: tasksFile, as: UTF8.self).contains(relative))
        // ... the uploaded file's bytes exactly where the row points, opened by the task page's own reader, ...
        #expect(try Data(contentsOf: b.tasks.cloudFilesFolder.appendingPathComponent(relative)) == bytes)
        let readerB = BackendTaskAttachments(persistence: try .init(directory: b.tasks.cloudFilesFolder, ownership: .exclusive),
            authorizeSource: { _ in throw CancellationError() })
        #expect(try readerB.path(relative).hasSuffix(relative))
        // ... and the finished run in the task's history; this Mac's own fields of A never travel.
        let run = try #require(try await b.tasks.agentRun(runID))
        #expect(run["task_id"].string == made.id && run["ended_at"].number == 61_000 && run["outcome"].string == "completed")
        #expect(run["summary"].string == "Wrote the report." && run["tokens"].number == 1_234)
        #expect(run["cwd"].isNullish && run["account_id"].isNullish)
        let runsFile = try Data(contentsOf: b.tasks.cloudFilesFolder.appendingPathComponent(BackendTaskStore.runsFile))
        #expect(String(decoding: runsFile, as: UTF8.self).contains(runID))

        // Nothing echoes back: B records nothing of its own for what arrived.
        try await f.settle(filesB)
        #expect(try await CloudFolderFixture.journal(filesB).isEmpty)
        let back = try await CloudLeanFixture.sync(startedB.activation, on: b.mac)
        #expect(!CloudLeanFixture.text(back).contains(runID) && !CloudLeanFixture.text(back).contains("local:" + external))
    }

    @Test func aFileRemovedFromATaskOnOneMacLeavesItsListOnTheOther() async throws {
        let clock = CloudLeanFixture.Clock()
        let a = try await TasksEverywhereTests.side(CloudLeanFixture.deviceA, clock)
        let b = try await TasksEverywhereTests.side(CloudLeanFixture.deviceB, clock)
        defer { CloudKindsTests.cleanup(a, b) }
        let external = UUID().uuidString.lowercased()
        let made = try await a.tasks.put(CloudKindsTests.task(external, title: "Two files")
            .setting("sessionId", .null).setting("process", .string("idle")), now: true)
        let attachments = BackendTaskAttachments(persistence: try .init(directory: a.tasks.cloudFilesFolder, ownership: .exclusive),
            authorizeSource: { _ in throw CancellationError() })
        let one = try attachments.upload(made, name: "one.txt", mime: nil, bytes: Data("one".utf8), actor: "riley")
        let two = try attachments.upload(made, name: "two.txt", mime: nil, bytes: Data("two".utf8), actor: "riley")
        _ = try await a.tasks.put(made.value.setting("detail", .object([.init("attachments", .array([one, two]))])), now: true)
        let startedA = try await CloudLeanFixture.start(a.adapters, on: a.mac)
        let startedB = try await CloudLeanFixture.start(b.adapters, on: b.mac)
        try await CloudKindsTests.settle(a, startedA.activation, b, startedB.activation, first: (startedA.sent, startedB.sent))
        #expect(try await b.tasks.byID(made.id)?.value["detail"]["attachments"].elements?.count == 2)

        // Removed on A (the page's remove): B's list loses it too, and B never sends it back.
        let current = try #require(try await a.tasks.byID(made.id))
        _ = try await a.tasks.put(current.value.setting("detail", current.value["detail"].setting("attachments", .array([two]))), now: true)
        let change = try await CloudLeanFixture.sync(startedA.activation, on: a.mac)
        try await CloudKindsTests.settle(a, startedA.activation, b, startedB.activation, first: (change, []))
        for side in [a, b] {
            let ids = try await side.tasks.byID(made.id)?.value["detail"]["attachments"].elements?.compactMap { $0["id"].string }
            #expect(ids == [two["id"].string ?? ""])
        }
    }

    /// Review 7D, P2-S7: he uploads a file into a task on Mac B; before B has sent it, a comment on the same task from
    /// Mac A arrives (A's file list is whole and does not know B's upload). B keeps the file's row, and then sends it, so
    /// both Macs end with both files and A's comment.
    @Test func aFileUploadedHereBeforeItWasSentSurvivesAnArrivingEditFromTheOtherMac() async throws {
        let clock = CloudLeanFixture.Clock()
        let a = try await TasksEverywhereTests.side(CloudLeanFixture.deviceA, clock)
        let b = try await TasksEverywhereTests.side(CloudLeanFixture.deviceB, clock)
        defer { CloudKindsTests.cleanup(a, b) }
        let external = UUID().uuidString.lowercased()
        let made = try await a.tasks.put(CloudKindsTests.task(external, title: "Files from two Macs")
            .setting("sessionId", .null).setting("process", .string("idle")), now: true)
        let onA = BackendTaskAttachments(persistence: try .init(directory: a.tasks.cloudFilesFolder, ownership: .exclusive),
            authorizeSource: { _ in throw CancellationError() })
        let one = try onA.upload(made, name: "one.txt", mime: nil, bytes: Data("one".utf8), actor: "riley")
        _ = try await a.tasks.put(made.value.setting("detail", .object([.init("attachments", .array([one]))])), now: true)
        let startedA = try await CloudLeanFixture.start(a.adapters, on: a.mac)
        let startedB = try await CloudLeanFixture.start(b.adapters, on: b.mac)
        try await CloudKindsTests.settle(a, startedA.activation, b, startedB.activation, first: (startedA.sent, startedB.sent))

        // B: a second file uploaded into the task, not sent yet.
        let hereB = try #require(try await b.tasks.byID(made.id))
        let onB = BackendTaskAttachments(persistence: try .init(directory: b.tasks.cloudFilesFolder, ownership: .exclusive),
            authorizeSource: { _ in throw CancellationError() })
        let two = try onB.upload(hereB, name: "two.txt", mime: nil, bytes: Data("two".utf8), actor: "riley")
        _ = try await b.tasks.put(hereB.value.setting("detail", hereB.value["detail"].setting("attachments", .array([one, two]))), now: true)

        // A: a comment on the same task, sent and delivered to B first.
        let hereA = try #require(try await a.tasks.byID(made.id))
        _ = try await a.tasks.put(hereA.value.setting("notes", .array([CloudKindsTests.note("n-1", at: 5_000, by: "riley", text: "Looks good")])), now: true)
        let change = try await CloudLeanFixture.sync(startedA.activation, on: a.mac)
        try await CloudKindsTests.settle(a, startedA.activation, b, startedB.activation, first: (change, []))
        let both = [one["id"].string ?? "", two["id"].string ?? ""]
        for side in [a, b] {
            let row = try #require(try await side.tasks.byID(made.id)?.value)
            let ids = row["detail"]["attachments"].elements?.compactMap { $0["id"].string }
            #expect(ids == both, "\(String(describing: ids))")
            #expect(row["notes"].elements?.compactMap { $0["id"].string } == ["n-1"])
        }
    }

    @Test func onlyFilesUploadedIntoTasksAreTaskFiles() {
        let task = UUID().uuidString.lowercased(), file = UUID().uuidString.lowercased()
        #expect(CloudTaskFilesRules.refusal(task + "/" + file + "-report.pdf") == nil)
        #expect(CloudTaskFilesRules.refusal(task + "/" + file + "-Ünïcode name (2).png") == nil)
        for refused in ["tasks.json", BackendTaskStore.runsFile, "task-config.json", "records-delete/ledger.db",
                        "agent-instructions/worker.md", task + "/brief.md", task + "/" + file + "-half.part",
                        task + "/" + file, "not-a-task/" + file + "-x.txt", task + "/sub/" + file + "-x.txt", task + "/.td-cloud-x"] {
            #expect(CloudTaskFilesRules.refusal(refused) != nil, "\(refused)")
        }
        #expect(CloudFileKind.taskFiles.domain == "task-files")
        #expect(CloudSyncKind.tasks.rows == ["I12", "I27"])
    }
}
