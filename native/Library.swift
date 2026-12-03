import Foundation
import CryptoKit
import Security

enum Kind: String, Codable, CaseIterable { case about, people, rules, decisions, projects, summary }

enum WeChatConversation {
    private static let officialTitles: Set<String> = [
        "official accounts", "official account", "公众号", "公眾號",
        "订阅号消息", "訂閱號消息", "订阅号", "訂閱號", "服务号", "服務號"
    ]

    static func isOfficial(_ title: String) -> Bool {
        let normalized = title.precomposedStringWithCompatibilityMapping
            .split(whereSeparator: \.isWhitespace).joined(separator: " ").lowercased()
        return officialTitles.contains(normalized)
    }
}

struct Source: Codable, Equatable {
    var id: String
    var conversation: String
    var sender: String
    var text: String
    var seen: Double
    var capturedDay: String? = nil
    var conversationIsGroup: Bool? = nil
    var senderCorrected: Bool? = nil

    var day: String {
        capturedDay ?? Self.localDay(at: seen)
    }

    static func localDay(at timestamp: Double) -> String {
        let parts = Calendar(identifier: .gregorian).dateComponents([.year, .month, .day], from: Date(timeIntervalSince1970: timestamp))
        return String(format: "%04d-%02d-%02d", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0)
    }
}

struct HistoryPage: Encodable {
    let records: [Source]
    let conversations: [String]
    let next: String?
    let totalCount: Int
    var conversationArea: MemoryArea? = nil
    var pendingInConversation: Int? = nil
}

struct Entry: Codable, Equatable {
    var id: String
    var kind: Kind
    var title: String
    var text: String
    var scope: String
    var sources: [String]
    var related: [String]
    var updated: Double
    var area: MemoryArea? = nil
    var person: String? = nil
    var personKey: String? = nil
    var explicitArea: Bool? = nil
    var externalReference: Bool? = nil
    var userEdited: Bool? = nil
    var sideReferenceConversations: [String]? = nil

    var summaryDay: String? {
        guard kind == .summary else { return nil }
        return id.split(separator: ":").dropFirst().first.map(String.init)
    }
}

struct Review: Codable, Equatable {
    var id: String
    var replaces: String
    var entry: Entry

    var isPossibility: Bool { replaces.isEmpty }
    var isVisible: Bool { !isPossibility || MemoryInference.accepts(title:entry.title,text:entry.text) }
}

struct Draft: Decodable {
    var id: String?
    var kind: Kind
    var title: String
    var text: String
    var scope: String
    var area: MemoryArea? = nil
    var resetArea: Bool? = nil
}

enum MemoryBasis: String, Decodable { case standing, repeated, sharedMethod, situational, banter, other }

struct Proposal: Decodable {
    let kind: Kind
    let title: String
    let text: String
    let scope: String
    let change: String
    let target: String
    let sourceIDs: [String]
    let relatedTitles: [String]
    var person: String? = nil
    var basis: MemoryBasis? = nil
}

struct SummaryProposal: Decodable {
    let title: String
    let text: String
    let sourceIDs: [String]
}

struct Organized: Decodable {
    let entries: [Proposal]
    let summaries: [SummaryProposal]

    init(entries: [Proposal], summaries: [SummaryProposal] = []) {
        self.entries = entries
        self.summaries = summaries
    }
}

struct LibraryData: Codable, Equatable {
    var pinnedMemories: [String]? = nil
    var ocrHold: [Source]? = nil
    var ocrQualityVersion: Int? = nil
    var seenGroupTitles: Set<String>? = nil
    var followedGroups: [String:Bool]? = nil
    var tagChoices: [String:RelationTagChoice]? = nil
    var relationFacts: [RelationFact]? = nil
    var relationExamined: Set<String>? = nil
    var enabled = false
    var entries: [Entry] = []
    var sources: [Source] = []
    var reviews: [Review] = []
    var processed: Set<String> = []
    var forgotten: Set<String> = []
    var callDay = ""
    var calls = 0
    var conversationAreas: [String: MemoryArea]? = nil
    var personNotes: [String: PersonNotes]? = nil
    var skippedPossibilities: Set<String>? = nil
    var historyReplayIDs: Set<String>? = nil
    var fullReplayActive: Bool? = nil
}

struct StillError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

