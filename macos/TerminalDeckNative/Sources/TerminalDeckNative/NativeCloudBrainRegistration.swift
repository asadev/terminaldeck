import Foundation
import TerminalDeckBackend
import TerminalDeckNativeCore

/// The one place brain adapters join the signed-in SYNC engine.
/// A row registers only after the integrator proved it end-to-end; an unproven row has no adapter, pump, coverage or tool.
enum NativeCloudBrainRegistration {
    /// Inventory rows (and "paths" for the device path map) proven by cloud-int, switched on for 0.22.0: memory
    /// I01-I06, boot files I09, agents I10, projects I11 (no "paths"). They still run ONLY for a signed-in account the
    /// service allow-lists (`gate.entitlesCloud`); with no account or a closed gate nothing is built or run.
    /// Lane L3 (14 Nov, the owner's "everything in the app in the Cloud"): tasks I12 and settings I21 (their own row;
    /// I11 is the project list) are switched on.
    /// Lane L3 slice 1 (14 Nov): the Cloud folder I24. It sends nothing until every Mac of the account announced that it
    /// understands Cloud folder records (`BackendCloudFolder`'s gate), so turning the row on harms no older build.
    /// Lane L3 slice 2 (14 Nov): artifacts I23, behind the same gate (every Mac understands artifacts records).
    /// 27 Nov (sign in and everything comes): files uploaded into tasks I27, with the tasks, behind their own gate.
    /// 27 Nov (sign in and everything comes): routines I28 and dev processes I29, each run on one Mac by the claim.
    static let provenRows: Set<String> = Set(["I01", "I02", "I03", "I04", "I05", "I06", "I09", "I10", "I11", "I12", "I21", "I23", "I24", "I26", "I27",
        "I28", "I29"]).union(BackendCloudReleasedChats.rows)
    /// The lean first version's memory (spec AM10, scope item 2): rows I01 to I06 as built. Prepared, not switched on.
    static let leanMemoryRows: Set<String> = ["I01", "I02", "I03", "I04", "I05", "I06"]
    /// What is switched on in THIS process: the proven rows and, in a DEBUG build running proof P3's scratch plan
    /// only, the lean memory rows (`NativeCloudScratch`). In a release build this is exactly `provenRows`.
    static var enabledRows: Set<String> {
        provenRows.union(NativeCloudScratch.memoryRows).union(NativeCloudScratch.recordRows).union(NativeCloudScratch.bootRows)
    }
    /// Lane F's boot files (lean scope item 8, row I09) are switched on. False in the app until proven.
    static var bootFilesOn: Bool { enabledRows.contains(CloudBootFilesFormat.inventoryRow) }
    static var memoryRows: [String] { CloudBrainMemoryFormat.inventoryRows.filter(enabledRows.contains) }
    /// Lane A2's rows that are switched on (lean scope item 7): I11 the project list, I10 agents with their
    /// instruction files. Empty in the app until they are proven; the scratch plan's `"records": true` in a debug build.
    static var recordRows: Set<String> { enabledRows.intersection(BackendCloudLeanRecords.rows) }
    /// Lane L3's rows that are switched on: tasks (I12) and settings (I21).
    static var kindsRows: Set<String> { enabledRows.intersection(BackendCloudKinds.rows) }
    /// Same everywhere (15 Nov): the switched-on rows this device keeps in sync, after his "Keep in sync on this Mac"
    /// choices (a kind off here is not started here; the account's shared marks, I05, always are).
    static func rowsHere(_ dataRoot: URL) -> Set<String> { NativeCloudSyncChoices.load(dataRoot: dataRoot).rows(enabledRows) }

    /// Project folders (19 Nov): every project of this Mac whose folder is chosen, real, and inside the home folder (never
    /// the home itself), by its key. The same project id gives the same key on every Mac.
    static func projectFolderRoots(_ places: [BackendCloudBootFilesPlace], home: URL = FileManager.default.homeDirectoryForCurrentUser) -> [String: URL] {
        let homePath = home.resolvingSymlinksInPath().standardizedFileURL.path
        var roots: [String: URL] = [:]
        for place in places where place.kind == .project && place.chosen {
            let root = place.root.resolvingSymlinksInPath().standardizedFileURL
            guard root.path.hasPrefix(homePath + "/"), CloudProjectFoldersRules.realFolder(root) else { continue }
            roots[CloudProjectFoldersRules.key(projectId: place.identity)] = root
        }
        return roots
    }

    /// Every domain SYNC may admit as brain content: only switched-on rows (finding 27: built in steps).
    static var brainDomains: Set<String> {
        let rows = enabledRows
        var domains: Set<String> = []
        for row in CloudBrainMemoryFormat.inventoryRows where rows.contains(row) { domains.insert(CloudBrainMemoryFormat.domain(row)) }
        for row in CloudBrainFilesFormat.inventoryRows where rows.contains(row) { domains.insert(CloudBrainFilesFormat.domain(row)) }
        if rows.contains("paths") { domains.insert("machines/paths") }
        domains.formUnion((try? BackendCloudLeanRecords.domains(rows)) ?? [])
        domains.formUnion((try? BackendCloudKinds.domains(rows)) ?? [])
        if rows.contains(CloudFolderFormat.inventoryRow) { domains.insert(CloudFolderFormat.domain) }
        if rows.contains(CloudArtifactsFormat.inventoryRow) { domains.insert(CloudArtifactsFormat.domain) }
        if rows.contains(CloudProjectFoldersRules.inventoryRow) { domains.insert(CloudFileKind.projectFolders.domain) }
        if rows.contains(BackendCloudPrograms.inventoryRow) { domains.insert(BackendCloudPrograms.domain) }
        domains.insert("backup")
        domains.formUnion(BackendCloudReleasedChats.domains)
        if rows.contains(CloudTaskFilesRules.inventoryRow) { domains.insert(CloudFileKind.taskFiles.domain) }
        if rows.contains(CloudRoutinesRules.inventoryRow) { domains.insert(CloudFileKind.routines.domain) }
        if rows.contains(CloudDevProcessRules.inventoryRow) { domains.insert(CloudFileKind.devProcesses.domain) }
        return domains
    }

