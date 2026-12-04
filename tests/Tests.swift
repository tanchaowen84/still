import AppKit
import CryptoKit
import Security
import WebKit

enum Tests {
    static func fail(_ detail: String) -> Never {
        FileHandle.standardError.write(Data(("FAIL " + detail + "\n").utf8))
        exit(1)
    }

    static func temporaryRoot() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("still-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        return url
    }

    static func storageBenchmark() {
        do {
            let root = try temporaryRoot()
            defer { try? FileManager.default.removeItem(at:root) }
            let lib = try Library(path:root.appendingPathComponent("bench.still"),key:SymmetricKey(size:.bits256))
            for batch in 0..<100 {
                let messages = (0..<1000).map { (sender:"我",text:"测试搜索数据第" + String(batch*1000+$0) + "行") }
                try lib.ingest(conversation:"测试会话",messages:messages,now:Double(batch))
            }
            func elapsed(_ f:() throws->Void) rethrows -> Double {
                let start = ProcessInfo.processInfo.systemUptime
                try f()
                return (ProcessInfo.processInfo.systemUptime-start)*1000
            }
            let write = try elapsed { _ = try lib.ingest(conversation:"测试会话",messages:[("我","新增加密记录")],now:102) }
            let search = try elapsed { let page = try lib.history(query:"没有这条文本",conversation:nil,before:nil); try require(page.records.isEmpty,"indexed miss") }
            let hit = try lib.history(query:"99998",conversation:nil,before:nil)
            try require(hit.records.count == 1 && hit.totalCount == 100001,"indexed hit in 100k stored records")
            print(String(format:"PASS 100001 rows; append %.2f ms; full-text miss %.2f ms",write,search))
        } catch { fail(error.localizedDescription) }
    }