final class Library {
    static let quietInterval: Double = 600
    private static let portraitSlot = try! NSRegularExpression(pattern: #"\{\{([1-9][0-9]*)\}\}"#)
    private static let personScopePattern = try! NSRegularExpression(pattern: #"^与\s*(.+?)\s*的(?:关系|沟通|交流|合作|协作)$"#)
    private(set) var data: LibraryData
    // Source IDs include the original text. This index also works for pre-upgrade memories.
    private var playfulSources = Set<String>()
    private var seriousSources = Set<String>()
    var backupWarning: String? { store.backupWarning }
    var revision: Int { store.revision }
    private let store: RowStore
    private var knownIDs: Set<String> = []

    private var groupTitles = Set<String>()
    private(set) var hiddenGroups = Set<String>()
    private func refreshGroups() {
        groupTitles = GroupFocus.names(in:data)
        hiddenGroups = Set(groupTitles.filter { !followsGroup($0) })
    }
    var captureGroupScope: CaptureGroupScope { CaptureGroupScope(known:groupTitles,hidden:hiddenGroups) }
    private func followsGroup(_ name:String) -> Bool {
        data.followedGroups?[name] ?? (GroupFocus.topic(name) != nil)
    }
    func allowsConversation(_ title:String) -> Bool {
        !hiddenGroups.contains(title) && !WeChatConversation.isOfficial(title)
    }
    func groupSettings() -> [GroupSetting] {
        let counts = Dictionary(grouping:data.sources,by:\.conversation).mapValues(\.count)
        return groupTitles.filter { !WeChatConversation.isOfficial($0) }.sorted().map { name in
            GroupSetting(name:name,followed:followsGroup(name),reason:data.followedGroups?[name] != nil ? "手动设置" : GroupFocus.topic(name) ?? "其他群",stored:counts[name] ?? 0)
        }
    }
    func setGroup(_ raw:String,followed:Bool) throws {
        let name = raw.trimmingCharacters(in:.whitespacesAndNewlines)
        guard (1...150).contains(name.count), !WeChatConversation.isOfficial(name) else { throw StillError("请输入有效的群聊名称。") }
        try transaction { state in
            var settings = state.followedGroups ?? [:]; settings[name] = followed; state.followedGroups = settings
        }
    }

    // Count and name are both part of the preview. Never expand a cleanup to
    // newly ignored rooms or to messages captured after the user saw the preview.
    func cleanIgnoredGroups(_ expected: [String:Int]) throws {
        let rooms = Set(expected.keys)
        let deleted = data.sources.filter { rooms.contains($0.conversation) }
        let counts = Dictionary(grouping:deleted,by:\.conversation).mapValues(\.count)
        guard !rooms.isEmpty, rooms.isSubset(of:hiddenGroups), counts == expected else {
            throw StillError("群聊范围或记录数已变化，请重新查看清理名单。")
        }
        try removeSources(deleted, rooms:rooms, quarantine:false)
    }

    private func repairHistoricalOCR() throws {
        guard data.ocrQualityVersion != 1 else { return }
        let suspect = data.sources.filter { OCRQuality.reason($0) != nil }
        guard !suspect.isEmpty else { return }
        let titles = Set(suspect.map(\.conversation).filter(OCRQuality.suspectTitle))
        try removeSources(suspect,rooms:titles,quarantine:true)
    }

    private func removeSources(_ deleted:[Source], rooms:Set<String>, quarantine:Bool) throws {
        let ids = Set(deleted.map(\.id))
        func dependsOnRoom(_ entry:Entry) -> Bool {
            entry.sources.contains(where:ids.contains) || (entry.kind == .summary && rooms.contains(entry.scope))
                || (entry.sideReferenceConversations ?? []).contains(where:rooms.contains)
        }

        try transaction(purgeBackup:!quarantine) { state in
            if quarantine {
                state.ocrQualityVersion = 1
                state.ocrHold = (state.ocrHold ?? []) + deleted
                guard !deleted.isEmpty else { return }
            } else {
                state.seenGroupTitles = (state.seenGroupTitles ?? []).union(rooms)
            }
            let stale = state.entries.filter { $0.userEdited != true && dependsOnRoom($0) }
            let gone = Set(stale.map(\.id))
            let staleReviews = state.reviews.filter { gone.contains($0.replaces) || dependsOnRoom($0.entry) }
            let reviewIDs = Set(staleReviews.map(\.id))
            let reprocess = stale.flatMap(\.sources) + staleReviews.flatMap { $0.entry.sources }

            state.entries.removeAll { gone.contains($0.id) }
            for i in state.entries.indices {
                state.entries[i].sources.removeAll(where:ids.contains)
                state.entries[i].related.removeAll(where:gone.contains)
                state.entries[i].sideReferenceConversations?.removeAll(where:rooms.contains)
            }
            state.reviews.removeAll { reviewIDs.contains($0.id) }
            for i in state.reviews.indices { state.reviews[i].entry.related.removeAll(where:gone.contains) }

            if var notes = state.personNotes {
                for (key,var person) in notes {
                    let findings = person.output.facts + person.output.summaries + (person.story?.findings ?? []) + (person.decisions ?? []).map(\.finding)
                    let keep: (PersonFinding) -> Bool = { !$0.sourceIDs.contains(where:ids.contains) }
                    let invalid = findings.filter { !keep($0) }
                    guard !invalid.isEmpty || !person.examined.isDisjoint(with:ids) else { continue }
                    person.examined.subtract(ids.union(invalid.flatMap(\.sourceIDs)))
                    person.output.facts.removeAll { !keep($0) }
                    person.output.summaries.removeAll { !keep($0) }
                    person.story = person.story?.keeping(keep)
                    person.decisions?.removeAll { !keep($0.finding) }
                    let empty = person.output.sourceIDs.isEmpty && (person.story?.findings.isEmpty ?? true)
                        && (person.decisions?.isEmpty ?? true) && person.examined.isEmpty
                    notes[key] = empty ? nil : person
                }
                state.personNotes = notes
            }
            // transaction also removes relation facts that cite changed sources.
            state.tagChoices = state.tagChoices?.filter { !rooms.contains($0.value.conversation) }
            state.relationFacts?.removeAll { rooms.contains($0.conversation) }
            state.relationExamined?.subtract(ids)
            state.processed.subtract(ids.union(reprocess))
            state.historyReplayIDs?.subtract(ids)
            state.sources.removeAll { ids.contains($0.id) }
        }
        playfulSources.subtract(ids)
        seriousSources.subtract(ids)
    }

    init(path: URL, key: SymmetricKey) throws {
        (store,data) = try RowStore.open(legacy:path,key:key)
        try repairHistoricalOCR()
        refreshKnownIDs()
        refreshGroups()
        indexTone(data.sources)
    }

    init(readOnly url:URL,key:SymmetricKey) throws {
        (store,data) = try RowStore.readOnly(url,key:key)
        refreshKnownIDs()
        refreshGroups()
        indexTone(data.sources)
    }

    func beginPersonReplay() throws {
        try transaction { state in
            for key in (state.personNotes ?? [:]).keys { state.personNotes?[key]?.examined.removeAll() }
        }
    }

    private func refreshKnownIDs() {
        knownIDs = data.processed.union(data.sources.map(\.id))
        for source in data.sources where source.senderCorrected == true {
            let normalized = Self.normalizedMessage(source.text)
            for sender in [source.sender,""] {
                knownIDs.insert(Self.messageID(conversation:source.conversation,sender:sender,normalized:normalized))
            }
        }
    }

    private func indexTone(_ sources: [Source]) {
        for source in sources {
            if MemoryInference.seriousBoundary(source.text) { seriousSources.insert(source.id) }
            else if MemoryInference.playfulRequest(source.text) { playfulSources.insert(source.id) }
        }
    }

    private func isPlayfulMemory(_ entry: Entry) -> Bool {
        guard !entry.sources.isEmpty, entry.userEdited != true, entry.kind != .summary,
              entry.kind == .rules || MemoryInference.prescribesBehavior(entry.title) else { return false }
        let ids = Set(entry.sources)
        if !ids.isDisjoint(with: seriousSources) { return false }
        return MemoryInference.playfulRequest(entry.title + " " + entry.text) || !ids.isDisjoint(with: playfulSources)
    }

    static func keyFromKeychain() throws -> SymmetricKey {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "Still Context Library",
            kSecAttrAccount as String: "local-v1"
        ]
        var found: CFTypeRef?
        var search = query
        search[kSecReturnData as String] = true
        let status = SecItemCopyMatching(search as CFDictionary, &found)
        if status == errSecSuccess, let bytes = found as? Data, bytes.count == 32 {
            return SymmetricKey(data: bytes)
        }
        guard status == errSecItemNotFound else { throw StillError("无法读取 Still 的钥匙串密钥（\(status)）。") }
        let key = SymmetricKey(size: .bits256)
        var item = query
        item[kSecValueData as String] = key.withUnsafeBytes { Data($0) }
        let add = SecItemAdd(item as CFDictionary, nil)
        if add == errSecDuplicateItem { return try keyFromKeychain() }
        guard add == errSecSuccess else { throw StillError("无法创建 Still 的钥匙串密钥（\(add)）。") }
        return key
    }

    func transaction(purgeBackup:Bool = false, _ mutate: (inout LibraryData) throws -> Void) throws {
        var next = data
        try mutate(&next)
        if let pins = next.pinnedMemories, next.entries != data.entries {
            let valid = Set(next.entries.lazy.filter { $0.kind != .summary }.map(\.id))
            next.pinnedMemories = pins.filter(valid.contains)
        }
        if data.sources != next.sources, next.relationFacts != nil || next.tagChoices != nil {
            let updated = Dictionary(uniqueKeysWithValues:next.sources.map { ($0.id,$0) })
            let changed = Set(data.sources.lazy.filter { updated[$0.id] != $0 }.map(\.id))
            if !changed.isEmpty {
                next.tagChoices = next.tagChoices?.filter { !$0.value.anchors.contains(where:changed.contains) }
            }
            let stale = next.relationFacts?.filter { $0.citations.contains { changed.contains($0.sourceID) } } ?? []
            let ids = Set(stale.map(\.id))
            next.relationFacts?.removeAll { ids.contains($0.id) }
            next.relationExamined?.subtract(changed.union(stale.flatMap { $0.citations.map(\.sourceID) }))
        }
        try store.save(from:data,to:next,purgeBackup:purgeBackup)
        let refreshGroupIndex = data.sources != next.sources || data.seenGroupTitles != next.seenGroupTitles || data.followedGroups != next.followedGroups
        let refresh = data.sources != next.sources || data.processed != next.processed
        data = next
        if refresh { refreshKnownIDs() }
        if refreshGroupIndex { refreshGroups() }
    }

    func setEnabled(_ enabled: Bool) throws { try transaction { $0.enabled = enabled } }
    func clear() throws {
        try transaction(purgeBackup:true) { $0 = LibraryData() }
        playfulSources.removeAll()
        seriousSources.removeAll()
    }

    @discardableResult
    func ingest(conversation: String, messages: [(sender: String, text: String)], now: Double,
                conversationIsGroup: Bool? = nil) throws -> Bool {
        guard !WeChatConversation.isOfficial(conversation), !OCRQuality.suspectTitle(conversation) else { return false }
        let knownGroup = groupTitles.contains(conversation)
        let reportedGroup = conversationIsGroup == true || GroupFocus.academicGroupTitle(conversation) || (conversationIsGroup == nil && GroupFocus.groupTitle(conversation))
        if !knownGroup && (reportedGroup || groupTitles.contains(where: { GroupFocus.roomKey($0) == GroupFocus.roomKey(conversation) })) {
            try transaction { state in
                state.seenGroupTitles = (state.seenGroupTitles ?? []).union([conversation])
            }
        }
        if hiddenGroups.contains(conversation) { return false }
        var batchIDs = Set<String>()
        let capturedDay = Source.localDay(at:now)
        let fresh = messages.compactMap { message -> Source? in
            let text = message.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty, !text.components(separatedBy:.newlines).contains(where:OCRQuality.unread) else { return nil }
            let normalized = Self.normalizedMessage(text)
            let id = Self.messageID(conversation: conversation, sender: message.sender, normalized: normalized)
            guard !knownIDs.contains(id), batchIDs.insert(id).inserted else { return nil }
            return Source(id: id, conversation: conversation, sender: message.sender, text: text,
                          seen: now, capturedDay: capturedDay, conversationIsGroup: conversationIsGroup)
        }
        guard !fresh.isEmpty else { return false }
        try store.append(fresh,start:data.sources.count,areas:data.conversationAreas ?? [:])
        data.sources.append(contentsOf:fresh)
        knownIDs.formUnion(batchIDs)
        indexTone(fresh)
        return true
    }

    private static func normalizedMessage(_ text: String) -> String {
        text.precomposedStringWithCompatibilityMapping.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    private static func messageID(conversation: String, sender: String, normalized: String) -> String {
        hash([conversation, sender, normalized].joined(separator: "\u{1f}"))
    }

    func correctOutgoing(_ id: String) throws {
        guard let index = data.sources.firstIndex(where: { $0.id == id }),
              !excludedSourceIDs.contains(id) else { throw StillError("没有找到这条记录。") }
        guard data.sources[index].sender != "我" else { return }
        try transaction(purgeBackup:true) { library in
            library.sources[index].sender = "我"
            library.sources[index].senderCorrected = true

            let affected = library.entries.filter { $0.userEdited != true && $0.sources.contains(id) }
            let removed = Set(affected.map(\.id))
            let reviews = library.reviews.filter { removed.contains($0.replaces) || $0.entry.sources.contains(id) }
            let reviewIDs = Set(reviews.map(\.id))
            library.entries.removeAll { removed.contains($0.id) }
            for position in library.entries.indices {
                library.entries[position].related.removeAll(where: removed.contains)
            }
            library.reviews.removeAll { reviewIDs.contains($0.id) }
            library.processed.subtract([id] + affected.flatMap(\.sources) + reviews.flatMap { $0.entry.sources })

            if var notes = library.personNotes {
                for key in notes.keys {
                    guard var person = notes[key] else { continue }
                    let safe: (PersonFinding) -> Bool = { !$0.sourceIDs.contains(id) }
                    let findings = person.output.facts + person.output.summaries + (person.story?.findings ?? [])
                    let stale = (findings + (person.decisions ?? []).map(\.finding)).filter { !safe($0) }
                    person.output.facts = person.output.facts.filter(safe)
                    person.output.summaries = person.output.summaries.filter(safe)
                    person.story = person.story?.keeping(safe)
                    person.decisions = person.decisions?.filter { safe($0.finding) }
                    person.examined.subtract([id] + stale.flatMap(\.sourceIDs))
                    notes[key] = person
                }
                library.personNotes = notes
            }
        }
    }

    var excludedSourceIDs: Set<String> {
        Set(data.sources.lazy.filter { !self.allowsConversation($0.conversation) }.map(\.id))
    }

    func includes(_ entry: Entry, excluding ids: Set<String>) -> Bool {
        if isPlayfulMemory(entry) { return false }
        if entry.kind == .summary && !allowsConversation(entry.scope) { return false }
        if let origins = entry.sideReferenceConversations,
           !origins.allSatisfy({ data.conversationAreas?[$0] == .side && allowsConversation($0) }) { return false }
        return !entry.sources.contains(where: ids.contains)
    }

    func area(for source: Source) -> MemoryArea {
        data.conversationAreas?[source.conversation] ?? MemoryArea.automatic(for: source)
    }

    func setConversationArea(_ conversation: String, area: MemoryArea?) throws {
        guard data.sources.contains(where: { $0.conversation == conversation }),
              allowsConversation(conversation) else { throw StillError("会话不存在。") }
        let previous = data.conversationAreas?[conversation]
        guard previous != area else { return }
        // Pinning a side-business source changes what can become a reference, even for records already in that area.
        let changed = data.sources.lazy.filter { source in
            guard source.conversation == conversation else { return false }
            let automatic = MemoryArea.automatic(for: source)
            return (previous ?? automatic) != (area ?? automatic) || previous == .side || area == .side
        }.map(\.id)
        try transaction { data in
            var areas = data.conversationAreas ?? [:]
            areas[conversation] = area
            data.conversationAreas = areas
            data.processed.subtract(changed)
        }
    }

    func presented(_ entry: Entry, sources: [String: Source]) -> Entry {
        var result = entry
        result.explicitArea = entry.area != nil
        let evidence = entry.sources.compactMap { sources[$0] }
        let areas = Set(evidence.map { area(for: $0) })
        if result.area == nil {
            result.area = areas.count == 1 ? areas.first : nil
            if result.area == nil {
                result.area = evidence.isEmpty && MemoryArea.workTitle(entry.scope) ? .work : .personal
            }
        }
        if entry.kind == .people {
            let fullRange = NSRange(entry.scope.startIndex..<entry.scope.endIndex, in: entry.scope)
            let legacyName = Self.personScopePattern.firstMatch(in: entry.scope, range: fullRange)
                .flatMap { Range($0.range(at: 1), in: entry.scope) }
                .map { String(entry.scope[$0]).trimmingCharacters(in: .whitespaces) }
            let chats = Set(evidence.map(\.conversation))
            if let name = entry.person ?? legacyName, !name.isEmpty, !["我","你","他","她","对方","用户"].contains(name),
               chats.count == 1, let chat = chats.first {
                let keyName = ParticipantName.clean(name) ?? name
                result.person = keyName
                result.personKey = Self.personKey(keyName, conversation: chat, area: result.area ?? .personal)
            }
        }
        if entry.kind == .projects, result.area == .personal, !evidence.isEmpty,
           evidence.allSatisfy({ $0.sender != "我" && $0.conversation.hasPrefix("哥飞") }) {
            result.externalReference = true
        }
        return result
    }

    func presentedEntries(_ entries: [Entry]) -> [Entry] {
        let byID = Dictionary(uniqueKeysWithValues: data.sources.map { ($0.id,$0) })
        return entries.map { presented($0, sources: byID) }
    }

    func observedPeople(excluding excluded: Set<String>) -> [ObservedPerson] {
        let chats = Dictionary(grouping: data.sources.filter { !excluded.contains($0.id) }, by: \.conversation)
        var people: [ObservedPerson] = []
        for (chat, rows) in chats {
            if let name = ParticipantName.directName(rows) {
                let incoming = rows.filter { $0.sender == chat }
                for (scope, messages) in Dictionary(grouping: incoming, by: { area(for: $0) }) {
                    people.append(Self.observed(name, chat: chat, area: scope, incoming: messages, inGroup: false))
                }
            } else {
                // A legacy group nickname must recur on different captures. Current records also carry the group flag.
                let named = rows.compactMap { source -> (String,Source)? in
                    guard source.sender != chat, source.conversationIsGroup != false,
                          let name = ParticipantName.clean(source.sender) else { return nil }
                    return (name,source)
                }
                for group in Dictionary(grouping: named, by: { Self.titleKey($0.0) }).values {
                    let name = group[0].0
                    let messages = group.map { $0.1 }
                    let current = messages.filter { $0.conversationIsGroup == true }.count >= 2
                    let legacy = messages.count >= 3 && Set(messages.map(\.seen)).count >= 2
                    guard current || legacy else { continue }
                    for (scope, evidence) in Dictionary(grouping: messages, by: { area(for: $0) }) {
                        people.append(Self.observed(name, chat: chat, area: scope, incoming: evidence, inGroup: true))
                    }
                }
            }
        }
        return people.sorted { $0.lastSeen == $1.lastSeen ? $0.id < $1.id : $0.lastSeen > $1.lastSeen }
    }

    func personPlan(area requestedArea: MemoryArea?, personID: String? = nil) -> [PersonWork] {
        let byChat = Dictionary(grouping: data.sources, by: \.conversation)
        return observedPeople(excluding: excludedSourceIDs).filter {
            (requestedArea == nil || $0.area == requestedArea) && (personID == nil || $0.id == personID)
        }.flatMap { person in
            let stored = data.personNotes?[person.id]
            let examined = stored?.revision == PersonNotes.currentRevision ? (stored?.examined ?? []) : []
            let evidence = PersonEvidence(person: person, conversation: byChat[person.conversation] ?? [], area: area(for:))
            let records = evidence.records.filter { evidence.anchors.contains($0.id) && !examined.contains($0.id) }
            func makeWork(_ batch: [Source]) -> PersonWork {
                guard person.inGroup else { return PersonWork(person:person,batch:batch) }
                let ids = Set(batch.map(\.id))
                let scene = evidence.records.filter { ids.contains($0.id) || evidence.neighbors[$0.id]?.isDisjoint(with: ids) == false }
                return PersonWork(person:person,batch:batch,context:scene)
            }
            var batches: [PersonWork] = []
            var pending: [Source] = []
            var bytes = 0
            for source in records {
                if !pending.isEmpty && (pending.count == (person.inGroup ? 36 : 110) || bytes + source.text.utf8.count > (person.inGroup ? 12_000 : 34_000)) {
                    batches.append(makeWork(pending))
                    pending = []
                    bytes = 0
                }
                pending.append(source)
                bytes += source.text.utf8.count
            }
            if !pending.isEmpty { batches.append(makeWork(pending)) }
            return batches
        }
    }

    private func personEvidence(for person: ObservedPerson) -> PersonEvidence {
        PersonEvidence(person:person, conversation:data.sources.filter { $0.conversation == person.conversation }, area:area(for:))
    }

    func personProfile(for person: ObservedPerson) -> PersonProfile? {
        guard let notes = data.personNotes?[person.id] else { return nil }
        let evidence = personEvidence(for:person)
        let valid: (PersonFinding) -> Bool = { evidence.supports($0.sourceIDs) }
        var story = notes.story?.keeping(valid)
        let scenes = story?.timeline ?? []
        if story?.threads?.isEmpty == false {
            let recorded = Dictionary(uniqueKeysWithValues:evidence.records.map { ($0.id,$0.seen) })
            story?.threads?.removeAll { !PersonStory.connectsScenes($0,scenes:scenes,recorded:recorded) }
        }
        story?.possibilities.removeAll { !MemoryInference.accepts(title:$0.title,text:$0.text) }
        let legacy = story?.hasNarrative == true ? nil : PersonOutput(facts: notes.output.facts.filter(valid),
                                                                       summaries: notes.output.summaries.filter(valid))
        return PersonProfile(story: story, legacy: legacy,
                             confirmed: (notes.decisions ?? []).filter(\.accepted).map(\.finding).filter(valid))
    }

    func mergePerson(_ story: PersonStory, work: PersonWork) throws {
        let evidenceScope = personEvidence(for:work.person)
        let sourceIndex = Dictionary(uniqueKeysWithValues:evidenceScope.records.map { ($0.id,$0) })
        let ids = Set(work.batch.map(\.id)).intersection(evidenceScope.anchors)
        let previous = personProfile(for: work.person)?.story
        let allowed = Set(work.messages.map(\.id)).union(previous?.sourceIDs ?? [])
        func checked(_ item: PersonFinding) throws -> PersonFinding {
            let title = item.title.trimmingCharacters(in: .whitespacesAndNewlines)
            let text = item.text.trimmingCharacters(in: .whitespacesAndNewlines)
            let evidence = Self.unique(item.sourceIDs)
            guard (1...80).contains(title.count), (1...900).contains(text.count),
                  (1...8).contains(evidence.count), evidence.allSatisfy(allowed.contains), evidenceScope.supports(evidence) else {
                throw StillError("人物整理有一条缺少可核对的原文，可重试这一批。")
            }
            let time = item.timeQuote?.trimmingCharacters(in:.whitespacesAndNewlines)
            let quoted = time.flatMap { value in
                (1...36).contains(value.count) && evidence.contains { sourceIndex[$0]?.text.contains(value) == true } ? value : nil
            }
            return PersonFinding(title:title,text:text,sourceIDs:evidence,timeQuote:quoted)
        }
        guard story.timeline.count <= 12, story.possibilities.count <= 6, (story.threads?.count ?? 0) <= 4 else { throw StillError("人物整理结果超出本批范围。") }
        let portrait = try story.portrait.map { paragraphs in
            guard paragraphs.count <= 3 else { throw StillError("人物叙述超过三段，请重试。") }
            return try paragraphs.map { paragraph in
                let item = try checked(paragraph)
                let slots = Self.portraitSlot.matches(in:item.text, range:NSRange(item.text.startIndex...,in:item.text)).compactMap { match in
                    Range(match.range(at:1), in:item.text).flatMap { Int(item.text[$0]) }
                }
                let prose = Self.portraitSlot.stringByReplacingMatches(in:item.text, range:NSRange(item.text.startIndex...,in:item.text), withTemplate:"")
                guard !prose.contains("{{"), !prose.contains("}}"),
                      item.sourceIDs == paragraph.sourceIDs, Set(slots) == Set(1...item.sourceIDs.count),
                      item.sourceIDs.count <= 5 else {
                    throw StillError("人物叙述有一处引文没有对应上，可继续整理此人。")
                }
                return item
            }
        }
        let overview = try story.overview.map(checked)
        let timeline = try story.timeline.map(checked)
        let possibilities = try story.possibilities.filter { MemoryInference.accepts(title:$0.title,text:$0.text) }.map(checked)
        let scenes = timeline.isEmpty ? previous?.timeline ?? [] : timeline
        let recorded = sourceIndex.mapValues(\.seen)
        let threads = try story.threads?.map(checked).filter { PersonStory.connectsScenes($0,scenes:scenes,recorded:recorded) }
        try transaction { library in
            var notes = library.personNotes ?? [:]
            var person = notes[work.person.id] ?? PersonNotes()
            let decided = Set((person.decisions ?? []).map { Self.titleKey($0.finding.title) })
            var seen = decided
            let pending = possibilities.filter { seen.insert(Self.titleKey($0.title)).inserted }
            if person.revision != PersonNotes.currentRevision { person.examined = [] }
            person.revision = PersonNotes.currentRevision
            person.story = PersonStory(overview: overview ?? previous?.overview,
                                       timeline: scenes, possibilities: pending, threads: threads, portrait: portrait)
            person.examined.formUnion(ids)
            notes[work.person.id] = person
            library.personNotes = notes
        }
    }

    func reviewPerson(_ id: String, finding: PersonFinding, accept: Bool) throws {
        guard let person = observedPeople(excluding: excludedSourceIDs).first(where: { $0.id == id }),
              personProfile(for: person)?.story?.possibilities.contains(finding) == true else {
            throw StillError("这条可能已更新，请核对新版后再确认。")
        }
        try transaction { library in
            guard var notes = library.personNotes?[id], var story = notes.story,
                  let index = story.possibilities.firstIndex(of: finding) else { return }
            story.possibilities.remove(at: index)
            notes.story = story
            notes.decisions = (notes.decisions ?? []) + [PersonDecision(finding: finding, accepted: accept)]
            library.personNotes?[id] = notes
        }
    }

    private static func personKey(_ name: String, conversation: String, area: MemoryArea) -> String {
        hash([area.rawValue,conversation,titleKey(name)].joined(separator: "\u{1f}"))
    }

    private static func observed(_ name: String, chat: String, area: MemoryArea,
                                 incoming: [Source], inGroup: Bool) -> ObservedPerson {
        let newest = incoming.sorted { $0.seen > $1.seen }
        return ObservedPerson(id: personKey(name, conversation: chat, area: area), name: name, area: area,
                              conversation: chat, inGroup: inGroup, received: incoming.count,
                              sourceIDs: Array(newest.prefix(3).map(\.id)), lastSeen: newest[0].seen)
    }
    private func allowsContext(_ entry: Entry, area scope: MemoryArea, sources: [String:Source]) -> Bool {
        let resolved = presented(entry, sources: sources)
        return resolved.area == scope && resolved.externalReference != true && entry.sources.allSatisfy { id in
            guard let source = sources[id] else { return false }
            return area(for: source) == scope
        }
    }

    var pendingCount: Int { data.sources.lazy.filter(isPending).count }
    var pendingIDs: Set<String> { Set(data.sources.lazy.filter(isPending).map(\.id)) }
    var historyReplayPendingIDs: Set<String> { (data.historyReplayIDs ?? []).intersection(pendingIDs) }

    func beginHistoryReplay(includeRelationships:Bool = false) throws {
        if data.fullReplayActive == true { return }
        let continuingHistory = !historyReplayPendingIDs.isEmpty
        if continuingHistory && !includeRelationships { return }
        let ids = Set(data.sources.map(\.id)).subtracting(excludedSourceIDs)
        guard !ids.isEmpty else { return }
        try transaction { library in
            if includeRelationships {
                library.fullReplayActive = true
                library.relationExamined?.subtract(ids)
            }
            guard !continuingHistory else { return }
            library.historyReplayIDs = ids
            library.processed.subtract(ids)
            // Keep the displayed profiles and their review decisions until the new batches commit.
            library.personNotes = library.personNotes?.mapValues { old in
                var notes = old
                notes.examined.removeAll()
                return notes
            }
        }
    }

    func history(query: String, conversation: String?, before: String?, area requestedArea: MemoryArea? = nil) throws -> HistoryPage {
        var page = try store.history(query:query,chat:conversation,before:before,area:requestedArea,hidden:hiddenGroups)
        page.conversationArea = conversation.flatMap { data.conversationAreas?[$0] }
        page.pendingInConversation = conversation.map { pendingIDs(in:$0).count }
        return page
    }

    private var pendingSources: [Source] { data.sources.filter(isPending) }

    func pendingIDs(in conversation: String) -> Set<String> {
        Set(data.sources.lazy.filter { $0.conversation == conversation && self.isPending($0) }.map(\.id))
    }

    private func isPending(_ source: Source) -> Bool {
        !data.processed.contains(source.id) && allowsConversation(source.conversation)
    }

    var nextBatchAt: Double? {
        lastSeenByConversation(pendingSources).values.min().map { $0 + Self.quietInterval }
    }

    func batch(now: Double, quiet: Double = Library.quietInterval, limit: Int = 12, ids: Set<String>? = nil) -> [Source] {
        let pending = pendingSources.filter { ids?.contains($0.id) ?? true }
        let lastSeen = lastSeenByConversation(pending)
        let ready = pending.lazy.filter { now - (lastSeen[$0.conversation] ?? $0.seen) >= quiet }
        guard let first = ready.first else { return [] }
        let scope = area(for: first)
        var characters = 0
        return Array(ready.lazy.filter { self.area(for: $0) == scope }.prefix(limit).prefix { source in
            characters += source.text.utf8.count
            return characters <= 31_000 || source.id == first.id
        })
    }

    private func lastSeenByConversation(_ sources: [Source]) -> [String: Double] {
        Dictionary(sources.map { ($0.conversation, $0.seen) }, uniquingKeysWith: max)
    }

    func context(for batch: [Source], onlyIn conversation: String? = nil) -> [Entry] {
        guard let first = batch.first else { return [] }
        let chats = Set(batch.map(\.conversation))
        let knownSourceIDs = Set(data.sources.lazy.filter { chats.contains($0.conversation) }.map(\.id))
        let input = batch.map(\.text).joined(separator: "\n").lowercased()
        let excluded = excludedSourceIDs
        let scope = area(for: first)
        let sourceIndex = Dictionary(uniqueKeysWithValues: data.sources.map { ($0.id,$0) })
        let eligible = data.entries.filter {
            includes($0, excluding: excluded) && allowsContext($0, area: scope, sources: sourceIndex) &&
                Self.belongsToConversation($0, conversation, sources: sourceIndex)
        }
        let summaries = Set(batch.map(Self.summaryID))
        let memories = eligible.sorted { $0.updated > $1.updated }.lazy.filter {
            $0.kind != .summary && ($0.sources.contains(where: knownSourceIDs.contains) || input.contains(Self.titleKey($0.title)))
        }
        return Array(memories.prefix(32)) + eligible.filter { $0.kind == .summary && summaries.contains(Self.summaryBase($0.id)) }
    }

    private static func belongsToConversation(_ entry: Entry, _ conversation: String?, sources: [String:Source]) -> Bool {
        guard let conversation else { return true }
        return !entry.sources.isEmpty && entry.sources.allSatisfy { sources[$0]?.conversation == conversation }
    }

    func mayCall(on day: String) -> Bool { data.callDay != day || data.calls < 12 }
    func countCall(on day: String) throws {
        try transaction {
            if $0.callDay != day { $0.callDay = day; $0.calls = 0 }
            $0.calls += 1
        }
    }

    func setMemoryPinned(_ id:String, pinned:Bool) throws {
        guard let entry = data.entries.first(where:{ $0.id == id }), entry.kind != .summary,
              includes(entry,excluding:excludedSourceIDs) else { throw StillError("这条记忆当前不可用。") }
        if (data.pinnedMemories ?? []).contains(id) == pinned { return }
        try transaction { state in
            var pins = state.pinnedMemories ?? []
            pins.removeAll { $0 == id }
            if pinned { pins.insert(id,at:0) }
            state.pinnedMemories = pins
        }
    }

    func save(_ draft: Draft, now: Double) throws {
        let title = draft.title.trimmingCharacters(in: .whitespacesAndNewlines)
        let text = draft.text.trimmingCharacters(in: .whitespacesAndNewlines)
        let scope = draft.scope.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (1...80).contains(title.count), (1...1500).contains(text.count), scope.count <= 100 else {
            throw StillError("请填写有效的标题和上下文。")
        }
        try transaction { library in
            guard draft.kind != .summary else { throw StillError("会话摘要由微信会话生成。") }
            if let id = draft.id {
                guard let index = library.entries.firstIndex(where: { $0.id == id }) else { throw StillError("此条上下文已被删除。") }
                guard library.entries[index].kind != .summary else { throw StillError("会话摘要由微信会话生成。") }
                library.entries[index].kind = draft.kind
                library.entries[index].scope = scope
                library.entries[index].title = title
                library.entries[index].text = text
                library.entries[index].area = draft.resetArea == true ? nil : draft.area ?? library.entries[index].area
                if draft.kind != .people { library.entries[index].person = nil }
                library.entries[index].updated = now
                library.entries[index].userEdited = true
                library.entries[index].sideReferenceConversations = nil
                library.reviews.removeAll { $0.replaces == id }
            } else {
                library.entries.append(Entry(id: UUID().uuidString, kind: draft.kind, title: title, text: text, scope: scope, sources: [], related: [], updated: now, area: draft.area))
            }
        }
    }

    func forget(_ id: String) throws {
        guard let item = data.entries.first(where:{ $0.id == id }) else { return }
        try transaction(purgeBackup:true) { library in
            let linked = Set(item.sources + library.reviews.filter { $0.replaces == id }.flatMap { $0.entry.sources })
            let sourceIndex = Dictionary(uniqueKeysWithValues: library.sources.map { ($0.id,$0) })
            let resolved = presented(item, sources: sourceIndex)
            let scope = resolved.area ?? .personal
            if item.kind == .summary {
                library.forgotten.insert(Self.summaryBase(id) + ":" + scope.rawValue)
            } else {
                library.forgotten.insert(Self.tombstone(item.kind, item.title, item.text, area: scope, personKey: resolved.personKey))
            }
            library.entries.removeAll { $0.id == id }
            for index in library.entries.indices { library.entries[index].related.removeAll { $0 == id } }
            library.reviews.removeAll { $0.replaces == id }
            let personReferences = (library.personNotes ?? [:]).values.flatMap(\.sourceIDs)
            let shared = Set(library.entries.flatMap(\.sources) + library.reviews.flatMap { $0.entry.sources } + personReferences)
            let relationshipReferences = (library.relationFacts ?? []).flatMap { $0.citations.map(\.sourceID) }
            let removed = linked.subtracting(shared).subtracting(relationshipReferences)
            for source in library.sources where removed.contains(source.id) && source.senderCorrected == true {
                let message = Self.normalizedMessage(source.text)
                library.processed.formUnion([source.sender, ""].map { Self.messageID(conversation:source.conversation,sender:$0,normalized:message) })
            }
            library.sources.removeAll { removed.contains($0.id) }
            library.processed.formUnion(removed)
            library.historyReplayIDs?.subtract(removed)
        }
    }

    func review(_ id: String, accept: Bool, now: Double) throws {
        try transaction { library in
            guard let pending = library.reviews.first(where: { $0.id == id && $0.isVisible }),
                  includes(pending.entry, excluding: excludedSourceIDs) else {
                throw StillError("这条待确认记录已处理。")
            }
            let sourceIndex = Dictionary(uniqueKeysWithValues: library.sources.map { ($0.id,$0) })
            let resolved = presented(pending.entry, sources: sourceIndex)
            if pending.isPossibility {
                let scope = resolved.area ?? .personal
                guard allowsContext(pending.entry, area: scope, sources: sourceIndex) else {
                    throw StillError("来源归属已变更，请先核对原文。")
                }
                if accept {
                    var entry = pending.entry
                    entry.updated = now
                    entry.userEdited = true
                    let sameFact = library.entries.contains { existing in
                        let other = presented(existing, sources: sourceIndex)
                        return other.area == resolved.area && other.personKey == resolved.personKey &&
                            Set(existing.sources) == Set(entry.sources) && existing.text == entry.text &&
                            Self.identity(existing.kind, existing.title) == Self.identity(entry.kind, entry.title)
                    }
                    if !sameFact { library.entries.append(entry) }
                } else {
                    let key = Self.possibilityKey(resolved, area: scope, sources: sourceIndex)
                    library.skippedPossibilities = (library.skippedPossibilities ?? []).union([key])
                }
                library.reviews.removeAll { $0.id == id }
                return
            }
            guard let index = library.entries.firstIndex(where: { $0.id == pending.replaces }) else {
                throw StillError("这条待确认记录已处理。")
            }
            if accept {
                var entry = pending.entry
                let current = library.entries[index]
                let scope = presented(current, sources: sourceIndex).area ?? .personal
                guard allowsContext(current, area: scope, sources: sourceIndex),
                      allowsContext(entry, area: scope, sources: sourceIndex) else {
                    throw StillError("来源归属已变更，请先核对两条记录。")
                }
                entry.id = pending.replaces
                entry.related = Self.unique(entry.related + library.entries[index].related)
                entry.area = library.entries[index].area
                entry.updated = now
                entry.userEdited = true
                library.entries[index] = entry
            } else {
                library.forgotten.insert(Self.tombstone(resolved.kind, resolved.title, resolved.text,
                                                       area: resolved.area ?? .personal, personKey: resolved.personKey))
            }
            library.reviews.removeAll { $0.id == id }
        }
    }

    func merge(_ proposals: Organized, batch: [Source], before: [Entry], now: Double, onlyIn conversation: String? = nil,
               replay: Bool = false) throws {
        guard batch.allSatisfy({ allowsConversation($0.conversation) }) else {
            throw StillError("公众号记录已从整理范围排除。")
        }
        if let conversation, !batch.allSatisfy({ $0.conversation == conversation }) {
            throw StillError("这批记录不属于当前会话。")
        }
        let sourceIDs = Set(batch.map(\.id))
        guard let first = batch.first else { return }
        let scopeArea = area(for: first)
        guard batch.allSatisfy({ area(for: $0) == scopeArea }) else { throw StillError("不同归属的摘录需要分开整理。") }
        let excluded = excludedSourceIDs
        let storedSources = Dictionary(uniqueKeysWithValues: data.sources.map { ($0.id,$0) })
        guard batch.allSatisfy({ storedSources[$0.id] == $0 }) else {
            throw StillError("这批原文已更新，请继续整理余下记录。")
        }
        func eligible(_ entry: Entry) -> Bool {
            includes(entry, excluding: excluded) && allowsContext(entry, area: scopeArea, sources: storedSources) &&
                Self.belongsToConversation(entry, conversation, sources: storedSources)
        }
        let previous = Dictionary(uniqueKeysWithValues: before.filter {
            $0.kind != .summary && eligible($0)
        }.map { ($0.id, $0) })
        guard proposals.entries.count <= Self.entryLimit(for: batch), proposals.summaries.count <= batch.count else {
            throw StillError("整理结果超过当前批次的上限。")
        }
        try transaction { library in
            var relationRequests: [(id: String, isReview: Bool, titles: [String])] = []
            for proposal in proposals.entries {
                let title = proposal.title.trimmingCharacters(in: .whitespacesAndNewlines)
                let text = proposal.text.trimmingCharacters(in: .whitespacesAndNewlines)
                let scope = proposal.scope.trimmingCharacters(in: .whitespacesAndNewlines)
                let evidence = Self.unique(proposal.sourceIDs)
                guard proposal.kind != .summary, (1...80).contains(title.count), (1...1500).contains(text.count), scope.count <= 100,
                      !evidence.isEmpty, evidence.allSatisfy(sourceIDs.contains),
                      ["new", "update", "conflict", "possible"].contains(proposal.change) else {
                    throw StillError("整理结果缺少可核对的微信来源。")
                }
                let identity = Self.identity(proposal.kind, title)
                let name = proposal.person?.trimmingCharacters(in: .whitespacesAndNewlines)
                var entry = Entry(id: UUID().uuidString, kind: proposal.kind, title: title, text: text, scope: scope,
                                  sources: evidence, related: [], updated: now,
                                  person: proposal.kind == .people && !(name ?? "").isEmpty ? name : nil)
                let cited = evidence.compactMap { storedSources[$0] }
                if proposal.basis == .banter || isPlayfulMemory(entry) { continue }
                if entry.kind == .people || entry.kind == .rules {
                    if proposal.basis == .situational || proposal.basis == .other { continue }
                    if proposal.basis == .repeated && Set(cited.map(\.seen)).count < 2 { continue }
                    if proposal.basis == .sharedMethod && !(entry.kind == .rules && cited.allSatisfy({
                        library.conversationAreas?[$0.conversation] == .side
                    })) { continue }
                }
                if entry.kind == .rules, cited.count == evidence.count, cited.allSatisfy({
                    $0.sender != "我" && library.conversationAreas?[$0.conversation] == .side
                }) {
                    entry.sideReferenceConversations = Self.unique(cited.map(\.conversation))
                }
                let profile = presented(entry, sources: storedSources)
                let personKey = profile.personKey
                let legacyKey = personKey.flatMap { _ in profile.person.flatMap { name in
                    evidence.first.flatMap { storedSources[$0] }.map { source in
                        Self.hash([scopeArea.rawValue,Self.titleKey(source.conversation),Self.titleKey(name)].joined(separator:"\u{1f}"))
                    }
                } }
                if library.forgotten.contains(Self.tombstone(proposal.kind, title, text)) ||
                    [personKey,legacyKey].contains(where: {
                        library.forgotten.contains(Self.tombstone(proposal.kind, title, text, area: scopeArea, personKey: $0))
                    }) { continue }
                func matchesPerson(_ existing: Entry) -> Bool {
                    guard proposal.kind == .people else { return true }
                    guard let personKey else { return false }
                    return presented(existing, sources: storedSources).personKey == personKey
                }
                if proposal.change == "possible" {
                    guard MemoryInference.accepts(title:title,text:text) else { continue }
                    let key = Self.possibilityKey(profile, area: scopeArea, sources: storedSources)
                    if library.skippedPossibilities?.contains(key) == true { continue }
                    func matching(_ existing: Entry) -> Bool {
                        eligible(existing) && matchesPerson(existing) && Self.identity(existing.kind, existing.title) == identity &&
                            Self.titleKey(existing.scope) == Self.titleKey(scope)
                    }
                    if !library.entries.contains(where: matching),
                       !library.reviews.contains(where: { $0.isPossibility && $0.isVisible && matching($0.entry) }) {
                        library.reviews.append(Review(id:UUID().uuidString,replaces:"",entry:entry))
                    }
                    continue
                }
                let index: Int?
                if proposal.target.isEmpty {
                    index = library.entries.firstIndex {
                        eligible($0) && matchesPerson($0) &&
                            Self.identity($0.kind, $0.title) == identity && Self.titleKey($0.scope) == Self.titleKey(scope)
                    }
                } else {
                    guard let target = previous[proposal.target], target.kind == proposal.kind,
                          let currentIndex = library.entries.firstIndex(where: { $0.id == target.id }) else { continue }
                    let current = library.entries[currentIndex]
                    guard current.kind == proposal.kind, eligible(current) else { continue }
                    index = matchesPerson(current) ? currentIndex : nil
                }
                if let index {
                    let old = library.entries[index]
                    let changedDuringCall = previous[old.id]?.updated != old.updated
                    let differentlyStated = old.title != title || old.text != text || old.scope != scope || old.kind != proposal.kind
                    let protected = replay && (old.userEdited == true || old.sources.isEmpty)
                    if (proposal.change != "update" || changedDuringCall || protected) && differentlyStated {
                        let id = UUID().uuidString
                        library.reviews.removeAll { $0.replaces == old.id }
                        library.reviews.append(Review(id: id, replaces: old.id, entry: entry))
                        relationRequests.append((id, true, proposal.relatedTitles))
                        continue
                    }
                    entry.id = old.id
                    entry.related = old.related
                    entry.sources = Self.unique(evidence + old.sources)
                    entry.area = old.area
                    entry.userEdited = old.userEdited
                    let origins = Self.unique((entry.sideReferenceConversations ?? []) + (old.sideReferenceConversations ?? []))
                    entry.sideReferenceConversations = origins.isEmpty ? nil : origins
                    entry.person = entry.person ?? old.person
                    library.entries[index] = entry
                } else {
                    library.entries.append(entry)
                }
                relationRequests.append((entry.id, false, proposal.relatedTitles))
            }
            for request in relationRequests {
                let titles = Set(request.titles.map(Self.titleKey))
                let related = library.entries.filter {
                    $0.kind != .summary && $0.id != request.id && titles.contains(Self.titleKey($0.title)) &&
                        eligible($0)
                }.map(\.id)
                if request.isReview, let index = library.reviews.firstIndex(where: { $0.id == request.id }) {
                    let old = library.reviews[index].replaces
                    library.reviews[index].entry.related = related.filter { $0 != old }
                } else if let index = library.entries.firstIndex(where: { $0.id == request.id }) {
                    library.entries[index].related = Self.unique(library.entries[index].related + related)
                }
            }
            try mergeSummaries(proposals.summaries, batch: batch, before: before, now: now,
                               scopeArea: scopeArea, storedSources: storedSources, into: &library)
            library.processed.formUnion(sourceIDs)
            library.historyReplayIDs?.subtract(sourceIDs)
            if library.historyReplayIDs?.isEmpty == true { library.historyReplayIDs = nil }
        }
    }

    static func entryLimit(for batch: [Source]) -> Int { max(12,batch.count) }

    private static func possibilityKey(_ entry: Entry, area: MemoryArea, sources: [String:Source]) -> String {
        let chats = Set(entry.sources.compactMap { sources[$0]?.conversation }).sorted()
        let note = tombstone(entry.kind, entry.title, entry.text, area: area, personKey: entry.personKey)
        return hash(([note] + chats).joined(separator:"\u{1f}"))
    }

    private func mergeSummaries(_ proposals: [SummaryProposal], batch: [Source], before: [Entry],
                                 now: Double, scopeArea: MemoryArea, storedSources: [String:Source],
                                 into library: inout LibraryData) throws {
        let indexed = Dictionary(uniqueKeysWithValues: batch.map { ($0.id, $0) })
        let prior = Dictionary(uniqueKeysWithValues: before.filter { $0.kind == .summary }.map { ($0.id, $0.updated) })
        var seen = Set<String>()
        for proposal in proposals {
            let title = proposal.title.trimmingCharacters(in: .whitespacesAndNewlines)
            let text = proposal.text.trimmingCharacters(in: .whitespacesAndNewlines)
            let evidence = Self.unique(proposal.sourceIDs)
            let sources = evidence.compactMap { indexed[$0] }
            guard (1...80).contains(title.count), (1...1500).contains(text.count), (1...3).contains(evidence.count), let first = sources.first,
                  sources.count == evidence.count else { throw StillError("会话摘要缺少可核对的微信来源。") }
            let base = Self.summaryID(first)
            guard sources.allSatisfy({ Self.summaryID($0) == base }), seen.insert(base).inserted else {
                throw StillError("会话摘要需要按会话和日期整理。")
            }
            let scoped = base + ":" + scopeArea.rawValue
            let candidates = library.entries.filter {
                $0.kind == .summary && Self.summaryBase($0.id) == base && allowsContext($0, area: scopeArea, sources: storedSources)
            }
            let id = candidates.first(where: { $0.id == scoped })?.id ?? candidates.first?.id ?? scoped
            let legacyArea: MemoryArea = MemoryArea.workTitle(first.conversation) ? .work : .personal
            if library.forgotten.contains(scoped) ||
                (scopeArea == legacyArea && library.forgotten.contains(base)) { continue }
            let index = library.entries.firstIndex { $0.id == id }
            let existing = index.map { library.entries[$0] }
            if let existing, !allowsContext(existing, area: scopeArea, sources: storedSources) { continue }
            if prior[id] != existing?.updated { continue }
            let keptSources = Self.unique(evidence + candidates.sorted { $0.updated > $1.updated }.flatMap(\.sources))
            let summary = Entry(id: id, kind: .summary, title: title, text: text, scope: first.conversation,
                                sources: keptSources, related: [], updated: now)
            if let index { library.entries[index] = summary }
            else { library.entries.append(summary) }
            let superseded = Set(candidates.map(\.id)).subtracting([id])
            library.entries.removeAll { superseded.contains($0.id) }
        }
    }

    private static func summaryID(_ source: Source) -> String {
        "summary:\(source.day):\(hash(source.conversation))"
    }

    private static func summaryBase(_ id: String) -> String {
        id.split(separator: ":").prefix(3).joined(separator: ":")
    }

    private static func tombstone(_ kind: Kind, _ title: String, _ text: String, area: MemoryArea? = nil, personKey: String? = nil) -> String {
        let key = identity(kind, title) + "\u{1f}" + text
        guard let area else { return hash(key) }
        return hash([area.rawValue,personKey ?? "",key].joined(separator: "\u{1f}"))
    }

    static func hash(_ text: String) -> String {
        SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    private static func titleKey(_ title: String) -> String {
        title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    private static func identity(_ kind: Kind, _ title: String) -> String { kind.rawValue + "\u{1f}" + titleKey(title) }

    private static func unique(_ values: [String]) -> [String] {
        var seen = Set<String>()
        return values.filter { seen.insert($0).inserted }
    }
}
