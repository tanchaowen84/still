import Foundation
import CryptoKit
import OSLog
import CStillCipher
import Darwin

private let copyText = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

/// A single SQLCipher connection. Bound values never appear in a database error.
private final class CipherDB {
    let db: OpaquePointer

    init(_ url: URL, key: SymmetricKey, readOnly: Bool = false) throws {
        var opened: OpaquePointer?
        let mode = readOnly ? SQLITE_OPEN_READONLY : SQLITE_OPEN_CREATE | SQLITE_OPEN_READWRITE
        let code = sqlite3_open_v2(url.path, &opened, mode | SQLITE_OPEN_FULLMUTEX, nil)
        guard code == SQLITE_OK, let opened else {
            sqlite3_close(opened)
            throw StillError("无法打开加密数据库（\(code)）。")
        }
        db = opened
        let rc = key.withUnsafeBytes { sqlite3_key(opened, $0.baseAddress, Int32($0.count)) }
        guard rc == SQLITE_OK else { throw StillError("无法解锁数据库。") }
        sqlite3_busy_timeout(opened, 4000)
        try exec("PRAGMA temp_store=MEMORY")
        try exec("PRAGMA secure_delete=ON")
        try exec("PRAGMA synchronous=FULL")
    }
    deinit { sqlite3_close(db) }

    func query<T>(_ sql: String, _ args: [String] = [], _ read: (OpaquePointer) throws -> T) throws -> [T] {
        var raw: OpaquePointer?
        var rc = sqlite3_prepare_v2(db,sql,-1,&raw,nil)
        guard rc == SQLITE_OK, let stmt = raw else { throw StillError("无法读取资料表（\(rc)）。") }
        defer { sqlite3_finalize(stmt) }
        for (offset, value) in args.enumerated() {
            rc = value.utf8CString.withUnsafeBufferPointer {
                sqlite3_bind_text(stmt,Int32(offset+1),$0.baseAddress,Int32($0.count-1),copyText)
            }
            guard rc == SQLITE_OK else { throw StillError("无法绑定查询参数（\(rc)）。") }
        }
        var rows: [T] = []
        while true {
            rc = sqlite3_step(stmt)
            if rc == SQLITE_DONE { return rows }
            guard rc == SQLITE_ROW else { throw StillError("数据库操作失败（\(rc)）。") }
            rows.append(try read(stmt))
        }
    }
    func exec(_ sql: String, _ args: [String] = []) throws { _ = try query(sql,args) { _ in () } }
    func strings(_ sql: String, _ args: [String] = []) throws -> [String] {
        try query(sql,args) { Self.string($0,0) }
    }
    static func string(_ stmt: OpaquePointer, _ column: Int32) -> String {
        guard let ptr = sqlite3_column_text(stmt,column) else { return "" }
        return String(decoding:UnsafeBufferPointer(start:ptr,count:Int(sqlite3_column_bytes(stmt,column))),as:UTF8.self)
    }
    func transaction<T>(write:Bool = true, _ job: () throws -> T) throws -> T {
        try exec(write ? "BEGIN IMMEDIATE":"BEGIN")
        do { let result = try job(); try exec("COMMIT"); return result }
        catch { try? exec("ROLLBACK"); throw error }
    }
}

final class RowStore {
    private let sql: CipherDB
    private let rollback: URL
    private(set) var revision = 0
    private(set) var backupWarning: String?
    private var rooms: [MemoryArea:[String:Int]] = [:]
    private var recordsByRoom: [String:Int] = [:]
    private var recordCount = 0

    private func indexRoom(_ row:Source,pos:Int,areas:[String:MemoryArea]) {
        guard !WeChatConversation.isOfficial(row.conversation) else { return }
        let area = areas[row.conversation] ?? MemoryArea.automatic(for:row)
        rooms[area,default:[:]][row.conversation] = pos
        recordsByRoom[row.conversation,default:0] += 1
        recordCount += 1
    }
    private func indexRooms(_ state:LibraryData) {
        rooms = [:]; recordsByRoom = [:]; recordCount = 0
        let areas = state.conversationAreas ?? [:]
        for (pos,row) in state.sources.enumerated() { indexRoom(row,pos:pos,areas:areas) }
    }
    private static func json<T: Encodable>(_ value:T) throws -> String {
        String(decoding:try JSONEncoder().encode(value),as:UTF8.self)
    }
    private static func decode<T: Decodable>(_ text:String, _:T.Type) throws -> T {
        try JSONDecoder().decode(T.self,from:Data(text.utf8))
    }

