import AppKit
import CoreGraphics
import CryptoKit
import OSLog
import WebKit

private struct Status: Encodable {
    let permission: Bool
    let auth: AuthState
    let accounts: [ChatGPTAccount]
    let accountID: String?
    let pendingAuthorization: Bool
    let enabled: Bool
    let watching: Bool
    let progress: String
    let pending: Int
    let processed: Int
    let recordCount: Int
    let nextBatchAt: Double?
    let dailyLimitReached: Bool
    let error: String?
    let storageError: String?
    let manualTotal: Int?
    let manualDone: Int?
    let peopleTotal: Int?
    let peopleDone: Int?
    let relationshipAreas: [String:Int]
    let relationshipPending: Int
    let relationshipProgress: Int?
    let relationshipTotal: Int?
    let libraryRevision: Int
    let historyReplayPending: Bool
    let update: StillUpdateState
}

private struct Snapshot: Encodable {
    let pinnedMemories: [String]
    let entries: [Entry]
    let sources: [Source]
    let reviews: [Review]
    let recordAreas: [String: Int]
    let conversationRules: [String: MemoryArea]
    let people: [ObservedPerson]
    let personNotes: [String:PersonProfile]
    let status: Status
}

@main
struct Still {
    @MainActor static func main() {
        #if STILL_TESTS
        if CommandLine.arguments.contains("--storage-benchmark") { Tests.storageBenchmark(); return }
        if CommandLine.arguments.contains("--self-test") { Tests.run(); return }
        if CommandLine.arguments.contains("--auth-smoke") {
            Tests.runAsync()
        }
        let uiSmoke = CommandLine.arguments.contains("--ui-smoke")
        guard uiSmoke else { Tests.fail("Run the test bundle with a documented test flag.") }
        #else
        if CommandLine.arguments.dropFirst().first == "--apply-still-update" {
            let args = CommandLine.arguments
            guard args.count == 5, let pid = pid_t(args[3]), ["restart", "quit"].contains(args[4]) else { exit(1) }
            do {
                try StillUpdatePackage.apply(candidate:URL(fileURLWithPath:args[2]), pid:pid, relaunch:args[4] == "restart")
            } catch {
                Logger(subsystem:"ai.still.context",category:"updates").error("Could not install the Still update: \(error.localizedDescription, privacy:.public)")
                exit(1)
            }
            return
        }
        if CommandLine.arguments.dropFirst().first == "--review-group-scope" {
            do {
                let root = try FileManager.default.url(for:.applicationSupportDirectory,in:.userDomainMask,appropriateFor:nil,create:false)
                let url = root.appendingPathComponent("Still/library.sqlite3")
                guard FileManager.default.fileExists(atPath:url.path) else { throw StillError("找不到现有资料库。") }
                let key = try Library.keyFromKeychain()
                let audit = try Library(readOnly:url,key:key)
                let state = audit.data
                let requested = Set(CommandLine.arguments.dropFirst(2))
                let encoded: Data
                if requested == ["--processing-status"] {
                    let visible = state.sources.filter { audit.allowsConversation($0.conversation) }
                    let byID = Dictionary(uniqueKeysWithValues:visible.map { ($0.id,$0) })
                    let facts = (state.relationFacts ?? []).filter { audit.allowsConversation($0.conversation) }
                    let citations = facts.flatMap(\.citations)
                    let graph = audit.network(area:nil)
                    var counts: [String:Int] = [:]
                    counts["eligible"] = visible.count
                    counts["relationshipPending"] = audit.relationPending.count
                    counts["peoplePending"] = audit.personPlan(area:nil).reduce(0) { $0 + $1.batch.count }
                    counts["historyPending"] = audit.pendingCount
                    counts["historyReplayPending"] = audit.historyReplayPendingIDs.count
                    let excluded = audit.excludedSourceIDs
                    let entries = state.entries.filter { audit.includes($0,excluding:excluded) }
                    let profiles = audit.observedPeople(excluding:excluded).compactMap { audit.personProfile(for:$0) }
                    counts["peopleNotes"] = profiles.filter { !$0.sourceIDs.isEmpty }.count
                    counts["memories"] = entries.filter { $0.kind != .summary }.count
                    counts["summaries"] = entries.filter { $0.kind == .summary }.count
                    let linked = entries.flatMap(\.sources) + profiles.flatMap(\.sourceIDs)
                    counts["unresolvedMemorySources"] = linked.filter { byID[$0] == nil }.count
                    counts["hold"] = state.ocrHold?.count ?? 0
                    counts["relationships"] = graph.edges.count
                    counts["nodes"] = graph.nodes.count
                    counts["observations"] = facts.count
                    counts["citations"] = citations.count
                    counts["invalidCitations"] = citations.filter { cite in byID[cite.sourceID]?.text.contains(cite.quote) != true }.count
                    encoded = try JSONEncoder().encode(counts)
                } else if requested == ["--role-tags"] {
                    let graph=audit.network(area:nil)
                    let tags=graph.edges.flatMap(\.tags)
                    let batches=audit.relationRolePlan(area:nil)
                    let report:[String:Any]=["labels":try JSONSerialization.jsonObject(with:JSONEncoder().encode(tags)),"batches":batches.count,"candidateRows":batches.reduce(0){$0+$1.count}]
                    encoded=try JSONSerialization.data(withJSONObject:report)
                } else if CommandLine.arguments.dropFirst(2).first == "--compare-backup" {
                    guard CommandLine.arguments.count == 4 else { throw StillError("请指定清理前的加密资料库。") }
                    let original = try RowStore.inspect(URL(fileURLWithPath:CommandLine.arguments[3]),key:key)
                    encoded = try JSONEncoder().encode(GroupFocus.verifyCleanup(before:original,after:state))
                } else if requested.isEmpty {
                    encoded = try JSONEncoder().encode(GroupFocus.report(state))
                } else {
                    let rooms = Dictionary(grouping:state.sources.filter { requested.contains($0.conversation) },by:\.conversation)
                    let samples = rooms.mapValues { rows in
                        let ordered = rows.sorted { $0.seen < $1.seen }
                        return Array(Set([0,ordered.count / 2,ordered.count - 1])).sorted().map { index in
                            let row = ordered[index]
                            return ["发言人":row.sender,"历史群标记":row.conversationIsGroup.map(String.init) ?? "未知","摘录":String(row.text.prefix(100))]
                        }
                    }
                    encoded = try JSONEncoder().encode(samples)
                }
                print(String(decoding:encoded,as:UTF8.self))
            } catch { FileHandle.standardError.write(Data((error.localizedDescription + "\n").utf8)); exit(1) }
            return
        }
        let uiSmoke = false
        #endif
        let app = NSApplication.shared
        let delegate = StillApp(uiSmoke: uiSmoke)
        app.delegate = delegate
        app.setActivationPolicy(.accessory)
        app.run()
        withExtendedLifetime(delegate) {}
    }
}

