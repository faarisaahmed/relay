import SwiftUI

/// One line in a chat: a message, a date, or the "unread" marker.
struct Row: Equatable, Identifiable {
    enum Kind: Equatable { case message(Message), day(String), unread(Int) }
    var id: String
    var kind: Kind
    var first = true // first and last of a run by the same person
    var last = true
    var sender: String? // set when the name should be shown
    var group = false
    var names = 0 // changes when contact names do, to redraw

    var message: Message? { if case .message(let m) = kind { return m }; return nil }
}

/// The messages of an open chat, newest first.
@MainActor
final class ChatModel: ObservableObject {
    let jid: String
    let app: AppModel
    @Published private(set) var rows: [Row] = []
    @Published private(set) var loaded = false
    @Published private(set) var loadingOlder = false
    @Published private(set) var note: String? // why there is nothing further back
    @Published var reply: Message?
    @Published var editing: Message?
    @Published var jump: Jump?
    @Published private(set) var missed = 0 // arrived while scrolled up
    struct Jump: Equatable { var id: String; var flash: Bool; var n = UUID() }

    private(set) var messages: [Message] = []
    private var index: [String: Int] = [:]
    private var atStart = false
    private var askedPhone = false
    private var marker: (after: Int64, count: Int)?
    var visible = false { didSet { if visible { app.watch(self); connected(); seen() } } }
    var atBottom = true { didSet { if atBottom && missed > 0 { missed = 0 } } }

    init(_ jid: String, _ app: AppModel) {
        self.jid = jid
        self.app = app
        if let c = app.chats[jid], c.unreadCount > 0 { marker = (c.readTs ?? 0, c.unreadCount) }
        app.watch(self)
        Task { await open() }
    }

    private func open() async {
        if let p = await app.cache.page(jid, before: .max, count: 60), !p.isEmpty {
            merge(p)
            loaded = true
        } else if let p = await app.fetchPage(jid, before: 0) {
            merge(p)
            loaded = true
        }
        if let j = app.jumpTo { app.jumpTo = nil; go(to: j) } else if let k = marker, let first = rows.last(where: { $0.message.map { $0.ts > k.after && !$0.mine } ?? false }), k.count > 8 {
            jump = Jump(id: first.id, flash: false)
        }
        seen()
    }

    func reload() {
        messages = []; index = [:]; atStart = false; askedPhone = false; loaded = false
        Task { await open() }
    }

    func connected() {
        if !loaded { Task { await open() } }
        if app.chats[jid]?.isChannel ?? false { let j = jid; Task { try? await app.api?.act("channel/open", ["chat": .s(j)]) } } else if !jid.hasSuffix("@g.us") { app.signal("watch", jid) }
    }

    private func merge(_ list: [Message]) {
        for m in list {
            if let i = index[m.id] {
                if m.seq >= messages[i].seq { messages[i] = m }
            } else {
                index[m.id] = messages.count
                messages.append(m)
            }
        }
        sort()
        build()
    }

    private func sort() {
        messages.sort { $0.ts > $1.ts }
        index = Dictionary(uniqueKeysWithValues: messages.enumerated().map { ($1.id, $0) })
    }

    /// Applies live changes that concern this chat.
    func changed(_ list: [Message], removed: [Removed], force: Bool = false) {
        var touched = false
        for r in removed where r.chat == jid {
            touched = true
            if let id = r.id { messages.removeAll { $0.id == id } } else { messages = [] }
        }
        if touched { sort() }
        var fresh = 0
        for m in list where m.chat == jid {
            if let i = index[m.id] {
                guard force || m.seq >= messages[i].seq, messages[i] != m else { continue }
                messages[i] = m
            } else {
                guard loaded || m.mine, messages.last.map({ m.ts >= $0.ts }) ?? true || atStart else { continue }
                index[m.id] = messages.count
                messages.append(m)
                if !m.mine && m.kind != "system" { fresh += 1 }
                if m.mine { marker = nil }
            }
            touched = true
        }
        guard touched else { return }
        sort()
        build()
        if fresh > 0 {
            if !atBottom { missed += fresh }
            seen()
        }
    }

    func markFailed(_ id: String) {
        guard let i = index[id] else { return }
        messages[i].status = Status.failed
        build()
    }

    /// Everything on screen counts as read once the chat is actually showing.
    func seen() {
        guard visible, loaded, UIApplication.shared.applicationState == .active else { return }
        app.markRead(jid)
    }