    static func open(legacy: URL, key: SymmetricKey) throws -> (RowStore,LibraryData) {
        let fm = FileManager.default
        let dest = legacy.deletingPathExtension().appendingPathExtension("sqlite3")
        let backup = legacy.appendingPathExtension("rollback")
        let lock = Darwin.open(dest.appendingPathExtension("lock").path, O_CREAT | O_RDWR, 0o600)
        guard lock >= 0 else { throw StillError("无法锁定资料库。") }
        defer { close(lock) }
        guard flock(lock,LOCK_EX) == 0 else { throw StillError("无法锁定资料库。") }
        let stage = dest.appendingPathExtension("migrating")
        if !fm.fileExists(atPath:dest.path) {
            guard !fm.fileExists(atPath:backup.path) else { throw StillError("找不到升级后的资料库。旧版加密备份仍在。") }
            let old: LibraryData
            if fm.fileExists(atPath:legacy.path) {
                let box = try AES.GCM.SealedBox(combined:Data(contentsOf:legacy))
                old = try JSONDecoder().decode(LibraryData.self,from:AES.GCM.open(box,using:key))
            } else { old = LibraryData() }
            guard Set(old.sources.map(\.id)).count == old.sources.count,
                  Set(old.entries.map(\.id)).count == old.entries.count,
                  Set(old.reviews.map(\.id)).count == old.reviews.count else {
                throw StillError("旧资料库有重复记录标识，原文件已保留。")
            }
            for suffix in ["","-journal","-wal","-shm"] {
                let url = URL(fileURLWithPath:stage.path+suffix)
                if fm.fileExists(atPath:url.path) { try fm.removeItem(at:url) }
            }
            do {
                let staging = try RowStore(url:stage,key:key,backup:backup)
                try staging.create()
                try staging.save(from:LibraryData(),to:old,initial:true)
            }
            do {
                let check = try RowStore(url:stage,key:key,backup:backup)
                let loaded = try check.load()
                guard loaded == old, try check.sql.strings("PRAGMA integrity_check") == ["ok"],
                      try check.sql.strings("PRAGMA cipher_integrity_check").isEmpty else {
                    throw StillError("迁移校验失败，原资料库已保留。")
                }
            }
            try fm.moveItem(at:stage,to:dest)
            Logger(subsystem:"ai.still.context",category:"storage").notice("Verified encrypted row store: records=\(old.sources.count,privacy:.public) entries=\(old.entries.count,privacy:.public) profiles=\(old.personNotes?.count ?? 0,privacy:.public) reviews=\(old.reviews.count,privacy:.public)")

        }
        let store = try RowStore(url:dest,key:key,backup:backup)
        let state = try store.load()
        if fm.fileExists(atPath:legacy.path) { try fm.moveItem(at:legacy,to:backup) }
        store.retryBackupCleanup()
        try store.sql.exec("PRAGMA journal_mode=WAL")
        return (store,state)
    }
    static func inspect(_ url: URL, key: SymmetricKey) throws -> LibraryData {
        try readOnly(url,key:key).1
    }
    static func readOnly(_ url:URL,key:SymmetricKey) throws -> (RowStore,LibraryData) {
        let store = try RowStore(url:url,key:key,backup:url,readOnly:true)
        return (store,try store.load())
    }
    private init(url: URL, key: SymmetricKey, backup: URL, readOnly: Bool = false) throws {
        sql = try CipherDB(url,key:key,readOnly:readOnly)
        rollback = backup
    }
    private func create() throws {
        try sql.transaction {
            try sql.exec("CREATE TABLE maintenance (task TEXT PRIMARY KEY)")
            try sql.exec("CREATE TABLE meta (id INTEGER PRIMARY KEY CHECK(id=1), rev INTEGER NOT NULL, data TEXT NOT NULL)")
            try sql.exec("CREATE TABLE items (kind TEXT, id TEXT, pos INTEGER NOT NULL, data TEXT NOT NULL, PRIMARY KEY(kind,id)) WITHOUT ROWID")
            try sql.exec("CREATE TABLE sources (id TEXT NOT NULL UNIQUE, pos INTEGER NOT NULL, chat TEXT NOT NULL, area TEXT NOT NULL, visible INTEGER NOT NULL, data TEXT NOT NULL)")
            try sql.exec("CREATE INDEX sources_recent ON sources(visible,pos DESC)")
            try sql.exec("CREATE INDEX sources_chat ON sources(visible,chat,pos DESC)")
            try sql.exec("CREATE INDEX sources_area ON sources(visible,area,pos DESC)")
            try sql.exec("CREATE VIRTUAL TABLE search USING fts5(body, tokenize='trigram')")
            try sql.exec("PRAGMA user_version=1")
        }
    }
    func load() throws -> LibraryData {
        guard try sql.strings("PRAGMA user_version") == ["1"] else { throw StillError("无法读取此版本的 Still 数据库。") }
        return try sql.transaction(write:false) {
            guard let (rev,header) = try sql.query("SELECT rev,data FROM meta WHERE id=1",[],{ (Int(sqlite3_column_int64($0,0)),CipherDB.string($0,1)) }).first else { throw StillError("资料库缺少版本记录。") }
            var state = try Self.decode(header,LibraryData.self)
            state.sources = try sql.strings("SELECT data FROM sources ORDER BY pos").map { try Self.decode($0,Source.self) }
            let items = try sql.query("SELECT kind,id,data FROM items ORDER BY kind,pos") { (CipherDB.string($0,0),CipherDB.string($0,1),CipherDB.string($0,2)) }
            for (kind,id,text) in items {
                switch kind {
                case "ocrHold": state.ocrHold?.append(try Self.decode(text,Source.self))
                case "relation": state.relationFacts?.append(try Self.decode(text,RelationFact.self))
                case "scanned": state.relationExamined?.insert(id)
                case "entry": state.entries.append(try Self.decode(text,Entry.self))
                case "review": state.reviews.append(try Self.decode(text,Review.self))
                case "person": state.personNotes?[id] = try Self.decode(text,PersonNotes.self)
                case "processed": state.processed.insert(id)
                case "forgotten": state.forgotten.insert(id)
                case "skip": state.skippedPossibilities?.insert(id)
                case "replay": state.historyReplayIDs?.insert(id)
                default: throw StillError("资料库包含未知记录类型。")
                }
            }
            revision = rev
            indexRooms(state)
            return state
        }
    }
    private func retryBackupCleanup() {
        do { try finishBackupCleanup() }
        catch { backupWarning = "修改已保存。旧版加密备份仍待清理，请检查文件权限后重新打开 Still。" }
    }
    private func finishBackupCleanup() throws {
        try sql.transaction {
            guard try !sql.strings("SELECT task FROM maintenance WHERE task='purge-legacy'").isEmpty else { return }
            if FileManager.default.fileExists(atPath:rollback.path) { try FileManager.default.removeItem(at:rollback) }
            try sql.exec("DELETE FROM maintenance WHERE task='purge-legacy'")
        }
        backupWarning = nil
    }