@MainActor
private final class StillApp: NSObject, NSApplicationDelegate, WKNavigationDelegate, WKScriptMessageHandlerWithReply {
    private let capture = WeChatCapture()
    private let uiSmoke: Bool
    private var library: Library?
    private var chatGPT: ChatGPTSession?
    private var loginTask: Task<Void, Never>?
    private var logoutTask: Task<Void, Never>?
    private var loginGeneration = 0
    private var auth: AuthState { loginTask == nil ? chatGPT?.auth ?? .unavailable : .signingIn }
    private var permission = false
    private var storageError: String?
    private var modelError: String?
    private var captureError: String?
    private var capturing = false
    private var organizationTask: Task<Void, Never>?
    private var manualTotal: Int?
    private var manualDone: Int?
    private var peopleTotal: Int?
    private var relationshipDone: Int?
    private var relationshipTotal: Int?
    private var peopleDone: Int?
    private var organizing: Bool { organizationTask != nil }
    private var watching = false
    private var epoch = 0
    private var timer: Timer?
    private var nextOrganization: TimeInterval = 0
    private var launchRequestedSettings = false
    private var statusItem: NSStatusItem?
    private let popover = StatusPopover()
    private let updater = StillUpdater()
    private var waitingForUpdaterOnQuit = false
    private var window: NSWindow?
    private var web: WKWebView?
    private var html: URL? { Bundle.main.resourceURL?.appendingPathComponent("web/index.html").standardizedFileURL }
    private var schema: URL? { Bundle.main.url(forResource: "organizer.schema", withExtension: "json") }
    private var dataRoot: URL?
    private var enabled: Bool { library?.data.enabled == true }
    private var now: Double { Date().timeIntervalSince1970 }

    init(uiSmoke: Bool) { self.uiSmoke = uiSmoke }

