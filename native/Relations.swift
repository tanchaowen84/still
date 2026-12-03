import Foundation

struct RelationCitation: Codable, Equatable {
    let sourceID: String
    let quote: String
}
struct RelationFact: Codable, Equatable {
    let id: String
    let from: String
    let to: String
    let conversation: String
    let verb: String
    let detail: String
    let citations: [RelationCitation]
    var role: String? = nil
}
struct RelationOutput: Decodable {
    struct Citation: Decodable { let row: Int; let quote: String }
    struct Fact: Decodable {
        let from: String; let to: String; let verb: String; let detail: String; let citations: [Citation]
    }
    let facts: [Fact]
    var roles:[Fact]? = nil
}
struct RelationNode: Encodable {
    let id: String; let name: String; let conversation: String
}
struct RelationEdge: Encodable {
    let id: String; let a: String; let b: String; let facts: [RelationFact]
    let left:String; let right:String; let conversation:String; let tags:[RelationTag]
}
struct RelationNetwork: Encodable { let nodes: [RelationNode]; let edges: [RelationEdge] }

extension Library {
    static func directContact(_ rows:[Source]) -> String? {
        if let known = ParticipantName.directName(rows) { return known }
        guard let chat = rows.first?.conversation, !GroupFocus.academicGroupTitle(chat), ParticipantName.permitsName(chat),
              !rows.contains(where:{ $0.conversationIsGroup == true }),
              rows.contains(where:{ $0.conversationIsGroup == false && $0.sender == chat }),
              rows.allSatisfy({ $0.sender.isEmpty || $0.sender == "我" || $0.sender == chat }) else { return nil }
        return chat
    }

    func beginRelationReplay(area:MemoryArea? = nil) throws {
        let ids = Set(data.sources.filter { allowsConversation($0.conversation) && (area == nil || self.area(for:$0) == area) }.map(\.id))
        try transaction { $0.relationExamined?.subtract(ids) }
    }

    var relationPending: [Source] {
        let done = data.relationExamined ?? []
        return data.sources.filter { !done.contains($0.id) && allowsConversation($0.conversation) }
    }

    func relationPlan(area requestedArea:MemoryArea? = nil) -> [[Source]] {
        let pending = relationPending.filter { requestedArea == nil || area(for:$0) == requestedArea }
        let groups = Dictionary(grouping:pending) { [$0.conversation,area(for:$0).rawValue] }.sorted {
            $0.value.count == $1.value.count ? $0.key.lexicographicallyPrecedes($1.key) : $0.value.count > $1.value.count
        }
        var chunks: [[Source]] = []
        for (_,rows) in groups {
            var batch: [Source] = [], bytes = 0
            for row in rows {
                let size = row.text.utf8.count + row.sender.utf8.count + row.conversation.utf8.count + 60
                if !batch.isEmpty && (bytes+size > 24_000 || batch.count >= 96) {
                    chunks.append(batch); batch = []; bytes = 0
                }
                batch.append(row); bytes += size
            }
            if !batch.isEmpty { chunks.append(batch) }
        }
        return chunks
    }

    func saveRelations(_ result: RelationOutput, batch: [Source],rolesOnly:Bool = false) throws {
        let live = Dictionary(uniqueKeysWithValues:data.sources.map { ($0.id,$0) })
        let chats = Set(batch.map(\.conversation))
        let scoped = Dictionary(grouping:data.sources.filter { chats.contains($0.conversation) },by:\.conversation)
        let direct = scoped.compactMapValues(Self.directContact)
        let unchanged = Set(batch.filter { live[$0.id] == $0 && allowsConversation($0.conversation) }.map(\.id))
        var values: [RelationFact] = []
        let proposals = (rolesOnly ? [] : result.facts.map { ($0,false) }) + (result.roles ?? []).map { ($0,true) }
        for (proposal,isRole) in proposals {
            let label=Self.roleName(proposal.verb)
            if isRole && !Self.modelRoleNames.contains(label) { continue }
            guard !proposal.citations.isEmpty, proposal.citations.count <= 4,
                  (1...20).contains(proposal.verb.count), (1...240).contains(proposal.detail.count) else { continue }
            let paired: [(Source,RelationCitation)] = proposal.citations.compactMap { cite in
                guard (1...batch.count).contains(cite.row) else { return nil }
                let row = batch[cite.row-1], quote = cite.quote.trimmingCharacters(in:.whitespacesAndNewlines)
                guard unchanged.contains(row.id), !quote.isEmpty, quote.count >= min(3,row.text.count), row.text.contains(quote) else { return nil }
                return (row,RelationCitation(sourceID:row.id,quote:quote))
            }
            guard paired.count == proposal.citations.count, let chat = paired.first?.0.conversation,
                  paired.allSatisfy({ $0.0.conversation == chat }) else { continue }
            func resolve(_ name:String) -> String? {
                if name == "我" {
                    return direct[chat] != nil || paired.contains { $0.0.sender == "我" } ? name:nil
                }
                guard ParticipantName.permitsName(name) else { return nil }
                if direct[chat] == name { return name }
                if name == chat { return nil }
                if paired.contains(where:{ $0.0.sender == name }) { return name }
                guard let clean = ParticipantName.clean(name), clean == name,
                      direct[chat] == clean || paired.contains(where: {
                          ParticipantName.clean($0.0.sender) == clean || $0.1.quote.contains(name)
                      }) else { return nil }
                return clean
            }
            guard let from = resolve(proposal.from), let to = resolve(proposal.to), from != to else { continue }
            if isRole {
                let ambiguous:Set<String>=["我妈","我爸","他妈妈","她妈妈","对方","家长","孩子","同学","老师","同事","父母","爸爸","妈妈","男朋友","女朋友"]
                guard [from,to].allSatisfy({ !ambiguous.contains($0) || direct[chat]==$0 || paired.map({$0.0.sender}).contains($0) }),
                      Self.parentClaimIsGrounded(label:label,from:from,to:to,paired:paired,direct:direct[chat]) else {continue}
            }
            let citations = paired.map(\.1)
            let id = Self.hash((isRole ? ["role",chat,from,to,label] : [chat,from,to,proposal.verb]) + citations.map(\.sourceID))
            values.append(RelationFact(id:id,from:from,to:to,conversation:chat,verb:proposal.verb,detail:proposal.detail,citations:citations,role:isRole ? label:nil))
        }
        try transaction { state in
            // Leave the previous graph visible until each replacement batch commits.
            // New observations and the durable checkpoint change in the same transaction.
            var facts = (state.relationFacts ?? []).filter { fact in
                if rolesOnly { return fact.role == nil || !fact.citations.allSatisfy { unchanged.contains($0.sourceID) } }
                return !fact.citations.contains { unchanged.contains($0.sourceID) }
            }
            var known = Set(facts.map(\.id))
            facts.append(contentsOf:values.filter { known.insert($0.id).inserted })
            state.relationFacts = facts
            if !rolesOnly { state.relationExamined = (state.relationExamined ?? []).union(unchanged) }
        }
    }

