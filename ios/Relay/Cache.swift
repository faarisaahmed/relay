import Foundation
import SQLite3

/// The copy of chats kept on the phone, so the app opens instantly and works
/// offline. The Mac holds the full history; this can be thrown away any time.
///
/// `floor` marks, per chat, how far back the cached messages are known to be
/// complete. Anything older is fetched, because a reaction to an old message
/// can put a lone message in the cache with a gap after it.
final class Cache {
    private var db: OpaquePointer?
    private let q = DispatchQueue(label: "relay.cache", qos: .userInitiated)
    private let enc = JSONEncoder(), dec = JSONDecoder()
    private var statements: [String: OpaquePointer] = [:]
    private static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    struct Outgoing { var req: SendRequest; var file: String? }

    init(folder: URL) {
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let path = folder.appendingPathComponent("cache.db").path
        sqlite3_open_v2(path, &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX | SQLITE_OPEN_FILEPROTECTION_COMPLETEUNTILFIRSTUSERAUTHENTICATION, nil)
        sqlite3_exec(db, """
        PRAGMA journal_mode=WAL; PRAGMA secure_delete=ON; PRAGMA synchronous=NORMAL;
        CREATE TABLE IF NOT EXISTS meta(k TEXT PRIMARY KEY, v INTEGER) WITHOUT ROWID;
        CREATE TABLE IF NOT EXISTS chats(jid TEXT PRIMARY KEY, doc BLOB) WITHOUT ROWID;
        CREATE TABLE IF NOT EXISTS contacts(jid TEXT PRIMARY KEY, doc BLOB) WITHOUT ROWID;
        CREATE TABLE IF NOT EXISTS messages(chat TEXT, id TEXT, ts INTEGER, doc BLOB, PRIMARY KEY(chat, id));
        CREATE INDEX IF NOT EXISTS messages_ts ON messages(chat, ts);
        CREATE TABLE IF NOT EXISTS floors(chat TEXT PRIMARY KEY, ts INTEGER) WITHOUT ROWID;
        CREATE TABLE IF NOT EXISTS outbox(n INTEGER PRIMARY KEY, id TEXT UNIQUE, doc BLOB, file TEXT);
        """, nil, nil, nil)
    }

    private enum V { case t(String), i(Int64), d(Data), null }

    private func run(_ sql: String, _ args: [V] = [], _ row: ((OpaquePointer) -> Void)? = nil) {
        var st = statements[sql]
        if st == nil {
            guard sqlite3_prepare_v2(db, sql, -1, &st, nil) == SQLITE_OK else { return }
            statements[sql] = st
        }
        guard let st else { return }
        defer { sqlite3_reset(st); sqlite3_clear_bindings(st) }
        for (i, a) in args.enumerated() {
            let n = Int32(i + 1)
            switch a {
            case .t(let s): sqlite3_bind_text(st, n, s, -1, Self.transient)
            case .i(let v): sqlite3_bind_int64(st, n, v)
            case .d(let d): _ = d.withUnsafeBytes { sqlite3_bind_blob(st, n, $0.baseAddress, Int32(d.count), Self.transient) }
            case .null: sqlite3_bind_null(st, n)
            }
        }
        while sqlite3_step(st) == SQLITE_ROW { row?(st) }
    }

    private func doc<T: Decodable>(_ st: OpaquePointer, _ col: Int32) -> T? {
        guard let p = sqlite3_column_blob(st, col) else { return nil }
        return try? dec.decode(T.self, from: Data(bytes: p, count: Int(sqlite3_column_bytes(st, col))))
    }

    private func txn(_ f: () -> Void) {
        sqlite3_exec(db, "BEGIN IMMEDIATE", nil, nil, nil)
        f()
        sqlite3_exec(db, "COMMIT", nil, nil, nil)
    }

    private func put(_ m: Message) {
        guard let d = try? enc.encode(m) else { return }
        run("INSERT OR REPLACE INTO messages(chat,id,ts,doc) VALUES(?,?,?,?)", [.t(m.chat), .t(m.id), .i(m.ts), .d(d)])
    }

    struct Snapshot { var chats: [Chat] = [], contacts: [Contact] = [], seq: Int64 = 0, epoch: Int64 = 0 }

    func load() -> Snapshot {
        q.sync {
            var s = Snapshot()
            run("SELECT doc FROM chats") { if let c: Chat = self.doc($0, 0) { s.chats.append(c) } }
            run("SELECT doc FROM contacts") { if let c: Contact = self.doc($0, 0) { s.contacts.append(c) } }
            run("SELECT v FROM meta WHERE k='seq'") { s.seq = sqlite3_column_int64($0, 0) }
            run("SELECT v FROM meta WHERE k='epoch'") { s.epoch = sqlite3_column_int64($0, 0) }
            return s
        }
    }