    static func run() {
        do {
            let root = try temporaryRoot()
            defer { try? FileManager.default.removeItem(at: root) }
            let path = root.appendingPathComponent("library.still")
            let key = SymmetricKey(size: .bits256)
            let library = try Library(path: path, key: key)
            try require(library.data.entries.isEmpty && library.data.sources.isEmpty && !library.data.enabled, "empty first launch")
            try library.setEnabled(true)
            let reopened = try Library(path: path, key: key)
            try require(reopened.data.enabled && reopened.data.entries.isEmpty, "encrypted reopen")
            try library.clear()
            try require(!library.data.enabled && library.pendingCount == 0 && library.nextBatchAt == nil, "clear")
            try library.ingest(conversation: "a", messages: [("", "1")], now: 1_000)
            try library.ingest(conversation: "a", messages: [("", "2")], now: 1_060)
            try library.ingest(conversation: "b", messages: [("", "3")], now: 1_040)
            try require(library.nextBatchAt == 1_640 && library.batch(now: 1_639).isEmpty, "displayed deadline matches first eligible batch")
            let firstBatch = library.batch(now: 1_640)
            try require(firstBatch.count == 1 && firstBatch[0].conversation == "b", "most recent message controls each conversation separately")
            try library.merge(Organized(entries: []), batch: firstBatch, before: [], now: 1_640)
            try require(library.pendingCount == 2 && library.data.processed.count == 1 && library.nextBatchAt == 1_660, "empty result advances visible progress")
            try checkSummary(library, path: path, key: key)
            try checkHistory(library)
            try checkOfficialExclusion(path: root.appendingPathComponent("official.still"), key: key)
            try checkStorageAndRelations(root:root,key:key)
            try checkRoleTags(root:root,key:key)
            try checkGroupScope(root:root,key:key)
            try checkOCRMessageQuality()
            try checkOutgoingBubble()
            try checkMisreadHistory(root:root,key:key)
            try checkAreas(root: root, key: key)
            try checkPeople(root: root, key: key)
            try checkSceneEvidence(root: root, key: key)
            try checkPortraitAndTone(root:root,key:key)
            try checkPossibilities(root: root, key: key)
            try checkHistoryReplay(root: root, key: key)
            try checkSenderCorrection(root: root, key: key)
            try checkIDToken()
            try checkUpdateRelease(root:root)
            var stream = ChatGPTResponseStream(requestID: nil)
            let delta = #"data: {"type":"response.output_text.delta","delta":"{\"entries\":[],\"summaries\":[]}"}"#
            let partial = try stream.consume(delta)
            try require(partial == nil, "waits for response completion")
            let completed = try stream.consume(#"data: {"type":"response.completed"}"#)
            try require(completed?.entries.isEmpty == true && completed?.summaries.isEmpty == true, "accepts completed empty result")
            print("PASS OCR quality, encrypted persistence, organization, summary sources, history retention/search/paging, official account exclusions, signed ID token validation and streamed result completion")
        } catch { fail(error.localizedDescription) }
    }

    private static func checkUpdateRelease(root:URL) throws {
        func release(_ tag:String, draft:Bool = false, prerelease:Bool = false, asset:String = StillUpdatePackage.assetName) -> StillUpdatePackage.Release {
            .init(tag_name:tag, draft:draft, prerelease:prerelease, assets:[.init(name:asset)])
        }
        let next = try StillUpdatePackage.newerRelease(release("v0.3.10"), than:"0.3.9")
        let same = try StillUpdatePackage.newerRelease(release("v0.3.10"), than:"0.3.10")
        let old = try StillUpdatePackage.newerRelease(release("v0.3.1"), than:"0.3.9")
        let draft = try StillUpdatePackage.newerRelease(release("v0.3.10", draft:true), than:"0.3.9")
        let beta = try StillUpdatePackage.newerRelease(release("v0.3.10", prerelease:true), than:"0.3.9")
        try require(next == "0.3.10" && same == nil && old == nil && draft == nil && beta == nil,
                    "automatic update selects only a newer stable release")
        for invalid in [release("v0.3.x"), release("v0.3.10",asset:"Other.dmg")] {
            let result = Result { try StillUpdatePackage.newerRelease(invalid, than:"0.3.9") }
            if case .success = result { throw StillError("selected an invalid update release") }
        }
        let unsigned = root.appendingPathComponent("unverified.dmg")
        try Data("unsigned".utf8).write(to:unsigned)
        let verification = Result { try StillUpdatePackage.verify(unsigned, identifier:StillUpdatePackage.imageID) }
        if case .success = verification { throw StillError("accepted an unsigned update image") }
        let child = Process()
        child.executableURL = URL(fileURLWithPath:"/bin/sleep")
        child.arguments = ["30"]
        let cancellation = UpdateCancellation()
        try cancellation.start(child)
        cancellation.cancel()
        child.waitUntilExit()
        try require(cancellation.isCancelled && child.terminationReason == .uncaughtSignal, "quitting stops the download subprocess")
        print("PASS stable update selection, version order, architecture asset, unsigned image rejection and download cancellation")
    }

    private static func checkRoleTags(root:URL,key:SymmetricKey) throws {
        let path=root.appendingPathComponent("relation-tags.still"), lib=try Library(path:path,key:key)
        try lib.ingest(conversation:"林安",messages:[("我","我妈妈刚给我打了电话"),("林安","我是你的母亲"),("我","咱俩一起把项目做完了")],now:350,conversationIsGroup:false)
        let rows=lib.data.sources
        func role(_ from:String,_ to:String,_ label:String,_ text:String)->RelationOutput.Fact {
            let index=rows.firstIndex(where:{$0.text==text})!
            return .init(from:from,to:to,verb:label,detail:"测试依据",citations:[.init(row:index+1,quote:text)])
        }
        let parent=role("林安","我","母亲","我是你的母亲")
        let wrongParent=role("林安","我","母亲","我妈妈刚给我打了电话")
        let backwards=role("我","林安","母亲","我是你的母亲")
        let team=role("我","林安","项目搭档","咱俩一起把项目做完了")
        let action=role("我","林安","协作","咱俩一起把项目做完了")
        try lib.saveRelations(.init(facts:[action],roles:[parent,wrongParent,backwards,team]),batch:rows)
        let edge=lib.network(area:nil).edges[0], mom=edge.tags.first(where:{$0.label=="母亲"})!
        try require(edge.facts.count==1 && edge.tags.count==2 && mom.from=="林安" && mom.to=="我" && mom.state=="possible" && mom.citations.count==1,"directional parenthood requires a quote connecting both people")
        try lib.reviewTag(edgeID:edge.id,tagID:mom.id,action:"confirm",from:"",label:"",area:nil)
        let colleague=edge.tags.first(where:{$0.label=="项目搭档"})!
        try lib.reviewTag(edgeID:edge.id,tagID:colleague.id,action:"dismiss",from:"",label:"",area:nil)
        try lib.reviewTag(edgeID:edge.id,tagID:nil,action:"add",from:"林安",label:"校友",area:nil)
        try lib.saveRelations(.init(facts:[],roles:[team]),batch:rows,rolesOnly:true)
        let reopened=try Library(path:path,key:key), after=reopened.network(area:nil).edges[0]
        try require(after.facts.count==1 && after.tags.count==2 && after.tags.contains(where:{$0.id==mom.id && $0.state=="confirmed"}) && after.tags.contains(where:{$0.label=="校友" && $0.state=="manual" && $0.citations.isEmpty}),"choices and genuine labels survive replay and restart")
        try reopened.saveRelations(.init(facts:[],roles:[]),batch:rows)
        try require(reopened.network(area:nil).edges[0].facts.isEmpty && reopened.network(area:nil).edges[0].tags.count==2,"confirmed pair remains readable without an event")
        try reopened.transaction { $0.sources=[] }
        try require(reopened.network(area:nil).edges.isEmpty && (reopened.data.tagChoices ?? [:]).isEmpty,"clearing supporting records removes scoped labels")
    }

    private static func checkStorageAndRelations(root:URL,key:SymmetricKey) throws {
        let path = root.appendingPathComponent("migration.still")
        let db = root.appendingPathComponent("migration.sqlite3")
        let quote = "我把小李的作品推荐给大家。"
        let row = Source(id:"stable-id",conversation:"写作讨论群",sender:"小张",text:quote,seen:300,conversationIsGroup:true)
        var old = LibraryData()
        old.followedGroups = ["写作讨论群":true,"JustAI":true]; old.sources = [row]; old.enabled = true; old.processed = [row.id]
        old.forgotten = ["gone"]; old.historyReplayIDs = []; old.personNotes = [:]
        old.skippedPossibilities = ["reviewed"]; old.conversationAreas = [row.conversation:.side]
        let original = try AES.GCM.seal(JSONEncoder().encode(old),using:key).combined!
        try original.write(to:path)
        let interrupted = db.appendingPathExtension("migrating")
        try Data([1,2]).write(to:interrupted)
        try require((try? Library(path:path,key:SymmetricKey(size:.bits256))) == nil && (try Data(contentsOf:path)) == original,"wrong legacy key preserves original")
        let library = try Library(path:path,key:key)
        try require(library.data == old && (try Data(contentsOf:path.appendingPathExtension("rollback"))) == original,"checked migration preserves complete state and backup")
        let bytes = try Data(contentsOf:db)
        try require(!bytes.starts(with:Data("SQLite format".utf8)) && bytes.range(of:Data(quote.utf8)) == nil,"encrypted SQLite header and content")
        try require((try? Library(path:path,key:SymmetricKey(size:.bits256))) == nil,"wrong SQLCipher key cannot open or restore stale backup")
        let stale = try Library(path:path,key:key)
        let cite = RelationOutput.Citation(row:1,quote:quote)
        func observation(_ who:String,_ target:String,_ refs:[RelationOutput.Citation]) -> RelationOutput.Fact {
            .init(from:who,to:target,verb:"推荐作品",detail:"小张推荐了小李的作品。",citations:refs)
        }
        let result = RelationOutput(facts:[observation("小张","小李",[cite]),observation("我","小李",[cite]),observation("小张","小王",[cite]),observation("小张","小李",[.init(row:1,quote:"不存在的原文")])])
        try library.saveRelations(result,batch:[row]); try library.saveRelations(result,batch:[row])
        let net = library.network(area:.side)
        try require(net.edges.count == 1 && net.nodes.count == 2 && net.edges[0].facts.count == 1 && net.edges[0].facts[0].citations == [RelationCitation(sourceID:row.id,quote:quote)],"only grounded named human pairs, retry is idempotent")
        try require(library.network(area:.personal).edges.isEmpty && library.relationPlan().isEmpty,"scopes and durable progress")
        try require((try? stale.setEnabled(false)) == nil,"stale instance cannot overwrite committed facts")
        try require(try Library(path:path,key:key).network(area:nil).edges.count == 1,"relation survives restart")
        let backup = path.appendingPathExtension("rollback")
        try require((try? stale.history(query:"",conversation:nil,before:nil)) == nil,"changed store does not mix stale counts with fresh rows")
        try stale.forget("absent")
        try require((try? stale.clear()) == nil && FileManager.default.fileExists(atPath:backup.path),"failed stale clear and absent forget preserve rollback")
        try library.transaction { $0.entries.append(Entry(id:"shared",kind:.projects,title:"作品",text:"推荐作品",scope:"",sources:[row.id],related:[],updated:302)) }
        try library.forget("shared")
        try require(library.data.sources == [row] && library.network(area:nil).edges.count == 1,"forget preserves relationship's only evidence")
        try library.correctOutgoing(row.id)
        try require(library.network(area:nil).edges.isEmpty && library.relationPending.count == 1 && !FileManager.default.fileExists(atPath:path.appendingPathExtension("rollback").path),"corrected sender invalidates the relationship and its old backup")
        try library.ingest(conversation:"写作讨论群",messages:[("阿Q","我感谢写作讨论群，也把小李的作品推荐给大家。")],now:301,conversationIsGroup:true)
        try library.ingest(conversation:"JustAI",messages:[("我","请帮忙核对一下需求。")],now:302,conversationIsGroup:true)
        let workRows = library.relationPlan(area:.work).flatMap { $0 }
        try require(workRows.count == 1 && workRows[0].conversation == "JustAI","work scope excludes personal and side conversations")
        let mixed = library.data.sources[1]
        let mixedCite = RelationOutput.Citation(row:1,quote:mixed.text)
        try library.saveRelations(.init(facts:[observation("阿Q","写作讨论群",[mixedCite]),observation("阿Q","小李",[mixedCite])]),batch:[mixed])
        try require(Set(library.network(area:nil).nodes.map(\.name)) == ["阿Q","小李"],"grounded mixed nickname and no group-title person")
        try library.ingest(conversation:"阿Q",messages:[("阿Q","我把作品寄给你看看。")],now:303,conversationIsGroup:false)
        try require(Library.directContact([Source(id:"service",conversation:"文件传输助手",sender:"文件传输助手",text:"收到",seen:1,conversationIsGroup:false)]) == nil,"service inbox cannot become a contact")
        let privateRow = library.data.sources.last!
        try library.saveRelations(.init(facts:[observation("阿Q","我",[.init(row:1,quote:privateRow.text)])]),batch:[privateRow])
        try require(library.network(area:.personal).edges.first?.facts.first?.conversation == "阿Q","explicit direct mixed nickname")
        try original.write(to:backup)
        try require(chflags(backup.path,UInt32(UF_IMMUTABLE)) == 0,"lock test backup")
        defer { _ = chflags(backup.path,0) }
        try library.clear()
        let lockedReopen = try Library(path:path,key:key)
        try require(lockedReopen.data == LibraryData() && lockedReopen.backupWarning != nil,"locked backup cannot disable committed store")
        try require(chflags(backup.path,0) == 0,"unlock test backup")
        try require(try Library(path:path,key:key).data == LibraryData(),"clear persists without resurrection")
        try require(!FileManager.default.fileExists(atPath:backup.path),"reopen completes deferred backup cleanup")
        print("PASS migration equality, ciphertext, interruptions, key failure, concurrent writers, evidence validation, relationship reopen and correction")
    }

    private static func checkGroupScope(root:URL,key:SymmetricKey) throws {
        let path=root.appendingPathComponent("focus.still"), lib=try Library(path:path,key:key)
        let ignored="前后端联调 -JustAI", extra="会客厅"
        let line = OCRLine(text:"摄影交流群",box:CGRect(x:5,y:4,width:84,height:16),confidence:0.96)
        let count = OCRLine(text:"(18)",box:CGRect(x:95,y:4,width:32,height:16),confidence:0.9)
        let split = wechatHeading([line,count],width:300)
        try require(split?.title=="摄影交流群" && split?.group==true && wechatHeading([line],width:300)?.group==true,"split or absent count retains an unambiguous group heading")
        var titled=line; titled.text="夜航"
        try require(wechatHeading([titled,count],width:300)?.group==true,"separate count marks an opaque group")
        let historic = [1,1,2].enumerated().map { i,time in Source(id:String(i),conversation:"夜航",sender:"阿文",text:"文",seen:Double(time)) }
        let direct = Source(id:"direct",conversation:"项目群负责人",sender:"我",text:"私聊",seen:2,conversationIsGroup:false)
        try require(GroupFocus.legacyGroups(historic+[direct]) == ["夜航"] && !GroupFocus.groupTitle(direct.conversation),"recurring legacy group speaker and outgoing-only private chat")
        try require(GroupFocus.topic("23级信计班（有班主任）") == "学校" && GroupFocus.topic("24级计科班") == "学校","academic cohort and class titles")
        let discarded = try lib.ingest(conversation:ignored,messages:[("阿文","不应落盘")],now:1,conversationIsGroup:true)
        try require(!discarded && !lib.data.sources.contains { $0.text == "不应落盘" },"unfollowed group is discarded at capture")
        for name in ["哥飞朋友们⑧","毕业论文答辩群","张老师"] {
            try lib.ingest(conversation:name,messages:[("我","同名测试证据")],now:2,conversationIsGroup:name != "张老师")
        }
        try lib.setGroup(extra,followed:true)
        try lib.ingest(conversation:extra,messages:[("阿文","我推荐小李的作品")],now:3,conversationIsGroup:true)
        let original=lib.data.sources.last!
        let item=Entry(id:"group-note",kind:.decisions,title:"建议",text:"有证据",scope:extra,sources:[original.id],related:[],updated:4)
        try lib.transaction { $0.entries.append(item) }
        let evidence=RelationOutput.Citation(row:1,quote:original.text)
        try lib.saveRelations(.init(facts:[.init(from:"阿文",to:"小李",verb:"推荐",detail:"阿文推荐小李的作品",citations:[evidence])]),batch:[original])
        try lib.setGroup(extra,followed:false)
        let page=try lib.history(query:"",conversation:nil,before:nil)
        try require(page.totalCount == 3 && !page.conversations.contains(extra) && page.records.count == 3,"active history totals, filters and paging exclude muted groups")
        try require(try lib.history(query:"小李的",conversation:extra,before:nil).records.isEmpty,"FTS also respects ignored rooms")
        try require(lib.network(area:nil).edges.isEmpty && !lib.includes(item,excluding:lib.excludedSourceIDs) && !lib.pendingIDs.contains(original.id) && !lib.relationPending.contains(original),"hidden group excluded from graph, memory and queues")
        let reopened=try Library(path:path,key:key)
        try require(!reopened.allowsConversation(ignored) && !reopened.allowsConversation(extra),"scope survives reopen")
        try reopened.setGroup(extra,followed:true)
        try require(reopened.network(area:nil).edges.count == 1 && reopened.pendingIDs.contains(original.id),"re-follow brings history and evidence back")
        for name in ["数院群","深大数院2024级","2023级","23级信计","数院2024级","年级群","数院研究生通知群","硕博交流群"] {
            try require(GroupFocus.topic(name) == "学校","school scope for " + name)
        }
        for name in ["数院群","2023级","研究生群","23级信计","数院2024级"] {
            var old=direct; old.conversation=name; old.sender=name
            try require(GroupFocus.legacyGroups([old]).contains(name) && Library.directContact([old]) == nil,"school room with missing group badge")
        }
        for name in ["数院学工办","研一小李","研究生导师张老师","23级王同学","游戏升到23级群"] {
            try require(!GroupFocus.academicGroupTitle(name),"private or unrelated title " + name)
        }
        try reopened.setGroup(extra,followed:false)
        let kept = reopened.data.sources.filter { $0.id != original.id }
        let kid = kept[0].id
        var manual = item; manual.id="edited"; manual.userEdited=true; manual.related=[item.id]
        let finding = PersonFinding(title:"引用",text:"混合材料",sourceIDs:[original.id,kid])
        try reopened.transaction { state in
            state.entries.append(manual)
            state.processed.formUnion([original.id,kid]); state.historyReplayIDs=[original.id,kid]
            state.reviews.append(Review(id:"review",replaces:item.id,entry:item))
            state.personNotes=["mixed":PersonNotes(output:PersonOutput(facts:[finding]),examined:[original.id,kid],story:PersonStory(timeline:[finding]),decisions:[PersonDecision(finding:finding,accepted:true)])]
        }
        for invalid in [[extra:2],[kept[0].conversation:1]] {
            do { try reopened.cleanIgnoredGroups(invalid); throw StillError("unexpected cleanup success") }
            catch let e as StillError { try require(e.message.contains("已变化"),"refuse stale or out of scope cleanup") }
        }
        let beforeCleanup = reopened.data
        try reopened.cleanIgnoredGroups([extra:1])
        let cleaned=try Library(path:path,key:key)
        let audit = try GroupFocus.verifyCleanup(before:beforeCleanup,after:cleaned.data)
        try require(audit["清理的原文"] == 1 && audit["其他原文逐条一致"] == kept.count && audit["关系判断"] == 1,"audit real stored dependencies from before and after")
        try require(cleaned.data.sources == kept && cleaned.data.entries.map(\.id) == ["edited"] && cleaned.data.entries[0].sources.isEmpty && cleaned.data.entries[0].related.isEmpty,"physical deletion preserves other rooms and authored notes after reopen")
        try require(cleaned.data.reviews.isEmpty && cleaned.data.personNotes?.isEmpty == true && cleaned.network(area:nil).edges.isEmpty && cleaned.data.relationFacts?.isEmpty == true && cleaned.data.relationExamined?.contains(original.id) != true,"derived material is removed from storage")
        try require(!cleaned.data.processed.contains(original.id) && cleaned.data.historyReplayIDs == [kid],"removed IDs are cleared from queues")
        try cleaned.setGroup(extra,followed:true)
        try require(try cleaned.history(query:"小李的",conversation:extra,before:nil).records.isEmpty,"removed records no longer return when re-enabled")
        let aliases = GroupFocus.names(in:LibraryData(seenGroupTitles:[ignored],sources:[Source(id:"alias",conversation:"前后端联调-JustAl",sender:"",text:"",seen:0)]))
        try require(aliases.contains("前后端联调-JustAl"),"OCR alias of a known whole group title")
        print("PASS cohort scope and selective physical removal including sources, FTS, profiles, reviews, relations and queues")
        print("PASS scoped group capture, historical views, model queues and reversible settings")
    }

    private static func checkHistoryReplay(root: URL, key: SymmetricKey) throws {
        let path = root.appendingPathComponent("replay.still")
        let library = try Library(path:path,key:key)
        try library.ingest(conversation:"Replay",messages:[("我","第一条")],now:100)
        let source = library.data.sources[0]
        func proposal(_ text:String) -> Proposal {
            Proposal(kind:.rules,title:"Rule",text:text,scope:"",change:"update",target:"",sourceIDs:[source.id],relatedTitles:[])
        }
        try library.merge(Organized(entries:[proposal("initial")]),batch:[source],before:[],now:105)
        let saved = library.data.entries[0]
        try library.setMemoryPinned(saved.id,pinned:true)
        try library.setMemoryPinned(saved.id,pinned:true)
        try require(library.data.pinnedMemories == [saved.id] && library.data.entries == [saved],
                    "marking a highlight is idempotent and preserves the original memory")
        try library.setMemoryPinned(saved.id,pinned:false)
        try require(library.data.pinnedMemories == [], "a highlight can be unmarked")
        try library.setMemoryPinned(saved.id,pinned:true)
        try library.save(Draft(id:saved.id,kind:saved.kind,title:saved.title,text:"manually edited",scope:""),now:110)
        try library.beginHistoryReplay()
        try library.ingest(conversation:"Other",messages:[("我","new arrival")],now:115)
        let resumed = try Library(path:path,key:key)
        try resumed.beginHistoryReplay()
        try require(resumed.data.pinnedMemories == [saved.id] && resumed.historyReplayPendingIDs == [source.id] && resumed.data.entries[0].text == "manually edited",
                    "reopen and resume retain the original replay boundary and user edits")
        try resumed.merge(Organized(entries:[proposal("regenerated")]),batch:[source],before:resumed.data.entries,now:120,replay:true)
        try require(resumed.historyReplayPendingIDs.isEmpty && resumed.pendingCount == 1 &&
                    resumed.data.entries[0].text == "manually edited" && resumed.data.reviews.first?.entry.text == "regenerated",
                    "manual edits survive historical replay and new arrivals have their own queue")
        let priorReview = resumed.data.reviews[0]
        let renamed = Proposal(kind:.rules,title:"Renamed",text:"manually edited",scope:"",change:"update",target:saved.id,
                               sourceIDs:[source.id],relatedTitles:[])
        try resumed.merge(Organized(entries:[renamed]),batch:[source],before:resumed.data.entries,now:121,replay:true)
        try require(resumed.data.entries[0].title == saved.title && resumed.data.reviews[0].id != priorReview.id,
                    "title changes require a new confirmation version")
        try resumed.beginHistoryReplay()
        try resumed.forget(saved.id)
        try require(resumed.data.pinnedMemories == [], "forgetting a memory also removes its highlight")
        let recaptured = try resumed.ingest(conversation:source.conversation,messages:[(source.sender,source.text)],now:130)
        try require(!recaptured && !resumed.historyReplayPendingIDs.contains(source.id) &&
                    (try? resumed.merge(Organized(entries:[proposal("stale")]),batch:[source],before:[],now:131,replay:true)) == nil,
                    "forget removes replay work and a delayed model result cannot re-create it")
    }

    private static func checkPeople(root: URL, key: SymmetricKey) throws {
        let lib = try Library(path: root.appendingPathComponent("people.still"), key: key)
        for name in ["工作联调-JustAI","临时会","旧版群"] { try lib.setGroup(name,followed:true) }
        try lib.ingest(conversation: "张明10.17", messages: [("张明10.17","第一条"),("张明10.17","第二条"),("我","回复")], now:100)
        try lib.ingest(conversation: "工作联调-JustAI", messages: [("李林","一"),("李林","二")], now:110, conversationIsGroup:true)
        try lib.ingest(conversation: "临时会", messages: [("李林","另一个会话一"),("李林","另一个会话二")], now:115, conversationIsGroup:true)
        try lib.ingest(conversation: "聊天记录", messages: [("聊天记录","一"),("聊天记录","二")], now:120)
        try lib.ingest(conversation: "其他讨论", messages: [("普通文字","一次识别片段")], now:120)
        try lib.ingest(conversation: "旧版群", messages: [("Alex","旧记录一")], now:119)
        try lib.ingest(conversation: "旧版群", messages: [("Alex","旧记录二")], now:122)
        try lib.ingest(conversation: "李雷", messages: [("我","只有我发出的消息")], now:120)
        let profiles = lib.observedPeople(excluding: lib.excludedSourceIDs)
        let direct = profiles.first { $0.name == "张明" }
        let sameName = profiles.filter { $0.name == "李林" }
        try require(direct?.received == 2 && direct?.sourceIDs.count == 2 && direct?.inGroup == false,
                    "legacy direct chats show real incoming records without requiring a generated memory")
        try require(sameName.count == 2 && Set(sameName.map(\.id)).count == 2 &&
                    sameName.contains { $0.area == .work && $0.inGroup },
                    "same group nicknames stay separate by originating conversation")
        try require(profiles.count == 3, "system headings, isolated unknown OCR and outgoing-only chats are not promoted")
        let source = lib.data.sources.first { $0.conversation == "张明10.17" }!
        let fact = Entry(id:"test",kind:.people,title:"张明",text:"关系",scope:"与张明的关系",sources:[source.id],related:[],updated:130)
        try require(lib.presentedEntries([fact]).first?.personKey == direct?.id, "stored facts attach to the observed profile")
        let plan = lib.personPlan(area:.personal)
        guard let work = plan.first(where: { $0.person.id == direct?.id }),
              let outside = lib.data.sources.first(where: { $0.conversation != work.person.conversation }) else {
            throw StillError("missing scoped person work")
        }
        try require(work.batch.count == 3 && work.batch.contains { $0.sender == "我" },
                    "person run uses both sides of an observed direct chat")
        let invalid = PersonFinding(title:"A",text:"A",sourceIDs:[outside.id])
        let rejected: Void? = try? lib.mergePerson(PersonStory(overview:invalid),work:work)
        try require(rejected == nil && lib.personPlan(area:.personal).contains { $0.person.id == work.person.id },
                    "person run rejects unrelated evidence and keeps the batch resumable")
        let valid = PersonFinding(title:"Overview",text:"A",sourceIDs:[source.id])
        let tentative = PersonFinding(title:"Possible",text:"B",sourceIDs:[source.id])
        let dismissed = PersonFinding(title:"Skip",text:"C",sourceIDs:[source.id])
        let advice = PersonFinding(title:"安静连线一起学习",text:"你提出过开着通话一起学习。以后遇到类似情况，可以先问她想不想连线。",sourceIDs:[source.id])
        let pendingBefore = lib.pendingCount
        let story = PersonStory(overview:valid,timeline:[valid],possibilities:[tentative,dismissed])
        let wire = story.remappingSourceIDs([source.id:"r1"])
        let withBadReference = PersonStory(overview:wire.overview,timeline:[invalid]+wire.timeline,possibilities:wire.possibilities)
        try require(withBadReference.remappingSourceIDs(["r1":source.id]) == story,
                    "wire aliases resolve to exact raw sources and omit an item with an invalid citation")
        try lib.mergePerson(PersonStory(overview:valid,timeline:[valid],possibilities:[tentative,dismissed,advice]),work:work)
        try require(lib.personProfile(for:work.person)?.story == story &&
                    !lib.personPlan(area:.personal).contains { $0.person.id == work.person.id } && pendingBefore == lib.pendingCount,
                    "person notes retain their source and do not alter the regular queue")
        let staleChoice = PersonFinding(title:tentative.title,text:"Older version",sourceIDs:tentative.sourceIDs)
        try require((try? lib.reviewPerson(work.person.id,finding:staleChoice,accept:true)) == nil,
                    "confirmation is applied only to the exact version shown")
        try lib.reviewPerson(work.person.id,finding:tentative,accept:true)
        try lib.reviewPerson(work.person.id,finding:dismissed,accept:false)
        let reopened = try Library(path:root.appendingPathComponent("people.still"),key:key)
        try require(reopened.personProfile(for:work.person)?.confirmed == [tentative] &&
                    reopened.personProfile(for:work.person)?.story?.overview == valid,
                    "the profile and user confirmation survive encrypted reopen")
        try lib.ingest(conversation:"张明10.17",messages:[("张明10.17","Later event")],now:132)
        guard let next = lib.personPlan(area:.personal,personID:work.person.id).first, let recent = next.batch.first else {
            throw StillError("missing new person evidence")
        }
        let later = PersonFinding(title:"Later",text:"Updated",sourceIDs:[recent.id,source.id])
        try lib.mergePerson(PersonStory(overview:later,timeline:[valid,later],possibilities:[tentative,dismissed]),work:next)
        try require(lib.personProfile(for:work.person)?.story == PersonStory(overview:later,timeline:[valid,later]),
                    "the rolling profile uses earlier evidence and suppresses handled suggestions")
        try lib.ingest(conversation:"Alice",messages:[("Alice","record")],now:140,conversationIsGroup:false)
        try lib.ingest(conversation:"alice",messages:[("alice","record")],now:140,conversationIsGroup:false)
        let latin = lib.observedPeople(excluding:[]).filter { $0.name.lowercased() == "alice" }
        try require(latin.count == 2 && Set(latin.map(\.id)).count == 2, "case-distinct chats do not share person data")
    }

    private static func checkPortraitAndTone(root: URL, key: SymmetricKey) throws {
        let path = root.appendingPathComponent("portrait-tone.still")
        let lib = try Library(path:path,key:key)
        try lib.ingest(conversation:"阿明",messages:[("阿明","我要剥夺你今天发超过两条消息的权力"),("我","好，先去忙")],now:100,conversationIsGroup:false)
        let work = lib.personPlan(area:nil)[0]
        let ids = work.batch.map(\.id)
        let line = PersonFinding(title:"商量消息频率",text:"他打趣说{{1}}，你接着说{{2}}。",sourceIDs:ids)
        let story = PersonStory(portrait:[line])
        let keys = [ids[0]:"r1",ids[1]:"r2"]
        try require(story.remappingSourceIDs(keys).remappingSourceIDs(["r1":ids[0],"r2":ids[1]]) == story, "portrait quotations survive wire aliases")
        let invalid = PersonFinding(title:"错引",text:"{{1}}{{3}}",sourceIDs:ids)
        try require((try? lib.mergePerson(PersonStory(portrait:[invalid]),work:work)) == nil &&
                    !lib.personPlan(area:nil).isEmpty, "unresolved inline evidence cannot advance the batch")
        try lib.mergePerson(story,work:work)
        let reopened = try Library(path:path,key:key)
        try require(reopened.personProfile(for:work.person)?.story?.portrait == [line], "saved portrait retains exact ordered sources")
        let joke = Proposal(kind:.people,title:"他要求每天最多发两条",text:"每天最多发两条。",scope:"",change:"new",target:"",sourceIDs:ids,relatedTitles:[],person:"阿明",basis:.standing)
        try lib.merge(Organized(entries:[joke]),batch:work.batch,before:[],now:130)
        try require(lib.data.entries.isEmpty && lib.data.sources.count == 2, "a joking directive stays in chat even when the model calls it standing")
        var old = Entry(id:"old",kind:.people,title:joke.title,text:"他是开玩笑提出的。",scope:"",sources:ids,related:[],updated:101)
        try require(!reopened.includes(old,excluding:[]), "old joking relationship rule excluded on reopen")
        old.userEdited = true
        try require(reopened.includes(old,excluding:[]), "manual choices remain authoritative")
        try lib.ingest(conversation:"阿明",messages:[("阿明","不开玩笑，以后紧急事情请打电话")],now:180,conversationIsGroup:false)
        let serious = lib.data.sources.last!
        let rule = Proposal(kind:.rules,title:"急事请打电话",text:"以后紧急事情电话联系。",scope:"",change:"new",target:"",sourceIDs:[serious.id],relatedTitles:[],basis:.standing)
        try lib.merge(Organized(entries:[rule]),batch:[serious],before:[],now:181)
        try require(lib.data.entries.count == 1 && lib.includes(lib.data.entries[0],excluding:[]), "an explicitly serious limit is retained")
        try lib.correctOutgoing(ids[0])
        try require(lib.data.personNotes?[work.person.id]?.story?.portrait?.isEmpty == true, "speaker correction invalidates the affected portrait")
    }

    private static func checkSceneEvidence(root: URL, key: SymmetricKey) throws {
        let path = root.appendingPathComponent("scenes.still")
        let library = try Library(path:path,key:key)
        let chat = "讨论小组"
        try library.setGroup(chat,followed:true)
        try library.ingest(conversation:chat,messages:[("阿文","上个月那份草稿"),("小明","草稿我看过了"),("小李","另起话题")],now:100,conversationIsGroup:true)
        try library.ingest(conversation:chat,messages:[("小明","下周我们看看配色"),("阿文","我来发配色稿")],now:200,conversationIsGroup:true)
        let work = library.personPlan(area:nil).first { $0.person.name == "阿文" }!
        let rows = library.data.sources
        try require(work.messages.map(\.id) == [rows[0],rows[1],rows[3],rows[4]].map(\.id) && work.batch.count == 2,
                    "group scene keeps neighboring original speakers and screen order, omits unrelated rows")
        func finding(_ title: String, _ ids: [Int], _ time: String? = nil) -> PersonFinding {
            PersonFinding(title:title,text:title,sourceIDs:ids.map { rows[$0].id },timeQuote:time)
        }
        let near = finding("回看草稿",[0,1],"上个月")
        let next = finding("配色稿",[3,4],"2023年5月")
        let thread = finding("两次交流",[0,4])
        for wrong in [finding("只有他人",[1]),finding("隔场引用",[1,4]),finding("无关发言",[0,2])] {
            try require((try? library.mergePerson(PersonStory(timeline:[wrong]),work:work)) == nil, "group context needs its own cited anchor")
        }
        try library.mergePerson(PersonStory(timeline:[near,next],threads:[thread,finding("只有一幕",[0,1])]),work:work)
        let profile = library.personProfile(for:work.person)!.story!
        try require(profile.timeline[0].timeQuote == "上个月" && profile.timeline[1].timeQuote == nil &&
                    profile.threads == [thread], "only literal event time and independent cited scenes survive")
        var legacy = library.data
        legacy.personNotes?[work.person.id]?.revision = nil
        legacy.personNotes?[work.person.id]?.decisions = [PersonDecision(finding:near,accepted:true)]
        let old = root.appendingPathComponent("legacy-person.still")
        try AES.GCM.seal(JSONEncoder().encode(legacy),using:key).combined!.write(to:old)
        let upgraded = try Library(path:old,key:key)
        let replay = upgraded.personPlan(area:nil,personID:work.person.id)
        try require(replay.count == 1 && upgraded.personProfile(for:work.person)?.confirmed == [near], "pre-upgrade notes stay readable and queue once")
        try upgraded.mergePerson(profile,work:replay[0])
        try require(upgraded.personPlan(area:nil,personID:work.person.id).isEmpty &&
                    upgraded.personProfile(for:work.person)?.confirmed == [near], "upgrade resumes without losing user confirmations")
        try upgraded.beginHistoryReplay()
        let full = upgraded.personPlan(area:nil,personID:work.person.id)
        try require(full.flatMap(\.batch).map(\.id) == work.batch.map(\.id) &&
                    upgraded.personProfile(for:work.person)?.confirmed == [near],
                    "full replay queues previously examined people without clearing confirmed findings")
        try upgraded.mergePerson(profile,work:full[0])
        try upgraded.beginHistoryReplay()
        try require(upgraded.personPlan(area:nil,personID:work.person.id).isEmpty,
                    "resuming the historic cohort preserves committed person batches")
    }

    private static func checkOCRMessageQuality() throws {
        let area = CGSize(width: 320, height: 240)
        let lines = [
            OCRLine(text: "会议改到三点", box: CGRect(x: 32, y: 30, width: 110, height: 14), confidence: 0.30),
            OCRLine(text: "低置信度候选", box: CGRect(x: 32, y: 75, width: 110, height: 14), confidence: 0.24),
            OCRLine(text: "多行气泡的第一行", box: CGRect(x: 32, y: 120, width: 116, height: 14), confidence: 0.95),
            OCRLine(text: "多行气泡的第二行", box: CGRect(x: 32, y: 138, width: 116, height: 14), confidence: 0.25),
            OCRLine(text: "OK", box: CGRect(x: 254, y: 188, width: 20, height: 14), confidence: 0.89)
        ]
        let messages = wechatMessages(lines, area: area, title: "A", group: false, pixelsPerPoint: 1)
        try require(messages.map(\.text) == ["会议改到三点","OK"],
                    "rejects uncertain OCR including half of a wrapped bubble, keeps clear messages")
        let retina = [
            OCRLine(text: "裁切在上方", box: CGRect(x: 45, y: 8, width: 200, height: 18), confidence: 0.90),
            OCRLine(text: "保留这一条", box: CGRect(x: 50, y: 170, width: 200, height: 18), confidence: 0.90),
            OCRLine(text: "裁切在下方", box: CGRect(x: 45, y: 454, width: 200, height: 18), confidence: 0.90)
        ]
        let fromRetina = wechatMessages(retina, area: CGSize(width: 640,height:480), title: "A", group: false, pixelsPerPoint: 2)
        try require(fromRetina.map(\.text) == ["保留这一条"], "rejects Retina crop edges in point-scaled margins")
        let nearEdge = OCRLine(text: "完整但靠上", box: CGRect(x: 45, y: 17, width: 200, height: 34), confidence: 0.9)
        let complete = wechatMessages([nearEdge], area: CGSize(width: 640,height:480), title: "A", group: false, pixelsPerPoint: 2)
        try require(complete.map(\.text) == [nearEdge.text], "preserves complete Retina text near the top")
    }

    private static func checkSummary(_ library: Library, path: URL, key: SymmetricKey) throws {
        try library.ingest(conversation: "b", messages: [("", "4")], now: 1_100)
        let batch = library.batch(now: 1_700)
        let ids = batch.filter { $0.conversation == "a" }.map(\.id)
        try require(ids.count == 2 && batch.count == 3, "both conversations available")
        let mixed = SummaryProposal(title: "A", text: "1 4", sourceIDs: [ids[0], batch[2].id])
        try require((try? library.merge(Organized(entries: [], summaries: [mixed]), batch: batch, before: [], now: 1_700)) == nil,
                    "rejects cross-conversation evidence")
        try require(library.pendingCount == 3 && library.data.entries.isEmpty, "invalid summary leaves batch available to retry")

        let first = SummaryProposal(title: "A", text: "1 2", sourceIDs: ids)
        let decision = Proposal(kind: .decisions, title: "D", text: "1", scope: "", change: "new", target: "",
                                sourceIDs: [ids[0]], relatedTitles: [])
        try library.merge(Organized(entries: [decision], summaries: [first]), batch: batch, before: [], now: 1_700)
        guard let saved = library.data.entries.first(where: { $0.kind == .summary }) else { throw StillError("summary was not saved") }
        try require(saved.kind == .summary && saved.sources == ids && saved.summaryDay == batch[0].day,
                    "a standalone summary with real batch sources is saved")
        let loaded = try Library(path: path, key: key)
        try require(loaded.data.entries.contains(saved) && loaded.data.sources.map(\.text) == ["1","2","3","4"],
                    "cited and uncited sources persist, with the summary, in the encrypted library")

        try library.ingest(conversation: "a", messages: [("", "5"), ("", "6"), ("", "7")], now: 1_800)
        let next = library.batch(now: 2_400)
        try require(next.count == 3 && library.context(for: next).contains(where: { $0.id == saved.id }), "earlier summary from the same conversation and day is available")
        let fresh = SummaryProposal(title: "A", text: "1 2 5 6 7", sourceIDs: next.map(\.id))
        try library.merge(Organized(entries: [], summaries: [fresh]), batch: next, before: [saved], now: 2_400)
        let summaries = library.data.entries.filter { $0.kind == .summary }
        try require(summaries.count == 1 && summaries[0].id == saved.id &&
                    summaries[0].text == fresh.text && summaries[0].sources == next.map(\.id) + ids,
                    "same-day updates keep one summary and its evidence")
        try library.forget(saved.id)
        try require(library.data.entries.map(\.kind) == [.decisions] && library.data.sources.map(\.text) == ["1","3","4"],
                    "forget removes exclusive citations and keeps other history, including shared citations")
        try library.ingest(conversation: "a", messages: [("", "8")], now: 2_500)
        let forgottenBatch = library.batch(now: 3_100)
        let forgotten = SummaryProposal(title: "A", text: "8", sourceIDs: forgottenBatch.map(\.id))
        try library.merge(Organized(entries: [], summaries: [forgotten]), batch: forgottenBatch, before: [], now: 3_100)
        try require(library.data.entries.map(\.kind) == [.decisions] && library.pendingCount == 0, "forgotten summary stays removed for that day")
    }

    private static func checkOutgoingBubble() throws {
        let width = 400, height = 260
        var bytes = [UInt8](repeating: 248, count: width * height * 4)
        func fill(x: Range<Int>, y: Range<Int>, rgb: (UInt8, UInt8, UInt8)) {
            for row in y {
                for col in x {
                    let i = (row * width + col) * 4
                    (bytes[i], bytes[i+1], bytes[i+2], bytes[i+3]) = (rgb.0, rgb.1, rgb.2, 255)
                }
            }
        }
        fill(x: 32..<352, y: 18..<76, rgb: (149, 236, 105))
        fill(x: 43..<154, y: 53..<67, rgb: (18, 18, 18))
        fill(x: 32..<352, y: 80..<103, rgb: (35, 108, 70))
        fill(x: 29..<372, y: 129..<151, rgb: (220, 220, 220))
        // White shared screenshot. Its interior text has no enclosing chat bubble.
        fill(x: 32..<360, y: 153..<250, rgb: (255,255,255))
        guard let provider = CGDataProvider(data: Data(bytes) as CFData),
              let image = CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
                                  bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
                                  provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent) else {
            throw StillError("could not create bubble fixture")
        }
        let lines = [
            OCRLine(text:"wide first line",box:CGRect(x:43,y:36,width:285,height:14),confidence:0.95),
            OCRLine(text:"left-aligned last line",box:CGRect(x:43,y:53,width:110,height:14),confidence:0.95),
            OCRLine(text:"separate bubble",box:CGRect(x:43,y:85,width:123,height:14),confidence:0.95),
            OCRLine(text:"incoming",box:CGRect(x:40,y:134,width:325,height:14),confidence:0.95),
            OCRLine(text:"Created 1,986 commits in 13 repositories",box:CGRect(x:55,y:183,width:290,height:14),confidence:0.95),
            OCRLine(text:"time",box:CGRect(x:182,y:212,width:36,height:14),confidence:0.95)
        ]
        let records = wechatMessages(lines,area:CGSize(width:width,height:height),title:"A",group:false,pixelsPerPoint:1,messageImage:image)
        try require(records.map(\.sender) == ["我","我","A"] &&
                    records.first?.text == "wide first line\nleft-aligned last line", "outgoing bubble color and continuity beat OCR line alignment")
    }

