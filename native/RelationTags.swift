import Foundation

struct RelationTag: Codable, Equatable {
    let id:String
    let from:String
    let to:String
    let label:String
    let symmetric:Bool
    var state:String
    let reason:String
    var citations:[RelationCitation]
}

struct RelationTagChoice: Codable, Equatable {
    let conversation:String
    let anchors:[String]
    let tag:RelationTag
}

extension Library {
    static let reciprocalTags:Set<String> = ["同学","校友","同事","前同事","朋友","伴侣","室友","队友","合伙人","项目搭档","亲属","夫妻","兄弟姐妹"]
    static let modelRoleNames:Set<String> = reciprocalTags.union(["母亲","父亲","家长","儿子","女儿","子女","哥哥","姐姐","弟弟","妹妹","祖父","祖母","外祖父","外祖母","导师","学生","老师","上司","下属","客户"])
    static func roleName(_ raw:String) -> String {
        let name=raw.trimmingCharacters(in:.whitespacesAndNewlines)
        return ["妈妈":"母亲","爸爸":"父亲","父母":"家长","同班同学":"同学","合作伙伴":"项目搭档","项目伙伴":"项目搭档","恋人":"伴侣"][name] ?? name
    }
    static func tag(chat:String,from:String,to:String,label:String,reason:String,citations:[RelationCitation],state:String) -> RelationTag {
        let label=roleName(label)
        let pair=reciprocalTags.contains(label) ? [from,to].sorted() : [from,to]
        return RelationTag(id:hash([chat,pair[0],pair[1],label]),from:pair[0],to:pair[1],label:label,symmetric:reciprocalTags.contains(label),state:state,reason:reason,citations:citations)
    }
    func reviewTag(edgeID:String,tagID:String?,action:String,from:String,label:String,area:MemoryArea?,profileID:String? = nil) throws {
        var sourceAnchors:[String]=[]
        let edge:RelationEdge
        if let existing=network(area:area).edges.first(where:{$0.id==edgeID}) {edge=existing}
        else if edgeID.isEmpty, action=="add", let profileID,
                let p=observedPeople(excluding:excludedSourceIDs).first(where:{$0.id==profileID && !$0.inGroup && (area==nil || area==$0.area)}),
                let anchor=p.sourceIDs.first {
            sourceAnchors=[anchor]
            edge=RelationEdge(id:"",a:"",b:"self",facts:[],left:p.name,right:"我",conversation:p.conversation,tags:[])
        } else {throw StillError("这条关系已更新，请重新打开。")}
        let old=edge.tags.first(where:{$0.id==tagID})
        let value:RelationTag
        switch action {
        case "confirm","dismiss":
            guard var item=old,item.state=="possible" else { throw StillError("这个标签已经处理过了。") }
            item.state=action=="confirm" ? "confirmed":"hidden"; value=item
        case "remove":
            guard let old, old.state != "possible" else {throw StillError("找不到已确认的标签。")}
            // Keep a dismissal so the same inference does not reappear after replay.
            var item=old; item.state="hidden"; value=item
        case "add":
            let label=Self.roleName(label)
            guard [edge.left,edge.right].contains(from), (1...18).contains(label.count),
                  !label.unicodeScalars.contains(where:CharacterSet.controlCharacters.contains) else { throw StillError("请填写 1–18 个字的关系标签。") }
            let to=from==edge.left ? edge.right:edge.left
            var item=Self.tag(chat:edge.conversation,from:from,to:to,label:label,reason:"",citations:[],state:"manual")
            if let prior=edge.tags.first(where:{$0.id==item.id}) {
                if prior.state != "possible" { return }
                item=prior; item.state="confirmed"
            }
            value=item
        default: throw StillError("未知的关系标签操作。")
        }
        var anchors=value.citations.map(\.sourceID)
        if anchors.isEmpty {
            let prior=(data.tagChoices ?? [:]).values.filter {
                $0.conversation==edge.conversation && Set([$0.tag.from,$0.tag.to])==Set([edge.left,edge.right])
            }
            sourceAnchors += edge.facts.flatMap{$0.citations.map(\.sourceID)}
            sourceAnchors += edge.tags.flatMap{$0.citations.map(\.sourceID)}
            sourceAnchors += prior.flatMap(\.anchors)
            anchors=Array(Set(sourceAnchors)).sorted()
        }
        guard !anchors.isEmpty else { throw StillError("这条关系的原文已移除。") }
        try transaction { state in
            if state.tagChoices==nil {state.tagChoices=[:]}
            state.tagChoices?[value.id]=RelationTagChoice(conversation:edge.conversation,anchors:anchors,tag:value)
        }
    }