    /// M11: the ONE serialised place where memory sync is enabled and stopped for one signed-in identity.
    /// Every step runs in this actor; a stop bumps the generation, so an enable that was waiting can never switch
    /// capture back on or leave pumps running after sign-out or a closed gate.
    actor Running {
        struct Context: Sendable {
            let engine: any CloudOutboxPort; let deviceId: String; let subjectHash: String; let dataRoot: URL; let displayName: String?
            /// The app's live owners for lane A2's rows (the project registry, the task configuration); nil = those
            /// rows are not built in this run.
            var records: NativeCloudRecordsLive? = nil
            /// True once the person has trusted, by a press in this Mac's own window, at least one device other than
            /// this Mac (this Mac's trusted list answers). Without it lane A2 keeps a new agent's project and seat waiting.
            /// nil answer = this Mac's trusted list could not be read (lane A2 then waits instead of deciding).
            var firstArrivalConfirmed: (@Sendable () async -> Bool?)? = nil
            var arrival: NativeArrivalCoordinator? = nil
            var arrivalTaskLinks: BackendArrivalE2Tasks.Links? = nil
            var content: (any CloudContentPort)? = nil
            var code: NativeCloudReleasedCode.Ports? = nil
        }
        nonisolated let accountBinding = CloudArrivalWriteLifetime()
        init(context: Context? = nil) { self.context = context }
        private let releasedChats = NativeCloudReleasedChats()
        private var activation: BackendCloudBrainMemoryActivation?
        /// One renewal per active account. The memory pump sleeps on events when idle, so it cannot promise a
        /// 12-hour announcement by itself. This deadline reuses its writer/clock, not another transport or setting.
        private var deleteRuleRenewal: Task<Void, Never>?
        private var deleteRuleLaunchPending = true
        /// Lane A2's projects and agents for this identity, once built. Stopped and dropped at sign-out.
        private var records: BackendCloudLeanRecords?
        /// Lane F's boot files for this identity, once built.
        private var boot: BackendCloudBootFiles?
        /// Lane L3's tasks and settings for this identity, once built.
        private var kinds: BackendCloudKinds?
        private let programs = NativeCloudPrograms.Slot()
        /// Lane L3's Cloud folder for this identity, once built.
        private var cloudFolder: BackendCloudFolder?
        /// Lane L3 slice 2: artifacts for this identity, once built.
        private var artifacts: BackendCloudArtifacts?
        var codeBackup: BackendCloudCodeBackup?
        /// Lane L3 slice 2: the ONE daily send budget of the Cloud folder and artifacts on this Mac (200 MB together).
        private var dayBudget: CloudDayBudget?
        private func budget(_ context: Context) -> CloudDayBudget {
            if let dayBudget { return dayBudget }
            let made = CloudDayBudget(file: NativeCloudLaunch.folder(context.dataRoot).appendingPathComponent(context.subjectHash + "/file-day-budget.json"))
            dayBudget = made
            return made
        }
        private var enabling = false
        private var context: Context?
        private var generation = 0
        private var arrivalGeneration = CloudArrivalWriteLifetime()
        private var arrivalAccountLifetime: CloudArrivalWriteLifetime?
        func arrivalBindingOwners(subjectHash: String, lifetime: CloudArrivalWriteLifetime) throws -> NativeArrivalB1Files.AccountOwners {
            guard !stopped, let context, context.subjectHash == subjectHash else { throw ArrivalFailure.identityMismatch }
            try accountBinding.check()
            try lifetime.check()
            try arrivalGeneration.check()
            if let bound = arrivalAccountLifetime, bound !== lifetime { throw ArrivalFailure.identityMismatch }
            arrivalAccountLifetime = lifetime
            return .init(boot: boot, cloudFolder: cloudFolder, artifacts: artifacts, records: records, kinds: kinds,
                projectFolders: projectFolders, generation: arrivalGeneration)
        }
        private var arrivalSourceLifetime = CloudArrivalWriteLifetime()
        private var arrivalSourceEngine: BackendArrivalComposition.Engine?
        private var arrivalPaths: BackendCloudBrainPaths?
        private var arrivalArchive: BackendCloudConversationArchive?
        private var arrivalPathProof: NativeArrivalPathVerification?
        private var arrivalLinksTask: Task<BackendArrivalE2Tasks.Links, Error>?

        private var arrivalTaskStoreOwner: (store: BackendTaskStore, account: CloudArrivalWriteLifetime, attachment: CloudArrivalWriteLifetime)?
        private var arrivalTaskFileOwner: (engine: BackendArrivalComposition.Engine, adapter: BackendArrivalTaskLinks.Files, attachment: CloudArrivalWriteLifetime)?

        /// The account's existing outbox/content and task store are retained here, beside S2.
        /// No factory opens another store or substitutes a successful empty source.
        func arrivalSourceOwners(_ wave: NativeArrivalWaveContext, home: URL) throws -> NativeArrivalRetainedSources {
            guard wave.shared.capabilities.enabled, wave.shared.capabilities.storageEntitled else { throw ArrivalFailure.unavailable }
            try Task.checkCancellation()
            let hash = NativeCloudApplication.subjectHash(issuer: wave.configuration.issuer, userId: wave.shared.subject)
            let owners = try arrivalBindingOwners(subjectHash: hash, lifetime: wave.shared.lifetime)
            guard let context, context.dataRoot == wave.dataRoot,
                context.deviceId == wave.shared.device.deviceId,
                let content = context.content, let task = context.records?.taskStore, let registry = context.records?.registry,
                wave.shared.capabilities.enabled, wave.shared.capabilities.storageEntitled else { throw ArrivalFailure.unavailable }
            if let engine = arrivalSourceEngine, engine !== wave.shared.engine { throw ArrivalFailure.identityMismatch }
            return try wave.shared.lifetime.withMutation {
              try owners.generation.withMutation {
                let subject = CloudSubject(issuer: wave.configuration.issuer, sub: wave.shared.subject)
                let directory = NativeCloudLaunch.folder(context.dataRoot).appendingPathComponent(hash, isDirectory: true)
                if arrivalPaths == nil {
                    let sourceLifetime = arrivalSourceLifetime
                    let proof = NativeArrivalPathVerification(subject: subject.sub,
                        account: wave.shared.lifetime, attachment: arrivalSourceLifetime,
                        verifyEntry: { [weak self] entry, destination in
                            guard let self else { throw CancellationError() }
                            return try await self.arrivalVerifyPathEntry(entry, destination: destination,
                                account: wave.shared.lifetime, attachment: sourceLifetime)
                        })
                    let made = try BackendCloudBrainPaths(file: directory.appendingPathComponent("paths.json"),
                        allowedRoots: [home, context.dataRoot], subject: subject, deviceId: context.deviceId,
                        outbox: context.engine, verifyRestore: { plan, receipt in try await proof.verify(plan, receipt: receipt) },
                        now: { context.engine.serviceTime() ?? CloudSyncBytes.now() }, registry: registry, lifetime: wave.shared.lifetime)
                    arrivalPaths = made
                    arrivalPathProof = proof
                }
                if arrivalArchive == nil {
                    arrivalArchive = try BackendCloudConversationArchive(directory: directory.appendingPathComponent("conversations", isDirectory: true),
                        content: content, subjectHash: hash)
                }
                guard let paths = arrivalPaths, let archive = arrivalArchive, let proof = arrivalPathProof else {
                    throw ArrivalFailure.unavailable
                }
                arrivalSourceEngine = wave.shared.engine
                return NativeArrivalRetainedSources(paths: paths, archive: archive, task: task,
                generation: owners.generation, pathProof: proof)
              }
            }
        }
        private func arrivalVerifyPathEntry(_ entry: ArrivalEntry, destination: URL,
            account: CloudArrivalWriteLifetime, attachment: CloudArrivalWriteLifetime) async throws -> Bool {
            guard !stopped, arrivalAccountLifetime === account, arrivalSourceLifetime === attachment else { throw CancellationError() }
            try account.check()
            try attachment.check()
            try arrivalGeneration.check()
            let custody: BackendArrivalB1FileAuthority.Custody
            switch entry.kind {
            case "project-folders":
                guard let projectFolders else { throw ArrivalFailure.unavailable }
                custody = try await projectFolders.arrivalFileCustody()
            case "rules":
                guard let boot else { throw ArrivalFailure.unavailable }
                custody = try await boot.arrivalFileCustody()
            default: throw ArrivalFailure.unavailable
            }
            guard !stopped, arrivalAccountLifetime === account, arrivalSourceLifetime === attachment else { throw CancellationError() }
            try account.check()
            try attachment.check()
            try arrivalGeneration.check()
            return try custody.verify(entry, destination: destination)
        }

        func arrivalInstallTaskLinks(_ shared: BackendArrivalComposition.AttachmentContext) async throws {
            // S2 has already bound this account; links retain that owner's originals and file receipts.
            guard let active = context, let lifetime = arrivalAccountLifetime, lifetime === shared.lifetime,
                !stopped, let store = active.records?.taskStore else { throw ArrivalFailure.unavailable }
            try lifetime.check()
            try arrivalGeneration.check()
            if active.arrivalTaskLinks != nil { return }
            let local = arrivalGeneration
            let work: Task<BackendArrivalE2Tasks.Links, Error>
            if let task = arrivalLinksTask { work = task }
            else {
                work = Task {
                    let account = try CloudBrainAgentsAccount(subjectHash: active.subjectHash, deviceID: active.deviceId)
                    try await store.arrivalActivate(account: account, keyEpoch: shared.capabilities.unlock.brainEpoch,
                      lifetime: lifetime, enabled: { local.isActive && NativeCloudSyncChoices.isOn(.tasks, dataRoot: active.dataRoot) })
                    let attachment = try await store.arrivalLinkAttachment(account: lifetime)
                    try local.check()
                    arrivalTaskStoreOwner = (store, lifetime, attachment)
                    let content = try await shared.engine.arrivalContent()
                    let links = try await BackendArrivalTaskLinks.make(owner: store, content: content, lifetime: lifetime)
                    let check: @Sendable () async throws -> Void = {
                      try lifetime.check(); try local.check(); try await shared.check()
                    }
                    let originals: @Sendable () async throws -> [CloudOperation] = {
                      try await self.arrivalTaskFileOriginals(epoch: shared.capabilities.unlock.brainEpoch)
                    }
                    if let existing = arrivalTaskFileOwner, existing.engine === shared.engine {
                      try await existing.adapter.rebind(attachment: local, check: check, originals: originals)
                      try local.check()
                      arrivalTaskFileOwner = (shared.engine, existing.adapter, local)
                    } else {
                      let files = BackendArrivalTaskLinks.Files(store: store, content: content,
                        stage: try await shared.engine.arrivalReceiveStage(), subject: shared.subject,
                        epoch: shared.capabilities.unlock.brainEpoch, attachment: local, check: check, originals: originals)
                      arrivalTaskFileOwner = (shared.engine, files, local)
                      do { try await shared.engine.attach(files.attachment()) }
                      catch {
                        if arrivalTaskFileOwner?.adapter === files { arrivalTaskFileOwner = nil }
                        throw error
                      }
                    }
                    return NativeArrivalTaskLinkBinding.bind(links, account: lifetime, attachment: local)
                }
                arrivalLinksTask = work
            }
            do {
                let links = try await work.value
                try lifetime.check()
                try local.check()
                guard !stopped, arrivalAccountLifetime === lifetime, arrivalGeneration === local else { throw CancellationError() }
                self.context?.arrivalTaskLinks = links
                arrivalLinksTask = nil
            } catch {
                if arrivalGeneration === local { arrivalLinksTask = nil }
                throw error
            }
        }

        func arrivalTaskLinkSupplier(lifetime: CloudArrivalWriteLifetime) throws -> BackendArrivalE2Tasks.Links {
            guard !stopped, arrivalAccountLifetime === lifetime, let links = context?.arrivalTaskLinks else { throw ArrivalFailure.unavailable }
            try lifetime.check()
            try arrivalGeneration.check()
            return links
        }

        func arrivalDetachSources(lifetime: CloudArrivalWriteLifetime,
            generation expected: CloudArrivalWriteLifetime, engine: BackendArrivalComposition.Engine? = nil) async {
            guard arrivalAccountLifetime === lifetime else { return }
            if let engine { guard arrivalSourceEngine === engine else { return } }
            else { guard arrivalGeneration === expected else { return } }
            arrivalGeneration.invalidate()
            arrivalGeneration = CloudArrivalWriteLifetime()
            arrivalAccountLifetime = nil
            await stopArrivalSources()
        }

        private func stopArrivalLinks() async {
            let task = arrivalLinksTask
            let files = arrivalTaskFileOwner
            let owner = arrivalTaskStoreOwner
            arrivalTaskStoreOwner = nil
            owner?.attachment.invalidate()
            arrivalLinksTask = nil
            task?.cancel()
            // Clear only this Running's references; a replacement Running owns its own binding.
            context?.arrivalTaskLinks = nil
            if let files { await files.adapter.suspend(attachment: files.attachment) }
            await arrivalPathProof?.clear()
            if let task { _ = await task.result }
            if let owner { await owner.store.arrivalRetireLinkDelivery(account: owner.account, attachment: owner.attachment) }
        }
        private func stopArrivalSources() async {
            arrivalSourceLifetime.invalidate()
            arrivalSourceLifetime = CloudArrivalWriteLifetime()
            let proof = arrivalPathProof
            arrivalPathProof = nil
            arrivalArchive = nil
            arrivalPaths = nil
            arrivalSourceEngine = nil
            let files = arrivalTaskFileOwner
            await stopArrivalLinks()
            if let files, arrivalTaskFileOwner?.adapter === files.adapter { arrivalTaskFileOwner = nil }
            await proof?.stop()
        }
        private var stopped = false
        func attach(_ context: Context) async {
            guard !stopped, accountBinding.isActive else { return }
            self.context = context
            let choice = NativeCloudLaunch.memoryChoice(dataRoot: context.dataRoot, subjectHash: context.subjectHash)
            await MainActor.run {
                NativeCloudAccount.shared.memoryIncluded = choice
                NativeCloudSyncChoices.shared.use(dataRoot: context.dataRoot)
            }
            await context.arrival?.attach()
        }

        /// These are the activated owners themselves, so retrying setup never leaves Arrival
        /// reading a second database, a reconstructed folder URL or a pending-own-only export.
        func arrivalRecordSources(kind: String, keyEpoch: Int) async throws -> [BackendArrivalRecords.Source] {
            guard !stopped, let context else { throw CancellationError() }
            let choice: CloudSyncKind
            switch kind {
            case "memory": choice = .memory
            case "seats": choice = .agents
            case "settings": choice = .settings
            case "tasks": choice = .tasks
            default: throw ArrivalFailure.unavailable
            }
            guard NativeCloudSyncChoices.isOn(choice, dataRoot: context.dataRoot) else { throw ArrivalFailure.unavailable }
            switch kind {
            case "memory":
                guard let activation else { throw ArrivalFailure.unavailable }
                return try await activation.arrivalSources(keyEpoch: keyEpoch)
            case "seats":
                guard let source = try records?.arrivalSeats(keyEpoch: keyEpoch) else { throw ArrivalFailure.unavailable }
                return [source]
            case "settings":
                guard let source = try kinds?.arrivalSettings(keyEpoch: keyEpoch) else { throw ArrivalFailure.unavailable }
                return [source]
            case "tasks":
                guard let lifetime = arrivalAccountLifetime else { throw ArrivalFailure.unavailable }
                let links = try arrivalTaskLinkSupplier(lifetime: lifetime)
                try await links.check()
                guard let source = try kinds?.arrivalTasks(keyEpoch: keyEpoch, links: links, lifetime: lifetime) else {
                    throw ArrivalFailure.unavailable
                }
                return [source]
            default:
                // An unbound kind cannot be an exhaustive empty source. Task links and file kinds
                // attach their owning sources separately; they never pass through a record guess.
                throw ArrivalFailure.unavailable
            }
        }

        private func arrivalTaskFileOriginals(epoch: Int) async throws -> [CloudOperation] {
            let sources = try await arrivalRecordSources(kind: "tasks", keyEpoch: epoch)
            var operations: [CloudOperation] = []
            for source in sources {
                let cut = CloudSnapshotCut(snapshotId: UUID().uuidString.lowercased(), at: CloudSyncBytes.now(), watermarks: [:])
                for try await page in await source.pages(cut: cut) {
                    for entry in page.entries where entry.removed == nil {
                        operations.append(try CloudWire.decode(CloudOperation.self,
                          from: CloudWire.canonical(CloudValue(entry.payload.raw["legacyOperation"]))))
                    }
                }
            }
            return operations
        }

        func arrivalDisposition(_ entry: ArrivalEntry) async throws -> ArrivalLocalDisposition {
            guard !stopped, let context else { throw CancellationError() }
            if ["memory", "seats", "tasks"].contains(entry.kind) {
                guard let lifetime = arrivalAccountLifetime else { throw ArrivalFailure.unavailable }
                let owners = try arrivalBindingOwners(subjectHash: context.subjectHash, lifetime: lifetime)
                return try await NativeArrivalB9Keepers.recordDisposition(entry, owners: owners, lifetime: lifetime)
            }
            let choice: CloudSyncKind
            switch entry.kind {
            case "memory": choice = .memory
            case "seats": choice = .agents
            case "settings": choice = .settings
            case "tasks": choice = .tasks
            default: throw ArrivalReceiveFailure.unsupportedPlacement
            }
            guard NativeCloudSyncChoices.isOn(choice, dataRoot: context.dataRoot) else { return .syncOff }
            if entry.kind == "memory" {
                guard DeckMemoryCenter.shared.isReady, let store = DeckMemoryCenter.shared.store as? DeckMemoryStore else {
                    throw ArrivalFailure.unavailable
                }
                let operation = try CloudWire.decode(CloudOperation.self,
                    from: CloudWire.canonical(CloudValue(entry.payload.raw["legacyOperation"])))
                guard operation.source.recordId.hasPrefix("file/") else { return .required }
                let path = String(operation.source.recordId.dropFirst(5))
                if let mark = try await store.notHere().first(where: {
                    $0.item.place == path || $0.item.id == "memory:" + path
                }) {
                    return mark.mark == .notOnThisMac ? .notOnThisDevice : .onlyOnThisDevice
                }
            }
            return .required
        }
        /// A "Keep in sync on this Mac" switch moved: every part stops (nothing is deleted anywhere) and the parts that
        /// are on start again, each by its own joining rule, so a kind switched on again joins like a device that was off.
        func choicesChanged() async {
            guard let context, !stopped else { return }
            let routinesStayInSync = NativeCloudBrainRegistration.rowsHere(context.dataRoot).contains(CloudRoutinesRules.inventoryRow)
            await pauseMemory(keepRoutinesGated: routinesStayInSync)
            try? await enable()
        }
        /// "See what is in your Cloud": the sync store's local read. nil before this identity's sync core exists;
        /// it is never built for this read.
        func contents(limit: Int) async -> CloudSyncContents? {
            guard let context, !stopped else { return nil }
            do {
                let read = try await context.engine.contents(limit: limit)
                contentsFailureSaid = false
                return read
            } catch {
                // Said once until it works again: the open page asks every three seconds.
                if !contentsFailureSaid { CloudSyncDiagnostics.shared.info("cloud contents: what is in the Cloud could not be read (" + CloudSyncDiagnostics.kind(error) + ")") }
                contentsFailureSaid = true
                return nil
            }
        }
        private var contentsFailureSaid = false
        /// The Cloud page switch (N6). No → Yes starts the first snapshot; Yes → No stops uploading and deletes nothing in Cloud.
        func setChoice(_ include: Bool) async {
            guard let context, !stopped else { return }
            NativeCloudLaunch.setMemoryChoice(include, dataRoot: context.dataRoot, subjectHash: context.subjectHash)
            await MainActor.run { NativeCloudAccount.shared.memoryIncluded = include }
            if include { try? await enable() } else { await pauseMemory() }
        }
        /// Starts what is switched on for this identity, in one order: memory first, then projects and agents (the
        /// sync core takes one setup at a time). Safe to call again: each part starts once.
        func enable() async throws {
            // One at a time: a second call while one is under way (the page opening while the memory question is
            // still on screen) sets nothing up twice. Proof 2 (13 Nov): it is not lost either: a folder chosen or
            // files that arrived meanwhile are looked at once more as soon as the running call ends.
            guard !stopped, context != nil else { return }
            guard !enabling else { enableAgain = true; return }
            enabling = true
            sourceSetupFailure = nil
            defer { enabling = false; finishSourceSetupWaiters() }
            repeat {
                enableAgain = false
                do { try await enableOnce() }
                catch {
                    sourceSetupFailure = error
                    if !stopped { await context?.arrival?.event("sources.ready") }
                    throw error
                }
                if !stopped { await context?.arrival?.event("sources.ready") }
            } while enableAgain && !stopped
        }
        private var sourceSetupWaiters: [UUID: CheckedContinuation<Void, Error>] = [:]
        private var sourceSetupFailure: (any Error)?
        func arrivalWaitForSetup() async throws {
            try Task.checkCancellation()
            guard !stopped else { throw CancellationError() }
            if !enabling { try await enable(); return }
            let id = UUID()
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                    if Task.isCancelled { continuation.resume(throwing: CancellationError()) }
                    else { sourceSetupWaiters[id] = continuation }
                }
            } onCancel: { Task { await self.cancelSourceSetupWaiter(id) } }
        }
        private func cancelSourceSetupWaiter(_ id: UUID) {
            sourceSetupWaiters.removeValue(forKey: id)?.resume(throwing: CancellationError())
        }
        private func finishSourceSetupWaiters() {
            let waiting = sourceSetupWaiters.values
            sourceSetupWaiters.removeAll()
            for continuation in waiting {
                if stopped { continuation.resume(throwing: CancellationError()) }
                else if let sourceSetupFailure { continuation.resume(throwing: sourceSetupFailure) }
                else { continuation.resume() }
            }
        }
        private var enableAgain = false
        private func enableOnce() async throws {
            guard !stopped, let context else { return }
            // Sync trust core review, hand-back 4: on a Mac that has just signed in, nothing of its own is set up (no
            // baseline is cut or sent) until the person has answered the new-Mac sheet. The answer calls
            // `newMacAnswered()`, which comes back here.
            guard await MainActor.run(body: { !NativeCloudAccount.shared.newMacPending }) else { return }
            // 26 Nov (MacBook): one kind failing no longer stops the kinds after it, and each failure names its step.
            // 13 Nov blocker: a setup that stops is never silent, and it is tried again by itself.
            let failed = try await CloudSetupSteps.run([
                ("memory", { try await self.enableMemory(context); await self.startDeleteRuleAnnouncements() }),
                ("projects and agents", { try await self.enableRecords(context) }),
                ("AI instruction files", { try await self.enableBoot(context) }),
                ("tasks and settings", { try await self.enableKinds(context) }),
                ("AI programs", { if await self.useCloudHere(context) { try await self.programs.enable(context, account: self.accountBinding) } }),
                ("Cloud folder", { try await self.enableCloudFolder(context) }),
                ("artifacts", { try await self.enableArtifacts(context) }),
                ("project folders", { try await self.enableProjectFolders(context) }),
                ("code", { if await self.useCloudHere(context) { try await self.enableReleasedCode(context) } }),
                ("sessions and chats", { try await self.releasedChats.enable(context) }),
                ("task files", { try await self.enableTaskFiles(context) }),
                ("routines and dev processes", { try await self.enableBackground(context) }),
            ], report: { step, error in _ = CloudSyncDiagnostics.shared.reportStep(step, error) })
            await announceKindsOffHere(context)
            if let failed {
                scheduleSetupRetry()
                throw failed
            }
            setupRetries = 0
        }
        /// 15 Dec (SYNC-WRITES.md, part 10): a file kind sends nothing of this Mac's own before it has read the Cloud once. That
        /// read was asked for inside the setup and refused whenever sync was busy, so with a long queue project folders,
        /// routines and dev processes never began. It waits its turn now, beside the setup, and goes on until it had it.
        private var firstReads: [ObjectIdentifier: Task<Void, Never>] = [:]
        /// The Macs a kind waits for, by the names the page shows.
        private static func whoWaits(_ feature: String, format: Int) -> @Sendable () async -> [String] {
            {
                guard let store = await MainActor.run(body: { DeckMemoryCenter.shared.isReady ? DeckMemoryCenter.shared.store as? DeckMemoryStore : nil }) else { return [] }
                let ids = await store.cloudFeatureMacsWaiting(feature, format: format)
                return await MainActor.run {
                    ids.map { id in
                        NativeCloudAccount.shared.snapshot.devices.first { $0.deviceId.lowercased() == id.lowercased() }
                            .flatMap { BackendCloudContentsWords.plain($0.shownName) } ?? "One of your devices"
                    }
                }
            }
        }
        private func readCloudFirst(_ name: String, _ owner: BackendCloudFolder, _ context: Context) async {
            guard (try? await owner.hasReadCloud()) != true else { return }
            let key = ObjectIdentifier(owner), engine = context.engine
            guard firstReads[key] == nil, !stopped else { return }
            firstReads[key] = Task { [weak self] in
                while !Task.isCancelled {
                    do {
                        // 15 Dec (part 11): after a fresh start nothing comes in, so nothing is read, until every Mac has updated.
                        while await owner.arrivalsWait() { try await Task.sleep(nanoseconds: 60 * 1_000_000_000) }
                        try await engine.firstRead(owner: name, domains: [owner.profile.domain])
                        try Task.checkCancellation()
                        try await owner.markCloudRead()
                        break
                    } catch is CancellationError { break }
                    catch {
                        _ = CloudSyncDiagnostics.shared.report(name + ": the first Cloud read", error)
                        try? await Task.sleep(nanoseconds: 300 * 1_000_000_000)
                    }
                }
                await self?.firstReadEnded(key, owner)
            }
        }
        /// `owner` is held until here, so its key cannot name another one meanwhile.
        private func firstReadEnded(_ key: ObjectIdentifier, _ owner: BackendCloudFolder) { firstReads[key] = nil }
        private func dropFirstRead(_ owner: BackendCloudFolder?) {
            guard let owner else { return }
            firstReads.removeValue(forKey: ObjectIdentifier(owner))?.cancel()
        }
        /// Code backup's start, with its first read, runs beside the setup too.
        var codeStart: Task<Void, Never>?
        private var setupRetries = 0
        private var setupRetry: Task<Void, Never>?
        /// 26 Nov: never gives up (before: six tries, then nothing until the Cloud page was opened). The pause grows
        /// to ten minutes and stays there; a stop or sign-out ends it (`generation`, `stopped`).
        private func scheduleSetupRetry() {
            guard !stopped, setupRetry == nil else { return }
            let delay = CloudSetupSteps.retryDelay(attempt: setupRetries), mine = generation
            setupRetries += 1
            setupRetry = Task { [weak self] in
                try? await Task.sleep(nanoseconds: delay * 1_000_000_000)
                await self?.retrySetup(generation: mine)
            }
        }
        private func retrySetup(generation mine: Int) async {
            setupRetry = nil
            guard mine == generation, !stopped else { return }
            try? await enable()
        }
        /// Boot files (lane F, lean scope item 8), after memory and after projects. They follow the "Use Cloud here"
        /// answer, memory rows on or not: a Mac whose person said "Not now" sends and applies nothing. Called again (the
        /// Cloud page opened, a session ended, the app came to the front) it hands lane F the current folders and
        /// has it look at them; lane F has no watcher and no timer of its own.
        private func enableBoot(_ context: Context) async throws {
            guard NativeCloudBrainRegistration.rowsHere(context.dataRoot).contains(CloudBootFilesFormat.inventoryRow), !stopped else { return }
            // Security look (13 Nov): the "Use Cloud here" answer governs boot files whether or not memory rows are
            // on: no answer yet = the question is asked; "Not now" = nothing is sent or applied.
            guard await useCloudHere(context), !stopped else { return }
            // Decker's ruling on S2: the folder chosen for each project's AI instruction files, kept on this Mac only.
            let foldersFile = NativeCloudBootPlaces.choicesFile(dataRoot: context.dataRoot, subjectHash: context.subjectHash)
            let found = await NativeCloudBootPlaces.current(file: foldersFile)
            let places = found.places, choices = found.choices
            let automatic = await MainActor.run { NativeCloudAccount.shared.trustMode == .account }
            if let existing = boot {
                await existing.setAutoAccept(automatic)
                // `setPlaces` is the look. 15 Dec (SYNC-CPU.md): a second whole look followed it at once, at every app switch
                // and session end; now only a folder that misses a file is looked at again, after its three seconds.
                do {
                    try await existing.setPlaces(places)
                    try await existing.lookAgainAtMissing()
                } catch is CancellationError {} catch {
                    // As before: the folders it already had are still looked at.
                    _ = CloudSyncDiagnostics.shared.report("ai files: looking at this Mac's folders", error)
                    try? await existing.refresh()
                }
                await MainActor.run { NativeCloudBoot.shared.update(places: places, choices: choices) }
                return
            }
            let mine = generation
            let engine = context.engine
            let made = try BackendCloudBootFiles(deviceId: context.deviceId,
                stateRoot: NativeCloudLaunch.folder(context.dataRoot).appendingPathComponent(context.subjectHash + "/boot-files", isDirectory: true),
                now: { engine.serviceTime() ?? Int64(Date().timeIntervalSince1970 * 1000) })
            boot = made
            await made.watchPlaces()
            await made.setAutoAccept(automatic)
            await made.setFileKindsGate { await NativeCloudFileKindsGate.open() }
            await NativeCloudAISettings.attachBoot(made, subjectHash: context.subjectHash)
            await made.setHomeResolver { kind, identity in try await NativeCloudBootPlaces.resolveHome(kind, identity: identity, file: foldersFile) }
            await made.setProjectResolver { project, root in try await NativeCloudBootPlaces.resolveProject(project, root: root, file: foldersFile) }
            await made.setSetupKeeper { root in BackendAISetupKeeper.align(project: root) }
            // Delete rule (L2): gate, which Macs announced the rule, and one name per Mac, before the first engine event.
            await made.setDeleteRuleGate(NativeCloudFolder.deleteRuleIsOpen)
            await made.setDeleteRuleAnnounced(NativeCloudFolder.deleteRuleAnnounced)
            await made.setMacName(NativeCloudDeleteNames.macName)
            // Proof 2 (13 Nov): files from another device are applied by themselves as they arrive (lane F settles a
            // place it has); the list and the places are then looked at again, with no page visit. A project that gets
            // its first folder (made here, or chosen for a project that came from Cloud) does the same.
            // 14 Dec (MacBook, 0.23.6.7): the notice re-ran the whole setup for EVERY applied pack (a full look over
            // ~23,860 files under the owner's lock), so each next pack waited minutes and the app sat at 200-450% CPU.
            // The pack's own paths are already settled by `applyPrepared`; the list is read again here. Full looks stay
            // on app start, the app coming forward, a session ending and the Cloud page opening.
            await made.setArrivalNotice { await MainActor.run { NativeCloudBoot.shared.refresh() } }
            if !watchingFolders, let registry = BackendPROJRegistry.installed {
                watchingFolders = true
                await registry.cloudLeanWhenFolderAdded { [weak self] in
                    guard let self, await self.bootRunning() else { return false }
                    await MainActor.run { NativeCloudBrainRegistration.pageOpened() }
                    return true
                }
            }
            // 14 Dec (SYNC-UPLOADER.md, B): a version released from the kind-waiting backlog goes to history; only the
            // newest of each file is decided, once nothing of that backlog waits. Set before the first arrival.
            if let sync = engine as? CloudSyncEngine {
                await made.setBacklogWaits { seq in
                    do { return try await sync.backlogWaits(after: seq, domain: CloudBootFilesFormat.domain) }
                    catch {
                        CloudSyncDiagnostics.shared.info("ai files: could not read whether older packs still wait (" + CloudSyncDiagnostics.kind(error)
                            + "); an arrival follows the usual rule and held versions wait for the next look")
                        return nil
                    }
                }
            }
            do { try await made.start(outbox: engine, subjectHash: context.subjectHash) }
            catch { if boot === made { boot = nil }; throw error }
            // 14 Dec (SYNC-DRAIN.md, Decker): copies of an AI app's own bin and cache already queued by an earlier build
            // leave the send queue (never sent; nothing deleted, no removal made). Once per start; later ones are never
            // queued (`CloudBootFilesRules.appsOwn`).
            if let sync = engine as? CloudSyncEngine {
                do {
                    let left = try await sync.leaveOutQueued(domain: CloudBootFilesFormat.domain, where: { CloudBootFilesRules.appsOwnRecord($0) })
                    if left > 0 { CloudSyncDiagnostics.shared.info("ai files: \(left) queued copies of the AI apps' own bin and cache files are not sent; nothing was deleted") }
                } catch {
                    CloudSyncDiagnostics.shared.info("ai files: taking the AI apps' own bin and cache copies out of the queue did not finish ("
                        + CloudSyncDiagnostics.kind(error) + "); it is tried again at the next start")
                }
            } else {
                CloudSyncDiagnostics.shared.info("ai files: this send queue is not the Cloud sync engine; queued bin and cache copies were not looked at, "
                    + "and versions from a waiting backlog follow the usual rule")
            }
            // What Cloud already holds comes in first (it waits), so identical files are not sent again and a
            // differing local file is listed instead of going up as a rival.
            _ = try? await engine.pull()
            try? await made.setPlaces(places)
            // A stop that landed meanwhile wins: undo at once.
            if mine != generation || stopped { await stopBoot(); return }
            await MainActor.run { NativeCloudBoot.shared.attach(made, places: places, choices: choices, foldersFile: foldersFile) }
            await NativeCloudReleasedProgressOwners.bind(boot: made, to: engine, lifetime: accountBinding)
        }
        /// Tasks and settings (lane L3), after projects (a task waits for its project). They follow the "Use Cloud here"
        /// answer like projects and agents. Nothing from the Cloud starts work: a task arrives stopped and unassigned.
        private func enableKinds(_ context: Context) async throws {
            let rows = NativeCloudBrainRegistration.rowsHere(context.dataRoot).intersection(BackendCloudKinds.rows)
            guard !rows.isEmpty, !stopped, let live = context.records else { return }
            guard await useCloudHere(context), !stopped else { return }
            let engine = context.engine
            if let existing = kinds {
                if !(await existing.activation.isRunning) { try await existing.activation.start(outbox: engine) }
                return
            }
            let mine = generation
            let registry = live.registry
            guard let made = try BackendCloudKinds.make(enabledRows: rows, cloudFolder: NativeCloudLaunch.folder(context.dataRoot),
                subjectHash: context.subjectHash, deviceId: context.deviceId, serviceTime: { engine.serviceTime() },
                taskStore: live.taskStore,
                projects: {
                    guard let registry, let all = try? await registry.projects() else { return nil }
                    return all.map { BackendCloudKindsProject(id: $0.id, folders: $0.folders) }
                },
                appSettings: live.appSettings, state: live.state, tasksChanged: live.tasksChanged,
                settingsChanged: live.settingsChanged,
                fullAccess: { await MainActor.run { NativeCloudAccount.shared.trustMode == .account } },
                // Same everywhere (15 Nov): the screens' choices travel too, once every computer knows them.
                choices: BackendCloudKindsChoices(),
                newKindsOpen: { await NativeCloudFolder.deleteRuleIsOpen() }) else { return }
            guard mine == generation, !stopped else { return }
            // Delete rule (L4): the gate, Mac names (one name per Mac: the device list's shown name) and the service clock.
            made.tasks?.configureDeleteRule(gate: NativeCloudDeleteNames.gate, macNames: NativeCloudDeleteNames.recordMacName,
                                            serviceTime: { engine.serviceTime() })
            // Tasks everywhere: the connections to connected task systems and this Mac's CRM task links travel too.
            await made.tasks?.setConnectedSystems(live.connectedTasks, links: live.roster)
            kinds = made
            await MainActor.run { NativeCloudBrainRegistration.kinds = made }
            try await made.activation.start(outbox: engine)
            await NativeCloudReleasedProgressOwners.bind(kinds: made, to: engine, lifetime: accountBinding)
            if mine != generation || stopped { await stopKinds() }
        }
        /// The Cloud folder (lane L3 slice 1), last. It follows the "Use Cloud here" answer. Order on a Mac: the folder is
        /// made (first time only), the adapter joins, the Cloud is read (pull), and only then may this Mac's own files be
        /// recorded; the gate (every Mac understands) is asked at every look.
        private func enableCloudFolder(_ context: Context) async throws {
            guard NativeCloudBrainRegistration.rowsHere(context.dataRoot).contains(CloudFolderFormat.inventoryRow), !stopped else { return }
            guard await useCloudHere(context), !stopped else { return }
            if let existing = cloudFolder {
                // A first read that failed earlier is tried again here (the page opened, a retry).
                await readCloudFirst("Cloud folder", existing, context)
                return
            }
            let mine = generation, engine = context.engine
            let folder = NativeCloudFolder.prepare(dataRoot: context.dataRoot)
            let stateRoot = NativeCloudLaunch.folder(context.dataRoot).appendingPathComponent(context.subjectHash + "/cloud-folder", isDirectory: true)
            let made = try BackendCloudFolder(deviceId: context.deviceId, folder: folder, stateRoot: stateRoot,
                everyMacUnderstands: {
                    guard let store = await MainActor.run(body: { DeckMemoryCenter.shared.isReady ? DeckMemoryCenter.shared.store as? DeckMemoryStore : nil }) else { return false }
                    _ = try? await store.cloudFeatureAnnounce(CloudFolderFormat.feature, format: CloudFolderFormat.format)
                    return await store.cloudFeatureEveryMacUnderstands(CloudFolderFormat.feature, format: CloudFolderFormat.format)
                },
                now: { engine.serviceTime() ?? Int64(Date().timeIntervalSince1970 * 1000) })
            await made.setDeleteRuleGate(NativeCloudFolder.deleteRuleIsOpen)
            await made.setDeleteRuleAnnounced(NativeCloudFolder.deleteRuleAnnounced)
            // Review 14 Nov: the page names the Mac that keeps the gate closed, and a file kept beside another by capitals
            // names the Mac it came from.
            await made.setWhoWaits {
                guard let store = await MainActor.run(body: { DeckMemoryCenter.shared.isReady ? DeckMemoryCenter.shared.store as? DeckMemoryStore : nil }) else { return [] }
                let ids = await store.cloudFeatureMacsWaiting(CloudFolderFormat.feature, format: CloudFolderFormat.format)
                return await MainActor.run {
                    ids.map { id in
                        NativeCloudAccount.shared.snapshot.devices.first { $0.deviceId.lowercased() == id.lowercased() }
                            .flatMap { BackendCloudContentsWords.plain($0.shownName) } ?? "One of your devices"
                    }
                }
            }
            // Review 14 Nov (cost): the account's room left, as the service answered (`/state` budget `bytesLeft`).
            await made.setRoomLeft { await MainActor.run { NativeCloudAccount.shared.storageLeft } }
            // Lane L3 slice 2: one daily budget for the Cloud folder and artifacts together.
            await made.setDayBudget(budget(context))
            await made.setMacName { id in
                await MainActor.run {
                    NativeCloudAccount.shared.snapshot.devices.first { $0.deviceId.lowercased() == id.lowercased() }.flatMap { BackendCloudContentsWords.plain($0.shownName) }
                }
            }
            guard mine == generation, !stopped else { return }
            cloudFolder = made
            // 13 Dec: a start that failed is dropped, so the setup retry builds it again (before, the kept owner was
            // taken as running and this kind stayed stopped until the app restarted).
            do { try await made.start(outbox: engine, subjectHash: context.subjectHash) }
            catch { if cloudFolder === made { cloudFolder = nil }; throw error }
            // A Mac that joins reads the Cloud before it sends anything of its own.
            await readCloudFirst("Cloud folder", made, context)
            await MainActor.run { NativeCloudFolder.current = made }
            if mine != generation || stopped { await stopCloudFolder(keepRoutinesGated: true) }
        }
        private func stopCloudFolder(keepRoutinesGated: Bool) async {
            let current = cloudFolder; cloudFolder = nil
            dropFirstRead(current)
            await current?.stop()
            await MainActor.run { NativeCloudFolder.current = nil }
            await stopArtifacts()
            await stopProjectFolders()
            await stopTaskFiles()
            await stopBackground(keepRoutinesGated: keepRoutinesGated)
        }
        /// Lane L3 slice 2: artifacts, after the Cloud folder, the same way: the store is made (first time only), the
        /// owner joins, the Cloud is read (pull), and only then is anything of this Mac's own copied in and recorded; the
        /// gate (every Mac understands artifacts records) is asked at every look.
        private func enableArtifacts(_ context: Context) async throws {
            guard NativeCloudBrainRegistration.rowsHere(context.dataRoot).contains(CloudArtifactsFormat.inventoryRow), !stopped else { return }
            guard await useCloudHere(context), !stopped else { return }
            if let existing = artifacts {
                await readCloudFirst("artifacts", existing.owner, context)
                return
            }
            let mine = generation, engine = context.engine
            let subject = NativeCloudLaunch.folder(context.dataRoot).appendingPathComponent(context.subjectHash, isDirectory: true)
            let made = try BackendCloudArtifacts(deviceId: context.deviceId, store: subject.appendingPathComponent("artifacts-files", isDirectory: true),
                stateRoot: subject.appendingPathComponent("artifacts", isDirectory: true),
                everyMacUnderstands: {
                    guard let store = await MainActor.run(body: { DeckMemoryCenter.shared.isReady ? DeckMemoryCenter.shared.store as? DeckMemoryStore : nil }) else { return false }
                    _ = try? await store.cloudFeatureAnnounce(CloudArtifactsFormat.feature, format: CloudArtifactsFormat.format)
                    return await store.cloudFeatureEveryMacUnderstands(CloudArtifactsFormat.feature, format: CloudArtifactsFormat.format)
                },
                now: { engine.serviceTime() ?? Int64(Date().timeIntervalSince1970 * 1000) })
            let owner = made.owner
            await owner.setDeleteRuleGate(NativeCloudFolder.deleteRuleIsOpen)
            await owner.setDeleteRuleAnnounced(NativeCloudFolder.deleteRuleAnnounced)
            await owner.setWhoWaits {
                guard let store = await MainActor.run(body: { DeckMemoryCenter.shared.isReady ? DeckMemoryCenter.shared.store as? DeckMemoryStore : nil }) else { return [] }
                let ids = await store.cloudFeatureMacsWaiting(CloudArtifactsFormat.feature, format: CloudArtifactsFormat.format)
                return await MainActor.run {
                    ids.map { id in
                        NativeCloudAccount.shared.snapshot.devices.first { $0.deviceId.lowercased() == id.lowercased() }
                            .flatMap { BackendCloudContentsWords.plain($0.shownName) } ?? "One of your devices"
                    }
                }
            }
            await owner.setRoomLeft { await MainActor.run { NativeCloudAccount.shared.storageLeft } }
            await owner.setDayBudget(budget(context))
            await owner.setMacName { id in
                await MainActor.run {
                    NativeCloudAccount.shared.snapshot.devices.first { $0.deviceId.lowercased() == id.lowercased() }.flatMap { BackendCloudContentsWords.plain($0.shownName) }
                }
            }
            guard mine == generation, !stopped else { return }
            try await made.prepareStore()
            artifacts = made
            try await owner.start(outbox: engine, subjectHash: context.subjectHash)
            await readCloudFirst("artifacts", owner, context)
            await MainActor.run { NativeCloudArtifacts.shared.attach(made) }
            if mine != generation || stopped { await stopArtifacts() }
        }
        /// Folders that travel with a project (19 Nov): one owner over every project folder of this Mac (row I26), the Cloud
        /// folder's way (read the Cloud first, the every-Mac gate, nothing overwritten without a kept version). Called again
        /// (page opened, a project added or moved), it hands the owner the current project folders.
        private var projectFolders: BackendCloudFolder?
        /// fix11 C09: the running project folders' owner, for the Your Cloud page's "Not on this Mac · Bring back" and
        /// its Bin (`NativeCloudDeleteOwners.all`). nil while project folders are not running for this identity.
        func projectFoldersOwner() -> BackendCloudFolder? { stopped ? nil : projectFolders }
        private func enableProjectFolders(_ context: Context) async throws {
            guard NativeCloudBrainRegistration.rowsHere(context.dataRoot).contains(CloudProjectFoldersRules.inventoryRow), !stopped,
                  CloudProjectFoldersRules.isOn() else { return }
            guard await useCloudHere(context), !stopped else { return }
            let rootFile = NativeCloudLaunch.folder(context.dataRoot).appendingPathComponent(context.subjectHash + "/project-folder-roots.json")
            guard let rootOwner = await NativeCloudProjectFolderRoots.owner(file: rootFile) else { return }
            let roots = try await rootOwner.roots()
            if let existing = projectFolders {
                await existing.setRoots(roots)
                await readCloudFirst("project folders", existing, context)
                return
            }
            let mine = generation, engine = context.engine
            let subject = NativeCloudLaunch.folder(context.dataRoot).appendingPathComponent(context.subjectHash, isDirectory: true)
            let made = try BackendCloudFolder(deviceId: context.deviceId, folder: subject.appendingPathComponent("project-folders-root", isDirectory: true),
                stateRoot: subject.appendingPathComponent("project-folders", isDirectory: true), kind: .projectFolders,
                roots: CloudFolderRoots(many: roots),
                everyMacUnderstands: {
                    guard let store = await MainActor.run(body: { DeckMemoryCenter.shared.isReady ? DeckMemoryCenter.shared.store as? DeckMemoryStore : nil }) else { return false }
                    _ = try? await store.cloudFeatureAnnounce(CloudProjectFoldersRules.feature, format: CloudProjectFoldersRules.format)
                    return await store.cloudFeatureEveryMacUnderstands(CloudProjectFoldersRules.feature, format: CloudProjectFoldersRules.format)
                },
                now: { engine.serviceTime() ?? Int64(Date().timeIntervalSince1970 * 1000) })
            await made.setDeleteRuleGate(NativeCloudFolder.deleteRuleIsOpen)
            await made.setDeleteRuleAnnounced(NativeCloudFolder.deleteRuleAnnounced)
            await made.setMacName { id in
                await MainActor.run {
                    NativeCloudAccount.shared.snapshot.devices.first { $0.deviceId.lowercased() == id.lowercased() }.flatMap { BackendCloudContentsWords.plain($0.shownName) }
                }
            }
            await made.setWhoWaits(Self.whoWaits(CloudProjectFoldersRules.feature, format: CloudProjectFoldersRules.format))
            guard mine == generation, !stopped else { return }
            projectFolders = made
            await made.setRootsResolver { try await rootOwner.resolve($0) }
            // 13 Dec: a start that failed is dropped, so the setup retry builds it again (MacBook: project folders
            // stayed stopped from 13 Dec with no line, the kept owner taken as running).
            do { try await made.start(outbox: engine, subjectHash: context.subjectHash) }
            catch { if projectFolders === made { projectFolders = nil }; throw error }
            await readCloudFirst("project folders", made, context)
            if mine != generation || stopped { await stopProjectFolders() }
        }
        private func stopProjectFolders() async {
            let current = projectFolders; projectFolders = nil
            dropFirstRead(current)
            await current?.stop()
        }
        /// Files uploaded into tasks (27 Nov, row I27): the task list's own folder, the Cloud folder's way (read the Cloud
        /// first, the every-Mac gate, nothing overwritten without a kept version). A file lands where its task's row
        /// points, so the task arriving with the task rows opens it.
        private var taskFiles: BackendCloudFolder?
        private func enableTaskFiles(_ context: Context) async throws {
            guard NativeCloudBrainRegistration.rowsHere(context.dataRoot).contains(CloudTaskFilesRules.inventoryRow), !stopped,
                  let store = context.records?.taskStore else { return }
            guard await useCloudHere(context), !stopped else { return }
            if let existing = taskFiles {
                await readCloudFirst("task files", existing, context)
                return
            }
            let mine = generation, engine = context.engine
            let subject = NativeCloudLaunch.folder(context.dataRoot).appendingPathComponent(context.subjectHash, isDirectory: true)
            let made = try BackendCloudFolder(deviceId: context.deviceId, folder: store.cloudFilesFolder,
                stateRoot: subject.appendingPathComponent("task-files", isDirectory: true), kind: .taskFiles,
                everyMacUnderstands: {
                    guard let memory = await MainActor.run(body: { DeckMemoryCenter.shared.isReady ? DeckMemoryCenter.shared.store as? DeckMemoryStore : nil }) else { return false }
                    _ = try? await memory.cloudFeatureAnnounce(CloudTaskFilesRules.feature, format: CloudTaskFilesRules.format)
                    return await memory.cloudFeatureEveryMacUnderstands(CloudTaskFilesRules.feature, format: CloudTaskFilesRules.format)
                },
                now: { engine.serviceTime() ?? Int64(Date().timeIntervalSince1970 * 1000) })
            await made.setDeleteRuleGate(NativeCloudFolder.deleteRuleIsOpen)
            await made.setDeleteRuleAnnounced(NativeCloudFolder.deleteRuleAnnounced)
            await made.setMacName { id in
                await MainActor.run {
                    NativeCloudAccount.shared.snapshot.devices.first { $0.deviceId.lowercased() == id.lowercased() }.flatMap { BackendCloudContentsWords.plain($0.shownName) }
                }
            }
            await made.setWhoWaits(Self.whoWaits(CloudTaskFilesRules.feature, format: CloudTaskFilesRules.format))
            guard mine == generation, !stopped else { return }
            taskFiles = made
            // 13 Dec: a start that failed is dropped, so the setup retry builds it again.
            do { try await made.start(outbox: engine, subjectHash: context.subjectHash) }
            catch { if taskFiles === made { taskFiles = nil }; throw error }
            await readCloudFirst("task files", made, context)
            if mine != generation || stopped { await stopTaskFiles() }
        }
        private func stopTaskFiles() async {
            let current = taskFiles; taskFiles = nil
            dropFirstRead(current)
            await current?.stop()
        }
        /// Routines (row I28) and dev processes (row I29), 27 Nov: their files travel the Cloud folder's way, and each one
        /// runs on one of his Macs: the account-wide claim (`BackendReleasedBackgroundClaims`) over the existing signed
        /// claim client and this account's Arrival transport, asked whatever this Mac's V2 switch says. A refused claim
        /// leaves the item listed, not started, and logged.
        private var routineFiles: BackendCloudFolder?
        private var devFiles: BackendCloudFolder?
        private var backgroundClaims: BackendReleasedBackgroundClaims?
        private var devProcesses: BackendReleasedDevProcesses?
        private var routinesEngine: BackendRoutinesEngine?
        func networkReturned() async {
            await backgroundClaims?.recheckWaitingRoutines()
        }
        private func backgroundFolder(_ context: Context, kind: CloudFileKind, folder: URL, state: String) async throws -> BackendCloudFolder? {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            let engine = context.engine
            let subject = NativeCloudLaunch.folder(context.dataRoot).appendingPathComponent(context.subjectHash, isDirectory: true)
            let feature = kind.feature, format = kind.format
            let made = try BackendCloudFolder(deviceId: context.deviceId, folder: folder,
                stateRoot: subject.appendingPathComponent(state, isDirectory: true), kind: kind,
                everyMacUnderstands: {
                    guard let memory = await MainActor.run(body: { DeckMemoryCenter.shared.isReady ? DeckMemoryCenter.shared.store as? DeckMemoryStore : nil }) else { return false }
                    _ = try? await memory.cloudFeatureAnnounce(feature, format: format)
                    return await memory.cloudFeatureEveryMacUnderstands(feature, format: format)
                },
                now: { engine.serviceTime() ?? Int64(Date().timeIntervalSince1970 * 1000) })
            await made.setDeleteRuleGate(NativeCloudFolder.deleteRuleIsOpen)
            await made.setDeleteRuleAnnounced(NativeCloudFolder.deleteRuleAnnounced)
            await made.setMacName { id in
                await MainActor.run {
                    NativeCloudAccount.shared.snapshot.devices.first { $0.deviceId.lowercased() == id.lowercased() }.flatMap { BackendCloudContentsWords.plain($0.shownName) }
                }
            }
            await made.setWhoWaits(Self.whoWaits(feature, format: format))
            try await made.start(outbox: engine, subjectHash: context.subjectHash)
            await readCloudFirst(state, made, context)
            return made
        }
        private func enableBackground(_ context: Context) async throws {
            let rows = NativeCloudBrainRegistration.rowsHere(context.dataRoot)
            let routinesOn = rows.contains(CloudRoutinesRules.inventoryRow), devOn = rows.contains(CloudDevProcessRules.inventoryRow)
            guard routinesOn || devOn, !stopped, backgroundClaims == nil, let arrival = context.arrival else {
                if let devProcesses { await devProcesses.refresh() }
                return
            }
            let mine = generation
            guard await useCloudHere(context), mine == generation, !stopped else { return }
            let owners = await MainActor.run { () -> (BackendRoutinesService?, BackendDevServers?) in
                let production = NativeArrivalWave.liveOwners?()?.production
                return (production?.routinesOwner, production?.files?.dev)
            }
            let transport = await arrival.composition.transport
            guard mine == generation, !stopped else { return }
            let device = context.deviceId.lowercased()
            let log: @Sendable (String) -> Void = { line in Task { @MainActor in NativeCloudAccount.log(line) } }
            let claimSupport = NativeCloudLaunch.folder(context.dataRoot)
                .appendingPathComponent(context.subjectHash, isDirectory: true)
                .appendingPathComponent("background-claims-supported")
            let claims = BackendReleasedBackgroundClaims(deviceId: device, makeClient: {
                try BackendArrivalBackgroundAccountClient(deviceId: device, current: {}, wire: { operation, body in
                    try await transport.background(operation, body: body)
                })
            }, renewAll: { try await transport.backgroundRenewAll(body: $0) }, claimSupportFile: claimSupport, log: log)
            backgroundClaims = claims
            let routines = routinesOn ? owners.0 : nil, devServers = devOn ? owners.1 : nil
            if let routines { routinesEngine = routines.engine }
            do {
                _ = try await BackendReleasedBackgroundWiring.wire(claims: claims, routines: routines?.engine, routineFiles: {
                    if let routines { try await self.makeRoutineFiles(context, routines: routines) }
                }, dev: {
                    guard let devServers else { return nil }
                    return try await self.makeDevProcesses(context, dev: devServers, claims: claims, device: device, log: log)
                })
            } catch {
                // S2: nothing half-made stays behind, so the setup's own retry builds it again.
                if backgroundClaims === claims { await stopBackground(keepRoutinesGated: true) }
                throw error
            }
            if backgroundClaims === claims, mine != generation || stopped {
                await stopBackground(keepRoutinesGated: true)
            }
        }
        private func makeRoutineFiles(_ context: Context, routines: BackendRoutinesService) async throws {
            routineFiles = try await backgroundFolder(context, kind: .routines, folder: routines.store.directory, state: "routine-files")
        }
        private func makeDevProcesses(_ context: Context, dev: BackendDevServers, claims: BackendReleasedBackgroundClaims,
                                      device: String, log: @escaping @Sendable (String) -> Void) async throws -> BackendReleasedDevProcesses {
            let folder = context.dataRoot.appendingPathComponent(CloudDevProcessRules.folderName, isDirectory: true)
            devFiles = try await backgroundFolder(context, kind: .devProcesses, folder: folder, state: "dev-process-files")
            let places = NativeCloudBootPlaces.choicesFile(dataRoot: context.dataRoot, subjectHash: context.subjectHash)
            let made = BackendReleasedDevProcesses(folder: folder, deviceId: device, claims: claims, projectFolder: { projectId in
                let found = await NativeCloudBootPlaces.current(file: places)
                return NativeCloudBrainRegistration.projectFolderRoots(found.places)[CloudProjectFoldersRules.key(projectId: projectId)]?.path
            }, start: { path in
                try await dev.start(folder: path, context: .init(caller: .internalEngine, ownerID: BackendDevServers.releasedBackgroundOwner))
            }, log: log)
            devProcesses = made
            await dev.setUserStartHandler { path in
                let found = await NativeCloudBootPlaces.current(file: places)
                let target = URL(fileURLWithPath: path).resolvingSymlinksInPath().standardizedFileURL.path
                guard let place = found.places.first(where: { $0.kind == .project
                    && $0.root.resolvingSymlinksInPath().standardizedFileURL.path == target }) else { return }
                await made.noteStartedByHand(projectId: place.identity, name: URL(fileURLWithPath: target).lastPathComponent)
            }
            return made
        }
        private func stopBackground(keepRoutinesGated: Bool) async {
            let claims = backgroundClaims, dev = devProcesses, engine = routinesEngine, files = [routineFiles, devFiles]
            backgroundClaims = nil; devProcesses = nil; routineFiles = nil; devFiles = nil
            if !keepRoutinesGated { routinesEngine = nil }
            await dev?.stop()
            await BackendReleasedBackgroundWiring.stop(claims: claims, routines: engine, keepRoutinesGated: keepRoutinesGated)
            for owner in files { dropFirstRead(owner); await owner?.stop() }
        }
        private func stopArtifacts() async {
            let current = artifacts; artifacts = nil
            dropFirstRead(current?.owner)
            await current?.owner.stop()
            await MainActor.run { NativeCloudArtifacts.shared.attach(nil) }
        }
        private func stopKinds() async {
            let current = kinds; kinds = nil
            await current?.activation.stop()
            if current != nil, let context, let store = context.records?.taskStore,
              let account = try? CloudBrainAgentsAccount(subjectHash: context.subjectHash, deviceID: context.deviceId) {
                await store.cloudDetach(account: account)
            }
            await MainActor.run { NativeCloudBrainRegistration.kinds = nil }
        }
        private var watchingFolders = false
        private func bootRunning() -> Bool {
            let running = boot != nil && !stopped
            if !running { watchingFolders = false }
            return running
        }
        private func stopBoot() async {
            let current = boot; boot = nil
            await current?.stop()
            if let current { await MainActor.run { NativeCloudBoot.shared.detach(current); NativeCloudAISettings.detachBoot(current) } }
        }
        /// Projects and agents (lane A2, lean scope item 7), after memory's own setup has returned. They follow the
        /// "Use Cloud here" answer, memory rows on or not: a Mac whose person said "Not now" sends and applies nothing. Nothing from the Cloud starts work here; lane A2's own rules decide what is
        /// applied and what waits.
        private func enableRecords(_ context: Context) async throws {
            let rows = NativeCloudBrainRegistration.rowsHere(context.dataRoot).intersection(BackendCloudLeanRecords.rows)
            guard !rows.isEmpty, !stopped, let live = context.records else { return }
            // Security look (13 Nov): the same answer governs projects and agents, with or without memory rows.
            guard await useCloudHere(context), !stopped else { return }
            let engine = context.engine
            if let existing = records {
                // Built earlier; a start that met the sync core busy with another setup is tried again (the saved
                // cut is reused, and a running activation is left alone).
                let alreadyRunning = await existing.activation.isRunning
                if !alreadyRunning { try await existing.activation.start(outbox: engine) }
                return
            }
            let mine = generation
            let memoryStore = DeckMemoryCenter.shared.isReady ? DeckMemoryCenter.shared.store as? DeckMemoryStore : nil
            let built = try BackendCloudLeanRecords.make(enabledRows: rows, cloudFolder: NativeCloudLaunch.folder(context.dataRoot),
                subjectHash: context.subjectHash, deviceId: context.deviceId, serviceTime: { engine.serviceTime() },
                registry: live.registry, roster: live.roster, defaultProvider: live.defaultProvider,
                projectsChanged: live.projectsChanged, agentsChanged: live.agentsChanged,
                // MAC-NEXT-7 (B): never awaited by the caller. These are called from INSIDE the sync core's apply of a
                // project or agent record; awaiting a release of 37,000 rows there held the fetch for 228 s (MacBook,
                // 13 Nov 14:57:58 -> 15:01:46). The release runs on its own; fetch and send go on.
                placeMemory: { _ = Task.detached { await NativeCloudBrainRegistration.placeWaitingMemory(memoryStore) } },
                recordsApplied: { _ = Task.detached { await NativeCloudBrainRegistration.placeWaitingMemory(memoryStore, retrySetAside: true) } },
                firstArrivalConfirmed: context.firstArrivalConfirmed ?? { false },
                // Y2 (13 Nov): "full access always with the account". With the device-trust setting at its default,
                // "Automatically, with my account", project and agent changes from the account's own trusted devices
                // are applied in full; "Ask me for each new device" keeps them held and listed.
                fullAccess: { await MainActor.run { NativeCloudAccount.shared.trustMode == .account } },
                // Project folders (owner, 14 Nov): a project with no folder on this Mac gets one by itself.
                folders: BackendProjectFolders.installed)
            guard let made = built else { return }
            // Delete rule (L4): gate, one name per Mac, the service clock and the registry's entry-only writers, before start.
            made.agents?.configureDeleteRule(gate: NativeCloudDeleteNames.gate, macNames: NativeCloudDeleteNames.recordMacName,
                                             serviceTime: { engine.serviceTime() })
            made.projects?.configureDeleteRule(gate: NativeCloudDeleteNames.gate, macNames: NativeCloudDeleteNames.recordMacName,
                                               serviceTime: { engine.serviceTime() })
            if let registry = live.registry, let projects = made.projects {
                await projects.setEntryWriters(
                    remove: { id in try await registry.cloudDeleteEntryOnly(id) },
                    restore: { project in try await registry.cloudPutBackEntryOnly(project) })
            }
            // Lane A2's project rule joins the lean one: memory for a project that arrived through Cloud is merged
            // once the person has chosen a folder for it on this Mac (the same id); anything else still waits.
            if let projects = made.projects, let memoryStore {
                // MAC-NEXT-7: the arrived projects are confirmed BEFORE the rule's first release runs.
                await projects.confirmProjects()
                _ = try? await memoryStore.cloudUseLeanProjectRule(then: projects.memoryResolver())
                // Y1: whatever that first release could not do is said (and tried again) here, never swallowed.
                await NativeCloudBrainRegistration.placeWaitingMemory(memoryStore)
            }
            guard mine == generation, !stopped else { return }
            records = made
            await MainActor.run { NativeCloudRecords.shared.attach(made) }
            try await made.activation.start(outbox: engine)
            await NativeCloudReleasedProgressOwners.bind(records: made, to: engine, lifetime: accountBinding)
            // A stop that landed while start was waiting wins: undo at once.
            if mine != generation || stopped { await stopRecords() }
        }
        private func stopRecords() async {
            let current = records; records = nil
            await current?.activation.stop()
            if let current { await MainActor.run { NativeCloudRecords.shared.detach(current) } }
        }
        /// The recorded "Use Cloud here" answer for this identity; asked once (N6) when there is none yet. true only for
        /// "Use Cloud here". Memory, projects and agents, and boot files all follow it (security look, 13 Nov).
        private func useCloudHere(_ context: Context) async -> Bool {
            if let recorded = NativeCloudLaunch.memoryChoice(dataRoot: context.dataRoot, subjectHash: context.subjectHash) { return recorded }
            // Owner, 13 Nov: joining is automatic. Signing in IS the choice: Cloud is on for this Mac, both
            // directions, with no question. The Cloud page's switch turns it off.
            guard !stopped else { return false }
            NativeCloudLaunch.setMemoryChoice(true, dataRoot: context.dataRoot, subjectHash: context.subjectHash)
            await MainActor.run {
                NativeCloudAccount.shared.memoryIncluded = true
                NativeCloudAccount.log("cloud sign-in: join ok")
            }
            return true
        }
        /// Starts memory rows if the person chose to include this Mac's memory. Asks once, here, when the first memory
        /// row is about to be enabled (N6). Never at sign-in.
        private func enableMemory(_ context: Context) async throws {
            let here = NativeCloudBrainRegistration.rowsHere(context.dataRoot)
            let rows = NativeCloudBrainRegistration.memoryRows.filter(here.contains)
            guard !rows.isEmpty, !stopped, activation == nil else { return }
            let mine = generation
            guard await useCloudHere(context), mine == generation, !stopped else { return }
            guard DeckMemoryCenter.shared.isReady, let store = DeckMemoryCenter.shared.store as? DeckMemoryStore else { return }
            // Round 5: stamps use the sync core's service clock once its offset is known and this Mac's clock until then
            // (the offset is learned from the first pack commit, which this very setup produces), so nothing waits here.
            let engine = context.engine
            await store.cloudSetClock { engine.serviceTime() }
            // Lean project rule (spec AM10): project memory is merged only into a project with the SAME id on this
            // Mac; anything else waits and is listed. Set before anything can be imported. With lane A2's projects
            // already built for this identity, its rule stays joined to it.
            _ = try? await store.cloudUseLeanProjectRule(then: records?.projects?.memoryResolver())
            guard mine == generation, !stopped else { return }
            let stateRoot = NativeCloudLaunch.folder(context.dataRoot).appendingPathComponent(context.subjectHash + "/memory", isDirectory: true)
            let made = try BackendCloudBrainMemoryActivation(store: store, deviceId: context.deviceId, subjectHash: context.subjectHash, stateRoot: stateRoot, rows: rows)
            activation = made
            do { try await made.start(outbox: context.engine) }
            catch { if activation === made, mine == generation { activation = nil }; throw error }
            // A stop that landed while start was waiting wins: undo at once.
            if mine != generation || stopped { await made.stop(); return }
            await NativeCloudReleasedProgressOwners.bind(memory: store, to: engine, lifetime: accountBinding)
            // Memory seat (one rule, phase 2): the account's Macs as known now (the account wiring keeps it current).
            // Read with its number in one step: a newer status published meanwhile is never replaced by this one.
            let (macs, generation, devices, seen) = await MainActor.run {
                let snapshot = NativeCloudAccount.shared.snapshot
                return (DeckMemoryStore.oneRuleAccountMacs(snapshot), NativeCloudAccount.shared.oneRuleMacsGeneration, snapshot.devices,
                    DeckMemoryStore.oneRuleAccountMacsSeen(snapshot))
            }
            await store.cloudOneRuleSetAccountMacs(macs, generation: generation, seen: seen)
            // Delete rule (L1): the Macs' shown names for the Bin's groups (never an id as a name).
            try? await store.cloudDeleteSetDevices(devices)
            // Memory that waited for a project which now exists on this Mac is placed. MAC-NEXT-7: when projects travel
            // and their owner is not built yet, the release (and its line) waits for it: `enableRecords`, right after
            // this, confirms this Mac's project list first and then releases, so no arrived project is called absent.
            let projectsPending = records?.projects == nil && NativeCloudBrainRegistration.recordRows.contains(BackendCloudLeanRecords.projectsRow)
            if !projectsPending { await NativeCloudBrainRegistration.placeWaitingMemory(store) }
        }
        /// L1 adds the defaulted `force` argument to the EXISTING feature announcer (exact edit in L0's result).
        /// Force the first successful write and each 12-hour deadline; intervening events use the writer's deduplication.
        private func startDeleteRuleAnnouncements() async {
            guard activation != nil, !stopped, DeckMemoryCenter.shared.isReady,
                  let store = DeckMemoryCenter.shared.store as? DeckMemoryStore else { return }
            let mine = generation
            guard await renewDeleteRule(store, generation: mine), mine == generation, !stopped,
                  deleteRuleRenewal == nil else { return }
            deleteRuleRenewal = Task { [weak self] in
                while !Task.isCancelled {
                    do { try await Task.sleep(for: .milliseconds(CloudDeleteGate.renewAfter)) }
                    catch { return }
                    guard !Task.isCancelled, let self,
                          await self.renewDeleteRule(store, generation: mine, force: true) else { return }
                }
            }
        }
        private func renewDeleteRule(_ store: DeckMemoryStore, generation mine: Int, force: Bool = false) async -> Bool {
            guard mine == generation, !stopped, activation != nil, !Task.isCancelled else { return false }
            do {
                let written = try await store.cloudFeatureAnnounce(CloudDeleteGate.feature, format: CloudDeleteGate.format,
                                                                 force: force || deleteRuleLaunchPending)
                guard mine == generation, !stopped else { return false }
                if written { deleteRuleLaunchPending = false }
                if let context { await announceKindsOffHere(context) }
            } catch {
                CloudSyncDiagnostics.shared.report("Cloud delete-rule announcement", error)
            }
            return mine == generation && !stopped && activation != nil
        }
        /// A kind switched off here never holds the other devices back: this device still says it understands the Cloud
        /// folder's and the artifacts' records (it does), so their gates do not wait for it. Renewed with the delete rule.
        private func announceKindsOffHere(_ context: Context) async {
            let here = NativeCloudBrainRegistration.rowsHere(context.dataRoot)
            guard DeckMemoryCenter.shared.isReady, let store = DeckMemoryCenter.shared.store as? DeckMemoryStore else { return }
            if NativeCloudBrainRegistration.enabledRows.contains(CloudFolderFormat.inventoryRow), !here.contains(CloudFolderFormat.inventoryRow) {
                _ = try? await store.cloudFeatureAnnounce(CloudFolderFormat.feature, format: CloudFolderFormat.format)
            }
            if NativeCloudBrainRegistration.enabledRows.contains(CloudArtifactsFormat.inventoryRow), !here.contains(CloudArtifactsFormat.inventoryRow) {
                _ = try? await store.cloudFeatureAnnounce(CloudArtifactsFormat.feature, format: CloudArtifactsFormat.format)
            }
            if NativeCloudBrainRegistration.enabledRows.contains(CloudProjectFoldersRules.inventoryRow), !here.contains(CloudProjectFoldersRules.inventoryRow) {
                _ = try? await store.cloudFeatureAnnounce(CloudProjectFoldersRules.feature, format: CloudProjectFoldersRules.format)
            }
            if NativeCloudBrainRegistration.enabledRows.contains(CloudTaskFilesRules.inventoryRow), !here.contains(CloudTaskFilesRules.inventoryRow) {
                _ = try? await store.cloudFeatureAnnounce(CloudTaskFilesRules.feature, format: CloudTaskFilesRules.format)
            }
            for kind in [CloudFileKind.routines, .devProcesses]
            where NativeCloudBrainRegistration.enabledRows.contains(kind.inventoryRow) && !here.contains(kind.inventoryRow) {
                _ = try? await store.cloudFeatureAnnounce(kind.feature, format: kind.format)
            }
        }
        private func stopDeleteRuleAnnouncements() {
            deleteRuleRenewal?.cancel()
            deleteRuleRenewal = nil
            deleteRuleLaunchPending = true
        }
        /// The Cloud page opened: place memory whose project has appeared on this Mac since the last look, and
        /// start anything that could not start earlier (the sync core was busy with another setup).
        func retryWaitingProjects() async {
            try? await enable()
            guard activation != nil, !stopped, DeckMemoryCenter.shared.isReady, let store = DeckMemoryCenter.shared.store as? DeckMemoryStore else { return }
            await NativeCloudBrainRegistration.placeWaitingMemory(store)
        }
        /// Yes → No on the Cloud page: uploading stops; nothing is deleted in Cloud.
        func pauseMemory(keepRoutinesGated: Bool = false) async {
            generation += 1
            await releasedChats.stop()
            arrivalGeneration.invalidate(); arrivalGeneration = CloudArrivalWriteLifetime()
            await stopArrivalLinks()
            stopDeleteRuleAnnouncements()
            let current = activation; activation = nil
            await current?.stop()
            // Projects, agents and boot files follow the same choice: nothing of this Mac's own goes up after a "no".
            await stopRecords()
            await stopBoot()
            await stopKinds()
            await programs.pause()
            await stopCloudFolder(keepRoutinesGated: keepRoutinesGated)
            // Round 3 M1b limit 3: capture may be on with no activation held (after failed attempts); stop it on the store too.
            await NativeCloudBrainRegistration.suspendMemory()
        }
        /// Sign-out or a closed gate: final for this identity in this run.
        func stop() async {
            accountBinding.invalidate()
            stopped = true; generation += 1
            await releasedChats.stop()
            finishSourceSetupWaiters()
            arrivalGeneration.invalidate()
            await context?.arrival?.stop()
            codeStart?.cancel(); codeStart = nil
            await codeBackup?.stop(); codeBackup = nil
            await stopArrivalSources()
            stopDeleteRuleAnnouncements()
            let current = activation; activation = nil
            await current?.stop()
            // Final for these objects: a later sign-in builds new ones. Nothing is deleted.
            await stopRecords()
            await stopBoot()
            await stopKinds()
            await programs.pause()
            await stopCloudFolder(keepRoutinesGated: false)
            await NativeCloudBrainRegistration.suspendMemory()
        }
    }

    /// Y1 (13 Nov): every release of waiting project memory goes through here, so none is silent. One `cloud memory:`
    /// line per pass: released n, still waiting m and for which project, rows set aside and why (numbers and project
    /// ids only, never content). A call that joined a pass already running writes nothing (that pass reports).
    /// A failure is reported, never swallowed (before: `try?` at three places hid the stop after 8,000 rows).
    /// MAC-NEXT-7 (3): `retrySetAside` (a project or agent record was just applied) tries every set-aside row again
    /// now; otherwise they are tried again every 10 minutes (a timer armed while any is set aside), never only at the
    /// next app start.
    static func placeWaitingMemory(_ store: DeckMemoryStore?, retrySetAside: Bool = false) async {
        guard let store else { return }
        if retrySetAside { await store.cloudRetrySetAsideNow() }
        do {
            let result = try await store.cloudReleaseWaitingProjects(announce: { line in await MainActor.run { NativeCloudAccount.log(line) } })
            if let at = try? await store.cloudSetAsideRetryAt() { await retrySetAsideAt(at, store) }
            guard !result.joinedRunning else { return }
            // Nothing placed, nothing waiting, nothing set aside: no line (the page and the project list call often).
            let quiet = result.placed == 0 && result.parked == 0 && result.waiting.isEmpty && result.parkedNow == 0
            if quiet {
                // MAC-NEXT-8 (real check 4): the first pass of a run always says it ran, so the log shows the launch
                // pass even when there was nothing to place; later quiet passes stay silent (pages call this often).
                let first = await MainActor.run { () -> Bool in defer { quietPassLogged = true }; return !quietPassLogged }
                if first { await MainActor.run { NativeCloudAccount.log(result.line.replacingOccurrences(of: "released 0; still waiting 0", with: "nothing waiting to place")) } }
                return
            }
            let line = result.line
            await MainActor.run { NativeCloudAccount.log(line) }
            // Rows of a project here that are still waiting (they arrived during the very last round): once more soon.
            if !result.waiting.isEmpty { await placeAgainSoon(store) }
        } catch let failure as CloudFailure where failure == .unavailable {
            // Memory is not switched on for this account on this Mac (yet): nothing to place, nothing to say.
            return
        } catch {
            let kind = String(describing: type(of: error))
            await MainActor.run { NativeCloudAccount.log("cloud memory: placing waiting memory failed: " + kind + "; tried again in 60 s") }
            await placeAgainSoon(store)
        }
    }
    /// One timed retry at a time (60 s), so a release that failed or left releasable rows finishes by itself, with no
    /// page visit and no new arrival needed.
    @MainActor private static var retryPending = false
    @MainActor private static var quietPassLogged = false
    private static func placeAgainSoon(_ store: DeckMemoryStore) async {
        let start = await MainActor.run { () -> Bool in
            guard !retryPending else { return false }
            retryPending = true
            return true
        }
        guard start else { return }
        Task.detached {
            try? await Task.sleep(nanoseconds: 60 * 1_000_000_000)
            await MainActor.run { retryPending = false }
            await placeWaitingMemory(store)
        }
    }

    /// One 10-minute timer at a time for set-aside memory rows (MAC-NEXT-7 (3)).
    @MainActor private static var setAsideTimerPending = false
    private static func retrySetAsideAt(_ at: Date, _ store: DeckMemoryStore) async {
        let start = await MainActor.run { () -> Bool in
            guard !setAsideTimerPending else { return false }
            setAsideTimerPending = true
            return true
        }
        guard start else { return }
        let wait = max(1, at.timeIntervalSinceNow)
        Task.detached {
            try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000))
            await MainActor.run { setAsideTimerPending = false }
            await placeWaitingMemory(store)
        }
    }

    /// The running identity's place, so the Cloud page can change the memory choice (N6).
    @MainActor static var current: Running?
    /// Lane L3's tasks and settings of the running identity, for the Cloud pages' counts. nil while not built.
    @MainActor static var kinds: BackendCloudKinds?

    /// Stops memory capture on the live store directly; safe when nothing was started this launch (finding 2).
    static func suspendMemory() async {
        guard DeckMemoryCenter.shared.isReady, let store = DeckMemoryCenter.shared.store as? DeckMemoryStore else { return }
        try? await store.cloudSuspendCapture()
    }

    /// The person answered the new-Mac sheet: this Mac's memory may be set up now (see `Running.enable`).
    @MainActor static func newMacAnswered() {
        guard let running = current else { return }
        Task { try? await running.enable() }
    }
    @MainActor static func networkReturned() {
        guard let running = current else { return }
        Task { await running.networkReturned() }
    }
    /// The Cloud page opened (see `Running.retryWaitingProjects`).
    @MainActor static func pageOpened() {
        guard let running = current else { return }
        Task { await running.retryWaitingProjects() }
    }
    /// A "Keep in sync on this Mac" switch moved (see `Running.choicesChanged`).
    @MainActor static func choicesChanged() {
        guard let running = current else { return }
        Task { await running.choicesChanged() }
    }
    /// The Cloud page switch, routed to the running identity's serialised place.
    @MainActor static func setMemoryIncluded(_ include: Bool) {
        guard let running = current else { return }
        Task { await running.setChoice(include) }
    }
}