    func network(area: MemoryArea?) -> RelationNetwork {
        let sources = Dictionary(uniqueKeysWithValues:data.sources.map { ($0.id,$0) })
        let scoped = (data.relationFacts ?? []).filter { fact in
            let rows = fact.citations.compactMap { sources[$0.sourceID] }
            guard let first = rows.first, rows.count == fact.citations.count, allowsConversation(first.conversation) else { return false }
            return area == nil || rows.allSatisfy { self.area(for:$0) == area }
        }
        let choices=(data.tagChoices ?? [:]).values.filter { choice in
            guard allowsConversation(choice.conversation), !choice.anchors.isEmpty else {return false}
            return choice.anchors.allSatisfy { id in
                guard let row=sources[id],row.conversation==choice.conversation else { return false }
                return area == nil || self.area(for:row)==area
            }
        }
        return Self.makeNetwork(facts:scoped,sources:sources,choices:choices)
    }

    static func makeNetwork(facts:[RelationFact],sources:[String:Source],choices:[RelationTagChoice]=[]) -> RelationNetwork {
        var nodes:[String:RelationNode]=[:], pairs:[String:[RelationFact]]=[:], ends:[String:[String]]=[:]
        var tags:[String:[String:RelationTag]]=[:], rooms:[String:String]=[:]
        func edgeKey(_ chat:String,_ from:String,_ to:String) -> String {
            func node(_ name:String)->String {
                let id=name=="我" ? "self":Self.hash([chat,name])
                nodes[id]=RelationNode(id:id,name:name,conversation:name=="我" ? "":chat)
                return id
            }
            let pair=[node(from),node(to)].sorted(), key=pair.joined(separator:":")
            ends[key]=pair;rooms[key]=chat;return key
        }
        for fact in facts where !fact.citations.isEmpty && fact.citations.allSatisfy({sources[$0.sourceID]?.text.contains($0.quote)==true}) {
            let key=edgeKey(fact.conversation,fact.from,fact.to)
            if let label=fact.role {
                let item=tag(chat:fact.conversation,from:fact.from,to:fact.to,label:label,reason:fact.detail,citations:fact.citations,state:"possible")
                if var previous=tags[key]?[item.id] {
                    for cite in item.citations where !previous.citations.contains(cite) {previous.citations.append(cite)}
                    tags[key]?[item.id]=previous
                } else {tags[key,default:[:]][item.id]=item}
            } else { pairs[key,default:[]].append(fact) }
        }
        for choice in choices {
            let tag=choice.tag
            let key=edgeKey(choice.conversation,tag.from,tag.to)
            if tag.state=="hidden" {tags[key]?[tag.id]=nil}
            else {tags[key,default:[:]][tag.id]=tag}
        }
        var edges:[RelationEdge]=[]
        for (key,pair) in ends {
            let facts=pairs[key] ?? [], labels=(tags[key] ?? [:]).values.sorted {
                if ($0.state=="possible") != ($1.state=="possible") {return $0.state != "possible"}
                return $0.id < $1.id
            }
            guard !facts.isEmpty || !labels.isEmpty else {continue}
            edges.append(RelationEdge(id:key,a:pair[0],b:pair[1],facts:facts,left:nodes[pair[0]]!.name,right:nodes[pair[1]]!.name,conversation:rooms[key]!,tags:labels))
        }
        let visible=Set(edges.flatMap{[$0.a,$0.b]})
        nodes=nodes.filter{visible.contains($0.key)}
        edges.sort {
            if $0.facts.count == $1.facts.count { return $0.id < $1.id }
            return $0.facts.count > $1.facts.count
        }
        return RelationNetwork(nodes:nodes.values.sorted { $0.id < $1.id },edges:edges)
    }
    static func hash(_ components:[String]) -> String { hash(components.joined(separator:"\u{1f}")) }
}