    /// Saves a set of changes together with the position they bring us to.
    func apply(_ d: Delta) {
        q.async { [self] in
            txn {
                if d.reset ?? false {
                    for t in ["chats", "contacts", "messages", "floors"] { run("DELETE FROM \(t)") }
                }
                for r in d.removed ?? [] {
                    if let id = r.id {
                        run("DELETE FROM messages WHERE chat=? AND id=?", [.t(r.chat), .t(id)])
                    } else {
                        run("DELETE FROM messages WHERE chat=?", [.t(r.chat)])
                        run("DELETE FROM floors WHERE chat=?", [.t(r.chat)])
                        run("DELETE FROM chats WHERE jid=?", [.t(r.chat)])
                        for t in ["messages", "floors"] { run("DELETE FROM \(t) WHERE chat>? AND chat<?", [.t(r.chat + "/"), .t(r.chat + "0")]) } // replies
                    }
                }
                for c in d.chats ?? [] { if let b = try? enc.encode(c) { run("INSERT OR REPLACE INTO chats(jid,doc) VALUES(?,?)", [.t(c.jid), .d(b)]) } }
                for c in d.contacts ?? [] { if let b = try? enc.encode(c) { run("INSERT OR REPLACE INTO contacts(jid,doc) VALUES(?,?)", [.t(c.jid), .d(b)]) } }
                for m in d.messages ?? [] { put(m) }
                run("INSERT OR REPLACE INTO meta(k,v) VALUES('seq',?),('epoch',?)", [.i(d.seq), .i(d.epoch)])
            }
        }
    }

    /// Messages older than `before`, newest first, but only from the part of
    /// the chat known to be complete. `nil` means the Mac must be asked.
    func page(_ chat: String, before: Int64, count: Int) async -> [Message]? {
        await withCheckedContinuation { k in q.async { [self] in k.resume(returning: read(chat, before, count)) } }
    }

    /// The newest messages right away, so a chat has its words before it slides in.
    func first(_ chat: String, count: Int) -> [Message]? { q.sync { read(chat, .max, count) } }

    private func read(_ chat: String, _ before: Int64, _ count: Int) -> [Message]? {
        var floor: Int64?
        run("SELECT ts FROM floors WHERE chat=?", [.t(chat)]) { floor = sqlite3_column_int64($0, 0) }
        guard let floor else { return nil }
        var out: [Message] = []
        run("SELECT doc FROM messages WHERE chat=? AND ts<? AND ts>=? ORDER BY ts DESC LIMIT ?", [.t(chat), .i(before), .i(floor), .i(Int64(count))]) {
            if let m: Message = self.doc($0, 0) { out.append(m) }
        }
        return out
    }

    /// Stores a page from the Mac that joins on to what is already complete.
    func store(_ chat: String, _ page: [Message], floor: Int64) {
        q.async { [self] in
            txn {
                for m in page { put(m) }
                run("INSERT INTO floors(chat,ts) VALUES(?,?) ON CONFLICT(chat) DO UPDATE SET ts=min(ts,excluded.ts)", [.t(chat), .i(floor)])
            }
        }
    }

    func save(_ m: Message) { q.async { self.put(m) } }
    func forgetFloor(_ chat: String) { q.async { self.run("DELETE FROM floors WHERE chat=?", [.t(chat)]) } }
    func remove(_ chat: String, _ id: String) { q.async { self.run("DELETE FROM messages WHERE chat=? AND id=?", [.t(chat), .t(id)]) } }

    func queue(_ o: Outgoing) {
        q.async { [self] in
            guard let d = try? enc.encode(o.req) else { return }
            run("INSERT OR REPLACE INTO outbox(id,doc,file) VALUES(?,?,?)", [.t(o.req.id), .d(d), o.file.map { .t($0) } ?? .null])
        }
    }

    func unqueue(_ id: String) { q.async { self.run("DELETE FROM outbox WHERE id=?", [.t(id)]) } }

    func holds(_ id: String) -> Bool {
        q.sync { var n = false; run("SELECT 1 FROM outbox WHERE id=?", [.t(id)]) { _ in n = true }; return n }
    }

    func queued() -> [Outgoing] {
        q.sync {
            var out: [Outgoing] = []
            run("SELECT doc,file FROM outbox ORDER BY n") {
                if let r: SendRequest = self.doc($0, 0) { out.append(Outgoing(req: r, file: sqlite3_column_text($0, 1).map { String(cString: $0) })) }
            }
            return out
        }
    }

    func wipe() {
        q.sync {
            txn { for t in ["meta", "chats", "contacts", "messages", "floors", "outbox"] { run("DELETE FROM \(t)") } }
        }
    }

    func flush() { q.sync {} }
}