    private static func checkMisreadHistory(root:URL,key:SymmetricKey) throws {
        let bad="（L）C国内4飯金"
        let title=OCRLine(text:"董灵瑶",box:CGRect(x:16,y:10,width:50,height:16),confidence:0.9)
        let toolbar=OCRLine(text:bad,box:CGRect(x:145,y:8,width:120,height:24),confidence:0.9)
        try require(wechatHeading([toolbar,title],width:360)?.title=="董灵瑶" && wechatHeading([toolbar],width:360)==nil,"use title inset and reject toolbar icons")
        var malformed=title; malformed.text=bad
        try require(wechatHeading([malformed],width:360)==nil && OCRQuality.suspectTitle("L（500）（"),"reject known malformed and clipped headings")
        try require(OCRQuality.unread("会7 new message（s）") && OCRQuality.unread("入 7new message（s）") && !OCRQuality.unread("我看到了7条新消息"),"recognize badge variants without dropping actual speech")
        let path=root.appendingPathComponent("ocr-history.still")
        let real=Source(id:"real",conversation:"董灵瑶",sender:"我",text:"我在 GitHub 上看到 Contribution activity",seen:1)
        let invalid=Source(id:"bad",conversation:bad,sender:bad,text:"12月下旬我们准备带第三代真机",seen:2)
        let banner=Source(id:"notice",conversation:"董灵瑶",sender:"我",text:"会7 new message（s）",seen:2)
        let cit=RelationCitation(sourceID:invalid.id,quote:"12月下旬")
        let wrong=RelationFact(id:"old",from:"我",to:bad,conversation:bad,verb:"回复",detail:"无效",citations:[cit])
        var old=LibraryData();old.sources=[real,invalid,banner];old.relationFacts=[wrong];old.relationExamined=[real.id,invalid.id,banner.id]
        old.entries=[Entry(id:"old-note",kind:.about,title:"错放",text:"错放",scope:"",sources:[real.id,invalid.id],related:[],updated:2)]
        try AES.GCM.seal(JSONEncoder().encode(old),using:key).combined!.write(to:path)
        let lib=try Library(path:path,key:key)
        let saved=try Library(path:path,key:key)
        try require(saved.data.sources == [real] && saved.data.ocrHold == [invalid,banner] && saved.data.entries.isEmpty && saved.data.relationFacts?.isEmpty == true,"quarantine original text once and remove derived evidence after reopen")
        try require(try lib.ingest(conversation:bad,messages:[("我","谢谢")],now:5) == false,"invalid title cannot re-enter the library")
        let selfRow=Source(id:"self",conversation:real.conversation,sender:"我",text:"我请她帮忙",seen:4)
        let peer=Source(id:"peer",conversation:real.conversation,sender:real.conversation,text:"好，我来。",seen:5,conversationIsGroup:false)
        try lib.transaction { $0.sources += [selfRow,peer] }
        let output=RelationOutput(facts:[.init(from:"我",to:real.conversation,verb:"请教",detail:"请对方帮忙",citations:[.init(row:1,quote:"我请她帮忙")])])
        try lib.saveRelations(output,batch:[selfRow,peer]);try lib.beginRelationReplay()
        try require(lib.relationPending.count==3 && lib.network(area:nil).edges.count==1,"full replay retains previous evidence until replacement")
        try lib.saveRelations(.init(facts:[]),batch:[selfRow,peer])
        let resumed=try Library(path:path,key:key)
        try require(resumed.relationPending.map(\.id)==[real.id] && resumed.network(area:nil).edges.isEmpty,"empty rerun invalidates stale relationships and resumes from persisted checkpoint")
        try resumed.beginHistoryReplay(includeRelationships:true)
        try require(resumed.data.fullReplayActive == true && resumed.historyReplayPendingIDs.count == 3 && resumed.relationPending.count == 3,"full history action schedules relationship evidence too")
        try resumed.saveRelations(.init(facts:[]),batch:[real])
        try resumed.beginHistoryReplay(includeRelationships:true)
        try require(resumed.relationPending.count == 2,"continuing a full replay keeps completed checkpoints")
        print("PASS OCR toolbar, unread badges, quarantine and full relationship replay")
    }

