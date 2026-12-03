import Foundation

enum MemoryInference {
    private static let directAdvice = #"(?:^|[。！？；\n])\s*(?:建议(?:你|先|下次|以后)|你\s*(?:也|或许)?可以(?:试着|考虑|先|去|问|说|和|跟)|(?:你\s*)?(?:不妨|应该|最好|可以考虑|可以先|要记得|可先)|(?:如果|下次|以后|今后|接下来)[^。！？；\n]{0,24}[，,]\s*(?:你\s*)?(?:不妨|应该|最好|可以|可先|就先|先))"#
    private static let suggestedAction = #"(?:^|[，,。！？；\n])\s*(?:(?:下次|以后|之后|今后|接下来)\s*)?(?:你\s*)?(?:(?:可以|建议|最好|不妨)(?:先|试着)?|先)(?:问|确认|联系|聊|告诉|发|约|提醒|试着)"#

    private static let playful = try! NSRegularExpression(pattern: #"(?:(?:开(?:了个|个)?玩笑|半开玩笑|闹着玩|说着玩|打趣|戏称|玩笑(?:话|口吻)|调侃(?:说|道|地|着|他|她|对方|你|用户))|(?:我要|我宣布|我决定)剥夺(?:你|您).{0,52}权[利力])"#)
    private static let serious = try! NSRegularExpression(pattern: #"(?:不开玩笑|没(?:有)?开玩笑|不是(?:在)?开玩笑|我是认真的|说正经的|说真的)[，,。！!：:\s]*(?:我希望|请|以后|今后|从今|每次|一直|别|不要|必须|上班)"#)
    private static let directive = try! NSRegularExpression(pattern: #"(?:希望|要求|规定|规则|约定|限制|禁止|最多|不超过|不能|只能|不可|必须|一次.{0,8}条|每次|总是|不许|不希望|偏好|别再|不允许|上限)"#)

    private static func matches(_ pattern: NSRegularExpression, _ text: String) -> Bool {
        pattern.firstMatch(in:text,range:NSRange(text.startIndex...,in:text)) != nil
    }

    static func seriousBoundary(_ text: String) -> Bool { matches(serious,text) }
    static func prescribesBehavior(_ text: String) -> Bool { matches(directive,text) }
    static func playfulRequest(_ text: String) -> Bool {
        let compact = text.filter { !$0.isWhitespace }
        let affirmative = compact.replacingOccurrences(of: #"(?:不是在|不是|没有|并非|不要|不许|别|没|不)开玩笑"#, with:"",options:.regularExpression)
        return matches(playful,affirmative)
    }

    static func accepts(title: String, text: String) -> Bool {
        let copy = title + "\n" + text
        return [directAdvice,suggestedAction].allSatisfy { copy.range(of:$0,options:.regularExpression) == nil }
    }
}

struct ObservedPerson: Encodable {
    let id: String
    let name: String
    let area: MemoryArea
    let conversation: String
    let inGroup: Bool
    let received: Int
    let sourceIDs: [String]
    let lastSeen: Double
}

struct PersonFinding: Codable, Equatable {
    let title: String
    let text: String
    let sourceIDs: [String]
    var timeQuote: String? = nil
}

struct PersonOutput: Codable, Equatable {
    var facts: [PersonFinding] = []
    var summaries: [PersonFinding] = []

    var sourceIDs: [String] { (facts + summaries).flatMap(\.sourceIDs) }
}

struct PersonStory: Codable, Equatable {
    var overview: PersonFinding? = nil
    var timeline: [PersonFinding] = []
    var possibilities: [PersonFinding] = []

    var threads: [PersonFinding]? = nil

    // Each {{n}} in a portrait paragraph points to its own nth source, not model-written dialogue.
    var portrait: [PersonFinding]? = nil

    var hasNarrative: Bool { !(portrait ?? []).isEmpty || overview != nil || !timeline.isEmpty || !(threads ?? []).isEmpty }
    var findings: [PersonFinding] { [overview].compactMap { $0 } + timeline + possibilities + (threads ?? []) + (portrait ?? []) }
    var sourceIDs: [String] { findings.flatMap(\.sourceIDs) }

    func keeping(_ includes: (PersonFinding) -> Bool) -> PersonStory {
        PersonStory(overview: overview.flatMap { includes($0) ? $0 : nil },
                    timeline: timeline.filter(includes), possibilities: possibilities.filter(includes),
                    threads: threads?.filter(includes), portrait: portrait?.filter(includes))
    }

    static func connectsScenes(_ thread: PersonFinding, scenes: [PersonFinding], recorded: [String:Double]) -> Bool {
        let ids = Set(thread.sourceIDs)
        let linked = scenes.map { ids.intersection($0.sourceIDs) }.filter { !$0.isEmpty }
        return linked.enumerated().contains { i, first in
            linked.dropFirst(i + 1).contains { second in
                first.isDisjoint(with:second) && first.contains { a in
                    second.contains { b in recorded[a] != nil && recorded[b] != nil && recorded[a] != recorded[b] }
                }
            }
        }
    }

    func remappingSourceIDs(_ keys: [String:String]) -> PersonStory {
        func mapped(_ finding: PersonFinding) -> PersonFinding? {
            let ids = finding.sourceIDs.compactMap { keys[$0.trimmingCharacters(in:.whitespacesAndNewlines)] }
            guard !ids.isEmpty, ids.count == finding.sourceIDs.count else { return nil }
            return PersonFinding(title:finding.title,text:finding.text,sourceIDs:ids,timeQuote:finding.timeQuote)
        }
        return PersonStory(overview:overview.flatMap(mapped),timeline:timeline.compactMap(mapped),possibilities:possibilities.compactMap(mapped),
                           threads:threads?.compactMap(mapped),portrait:portrait?.compactMap(mapped))
    }
}

struct PersonDecision: Codable, Equatable {
    let finding: PersonFinding
    let accepted: Bool
}

struct PersonProfile: Encodable {
    let story: PersonStory?
    let legacy: PersonOutput?
    let confirmed: [PersonFinding]

    var sourceIDs: [String] { (story?.sourceIDs ?? []) + (legacy?.sourceIDs ?? []) + confirmed.flatMap(\.sourceIDs) }
}

struct PersonNotes: Codable, Equatable {
    static let currentRevision = 3
    var revision: Int? = nil
    var output = PersonOutput()
    var examined: Set<String> = []
    var story: PersonStory? = nil
    var decisions: [PersonDecision]? = nil

    var sourceIDs: [String] {
        (story?.sourceIDs ?? []) + (story?.hasNarrative == true ? [] : output.sourceIDs) +
            (decisions ?? []).filter(\.accepted).flatMap { $0.finding.sourceIDs }
    }
}

struct PersonWork {
    let person: ObservedPerson
    let batch: [Source]
    var context: [Source] = []
    var earlier: [Source] = []
    var messages: [Source] {
        // Ingest order is retained inside a capture. Sorting equal timestamps by
        // content hashes would silently scramble the displayed turn order.
        context.isEmpty ? batch : context
    }
}

// Nearby group messages retain their real speakers. A person's own cited message must
// accompany each supporting neighbor, even when previous findings are carried forward.
struct PersonEvidence {
    let records: [Source]
    let anchors: Set<String>
    let neighbors: [String:Set<String>]

    init(person: ObservedPerson, conversation: [Source], area: (Source) -> MemoryArea) {
        let eligible: (Source) -> Bool = { source in
            source.conversation == person.conversation &&
                (source.conversationIsGroup == nil || source.conversationIsGroup == person.inGroup)
        }
        let own = conversation.indices.filter { i in
            let row = conversation[i]
            guard eligible(row), area(row) == person.area else { return false }
            if !person.inGroup { return row.sender == "我" || row.sender == person.conversation }
            return ParticipantName.clean(row.sender)?.lowercased() == person.name.lowercased()
        }
        anchors = Set(own.map { conversation[$0].id })
        var connections: [String:Set<String>] = [:]
        if person.inGroup {
            for i in own {
                for j in [i-1,i+1] where conversation.indices.contains(j) {
                    let row = conversation[j]
                    guard row.seen == conversation[i].seen, eligible(row), area(row) == person.area,
                          !row.sender.isEmpty, !anchors.contains(row.id) else { continue }
                    connections[row.id,default:[]].insert(conversation[i].id)
                }
            }
        }
        neighbors = connections
        let included = anchors.union(connections.keys)
        records = conversation.filter { included.contains($0.id) }
    }

    func supports(_ ids: [String]) -> Bool {
        let cited = Set(ids)
        return !cited.isDisjoint(with: anchors) && ids.allSatisfy { id in
            anchors.contains(id) || neighbors[id]?.isDisjoint(with: cited) == false
        }
    }
}

enum ParticipantName {
    private static let dateSuffix = #"\s*[（(]?\d{1,2}[./-]\d{1,2}[）)]?$"#
    private static let namePattern = #"^(?:\p{Han}{2,6}|[A-Za-z][A-Za-z0-9._-]{1,23}(?: [A-Za-z][A-Za-z0-9._-]{1,23})?)$"#
    private static let nonPersonTitles = ["公众号","订阅号","服務號","文件传输助手","传输助手","聊天记录","朋友们","群聊","群友",
                                         "联调","团队","公告","通知","客服","客栈","season","chat history","official accounts","project team","group chat"]

    static func permitsName(_ heading:String) -> Bool {
        !heading.isEmpty && heading.count <= 38 && !["我","自己","用户","对方","未知","发送人未识别"].contains(heading) &&
            !nonPersonTitles.contains(where: { heading.localizedCaseInsensitiveContains($0) }) && !MemoryArea.workTitle(heading)
    }

    static func clean(_ original: String) -> String? {
        let heading = original.precomposedStringWithCompatibilityMapping.trimmingCharacters(in: .whitespacesAndNewlines)
        let name = heading.replacingOccurrences(of: dateSuffix, with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !["我","自己","用户","对方","未知","发送人未识别"].contains(name),
              permitsName(heading),
              name.range(of: namePattern, options: .regularExpression) != nil else { return nil }
        return name
    }

    static func directName(_ sources: [Source]) -> String? {
        guard let first = sources.first, !GroupFocus.academicGroupTitle(first.conversation), !sources.contains(where: { $0.conversationIsGroup == true }),
              let title = clean(first.conversation) else { return nil }
        let named = sources.filter { !$0.sender.isEmpty && $0.sender != "我" }
        let matching = named.filter { $0.sender == $0.conversation }
        guard matching.count == named.count,
              matching.count >= 2 || matching.contains(where: { $0.conversationIsGroup == false }) else { return nil }
        return title
    }

    static func directNames(in batch: [Source]) -> [String:String] {
        Dictionary(grouping: batch, by: \.conversation).compactMapValues(directName)
    }
}