    func applicationDidFinishLaunching(_ notification: Notification) {
        #if STILL_TESTS
        if uiSmoke {
            do {
                let root = try Tests.temporaryRoot()
                dataRoot = root
                let key = SymmetricKey(size: .bits256)
                library = try Library(path: root.appendingPathComponent("library.still"), key: key)
                chatGPT = try ChatGPTSession(path: root.appendingPathComponent("chatgpt.still"), key: key)
            } catch {
                Tests.fail("WebKit fixture: \(error.localizedDescription)")
            }
            openWindow()
            return
        }
        #endif
        if NSRunningApplication.runningApplications(withBundleIdentifier: Bundle.main.bundleIdentifier ?? "ai.still.context")
            .contains(where: { $0.processIdentifier != ProcessInfo.processInfo.processIdentifier && !$0.isTerminated }) {
            NSApp.terminate(nil)
            return
        }
        do {
            let root = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
                .appendingPathComponent("Still", isDirectory: true)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            dataRoot = root
            let key = try Library.keyFromKeychain()
            library = try Library(path: root.appendingPathComponent("library.still"), key: key)
            do { chatGPT = try ChatGPTSession(path: root.appendingPathComponent("chatgpt.still"), key: key) }
            catch { modelError = "无法读取 Still 的 ChatGPT 凭据，请检查本机的登录文件。" }
        } catch {
            storageError = "无法打开本机的加密上下文库。请确认仍可访问 Still 的钥匙串密钥。"
        }
        refreshPermission()
        completeSignOut()
        setupStatusItem()
        openWindow()
        updater.didChange = { [weak self] in self?.publish() }
        updater.start()
        if CommandLine.arguments.contains("--organize-relationships") || CommandLine.arguments.contains("--rebuild-relationships") || CommandLine.arguments.contains("--organize-tags") {
            do { try organizeRelationships(full:CommandLine.arguments.contains("--rebuild-relationships"),rolesOnly:CommandLine.arguments.contains("--organize-tags")) } catch { modelError = error.localizedDescription }
        }
        if CommandLine.arguments.contains("--rebuild-people") || CommandLine.arguments.contains("--resume-people") {
            do {
                if CommandLine.arguments.contains("--rebuild-people") { try library?.beginPersonReplay() }
                try organizePeople(area:nil,allowEmpty:true)
            } catch { modelError = error.localizedDescription }
        } else if CommandLine.arguments.contains("--rebuild-history") {
            do { try library?.beginHistoryReplay(); try organizeNow() } catch { modelError = error.localizedDescription }
        }
        timer = Timer.scheduledTimer(withTimeInterval: 1.5, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.tick() }
        }
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        guard !uiSmoke, dataRoot != nil else { return }
        refreshPermission()
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        openWindow()
        return true
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard !uiSmoke else { return .terminateNow }
        if waitingForUpdaterOnQuit { return .terminateLater }
        waitingForUpdaterOnQuit = updater.deferQuitIfChecking { sender.reply(toApplicationShouldTerminate:true) }
        return waitingForUpdaterOnQuit ? .terminateLater : .terminateNow
    }

    func applicationWillTerminate(_ notification: Notification) {
        timer?.invalidate()
        loginTask?.cancel()
        organizationTask?.cancel()
        if !uiSmoke { updater.finishOnQuit() }
    }

    private func refreshPermission() {
        let next = CGPreflightScreenCaptureAccess()
        guard permission != next else { return }
        permission = next
        if !permission { invalidateCapture(); cancelOrganization() }
        publish()
    }

    private func beginLogin(accountID: String?, newAccount: Bool) throws {
        guard loginTask == nil, auth != .signingOut, let chatGPT else { throw StillError("无法开始 ChatGPT 登录。") }
        if enabled { try setEnabled(false) }
        else { cancelOrganization() }
        modelError = nil
        loginGeneration += 1
        let generation = loginGeneration
        loginTask = Task {
            do {
                try await chatGPT.authorize(clientID: accountID, newAccount: newAccount, open: { NSWorkspace.shared.open($0) })
            } catch {
                if generation == loginGeneration {
                    modelError = error is StillError ? error.localizedDescription : "ChatGPT 登录未完成，请重试。"
                }
            }
            if generation == loginGeneration {
                loginTask = nil
                publish()
            }
        }
    }

    private func cancelLogin() {
        loginGeneration += 1
        loginTask?.cancel()
        loginTask = nil
        publish()
    }

    private func signOut() throws {
        guard loginTask == nil, let chatGPT else { return }
        if enabled { try setEnabled(false) }
        else { cancelOrganization() }
        try chatGPT.markSignOut()
        modelError = nil
        completeSignOut()
    }

    private func completeSignOut() {
        guard logoutTask == nil, auth == .signingOut, let chatGPT else { return }
        logoutTask = Task {
            defer { logoutTask = nil; publish() }
            do {
                if try await !chatGPT.finishSignOut() {
                    modelError = "本机已退出。可前往 ChatGPT 设置撤销 Still 的授权。"
                }
            } catch {
                modelError = "无法保存退出状态，请重新打开 Still。"
            }
        }
    }

    private func setEnabled(_ value: Bool) throws {
        guard let library else { throw StillError("当前无法写入上下文库。") }
        if value {
            guard permission, auth == .ready else { throw StillError("开始前请授权屏幕录制并连接 ChatGPT。") }
        }
        try library.setEnabled(value)
        invalidateCapture()
        captureError = nil
        if value { nextOrganization = 0 }
        else { cancelOrganization() }
        publish()
    }

    private func invalidateCapture() {
        epoch += 1
        capture.reset()
        watching = false
    }

    private func tick() {
        guard enabled, auth == .ready else { return }
        refreshPermission()
        guard permission else { return }
        if WeChatCapture.frontWeChat() != nil, !WeChatCapture.blocked() {
            if !watching { watching = true; publish() }
            if !capturing {
                capturing = true
                let start = epoch
                Task {
                    defer { capturing = false }
                    do {
                        guard let library else { return }
                        let read = try await capture.scan(scope:library.captureGroupScope)
                        guard start == epoch, enabled else { capture.reset(); return }
                        guard let read else { return }
                        let hiddenBefore = library.hiddenGroups
                        let changed = try library.ingest(conversation: read.title,
                            messages: read.messages.map { ($0.sender,$0.text) }, now: now, conversationIsGroup: read.group)
                        let scopeChanged = hiddenBefore != library.hiddenGroups
                        if scopeChanged && organizing { cancelOrganization() }
                        let hadError = captureError != nil
                        captureError = nil
                        if changed || hadError || scopeChanged { publish() }
                    } catch {
                        guard start == epoch, enabled else { return }
                        if captureError == nil {
                            captureError = "微信窗口暂时无法读取，或无法保存识别内容。"
                            publish()
                        }
                    }
                }
            }
        } else if watching {
            invalidateCapture()
            publish()
        }
        if Date().timeIntervalSinceReferenceDate >= nextOrganization {
            nextOrganization = Date().timeIntervalSinceReferenceDate + 30
            organize()
        }
    }

    private func organize() {
        refreshPermission()
        guard enabled, permission, auth == .ready, !organizing, modelError == nil,
              !WeChatCapture.blocked(), let library, let chatGPT, let schema else { return }
        guard library.historyReplayPendingIDs.isEmpty, library.data.fullReplayActive != true else { return }
        let date = Date()
        let day = organizationDay(date)
        let batch = library.batch(now: date.timeIntervalSince1970)
        guard !batch.isEmpty, library.mayCall(on: day) else { return }
        do { try library.countCall(on: day) }
        catch { modelError = "无法保存整理进度。"; publish(); return }
        runOrganization(library: library, chatGPT: chatGPT, schema: schema, first: batch)
    }

    private func organizeNow(conversation: String? = nil) throws {
        guard !organizing else { return }
        guard auth == .ready, let library, let chatGPT, let schema else { throw StillError("请先连接 ChatGPT 套餐。") }
        let pending = conversation.map { library.pendingIDs(in: $0) } ?? library.pendingIDs
        let historic = pending.intersection(library.historyReplayPendingIDs)
        let queued = historic.isEmpty ? pending : historic
        let limit = historic.isEmpty ? 48 : 96
        let first = library.batch(now: now, quiet: 0, limit: limit, ids: queued)
        guard !first.isEmpty else { return }
        modelError = nil
        manualTotal = queued.count
        manualDone = 0
        runOrganization(library: library, chatGPT: chatGPT, schema: schema, first: first, queued: queued,
                        conversation: conversation, limit: limit, replay: !historic.isEmpty)
    }

    private func runOrganization(library: Library, chatGPT: ChatGPTSession, schema: URL, first: [Source],
                                 queued: Set<String>? = nil, conversation: String? = nil, limit: Int = 48, replay: Bool = false) {
        let start = organizationEpoch
        organizationTask = Task {
            var runPeopleNext = false
            defer {
                organizationTask = nil
                manualTotal = nil
                manualDone = nil
                if runPeopleNext && start == organizationEpoch && !Task.isCancelled {
                    do {
                        if library.data.fullReplayActive == true { try continueFullReplay(library) }
                        else { try organizePeople(area:nil, allowEmpty:true) }
                    }
                    catch { modelError = error.localizedDescription }
                }
                publish()
            }
            do {
                var batch = first
                while !batch.isEmpty && start == organizationEpoch {
                    let before = library.data.entries
                    let related = library.context(for: batch, onlyIn: conversation)
                    let referenceConversations = Set(batch.map(\.conversation).filter { library.data.conversationAreas?[$0] == .side })
                    let result: Organized
                    do {
                        result = try await chatGPT.organize(batch: batch, entries: related, referenceConversations: referenceConversations, replay: replay, schema: schema)
                    } catch is HistoryCitationError where replay && batch.count > 1 {
                        batch = Array(batch.prefix(batch.count / 2))
                        continue
                    } catch where queued != nil && Self.transientOrganizationError(error) {
                        try await Task.sleep(for: .seconds(3))
                        try Task.checkCancellation()
                        result = try await chatGPT.organize(batch: batch, entries: related, referenceConversations: referenceConversations, replay: replay, schema: schema)
                    }
                    guard start == organizationEpoch, !Task.isCancelled else { return }
                    try library.merge(result, batch: batch, before: before, now: now, onlyIn: conversation, replay: replay)
                    guard let queued else { break }
                    manualDone = queued.count - queued.intersection(library.pendingIDs).count
                    publish()
                    batch = library.batch(now: now, quiet: 0, limit: limit, ids: queued)
                }
                runPeopleNext = replay && conversation == nil && library.historyReplayPendingIDs.isEmpty
            } catch {
                if start == organizationEpoch {
                    chatGPT.handle(error)
                    if auth != .ready {
                        invalidateCapture()
                        try? library.setEnabled(false)
                    }
                    modelError = Self.transientOrganizationError(error) ?
                        "与 ChatGPT 的连接中断，待整理记录已保留。可点「立即整理」继续。" :
                        (error is LocalizedError ? error.localizedDescription : "这批微信摘录暂未整理完成。")
                }
            }
        }
        publish()
    }

    private static func transientOrganizationError(_ error: Error) -> Bool {
        if let response = error as? ChatGPTRequestError { return [502,503,504].contains(response.status) }
        guard let network = error as? URLError else { return false }
        return [.networkConnectionLost, .timedOut, .cannotConnectToHost].contains(network.code)
    }

    private func continueFullReplay(_ library:Library) throws {
        guard !organizing, library.data.fullReplayActive == true else { return }
        if !library.historyReplayPendingIDs.isEmpty { try organizeNow() }
        else if !library.personPlan(area:nil).isEmpty { try organizePeople(area:nil) }
        else if !library.relationPending.isEmpty { try organizeRelationships() }
        else { try library.transaction { $0.fullReplayActive = nil } }
    }

    private func finishFullReplayPhase(_ library:Library, epoch:Int, succeeded:Bool) {
        guard succeeded, epoch == organizationEpoch, !Task.isCancelled, library.data.fullReplayActive == true else { return }
        do { try continueFullReplay(library) } catch { modelError = error.localizedDescription }
    }

    private func organizePeople(area: MemoryArea?, personID: String? = nil, allowEmpty: Bool = false) throws {
        guard !organizing else { return }
        guard auth == .ready, let library, let chatGPT,
              let schema = Bundle.main.url(forResource:"person.schema", withExtension:"json") else {
            throw StillError("请先连接 ChatGPT，再整理人物。")
        }
        let plan = library.personPlan(area: area, personID: personID)
        guard !plan.isEmpty else {
            if allowEmpty { return }
            throw StillError("这些人物的现有记录已整理。")
        }
        let start = organizationEpoch
        modelError = nil
        peopleTotal = plan.reduce(0) { $0 + $1.batch.count }
        peopleDone = 0
        organizationTask = Task {
            var succeeded = false
            defer {
                organizationTask = nil
                peopleTotal = nil
                peopleDone = nil
                finishFullReplayPhase(library,epoch:start,succeeded:succeeded)
                publish()
            }
            do {
                for var work in plan {
                    guard start == organizationEpoch, !Task.isCancelled else { return }
                    let past = library.personProfile(for: work.person)?.story ?? PersonStory()
                    let earlierIDs = Set(past.sourceIDs).subtracting(work.messages.map(\.id))
                    work.earlier = library.data.sources.filter { earlierIDs.contains($0.id) }
                    let reviewed = library.data.personNotes?[work.person.id]?.decisions?.suffix(30).map(\.finding.title) ?? []
                    let result: PersonStory
                    do { result = try await chatGPT.summarizePerson(work: work, past: past, reviewed: reviewed, schema: schema) }
                    catch where Self.transientOrganizationError(error) {
                        try await Task.sleep(for:.seconds(3))
                        try Task.checkCancellation()
                        result = try await chatGPT.summarizePerson(work: work, past: past, reviewed: reviewed, schema: schema)
                    }
                    guard start == organizationEpoch, !Task.isCancelled else { return }
                    try library.mergePerson(result, work: work)
                    peopleDone = (peopleDone ?? 0) + work.batch.count
                    publish()
                }
                succeeded = true
            } catch {
                guard start == organizationEpoch else { return }
                chatGPT.handle(error)
                modelError = error is LocalizedError ? error.localizedDescription : "人物整理暂停，已经保存的结果可继续查看。"
            }
        }
        publish()
    }

    private func organizeRelationships(area:MemoryArea? = nil, full:Bool = false, rolesOnly:Bool = false) throws {
        guard !organizing else { throw StillError("请等当前整理完成。") }
        guard let library, let chatGPT, auth == .ready,
              let schema = Bundle.main.url(forResource:"relations.schema",withExtension:"json") else {
            throw StillError("请先连接 ChatGPT，再整理关系。")
        }
        if full { try library.beginRelationReplay(area:area) }
        let plan = rolesOnly ? library.relationRolePlan(area:area) : library.relationPlan(area:area)
        guard !plan.isEmpty else { return }
        let direct = Dictionary(grouping:library.data.sources,by:\.conversation).compactMapValues(Library.directContact)
        modelError = nil
        relationshipDone = 0
        relationshipTotal = plan.reduce(0) { $0 + $1.count }
        let start = organizationEpoch
        organizationTask = Task {
            var succeeded = false
            defer {
                organizationTask = nil; relationshipDone = nil; relationshipTotal = nil
                finishFullReplayPhase(library,epoch:start,succeeded:succeeded)
                publish()
            }
            do {
                for batch in plan {
                    try Task.checkCancellation()
                    guard batch.allSatisfy({ library.allowsConversation($0.conversation) }) else { continue }
                    let result: RelationOutput
                    do { result = try await chatGPT.relationships(batch:batch,direct:direct,schema:schema,rolesOnly:rolesOnly) }
                    catch where Self.transientOrganizationError(error) {
                        try await Task.sleep(for:.seconds(3))
                        result = try await chatGPT.relationships(batch:batch,direct:direct,schema:schema,rolesOnly:rolesOnly)
                    }
                    guard start == organizationEpoch, !Task.isCancelled else { return }
                    try library.saveRelations(result,batch:batch,rolesOnly:rolesOnly)
                    relationshipDone = (relationshipDone ?? 0) + batch.count
                    Logger(subsystem:"ai.still.context",category:"relationships").notice("Processed \(self.relationshipDone ?? 0,privacy:.public)/\(self.relationshipTotal ?? 0,privacy:.public) records. Observations=\(library.data.relationFacts?.count ?? 0,privacy:.public)")
                    publish()
                }
                succeeded = true
                if rolesOnly {Logger(subsystem:"ai.still.context",category:"relationships").notice("Finished role tag review: \(self.relationshipDone ?? 0,privacy:.public) rows")}
            } catch {
                guard start == organizationEpoch, !Task.isCancelled else { return }
                chatGPT.handle(error)
                modelError = error.localizedDescription
            }
        }
        publish()
    }

    private var organizationEpoch = 0

    private func organizationDay(_ date: Date) -> String {
        let parts = Calendar.current.dateComponents([.year, .month, .day], from: date)
        return "\(parts.year ?? 0)-\(parts.month ?? 0)-\(parts.day ?? 0)"
    }

    private func cancelOrganization() {
        organizationEpoch += 1
        organizationTask?.cancel()
    }

    private func snapshot() throws -> Any {
        let excluded = library?.excludedSourceIDs ?? []
        let entries = library.map { library in
            library.presentedEntries(library.data.entries.filter { library.includes($0, excluding: excluded) })
        } ?? []
        let entryIDs = Set(entries.map(\.id))
        let reviews = library.map { library in
            library.data.reviews.filter {
                $0.isVisible && ($0.isPossibility || entryIDs.contains($0.replaces)) && library.includes($0.entry, excluding: excluded)
            }
        } ?? []
        let people = library?.observedPeople(excluding: excluded) ?? []
        let personNotes = Dictionary(uniqueKeysWithValues: people.compactMap { person -> (String,PersonProfile)? in
            guard let notes = library?.personProfile(for: person), !notes.sourceIDs.isEmpty else { return nil }
            return (person.id,notes)
        })
        let visible = Set(entries.flatMap(\.sources) + reviews.flatMap { $0.entry.sources } +
                          people.flatMap(\.sourceIDs) + personNotes.values.flatMap(\.sourceIDs))
        let sources = library?.data.sources.filter { visible.contains($0.id) && !excluded.contains($0.id) } ?? []
        var relationshipAreas: [String:Int] = [:]
        if let library {
            for row in library.relationPending { relationshipAreas[library.area(for:row).rawValue,default:0] += 1 }
        }
        let status = Status(permission: permission, auth: auth, accounts: chatGPT?.accounts ?? [],
                            accountID: chatGPT?.activeID, pendingAuthorization: chatGPT?.pendingAuthorization == true,
                            enabled: enabled && auth == .ready && permission, watching: watching,
                            progress: organizing ? "organizing" : "idle", pending: library?.pendingCount ?? 0,
                            processed: library.map { $0.data.processed.count - excluded.intersection($0.data.processed).count } ?? 0,
                            recordCount: (library?.data.sources.count ?? 0) - excluded.count,
                            nextBatchAt: library?.nextBatchAt,
                            dailyLimitReached: library?.mayCall(on: organizationDay(Date())) == false,
                            error: modelError ?? captureError, storageError: storageError ?? library?.backupWarning,
                            manualTotal: manualTotal, manualDone: manualDone, peopleTotal: peopleTotal, peopleDone: peopleDone,
                            relationshipAreas:relationshipAreas, relationshipPending: relationshipAreas.values.reduce(0,+), relationshipProgress: relationshipDone, relationshipTotal: relationshipTotal, libraryRevision: library?.revision ?? 0,
                            historyReplayPending: library?.historyReplayPendingIDs.isEmpty == false || library?.data.fullReplayActive == true,
                            update:updater.state)
        let recordAreas = library.map { library in
            library.data.sources.reduce(into: [String:Int]()) { counts, source in
                if !excluded.contains(source.id) { counts[library.area(for: source).rawValue, default: 0] += 1 }
            }
        } ?? [:]
        let state = Snapshot(pinnedMemories:(library?.data.pinnedMemories ?? []).filter(entryIDs.contains), entries: entries, sources: sources, reviews: reviews, recordAreas: recordAreas,
                             conversationRules: library.flatMap { lib in lib.data.conversationAreas?.filter { lib.allowsConversation($0.key) } } ?? [:],
                             people: people, personNotes: personNotes, status: status)
        return try JSONSerialization.jsonObject(with: JSONEncoder().encode(state))
    }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage,
                               replyHandler: @escaping (Any?, String?) -> Void) {
        guard message.name == "still", message.frameInfo.isMainFrame,
              message.frameInfo.request.url?.standardizedFileURL == html,
              let body = message.body as? [String: Any], let action = body["action"] as? String,
              let payload = body["payload"] as? [String: Any] else {
            replyHandler(nil, "Invalid Still request.")
            return
        }
        do {
            switch action {
            case "state": break
            case "checkUpdate":
                updater.check(manual:true)
            case "setAutomaticUpdates":
                guard let enabled = payload["enabled"] as? Bool else { throw StillError("无法读取自动更新设置。") }
                updater.setAutomatic(enabled)
            case "installUpdate":
                guard !organizing && loginTask == nil && logoutTask == nil else {
                    throw StillError("请等当前整理或登录完成，再重启更新。")
                }
                guard updater.state.phase == "ready" else { throw StillError("尚未下载可安装的更新。") }
                try updater.scheduleInstall(relaunch:true)
                DispatchQueue.main.async { NSApp.terminate(nil) }
            case "ocrHold":
                guard let library else { throw StillError("当前无法读取待核对原文。") }
                let rows = library.data.ocrHold ?? []
                let offset = max(0,min(rows.count,payload["offset"] as? Int ?? 0))
                let page = rows.reversed().dropFirst(offset).prefix(30)
                replyHandler(["total":rows.count,"rows":try JSONSerialization.jsonObject(with:JSONEncoder().encode(Array(page)))],nil)
                return
            case "groups":
                guard let library else { throw StillError("当前无法读取群聊范围。") }
                replyHandler(["groups":try JSONSerialization.jsonObject(with:JSONEncoder().encode(library.groupSettings()))],nil)
                return
            case "followGroup":
                guard let library, let name = payload["name"] as? String, let follow = payload["follow"] as? Bool else { throw StillError("缺少群聊名称。") }
                if organizing { cancelOrganization() }
                try library.setGroup(name,followed:follow)
                capture.reset()
                publish()
            case "cleanIgnoredGroups":
                guard let library, let rooms = payload["rooms"] as? [String:Int] else { throw StillError("缺少群聊清理名单。") }
                try library.cleanIgnoredGroups(rooms)
                if organizing { cancelOrganization() }
                invalidateCapture()
                publish()
            case "organizeRelationships":
                try organizeRelationships(area:(payload["area"] as? String).flatMap(MemoryArea.init(rawValue:)),full:payload["full"] as? Bool == true,rolesOnly:payload["rolesOnly"] as? Bool == true)
            case "reviewRelationTag":
                guard let library,let edge=payload["edge"] as? String,let action=payload["decision"] as? String else {throw StillError("请选择关系标签。")}
                try library.reviewTag(edgeID:edge,tagID:payload["tag"] as? String,action:action,from:payload["from"] as? String ?? "",label:payload["label"] as? String ?? "",area:(payload["area"] as? String).flatMap(MemoryArea.init(rawValue:)),profileID:payload["profileID"] as? String)
                publish()
            case "relations":
                guard let library else { throw StillError("当前无法读取关系网。") }
                let graph = library.network(area:(payload["area"] as? String).flatMap(MemoryArea.init(rawValue:)))
                replyHandler(["network":try JSONSerialization.jsonObject(with:JSONEncoder().encode(graph))],nil)
                return
            case "relationSources":
                guard let library, let ids = payload["ids"] as? [String] else { throw StillError("无法读取关系原文。") }
                let lookup = Set(ids)
                let rows = library.data.sources.filter { lookup.contains($0.id) && library.allowsConversation($0.conversation) }
                replyHandler(["sources":try JSONSerialization.jsonObject(with:JSONEncoder().encode(rows))],nil)
                return
            case "history":
                guard let library else { throw StillError("当前无法读取记录。") }
                let page = try library.history(query: payload["query"] as? String ?? "",
                                               conversation: payload["conversation"] as? String,
                                               before: payload["before"] as? String,
                                               area: (payload["area"] as? String).flatMap(MemoryArea.init(rawValue:)))
                let history = try JSONSerialization.jsonObject(with: JSONEncoder().encode(page))
                replyHandler(["history": history], nil)
                return
            case "permission":
                if !permission && !CGRequestScreenCaptureAccess() {
                    if let destination = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
                        NSWorkspace.shared.open(destination)
                    }
                }
                refreshPermission()
            case "login":
                try beginLogin(accountID: payload["accountID"] as? String, newAccount: payload["newAccount"] as? Bool == true)
            case "cancelLogin": cancelLogin()
            case "logout": try signOut()
            case "usage": NSWorkspace.shared.open(ChatGPTAPI.usage)
            case "setEnabled":
                guard let enabled = payload["enabled"] as? Bool else { throw StillError("缺少记录状态。") }
                try setEnabled(enabled)
            case "pinMemory":
                guard let library, let id = payload["id"] as? String, let pinned = payload["pinned"] as? Bool else { throw StillError("请选择一条记忆。") }
                try library.setMemoryPinned(id,pinned:pinned)
            case "save":
                guard let library else { throw StillError("当前无法写入上下文库。") }
                let draft = try JSONDecoder().decode(Draft.self, from: JSONSerialization.data(withJSONObject: payload))
                try library.save(draft, now: now)
            case "correctOutgoing":
                guard let library, let id = payload["id"] as? String else { throw StillError("没有找到这条记录。") }
                try library.correctOutgoing(id)
                if organizing { cancelOrganization() }
                publish()
            case "forget":
                guard let library, let id = payload["id"] as? String else { throw StillError("没有找到这条上下文。") }
                try library.forget(id)
                if organizing { cancelOrganization() }
            case "review":
                guard let library, let id = payload["id"] as? String, let accept = payload["accept"] as? Bool else {
                    throw StillError("没有找到这条待确认记录。")
                }
                try library.review(id, accept: accept, now: now)
            case "reviewPerson":
                guard let library, let id = payload["id"] as? String, let finding = payload["finding"],
                      let accept = payload["accept"] as? Bool else { throw StillError("没有找到这条可能。") }
                let item = try JSONDecoder().decode(PersonFinding.self,from:JSONSerialization.data(withJSONObject:finding))
                try library.reviewPerson(id,finding:item,accept:accept)
            case "clear":
                guard let library else { throw StillError("当前无法写入上下文库。") }
                try library.clear()
                cancelOrganization()
                invalidateCapture()
                captureError = nil
                modelError = nil
                publish()
            case "retry":
                guard enabled, permission, auth == .ready else { throw StillError("请先恢复微信记录并检查授权。") }
                modelError = nil
                organize()
            case "organizeNow": try organizeNow(conversation: payload["conversation"] as? String)
            case "rebuildHistory":
                guard !organizing, auth == .ready, let library, schema != nil else {
                    throw StillError("暂时无法重跑历史，请检查 ChatGPT 连接和整理状态。")
                }
                try library.beginHistoryReplay(includeRelationships:true)
                try continueFullReplay(library)
            case "organizePeople": try organizePeople(area:(payload["area"] as? String).flatMap(MemoryArea.init(rawValue:)),
                                                       personID:payload["personID"] as? String)
            case "stopOrganization":
                if manualTotal != nil || peopleTotal != nil || relationshipDone != nil { cancelOrganization() }
            case "conversationArea":
                guard !organizing, let library, let conversation = payload["conversation"] as? String else {
                    throw StillError("当前无法更改会话归属。")
                }
                try library.setConversationArea(conversation, area: (payload["area"] as? String).flatMap(MemoryArea.init(rawValue:)))
            case "copy":
                guard let value = payload["text"] as? String, value.count <= 2000 else { throw StillError("无法复制此条内容。") }
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(value, forType: .string)
            default: throw StillError("Still 不支持此操作。")
            }
            replyHandler(["state": try snapshot()], nil)
        } catch {
            replyHandler(["error": error is StillError ? error.localizedDescription : "无法完成操作，请稍后重试。"], nil)
        }
    }

    private func publish() {
        web?.evaluateJavaScript("window.dispatchEvent(new Event('still-update'))", completionHandler: nil)
        let recording = enabled && permission && auth == .ready
        let pending = library?.pendingCount ?? 0
        popover.status = organizing ? "正在整理" : !recording ? "已暂停" : watching ? "正在记录" : pending > 0 ? "待整理 \(pending) 条" : "等待微信"
        popover.action = recording ? "暂停" : "继续"
        popover.active = organizing || (recording && watching)
    }

    private func setupStatusItem() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        let mark = NSImage(size: NSSize(width: 18, height: 16), flipped: false) { _ in
            NSColor.black.setFill()
            for center in [CGPoint(x:9,y:11.5), CGPoint(x:5,y:5), CGPoint(x:13,y:5)] {
                NSBezierPath(ovalIn: NSRect(x:center.x - 2.15,y:center.y - 2.15,width:4.3,height:4.3)).fill()
            }
            return true
        }
        mark.isTemplate = true
        item.button?.image = mark
        item.button?.setAccessibilityLabel("Still")
        item.button?.toolTip = "Still"
        item.button?.target = self
        item.button?.action = #selector(showPopover)
        item.button?.sendAction(on: [.leftMouseUp, .rightMouseUp])
        statusItem = item
        publish()
    }

    @objc private func showPopover() {
        guard let button = statusItem?.button else { return }
        if NSApp.currentEvent?.type == .rightMouseUp {
            popover.close()
            let menu = NSMenu()
            let settings = NSMenuItem(title: "设置…", action: #selector(openSettings), keyEquivalent: "")
            settings.target = self
            menu.addItem(settings)
            let update = NSMenuItem(title:"检查更新…", action:#selector(checkForUpdate), keyEquivalent:"")
            update.target = self
            menu.addItem(update)
            let quit = NSMenuItem(title: "退出 Still", action: #selector(quit), keyEquivalent: "")
            quit.target = self
            menu.addItem(quit)
            menu.popUp(positioning: nil, at: NSPoint(x: 0, y: button.bounds.maxY), in: button)
        } else {
            popover.toggle(at: button, changeRecording: { [weak self] in self?.toggleFromMenu() },
                           openContext: { [weak self] in self?.openContext() })
        }
    }

    @objc private func openContext() {
        popover.close()
        openWindow()
    }

    @objc private func openSettings() {
        popover.close()
        launchRequestedSettings = true
        openWindow()
        if let web, !web.isLoading { dispatchSettings() }
    }

    @objc private func toggleFromMenu() {
        let recording = enabled && permission && auth == .ready
        do { try setEnabled(!recording) }
        catch { openSettings() }
    }

    @objc private func checkForUpdate() {
        updater.check(manual:true)
        openSettings()
    }

    @objc private func quit() { NSApp.terminate(nil) }

    private func openWindow() {
        if window == nil, let html {
            let preferences = WKWebViewConfiguration()
            preferences.websiteDataStore = .nonPersistent()
            if CommandLine.arguments.contains("--organize-relationships") || CommandLine.arguments.contains("--relationships") || CommandLine.arguments.contains("--rebuild-relationships") {
                preferences.userContentController.addUserScript(WKUserScript(source:"window.stillOpenRelationships = true",injectionTime:.atDocumentStart,forMainFrameOnly:true))
            }
            preferences.userContentController.addScriptMessageHandler(self, contentWorld: .page, name: "still")
            let web = WKWebView(frame: .zero, configuration: preferences)
            web.navigationDelegate = self
            let created = NSWindow(contentRect: NSRect(x:0,y:0,width:1040,height:680),
                                   styleMask:[.titled,.closable,.miniaturizable,.resizable], backing:.buffered, defer:false)
            created.title = "Still"
            created.minSize = NSSize(width: 700, height: 510)
            created.isReleasedWhenClosed = false
            created.contentView = web
            created.center()
            window = created
            self.web = web
            web.loadFileURL(html, allowingReadAccessTo: html.deletingLastPathComponent())
        }
        window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    private func dispatchSettings() {
        launchRequestedSettings = false
        web?.evaluateJavaScript("window.dispatchEvent(new Event('still-settings'))", completionHandler: nil)
    }

    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        decisionHandler(navigationAction.targetFrame?.isMainFrame == true &&
                        navigationAction.request.url?.standardizedFileURL == html ? .allow : .cancel)
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        if launchRequestedSettings { dispatchSettings() }
        #if STILL_TESTS
        if uiSmoke, let dataRoot { Tests.checkWeb(webView, root: dataRoot) }
        #endif
    }
}
