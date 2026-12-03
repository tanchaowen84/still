import Foundation

struct GroupSetting: Encodable {
    let name: String
    let followed: Bool
    let reason: String
    let stored: Int
}

struct CaptureGroupScope {
    let known: Set<String>
    let hidden: Set<String>
    func shouldRead(_ title:String,group:Bool) -> Bool {
        if hidden.contains(title) || WeChatConversation.isOfficial(title) { return false }
        return !group || known.contains(title) || GroupFocus.topic(title) != nil
    }
}

enum GroupFocus {
    static func normalized(_ name:String) -> String {
        name.precomposedStringWithCompatibilityMapping.lowercased().filter { !$0.isWhitespace }
    }
    // A cohort marker alone can occur in a contact nickname. Only collective titles
    // may override a historical "private" flag set when OCR missed the member count.
    private static let cohort = #"(?:20[0-9]{2}|[0-9]{2})[级級届屆]"#
    private static let schoolUnit = #"(?:数院|數院|数统院|数科院|数学系|數學系|信计|信計|数应|应数|数学|数统|统计|院系|本科生?|研究生|硕士|碩士|博士|硕博|研[一二三])"#
    private static let groupEnding = #"(?:群(?:[0-9一二三四五六七八九十]+)?|班)(?:\([^()]{1,18}\))?$"#
    static func academicGroupTitle(_ title:String) -> Bool {
        let name = normalized(title)
        if name.range(of: groupEnding,options:.regularExpression) != nil, academicTopic(name) { return true }
        let plainCohort = "^(?:(?:" + schoolUnit + "){0,3}" + cohort + "(?:" + schoolUnit + "){0,3}|" + schoolUnit + "年级)$"
        return name.range(of:plainCohort,options:.regularExpression) != nil
    }
    private static let schoolTerms = ["学校","大学","学院","中学","小学","高中","校友","校园","班级","班群","班委","班主任","年级","同学群","同學群","教务","教研","师门","课题组","毕业设计","毕业论文","毕业答辩","本科生","研究生","选课","课程群","家校","辅导员","专业课","畢業","大學","學院","學校","班級","年級","課題組","数院","數院","数统院","数科院","数学系","硕士","碩士","博士生","硕博","考研群","保研群","研一群","研二群","研三群"]
    static func academicTopic(_ title:String) -> Bool {
        let name = normalized(title)
        return schoolTerms.contains(where:name.contains)
            || name.range(of:"(?:^|" + schoolUnit + ")" + cohort,options:.regularExpression) != nil
            || name.range(of:#"(?:[0-9]+|[一二三四五六七八九十]+)班"#,options:.regularExpression) != nil
    }
    static func topic(_ title:String) -> String? {
        let name = normalized(title)
        if name.contains("哥飞") || name.contains("哥飛") { return "哥飞" }
        if academicTopic(name) { return "学校" }
        return nil
    }
    static func groupTitle(_ title:String) -> Bool {
        let s = normalized(title)
        if s.range(of:#"^(?:哥飞|哥飛)(?:的)?朋友[们們]"#,options:.regularExpression) != nil { return true }
        if academicGroupTitle(s) { return true }
        return ["群聊","朋友们","朋友們","同学群","班级群","交流群","讨论群","工作群","通知群","项目群","联调群"].contains(where:s.hasSuffix)

    }
    // A sender distinct from the chat title was only extracted by older group readers.
    // Older profiles also accepted a recurring named speaker across separate captures.
    static func legacyGroups(_ sources:[Source]) -> Set<String> {
        var found = Set<String>(), members:[String:[String:(count:Int,first:Double,separate:Bool)]] = [:], direct = Set<String>()
        for row in sources {
            if row.conversationIsGroup == true { found.insert(row.conversation); continue }
            if row.conversationIsGroup == false { direct.insert(row.conversation) }
            guard row.conversationIsGroup == nil, row.sender != row.conversation,
                  let member = ParticipantName.clean(row.sender) else { continue }
            let prior = members[row.conversation]?[member] ?? (count:0,first:row.seen,separate:false)
            members[row.conversation,default:[:]][member] = (prior.count+1,prior.first,prior.separate || prior.first != row.seen)
        }
        for (chat,names) in members where !direct.contains(chat) {
            if names.count >= 2 || names.values.contains(where:{ $0.count >= 3 && $0.separate }) { found.insert(chat) }
        }
        let titles = Set(sources.map(\.conversation))
        found.formUnion(titles.filter { academicGroupTitle($0) || (!direct.contains($0) && groupTitle($0)) })
        return found
    }
}

extension GroupFocus {
    // OCR can render the final capital I in JustAI as a lowercase L.
    // Resolve an alternative spelling only when the full title matches a known group.
    static func roomKey(_ title: String) -> String {
        let name = normalized(title)
        if name.count > 6 && name.hasSuffix("justal") { return String(name.dropLast()) + "i" }
        return name
    }
    static func names(in state: LibraryData) -> Set<String> {
        let known = legacyGroups(state.sources).union(state.seenGroupTitles ?? []).union(state.followedGroups?.keys.map { $0 } ?? [])
        let keys = Set(known.map(roomKey))
        return known.union(Set(state.sources.map(\.conversation)).filter { keys.contains(roomKey($0)) })
    }

    // Compare two encrypted snapshots without exporting message text or identifiers.
    static func verifyCleanup(before: LibraryData, after: LibraryData) throws -> [String:Int] {
        let live = Dictionary(uniqueKeysWithValues:after.sources.map { ($0.id,$0) })
        let removed = before.sources.filter { live[$0.id] == nil }
        let rooms = Set(removed.map(\.conversation))
        let ignored = Set(report(before).filter { $0.followed == false }.map(\.name))
        guard rooms.isSubset(of:ignored) else { throw StillError("发现清理范围以外的原文被移除。") }
        let ids = Set(removed.map(\.id))
        func affected(_ entry: Entry) -> Bool {
            entry.sources.contains(where:ids.contains)
                || (entry.kind == .summary && entry.userEdited != true && rooms.contains(entry.scope))
                || (entry.sideReferenceConversations ?? []).contains(where:rooms.contains)
        }
        func references(_ data: LibraryData) -> [String:Int] {
            let profiles = (data.personNotes ?? [:]).values
            var findings: [PersonFinding] = []
            for person in profiles {
                findings.append(contentsOf:person.output.facts)
                findings.append(contentsOf:person.output.summaries)
                findings.append(contentsOf:person.story?.findings ?? [])
                findings.append(contentsOf:person.decisions?.map(\.finding) ?? [])
            }
            let flags = data.processed.union(data.historyReplayIDs ?? []).union(data.relationExamined ?? [])
                .union(profiles.flatMap(\.examined))
            return ["自动摘要和记忆":data.entries.filter(affected).count,
                    "待确认":data.reviews.filter { affected($0.entry) }.count,
                    "人物记录":findings.filter { $0.sourceIDs.contains(where:ids.contains) }.count,
                    "关系判断":(data.relationFacts ?? []).filter { rooms.contains($0.conversation) || $0.citations.contains { ids.contains($0.sourceID) } }.count,
                    "处理标记":flags.intersection(ids).count]
        }
        guard references(after).values.allSatisfy({ $0 == 0 }) else { throw StillError("仍有内容引用已清理的群聊。") }
        var totals = references(before)
        totals["清理的原文"] = removed.count
        totals["其他原文逐条一致"] = before.sources.filter { live[$0.id] == $0 }.count
        totals["其他原文有修改"] = before.sources.count - removed.count - (totals["其他原文逐条一致"] ?? 0)
        return totals
    }

    struct RoomReview: Encodable {
        let name: String
        let group: Bool
        let followed: Bool?
        let records: Int
        let schoolMentions: [String]
    }
    static func report(_ state: LibraryData) -> [RoomReview] {
        let groups = names(in:state)
        let rooms = Dictionary(grouping:state.sources,by:\.conversation)
        let cues = ["年级群","数院","数学与统计学院","研究生院","研究生群","班主任","各班班长","各位同学","年级通知","辅导员","教务部","教务处"]
        return groups.union(rooms.keys).sorted().map { name in
            let rows = rooms[name] ?? []
            let hits = cues.filter { word in rows.contains { $0.text.contains(word) } }
            return RoomReview(name:name,group:groups.contains(name),
                              followed:groups.contains(name) ? state.followedGroups?[name] ?? (topic(name) != nil) : nil,
                              records:rows.count,schoolMentions:hits)
        }
    }
}