    private static func checkSenderCorrection(root: URL, key: SymmetricKey) throws {
        let path = root.appendingPathComponent("sender.still")
        let library = try Library(path:path,key:key)
        let chat = "林一"
        try library.ingest(conversation:chat,messages:[(chat,"原文一"),(chat,"原文二")],now:100,conversationIsGroup:false)
        let batch = library.data.sources
        let corrected = batch[0]
        let summary = SummaryProposal(title:"Affected",text:"Old sender",sourceIDs:batch.map(\.id))
        try library.merge(Organized(entries:[],summaries:[summary]),batch:batch,before:[],now:110)
        guard let person = library.personPlan(area:nil).first else { throw StillError("expected a direct contact") }
        let stale = PersonFinding(title:"Stale",text:"Old sender",sourceIDs:[corrected.id])
        let independent = PersonFinding(title:"Independent",text:"Other source",sourceIDs:[batch[1].id])
        try library.mergePerson(PersonStory(overview:stale,timeline:[stale,independent],possibilities:[stale]),work:person)
        try library.reviewPerson(person.person.id,finding:stale,accept:true)
        try library.correctOutgoing(corrected.id)
        let verified = try Library(path:path,key:key)
        try require(verified.data.sources.first?.sender == "我" && verified.data.sources.map(\.id) == batch.map(\.id),
                    "sender correction preserves raw records, IDs and evidence")
        try require(verified.data.entries.isEmpty && verified.pendingIDs(in:chat) == Set(batch.map(\.id)) &&
                    verified.personProfile(for:person.person)?.story == PersonStory(timeline:[independent]) &&
                    verified.personProfile(for:person.person)?.confirmed.isEmpty == true &&
                    verified.personPlan(area:nil).first?.batch.map(\.id) == [corrected.id],
                    "only affected summaries and findings are invalidated and their evidence can be organized again")
        let duplicating = try verified.ingest(conversation:chat,messages:[("我",corrected.text),(chat,corrected.text)],now:90_000)
        try require(!duplicating, "a repeat capture respects an explicit sender correction")
        let otherSpeaker = try verified.ingest(conversation:chat,messages:[("Other",corrected.text)],now:125)
        try require(otherSpeaker, "another recognized sender can say the same thing")
        try verified.merge(Organized(entries:[]),batch:verified.data.sources,before:[],now:130)
        try verified.ingest(conversation:"B",messages:[("Other","Unrelated")],now:132)
        try verified.setConversationArea(chat,area:.side)
        let scoped = verified.pendingIDs(in:chat)
        let selected = verified.batch(now:135,quiet:0,ids:scoped)
        try require(scoped.count == 3 && selected.count == 3 && selected.allSatisfy { verified.area(for:$0) == .side } &&
                    verified.pendingIDs(in:"B").count == 1, "a configured conversation requeues its old records and can be organized by itself")
        try verified.setConversationArea("B",area:.side)
        let unrelated = verified.data.sources.last!
        let unrelatedRule = Proposal(kind:.rules,title:"Unrelated",text:"Advice in B",scope:"",change:"new",target:"",
                                     sourceIDs:[unrelated.id],relatedTitles:[])
        try verified.merge(Organized(entries:[unrelatedRule]),batch:[unrelated],before:[],now:136,onlyIn:"B")
        let old = verified.data.entries
        try verified.ingest(conversation:chat,messages:[("Other","Unrelated should match the title in B")],now:137)
        let own = verified.data.sources.last!
        try require(verified.context(for:[own]).map(\.id) == old.map(\.id) && verified.context(for:[own],onlyIn:chat).isEmpty,
                    "a scoped request cannot send a matching memory from another conversation")
        let ownRule = Proposal(kind:.rules,title:"Unrelated",text:"Advice in A",scope:"",change:"update",target:"",
                               sourceIDs:[own.id],relatedTitles:["Unrelated"])
        try verified.merge(Organized(entries:[ownRule]),batch:[own],before:old,now:138,onlyIn:chat)
        try require(verified.data.entries.count == 2 && verified.data.entries[0] == old.first &&
                    verified.data.entries[1].related.isEmpty, "a scoped merge cannot change or relate the other conversation")
        try verified.setConversationArea("B",area:nil)
        try require(!verified.includes(old[0],excluding:[]) && verified.data.sources.contains(unrelated),
                    "removing a side-source assignment hides its generated reference and retains the raw source")
    }