    // A direct chat identifies the interlocutor, not the parent in "我妈说…".
    static func parentClaimIsGrounded(label:String,from:String,to:String,paired:[(Source,RelationCitation)],direct:String?) -> Bool {
        let terms:String
        switch label {
        case "母亲": terms="(?:妈妈|母亲|妈)"
        case "父亲": terms="(?:爸爸|父亲|爸)"
        case "家长": terms="(?:父母|家长|爸爸|妈妈|父亲|母亲)"
        case "子女","儿子","女儿":
            return parentClaimIsGrounded(label:"家长",from:to,to:from,paired:paired,direct:direct) ||
                kinStatement(terms:"(?:儿子|女儿|孩子)",from:from,to:to,paired:paired,direct:direct)
        default: return true
        }
        return kinStatement(terms:terms,from:from,to:to,paired:paired,direct:direct)
    }
    private static func kinStatement(terms:String,from:String,to:String,paired:[(Source,RelationCitation)],direct:String?) -> Bool {
        paired.contains { row,citation in
            guard !row.sender.isEmpty else {return false}
            func mentions(_ name:String)->String {
                var options=[NSRegularExpression.escapedPattern(for:name)]
                if name=="我" { options=[] } // "我" in a quote always refers to its speaker.
                if row.sender==name || ParticipantName.clean(row.sender)==name {options.append("我")}
                if direct != nil && ((row.sender=="我" && direct==name) || (row.sender != "我" && name=="我")) {options.append("你")}
                return options.isEmpty ? "(?!)":"(?:"+options.joined(separator:"|")+")"
            }
            let person=mentions(from),relative=mentions(to),quote=citation.quote
            let patterns=[person+"(?:是|就是)"+relative+"的?"+terms,relative+"的?"+terms+"(?:是|叫|名叫)"+person]
            guard !quote.contains("？"),!quote.contains("?"),!quote.contains("哈哈"),!quote.contains("开玩笑") else {return false}
            return patterns.contains{quote.range(of:$0,options:.regularExpression) != nil}
        }
    }

    // Backfill identities without replacing interaction summaries. Include evidence already used
    // for each pair plus surrounding turns for messages about family, school or shared work.
    func relationRolePlan(area requested:MemoryArea?) -> [[Source]] {
        let signal=try! NSRegularExpression(pattern:"爸|妈|父母|父亲|母亲|儿子|女儿|家长|哥哥|姐姐|弟弟|妹妹|亲戚|奶奶|爷爷|姥|同学|同班|校友|同届|室友|舍友|咱们班|我们班|咱班|同事|导师|师生|合伙|队友|搭档|上司|下属|男朋友|女朋友|夫妻|老公|老婆|发小|老朋友|一起做|我们组|咱们组|分工|咱俩")
        let evidence=Set((data.relationFacts ?? []).flatMap{$0.citations.map(\.sourceID)})
        let rooms=Dictionary(grouping:data.sources.filter{allowsConversation($0.conversation) && (requested==nil || area(for:$0)==requested)},by:\.conversation)
        var output:[[Source]]=[],batch:[Source]=[],bytes=0
        for name in rooms.keys.sorted() {
            let rows=rooms[name]!.sorted{$0.seen == $1.seen ? $0.id < $1.id : $0.seen < $1.seen}
            var chosen=Set<Int>()
            for (i,row) in rows.enumerated() {
                if evidence.contains(row.id) { chosen.insert(i) }
                let text=row.text
                if signal.firstMatch(in:text,range:NSRange(text.startIndex...,in:text)) != nil {
                    chosen.insert(i)
                    for j in [i-1,i+1] where rows.indices.contains(j) && abs(rows[j].seen-row.seen)<900 {chosen.insert(j)}
                }
            }
            let selected=chosen.sorted().map{rows[$0]}
            let roomBytes=selected.reduce(0){$0+$1.text.utf8.count+110}
            if !batch.isEmpty && (bytes+roomBytes>25000 || batch.count+selected.count>100) {output.append(batch);batch=[];bytes=0}
            for row in selected {
                let size=row.text.utf8.count+110
                if !batch.isEmpty && (bytes+size>25000 || batch.count>=100) { output.append(batch);batch=[];bytes=0 }
                batch.append(row); bytes+=size
            }
        }
        if !batch.isEmpty {output.append(batch)}
        return output
    }
}