    func loadOlder() {
        guard loaded, !loadingOlder, !atStart, let last = messages.last else { return }
        loadingOlder = true
        Task {
            defer { loadingOlder = false }
            if let p = await app.cache.page(jid, before: last.ts, count: 80), !p.isEmpty { return merge(p) }
            guard let p = await app.fetchPage(jid, before: last.ts, count: 80) else { return }
            if !p.isEmpty { return merge(p) }
            // The Mac has nothing older, but the phone might.
            guard !askedPhone, let api = app.api else { atStart = true; return }
            askedPhone = true
            do {
                try await api.act("older", ["chat": .s(jid)])
                if let p = await app.fetchPage(jid, before: last.ts, count: 80), !p.isEmpty { askedPhone = false; merge(p) } else { atStart = true }
            } catch {
                atStart = true
                note = "Older messages are on your phone. " + error.localizedDescription
            }
        }
    }

    /// Shows a message, loading back to it if it's far up.
    func go(to id: String) {
        if index[id] != nil { jump = Jump(id: id, flash: true); return }
        guard let api = app.api else { return }
        Task {
            do {
                let p: [Message] = try await api.get("messages", ["chat": jid, "from": id])
                app.cache.store(jid, p, floor: p.last?.ts ?? 0)
                merge(p)
                jump = Jump(id: id, flash: true)
            } catch { app.toast = error.localizedDescription }
        }
    }

    func message(_ id: String) -> Message? { index[id].map { messages[$0] } }

    func namesChanged() { build() }

    private func build() {
        let group = jid.hasSuffix("@g.us"), cal = Calendar.current, v = app.namesVersion
        var out: [Row] = []
        out.reserveCapacity(messages.count + 20)
        for (i, m) in messages.enumerated() {
            let newer = i > 0 ? messages[i - 1] : nil, older = i + 1 < messages.count ? messages[i + 1] : nil
            func joins(_ o: Message?) -> Bool {
                guard let o else { return false }
                return o.sender == m.sender && o.kind != "system" && m.kind != "system" && abs(o.ts - m.ts) < 300_000 && cal.isDate(o.date, inSameDayAs: m.date)
            }
            let first = !joins(older)
            out.append(Row(id: m.id, kind: .message(m), first: first, last: !joins(newer), sender: group && first && !m.mine && m.kind != "system" ? app.name(m.sender) : nil, group: group, names: group || m.mentions != nil ? v : 0))
            if let k = marker, !m.mine, m.ts > k.after, older.map({ $0.ts <= k.after }) ?? true { out.append(Row(id: "unread", kind: .unread(k.count))) }
            if older.map({ !cal.isDate($0.date, inSameDayAs: m.date) }) ?? true {
                let day = cal.startOfDay(for: m.date)
                out.append(Row(id: "day-\(Int(day.timeIntervalSince1970))", kind: .day(Clock.day(m.date))))
            }
        }
        rows = out
    }

    // MARK: actions

    func react(_ m: Message, _ emoji: String) {
        let mine = m.reactions?.first { $0.sender == app.me }?.emoji, next = mine == emoji ? "" : emoji
        if let i = index[m.id] { // show it now; the Mac confirms in a moment
            var r = (messages[i].reactions ?? []).filter { $0.sender != app.me }
            if !next.isEmpty { r.append(Reaction(emoji: next, sender: app.me)) }
            messages[i].reactions = r
            if messages[i].post != nil {
                var c = messages[i].counts ?? [:]
                if let mine { c[mine] = (c[mine] ?? 1) > 1 ? c[mine]! - 1 : nil }
                if !next.isEmpty { c[next, default: 0] += 1 }
                messages[i].counts = c
            }
            build()
        }
        act("react", m, ["emoji": .s(next)])
    }

    func vote(_ m: Message, _ option: String) {
        guard let p = m.poll else { return }
        var picked = Set(p.options.filter { $0.voters?.contains(app.me) ?? false }.map(\.name))
        if picked.contains(option) { picked.remove(option) } else { picked = p.multi ?? false ? picked.union([option]) : [option] }
        if let i = index[m.id] {
            for j in p.options.indices {
                var v = (p.options[j].voters ?? []).filter { $0 != app.me }
                if picked.contains(p.options[j].name) { v.append(app.me) }
                messages[i].poll?.options[j].voters = v
            }
            build()
        }
        act("vote", m, ["options": .a(p.options.map(\.name).filter(picked.contains))])
    }

    func star(_ m: Message) { act("star", m, ["on": .b(!m.isStarred)]) }

    func delete(_ m: Message, everyone: Bool) {
        if m.status == Status.failed && m.mine { return app.discard(m) }
        act("delete", m, ["everyone": .b(everyone)])
    }

    /// Runs an action on a message; if it fails, puts back what the Mac has.
    private func act(_ path: String, _ m: Message, _ extra: [String: JSON]) {
        guard let api = app.api else { return }
        Task {
            do {
                try await api.act(path, extra.merging(["chat": .s(m.chat), "id": .s(m.id)]) { a, _ in a })
            } catch {
                app.toast = error.localizedDescription
                changed([m], removed: [], force: true)
            }
        }
    }
}