    private static func checkPossibilities(root: URL, key: SymmetricKey) throws {
        let path = root.appendingPathComponent("possible.still")
        let library = try Library(path:path,key:key)
        try library.ingest(conversation:"Project",messages:[("我","Something to investigate")],now:100)
        let source = library.data.sources[0]
        func proposal(_ title:String,_ change:String) -> Proposal {
            Proposal(kind:.projects,title:title,text:"Possible plan",scope:"",change:change,target:"",sourceIDs:[source.id],relatedTitles:[])
        }
        try library.merge(Organized(entries:[proposal("A","possible"),proposal("B","possible")]),batch:[source],before:[],now:110)
        try require(library.data.entries.isEmpty && library.data.reviews.count == 2, "possibilities stay out of confirmed memory")
        try library.review(library.data.reviews[0].id,accept:true,now:115)
        try library.review(library.data.reviews[0].id,accept:false,now:116)
        let checked = try Library(path:path,key:key)
        try checked.merge(Organized(entries:[proposal("A","possible"),proposal("B","possible")]),batch:[source],before:[],now:117)
        try require(checked.data.entries.map(\.title) == ["A"] && checked.data.reviews.isEmpty && checked.data.sources == [source],
                    "confirm moves a proposal to memory and skip preserves the raw source without suggesting it again")
        try checked.ingest(conversation:"Other Project",messages:[("我","Different conversation")],now:117)
        let other = checked.data.sources.last!
        let otherProposal = Proposal(kind:.projects,title:"B",text:"Possible plan",scope:"",change:"possible",target:"",sourceIDs:[other.id],relatedTitles:[])
        try checked.merge(Organized(entries:[otherProposal]),batch:[other],before:[],now:117,onlyIn:other.conversation)
        try require(checked.data.reviews.map(\.entry.sources) == [[other.id]], "skip applies only to its originating conversation")
        try checked.merge(Organized(entries:[proposal("B","new")]),batch:[source],before:[],now:118)
        try require(checked.data.entries.map(\.title) == ["A","B"], "a skipped possibility does not block a later fact")
        let advice = Proposal(kind:.projects,title:"问进度",text:"下次遇到这种情况，你可以先问对方确认。",scope:"",change:"possible",target:"",sourceIDs:[source.id],relatedTitles:[])
        try checked.merge(Organized(entries:[advice]),batch:[source],before:[],now:119)
        try require(!checked.data.reviews.contains { $0.entry.title == advice.title } &&
                    !MemoryInference.accepts(title:"聊到容易误会的地方时，先问她想不想通话",text:"类似话题再出现时，可以问她想继续打字，还是通话。") &&
                    !MemoryInference.accepts(title:"连线学习",text:"之前提过打开通话；下次可以先问她是否想连线。") &&
                    MemoryInference.accepts(title:"对方可能偏好文字同步",text:"对方两次在电话后都请你补一份文字。"),
                    "action advice stays out while evidence-based inferences pass")
    }