struct NativeArrivalRetainedSources: Sendable {
  let paths: BackendCloudBrainPaths
  let archive: BackendCloudConversationArchive
  let task: BackendTaskStore
  let generation: CloudArrivalWriteLifetime
  let pathProof: NativeArrivalPathVerification
}

/// A projection of the receiver's authenticated cut and actual owner receipts, never another restore journal.
actor NativeArrivalPathVerification {
  private let subject: String
  private let account: CloudArrivalWriteLifetime
  private let attachment: CloudArrivalWriteLifetime
  private let verifyEntry: @Sendable (ArrivalEntry, URL) async throws -> Bool
  private var cut: (ArrivalVerifiedIndex, ArrivalReceiveResult)?
  private var stopped = false
  private var revision = 0

  init(subject: String, account: CloudArrivalWriteLifetime, attachment: CloudArrivalWriteLifetime,
    verifyEntry: @escaping @Sendable (ArrivalEntry, URL) async throws -> Bool) {
    self.subject = subject
    self.account = account
    self.attachment = attachment
    self.verifyEntry = verifyEntry
  }
  func catalog(_ index: ArrivalVerifiedIndex, result: ArrivalReceiveResult?) throws {
    try check()
    guard index.isForAccount(subject), index.projectId == nil, index.scanComplete else { throw ArrivalFailure.identityMismatch }
    revision += 1
    cut = result.map { (index, $0) }
  }
  func verify(_ plan: CloudPathPlan, receipt: CloudVerification) async throws -> Bool {
    try check()
    guard receipt.verified, receipt.counts.blocked == 0, plan.conflicts.isEmpty,
      let (index, result) = cut else { throw ArrivalFailure.unavailable }
    let observedRevision = revision
    let entries = index.entries.filter { $0.projectId == plan.projectId && $0.rootId == plan.rootId && $0.removed == nil }
    // A missing root is not a zero-byte verified root. The directory itself must be present.
    guard entries.contains(where: { $0.path?.segments.isEmpty == true && $0.payload.raw["type"].string == "directory" }) else {
      throw ArrivalFailure.unavailable
    }
    for entry in entries {
      guard let path = entry.path, path.anchor == .project, path.projectId == plan.projectId,
        path.rootId == plan.rootId, result.receipts.filter({ $0.recordId == entry.recordId
          && $0.versionId == entry.versionId && $0.rawSha256 == entry.rawSha256
          && $0.normalizedSha256 == entry.normalizedSha256 }).count == 1 else { return false }
      try path.validate()
      let target = path.segments.reduce(URL(fileURLWithPath: plan.destination, isDirectory: true)) { $0.appendingPathComponent($1) }
      guard try await verifyEntry(entry, target) else { return false }
      try check()
      guard revision == observedRevision else { throw CloudFailure.versionChanged }
    }
    try check()
    return true
  }
  private func check() throws {
    guard !stopped else { throw CancellationError() }
    try account.check()
    try attachment.check()
  }
  func clear() { revision += 1; cut = nil }
  func stop() { stopped = true; clear() }
}


/// Adds the native account/attachment pair without reconstructing a single comment or file identity.
enum NativeArrivalTaskLinkBinding {
  static func bind(_ original: BackendArrivalE2Tasks.Links, account: CloudArrivalWriteLifetime,
    attachment: CloudArrivalWriteLifetime) -> BackendArrivalE2Tasks.Links {
    let check: @Sendable () throws -> Void = { try account.check(); try attachment.check() }
    return .init(check: {
      try check()
      try await original.check()
      try check()
    }, capture: { operation in
      try check()
      let links = try original.original(operation)
      try check()
      return links
    }, ready: { entity, links in
      try check()
      let ready = try await original.ready(entity, links)
      try check()
      return ready
    }, readback: { entity in
      try check()
      let links = try await original.readback(entity)
      try check()
      return links
    }).withDeliveryVerification { entity, links in
      try check()
      let previous = BackendArrivalE2Tasks.additionalCheck
      let verified = try await BackendArrivalE2Tasks.$additionalCheck.withValue({
        try previous?()
        try check()
      }) { try await original.verify(entity, links) }
      try check()
      return verified
    }
  }
}