    private func expectCurrent() throws {
        guard try sql.strings("SELECT rev FROM meta WHERE id=1") == [String(revision)] else { throw StillError("资料库已被其他实例更新，请重新打开 Still。") }
    }
    private func item(_ kind:String,_ id:String,_ pos:Int,_ value:String) throws {
        try sql.exec("INSERT OR REPLACE INTO items VALUES(?,?,?,?)",[kind,id,String(pos),value])
    }
    private func sync<T: Equatable & Encodable>(_ kind:String,_ old:[T],_ new:[T],id:KeyPath<T,String>) throws {
        if old == new { return }
        let previous = Dictionary(uniqueKeysWithValues:old.enumerated().map { ($0.element[keyPath:id],$0.offset) })
        let ids = Set(new.map { $0[keyPath:id] })
        for gone in previous.keys where !ids.contains(gone) { try sql.exec("DELETE FROM items WHERE kind=? AND id=?",[kind,gone]) }
        for (pos,row) in new.enumerated() {
            let key = row[keyPath:id]
            if previous[key] != pos || old[pos] != row { try item(kind,key,pos,Self.json(row)) }
        }
    }
    private func syncSet(_ kind:String,_ old:Set<String>,_ new:Set<String>) throws {
        for id in old.subtracting(new) { try sql.exec("DELETE FROM items WHERE kind=? AND id=?",[kind,id]) }
        for id in new.subtracting(old) { try item(kind,id,0,"") }
    }
    private static func fold(_ text:String) -> String {
        text.folding(options:[.caseInsensitive,.diacriticInsensitive],locale:Locale(identifier:"en_US_POSIX")).precomposedStringWithCanonicalMapping
    }
    private func writeSource(_ row:Source, pos:Int, area:MemoryArea) throws {
        try sql.exec("INSERT INTO sources VALUES(?,?,?,?,?,?) ON CONFLICT(id) DO UPDATE SET pos=excluded.pos,chat=excluded.chat,area=excluded.area,visible=excluded.visible,data=excluded.data",
                     [row.id,String(pos),row.conversation,area.rawValue,WeChatConversation.isOfficial(row.conversation) ? "0":"1",try Self.json(row)])
        try sql.exec("INSERT OR REPLACE INTO search(rowid,body) SELECT rowid,? FROM sources WHERE id=?",
                     [Self.fold([row.conversation,row.sender,row.text].joined(separator:"\n")),row.id])
    }
    /// Capture appends do not visit or serialize the previous history.
    func append(_ fresh:[Source],start:Int,areas:[String:MemoryArea]) throws {
        try sql.transaction {
            try expectCurrent()
            for (offset,row) in fresh.enumerated() { try writeSource(row,pos:start+offset,area:areas[row.conversation] ?? MemoryArea.automatic(for:row)) }
            try sql.exec("UPDATE meta SET rev=rev+1 WHERE id=1")
        }
        revision += 1
        for (i,row) in fresh.enumerated() { indexRoom(row,pos:start+i,areas:areas) }
    }
    func save(from old:LibraryData,to next:LibraryData,initial:Bool = false,purgeBackup:Bool = false) throws {
        var header = next
        header.sources = []; header.entries = []; header.reviews = []; header.processed = []; header.forgotten = []
        header.ocrHold = next.ocrHold.map { _ in [] }
        header.relationFacts = next.relationFacts.map { _ in [] }
        header.relationExamined = next.relationExamined.map { _ in [] }
        header.personNotes = next.personNotes.map { _ in [:] }
        header.skippedPossibilities = next.skippedPossibilities.map { _ in [] }
        header.historyReplayIDs = next.historyReplayIDs.map { _ in [] }
        try sql.transaction {
            if !initial { try expectCurrent() }
            if purgeBackup { try sql.exec("INSERT OR IGNORE INTO maintenance VALUES('purge-legacy')") }
            if old.sources != next.sources || old.conversationAreas != next.conversationAreas {
                let previous = Dictionary(uniqueKeysWithValues:old.sources.enumerated().map { ($0.element.id,$0.offset) })
                let kept = Set(next.sources.map(\.id))
                for id in previous.keys where !kept.contains(id) {
                    try sql.exec("DELETE FROM search WHERE rowid=(SELECT rowid FROM sources WHERE id=?)",[id])
                    try sql.exec("DELETE FROM sources WHERE id=?",[id])
                }
                for (pos,row) in next.sources.enumerated() {
                    if previous[row.id] != pos || row != old.sources[pos] || old.conversationAreas?[row.conversation] != next.conversationAreas?[row.conversation] {
                        try writeSource(row,pos:pos,area:next.conversationAreas?[row.conversation] ?? MemoryArea.automatic(for:row))
                    }
                }
            }
            try syncSet("scanned",old.relationExamined ?? [],next.relationExamined ?? [])
            try sync("ocrHold",old.ocrHold ?? [],next.ocrHold ?? [],id:\.id)
            try sync("relation",old.relationFacts ?? [],next.relationFacts ?? [],id:\.id)
            try sync("entry",old.entries,next.entries,id:\.id)
            try sync("review",old.reviews,next.reviews,id:\.id)
            let before = old.personNotes ?? [:], after = next.personNotes ?? [:]
            for key in before.keys where after[key] == nil { try sql.exec("DELETE FROM items WHERE kind='person' AND id=?",[key]) }
            for (key,value) in after where before[key] != value { try item("person",key,0,Self.json(value)) }
            try syncSet("processed",old.processed,next.processed)
            try syncSet("forgotten",old.forgotten,next.forgotten)
            try syncSet("skip",old.skippedPossibilities ?? [],next.skippedPossibilities ?? [])
            try syncSet("replay",old.historyReplayIDs ?? [],next.historyReplayIDs ?? [])
            try sql.exec("INSERT OR REPLACE INTO meta VALUES(1,?,?)",[String(revision+1),try Self.json(header)])
        }
        revision += 1
        if old.sources != next.sources || old.conversationAreas != next.conversationAreas { indexRooms(next) }
        if purgeBackup || backupWarning != nil {
            retryBackupCleanup()
        }
    }