    private static func checkAreas(root: URL, key: SymmetricKey) throws {
        let path = root.appendingPathComponent("areas.still")
        let library = try Library(path: path, key: key)
        try library.ingest(conversation: "联调-JustAl", messages: [("", "确认接口")], now: 100)
        try library.ingest(conversation: "A", messages: [("我", "我做的网站打算收费"), ("对方", "我做的网站也打算收费")], now: 110)
        try library.ingest(conversation: "B", messages: [("我", "只是聊到 Cosein")], now: 112)
        let originalQueue = library.pendingIDs
        try library.ingest(conversation: "联调-JustAl", messages: [("", "新增接口")], now: 115)
        let first = library.batch(now: 115, quiet: 0, limit: 48, ids: originalQueue)
        try require(first.count == 1 && library.area(for: first[0]) == .work, "backlog processes one area and skips new arrivals")
        let side = try library.history(query:"", conversation:nil, before:nil, area:.side)
        let personal = try library.history(query:"", conversation:nil, before:nil, area:.personal)
        try require(side.records.count == 1 && personal.records.count == 2, "ownership and a commercial plan identify side projects")
        try library.setConversationArea("A", area: .side)
        let corrected = try library.history(query:"", conversation:nil, before:nil, area:.side)
        try require(corrected.records.count == 2, "manual conversation area wins")

        let a = corrected.records[0]
        let other = personal.records.first { $0.conversation == "B" }!
        let entries = [
            Entry(id:"a",kind:.people,title:"Name communicates",text:"a",scope:"与 Name 的关系",sources:[a.id],related:[],updated:120),
            Entry(id:"b",kind:.people,title:"Name collaborates",text:"b",scope:"与Name的沟通",sources:[a.id],related:[],updated:130),
            Entry(id:"c",kind:.people,title:"The other Name",text:"c",scope:"与Name的关系",sources:[other.id],related:[],updated:140)
        ]
        let cards = library.presentedEntries(entries)
        try require(cards[0].personKey != nil && cards[0].personKey == cards[1].personKey && cards[0].personKey != cards[2].personKey,
                    "matching person facts share a card within a verified conversation")
        let cross: Void? = try? library.merge(Organized(entries:[]), batch:[a,other], before: [], now: 150)
        try require(cross == nil, "mixed-area batches cannot be committed")
        let noAds = Source(id:"noads",conversation:"C",sender:"我",text:"我自己的项目不打算收费，也不接广告",seen:150)
        let adSupported = Source(id:"ads",conversation:"C",sender:"我",text:"我的产品不收费，靠广告变现",seen:150)
        let friendCharges = Source(id:"otherperson",conversation:"C",sender:"我",text:"我自己的工具完全免费，朋友的同类产品已经开始收费",seen:150)
        try require(MemoryArea.automatic(for: noAds) == .personal && MemoryArea.automatic(for: adSupported) == .side,
                    "negative language does not imply a commercial plan")
        try require(MemoryArea.automatic(for: friendCharges) == .personal, "a friend's pricing is not attributed to the user")
        try require(Library.entryLimit(for: Array(repeating: a,count:48)) == 48,
                    "the manual request can return one result for every eligible source")

        try library.setConversationArea("A", area: nil)
        let firstSide = side.records[0]
        let conversationPersonal = personal.records.first { $0.conversation == "A" }!
        let sideSummary = SummaryProposal(title:"A",text:"Side notes",sourceIDs:[firstSide.id])
        try library.merge(Organized(entries:[],summaries:[sideSummary]), batch:[firstSide], before:[], now: 151)
        let savedSide = library.data.entries.first!
        try library.forget(savedSide.id)
        let otherSummary = SummaryProposal(title:"A",text:"Personal notes",sourceIDs:[conversationPersonal.id])
        try library.merge(Organized(entries:[],summaries:[otherSummary]), batch:[conversationPersonal], before:[], now: 152)
        try require(library.data.entries.count == 1 && library.data.entries[0].id.hasSuffix(":personal"),
                    "forgetting a summary does not suppress another area for the same conversation and day")
        let original = library.data.entries[0]
        try library.setConversationArea("A", area: .work)
        try library.ingest(conversation: "A", messages: [("我","新的确认信息")], now: 155)
        let changed = library.data.sources.first { $0.text == "新的确认信息" }!
        try require(library.context(for:[changed]).contains { $0.id == original.id },
                    "reassigned conversation context follows the summary sources")
        let update = SummaryProposal(title:"A",text:"Updated same-day notes",sourceIDs:[changed.id])
        try library.merge(Organized(entries:[],summaries:[update]), batch:[changed], before:[original], now:156)
        try require(library.data.entries.count == 1 && library.data.entries[0].id == original.id,
                    "a conversation reassignment still updates the current-day summary")
    }