    func history(query:String, chat:String?, before:String?, area:MemoryArea?,hidden:Set<String>) throws -> HistoryPage {
        try sql.transaction(write:false) {
            try expectCurrent()
            return try readHistory(query:query,chat:chat,before:before,area:area,hidden:hidden)
        }
    }
    private func readHistory(query:String, chat:String?, before:String?, area:MemoryArea?,hidden:Set<String>) throws -> HistoryPage {
        var clauses = ["s.visible=1"], args: [String] = []
        if !hidden.isEmpty {
            clauses.append("s.chat NOT IN (SELECT value FROM json_each(?))")
            args.append(try Self.json(hidden))
        }
        let scope = area.map { ["s.area=?", $0.rawValue] }
        if let scope { clauses.append(scope[0]); args.append(scope[1]) }
        let recent: [String:Int]
        if let area { recent = rooms[area] ?? [:] }
        else { recent = rooms.values.reduce(into:[:]) { $0.merge($1,uniquingKeysWith:max) } }
        let chats = recent.filter { !hidden.contains($0.key) }.sorted { $0.value > $1.value }.map(\.key)
        if let chat { clauses.append("s.chat=?"); args.append(chat) }
        if let before {
            guard let pos = try sql.strings("SELECT pos FROM sources WHERE id=?",[before]).first else { throw StillError("记录已更新，请刷新后再查看。") }
            clauses.append("s.pos < CAST(? AS INTEGER)"); args.append(pos)
        }
        let term = Self.fold(query.trimmingCharacters(in:.whitespacesAndNewlines))
        var from = "sources s"
        if !term.isEmpty {
            from = "sources s JOIN search ON search.rowid=s.rowid"
            if term.unicodeScalars.count >= 3 {
                from = "search CROSS JOIN sources s ON s.rowid=search.rowid"
                clauses.append("search MATCH ?"); args.append("\"" + term.replacingOccurrences(of:"\"",with:"\"\"") + "\"")
            } else { clauses.append("instr(search.body,?)>0"); args.append(term) }
        }
        let rows = try sql.strings("SELECT s.data FROM \(from) WHERE \(clauses.joined(separator:" AND ")) ORDER BY s.pos DESC LIMIT 51",args).map { try Self.decode($0,Source.self) }
        let records = Array(rows.prefix(50))
        return HistoryPage(records:records,conversations:chats,next:rows.count > 50 ? records.last?.id:nil,totalCount:recordCount - hidden.reduce(0) { $0 + (recordsByRoom[$1] ?? 0) })
    }
}