    private static func checkHistory(_ library: Library) throws {
        try library.clear()
        try library.ingest(conversation: "a", messages: (1...55).map { ("A", "A-\($0)") }, now: 4_000)
        try library.ingest(conversation: "b", messages: [("Z", "B-1")], now: 4_020)
        let latest = try library.history(query: "", conversation: nil, before: nil)
        try require(latest.records.count == 50 && latest.totalCount == 56 && latest.records.first?.text == "B-1" &&
                    latest.conversations == ["b","a"] && latest.next != nil, "history starts with newest captured records")
        try library.ingest(conversation: "a", messages: [("A", "A-56")], now: 4_040)
        let older = try library.history(query: "", conversation: nil, before: latest.next)
        try require(older.records.map(\.text) == (1...6).reversed().map { "A-\($0)" } && older.next == nil && older.totalCount == 57,
                    "appending newer records does not move the older cursor")
        let query = try library.history(query: " a-56 ", conversation: "a", before: nil)
        let wrongChat = try library.history(query: "Z", conversation: "a", before: nil)
        let sender = try library.history(query: "Z", conversation: nil, before: nil)
        try require(query.records.first?.text == "A-56" && wrongChat.records.isEmpty && sender.records.first?.text == "B-1",
                    "history searches text and senders within the requested conversation")
        try library.clear()
        let cleared = try library.history(query: "", conversation: nil, before: nil)
        try require(cleared.records.isEmpty && cleared.conversations.isEmpty, "clear removes all history")
    }

    private static func checkOfficialExclusion(path: URL, key: SymmetricKey) throws {
        let prior = Source(id: "p", conversation: "Official Accounts", sender: "", text: "1", seen: 4_000)
        let queued = Source(id: "q", conversation: "公眾號", sender: "", text: "2", seen: 4_001)
        let chat = Source(id: "c", conversation: "A", sender: "", text: "Matching title about 公众号", seen: 4_002)
        let hidden = Entry(id: "old", kind: .projects, title: "Matching title", text: "1", scope: "",
                           sources: [prior.id], related: [], updated: 4_100)
        var old = LibraryData()
        old.sources = [prior, queued, chat]
        old.processed = [prior.id]
        old.entries = [hidden]
        let bytes = try JSONEncoder().encode(old)
        guard let encrypted = try AES.GCM.seal(bytes, using: key).combined else { throw StillError("fixture encryption failed") }
        try encrypted.write(to: path)
        let library = try Library(path: path, key: key)
        let batch = library.batch(now: 5_000)
        let history = try library.history(query: "", conversation: nil, before: nil)
        try require(batch == [chat] && library.pendingCount == 1 && library.context(for: batch).isEmpty,
                    "legacy official records and derived memory stay outside the next model request")
        try require(history.records == [chat] && history.conversations == ["A"] && history.totalCount == 1,
                    "only ordinary chat appears in history")
        try require(library.excludedSourceIDs == [prior.id,queued.id] && library.data.sources.count == 3,
                    "hiding legacy records preserves the encrypted sources")
        let officialIngested = try library.ingest(conversation: "  OFFICIAL  ACCOUNTS  ", messages: [("", "3")], now: 4_002)
        try require(!officialIngested && !WeChatConversation.isOfficial("Official Accounts Discussion"),
                    "future official captures are rejected and similar chat titles remain eligible")
        let proposal = Proposal(kind: .projects, title: hidden.title, text: chat.text, scope: "", change: "new", target: "",
                                sourceIDs: [chat.id], relatedTitles: [])
        try library.merge(Organized(entries: [proposal]), batch: batch, before: old.entries, now: 5_000)
        let eligible = library.data.entries.filter { library.includes($0, excluding: library.excludedSourceIDs) }
        try require(eligible.count == 1 && eligible[0].sources == [chat.id] && library.data.reviews.isEmpty,
                    "a normal result with the same title does not merge into a hidden record")
    }

    private static func checkIDToken() throws {
        let attributes = [kSecAttrKeyType: kSecAttrKeyTypeRSA, kSecAttrKeySizeInBits: 2048] as CFDictionary
        guard let signing = SecKeyCreateRandomKey(attributes, nil), let publicKey = SecKeyCopyPublicKey(signing),
              let publicDER = SecKeyCopyExternalRepresentation(publicKey, nil) else { throw StillError("test signing key") }
        func base64(_ data: Data) -> String {
            data.base64EncodedString().replacingOccurrences(of: "+", with: "-")
                .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
        }
        let source = Array(publicDER as Data)
        var offset = 0
        func value(_ tag: UInt8) throws -> ArraySlice<UInt8> {
            guard source[offset] == tag else { throw StillError("test ASN.1 key") }
            offset += 1
            var size = Int(source[offset]); offset += 1
            if size > 127 {
                let length = size - 128
                size = 0
                for _ in 0..<length { size = size * 256 + Int(source[offset]); offset += 1 }
            }
            return source[offset..<(offset + size)]
        }
        _ = try value(0x30)
        let modulus = try value(2)
        offset = modulus.endIndex
        let exponent = try value(2)
        let jwks = try JSONSerialization.data(withJSONObject: ["keys": [[
            "kid":"test-signing-key","alg":"RS256","kty":"RSA",
            "n":base64(Data(modulus.drop(while: { $0 == 0 }))), "e":base64(Data(exponent))
        ]]])
        let header = try JSONSerialization.data(withJSONObject: ["alg":"RS256","kid":"test-signing-key"])
        let claims = try JSONSerialization.data(withJSONObject: [
            "iss":"https://auth.openai.com","aud":"oaiapp_test","sub":"subject","nonce":"nonce","exp":Date().timeIntervalSince1970 + 120
        ])
        let unsigned = base64(header) + "." + base64(claims)
        guard let result = SecKeyCreateSignature(signing, .rsaSignatureMessagePKCS1v15SHA256, Data(unsigned.utf8) as CFData, nil) else {
            throw StillError("test signature")
        }
        let token = unsigned + "." + base64(result as Data)
        let verified = try ChatGPTIDToken.verify(token, keys: jwks, clientID: "oaiapp_test", nonce: "nonce")
        try require(verified.sub == "subject", "verified subject")
        try require((try? ChatGPTIDToken.verify(token, keys: jwks, clientID: "oaiapp_test", nonce: "wrong")) == nil, "wrong nonce rejected")
        try require((try? ChatGPTIDToken.verify(token, keys: jwks, clientID: "wrong", nonce: "nonce")) == nil, "wrong audience rejected")
        let broken = unsigned + "." + base64(Data(repeating: 7, count: (result as Data).count))
        try require((try? ChatGPTIDToken.verify(broken, keys: jwks, clientID: "oaiapp_test", nonce: "nonce")) == nil, "bad signature rejected")
    }

    @MainActor static func runAsync() -> Never {
        Task { @MainActor in
            do {
                let root = try temporaryRoot()
                defer { try? FileManager.default.removeItem(at: root) }
                let session = try ChatGPTSession(path: root.appendingPathComponent("cancel.still"), key: SymmetricKey(size: .bits256))
                try require(session.auth == .signedOut && session.accounts.isEmpty, "empty session")
                let endpoint = URLSessionConfiguration.ephemeral
                endpoint.protocolClasses = [RejectTokenExchange.self]
                let api = ChatGPTAPI(session: URLSession(configuration: endpoint))
                let path = root.appendingPathComponent("chatgpt.still")
                let key = SymmetricKey(size:.bits256)
                let newSession = try ChatGPTSession(path:path,key:key,api:api)
                try await callbackTest(session, expectedClient: "dynamic_agent_client", reply: ["error":"access_denied"],
                                       expectedError: "ChatGPT 授权已取消。")
                try await callbackTest(newSession, expectedClient: "dynamic_agent_client",
                                       reply: ["code":"protocol-check","client_id":"oaiapp_protocol_test"], expectedError: "ChatGPT 的授权链接已失效，请重新登录。")
                let reopened = try ChatGPTSession(path:path,key:key,api:api)
                try await callbackTest(reopened, expectedClient: "oaiapp_protocol_test", reply: ["error":"access_denied"],
                                       expectedError: "ChatGPT 授权已取消。")
                print("PASS direct auth URL, local PKCE callback, wrong state, denial and retries reuse issued registration")
            } catch { fail(error.localizedDescription) }
            exit(0)
        }
        RunLoop.main.run()
        fail("test run loop returned")
    }

    private final class RejectTokenExchange: URLProtocol {
        override class func canInit(with request: URLRequest) -> Bool {
            request.url?.host == "auth.openai.com" && request.url?.path == "/api/accounts/oauth/token"
        }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
        override func startLoading() {
            let response = HTTPURLResponse(url: request.url!, statusCode: 400, httpVersion: "HTTP/1.1",
                                           headerFields: ["Content-Type":"application/json"])!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data(#"{"error":"invalid_grant"}"#.utf8))
            client?.urlProtocolDidFinishLoading(self)
        }
        override func stopLoading() {}
    }

    @MainActor private static func callbackTest(_ session: ChatGPTSession, expectedClient: String,
                                                 reply: [String:String], expectedError: String) async throws {
        var wrongStateRejected = false
        var validCallback = false
        do {
            try await session.authorize(clientID: nil) { url in
                guard let parsed = URLComponents(url: url, resolvingAgainstBaseURL: false),
                      parsed.host == "auth.openai.com", parsed.path == "/api/accounts/authorize" else { return false }
                let items = Dictionary(uniqueKeysWithValues: (parsed.queryItems ?? []).map { ($0.name, $0.value ?? "") })
                guard items["client_id"] == expectedClient,
                      items["agent_name_hint"] == (expectedClient == "dynamic_agent_client" ? "Still" : nil),
                      items["resource"] == "https://api.openai.com/v1", items["scope"]?.contains("chatgpt.tokens.use.direct") == true,
                      items["ext_agent_host_id"]?.hasPrefix("urn:uuid:") == true,
                      items["code_challenge_method"] == "S256", items["code_challenge"]?.count == 43,
                      items["nonce"]?.count == 43, let state = items["state"], state.count == 43,
                      let address = items["redirect_uri"], var callback = URLComponents(string: address),
                      callback.host == "127.0.0.1", callback.path == "/auth/callback" else { return false }
                Task { @MainActor in
                    do {
                        callback.queryItems = [URLQueryItem(name:"state",value:"wrong"), URLQueryItem(name:"error",value:"access_denied")]
                        let (_, wrong) = try await URLSession.shared.data(from: callback.url!)
                        wrongStateRejected = (wrong as? HTTPURLResponse)?.statusCode == 400
                        callback.queryItems = [URLQueryItem(name:"state",value:state)] + reply.map { URLQueryItem(name:$0.key,value:$0.value) }
                        let (_, correct) = try await URLSession.shared.data(from: callback.url!)
                        validCallback = (correct as? HTTPURLResponse)?.statusCode == 200
                    } catch { fail("loopback request: \(error.localizedDescription)") }
                }
                return true
            }
            fail("unsuccessful consent reported as signed in")
        } catch {
            try require(error.localizedDescription == expectedError, "unexpected callback result: \(error.localizedDescription)")
        }
        try await Task.sleep(for: .milliseconds(100))
        try require(wrongStateRejected && validCallback && session.auth == .signedOut, "local callback rejects wrong state")
    }

    @MainActor static func checkWeb(_ web: WKWebView, root: URL) {
        Task {
            do {
                try await Task.sleep(for: .milliseconds(700))
                let result = try await web.callAsyncJavaScript(
                    """
                    const reply = await window.webkit.messageHandlers.still.postMessage({action:'state', payload:{}});
                    const state = reply.state;
                    if (!state || state.entries.length || state.sources.length || state.reviews.length || state.status.enabled) return "library not empty";
                    const history = await window.webkit.messageHandlers.still.postMessage({action:'history', payload:{}});
                    if (!history.history || history.history.records.length || history.history.conversations.length) return "history not empty";
                    if (state.status.auth !== 'signedOut' || state.status.accounts.length !== 0) return "session not empty";
                    if (!document.body.innerText.includes('继续使用 ChatGPT')) return "missing direct ChatGPT sign-in";
                    if (document.body.innerText.includes('Codex') || document.querySelector('canvas')) return "unexpected dependency or seeded graph";
                    const buttons = selector => [...document.querySelectorAll(selector)];
                    const labels = selector => buttons(selector).map(button => button.textContent.trim()).join('|');
                    const main = 'nav[aria-label="主导航"] button';
                    const records = 'nav[aria-label="记录视图"] button';
                    const memory = 'nav[aria-label="记忆视图"] button';
                    const heading = () => document.querySelector('main h1')?.textContent;
                    const click = async (selector, text) => {
                        const button = buttons(selector).find(item => item.textContent.trim() === text);
                        if (!button) return false;
                        button.click();
                        await new Promise(resolve => setTimeout(resolve, 0));
                        return true;
                    };
                    if (labels(main) !== '记忆|记录') return "expected two primary destinations";
                    if (!await click(main, '记录') || labels(records) !== '原文|摘要' || heading() !== '记录') return "records navigation";
                    if (!await click(records, '摘要') || heading() !== '会话摘要') return "summary navigation";
                    if (!await click(main, '记忆') || labels(memory) !== '重点|全部记忆|人物|图谱') return "memory navigation";
                    if (!await click(memory, '人物') || heading() !== '人物') return "people navigation with an empty library";
                    const settings = document.querySelector(".sidebar-foot .status-link");
                    if (!settings) return "settings entry missing";
                    settings.click();
                    await new Promise(resolve => setTimeout(resolve, 0));
                    if (!buttons("dialog[open] button").some(button => button.textContent.includes("检查更新"))) return "update settings missing";
                    return "ok";
                    """, arguments: [:], contentWorld: .page)
                try require(result as? String == "ok", "packaged WebKit onboarding: \(String(describing: result))")
                try FileManager.default.removeItem(at: root)
                print("PASS packaged WebKit starts empty, displays direct ChatGPT sign-in, and opens records, summaries and people")
                exit(0)
            } catch {
                try? FileManager.default.removeItem(at: root)
                fail(error.localizedDescription)
            }
        }
    }

    private static func require(_ condition: Bool, _ detail: String) throws {
        if !condition { throw StillError(detail) }
    }
}
