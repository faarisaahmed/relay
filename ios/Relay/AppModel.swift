import Combine
import SwiftUI
import UserNotifications

/// Everything the app knows, kept in step with the Mac over one socket.
@MainActor
final class AppModel: ObservableObject {
    static let shared = AppModel()

    enum Connection { case offline, connecting, online }
    struct Typing: Equatable { var sender: String; var audio: Bool; var until: Date }
    struct Presence: Equatable { var online: Bool; var lastSeen: Date? }

    @Published private(set) var paired = false
    @Published private(set) var connection = Connection.connecting
    @Published private(set) var state: ServerState?
    @Published private(set) var list: [Chat] = []       // main list, pinned first
    @Published private(set) var archived: [Chat] = []
    @Published private(set) var channels: [Chat] = []
    @Published private(set) var hidden: [Chat] = [] // locked chats
    @Published var composing = false // choosing who to write to
    @Published private(set) var communities: [Chat] = []
    @Published private(set) var laterVersion = 0 // changes when a scheduled message does
    @Published private(set) var groupVersion = 0 // changes when a group does
    @Published private(set) var statusVersion = 0 // changes when a status does
    @Published private(set) var typing: [String: Typing] = [:]
    @Published private(set) var presence: [String: Presence] = [:]
    @Published private(set) var uploads: [String: Double] = [:]
    @Published private(set) var namesVersion = 0
    @Published var path: [Route] = []
    @Published var updates: [Route] = [] // the same, for the Updates tab
    @Published var places: [Route] = [] // and for Communities
    @Published var tab = 0
    @Published var toast: String?
    @Published var invitation: InviteRef?
    @Published var joining: String? // a call link someone sent
    var speakIn: String? // start recording when this chat opens
    @Published var recents: [Route] = [] // the Calls tab
    @Published var extra: [Int: [Route]] = [:] // Catch up and Starred, when they have tabs
    @Published var shared: ChatView.Doc? // a file opened from another app
    var carry: Message? // quoted when the next chat opens, for private replies
    var jumpTo: String? // message to show when the next chat opens

    private(set) var chats: [String: Chat] = [:]
    private(set) var contacts: [String: Contact] = [:]
    private(set) var api: API?
    let cache: Cache
    let files: Files
    private(set) var seq: Int64 = 0
    var fresh: Bool { seq == 0 } // nothing has ever been loaded
    private(set) var epoch: Int64 = 0
    private var synced = false
    private var loop: Task<Void, Never>?
    private var socket: URLSessionWebSocketTask?
    private var lanes: [String: Task<Void, Never>] = [:]
    private var sending: Set<String> = []
    private var open: [ObjectIdentifier: Weak] = [:]
    private struct Weak { weak var chat: ChatModel? }

    var me: String { state?.me ?? "" }
    var isLinked: Bool { state?.wa != "unlinked" }

    init() {
        let root = Self.root
        cache = Cache(folder: root)
        var keep = root, v = URLResourceValues()
        v.isExcludedFromBackup = true // the Mac has everything; backups may not be encrypted
        try? keep.setResourceValues(v)
        files = Files(folder: root)
        if let d = UserDefaults.standard.data(forKey: "state") { state = try? JSONDecoder().decode(ServerState.self, from: d) }
        let s = cache.load()
        for c in s.chats { chats[c.jid] = c }
        for c in s.contacts { contacts[c.jid] = c }
        (seq, epoch) = (s.seq, s.epoch)
        rebuild()
        let first = Style.shared.prefs
        tab = first.firstTab
        try? FileManager.default.removeItem(at: Files.once) // view-once media never outlives the app
        if let p = Pairing.load() { api = API(p); paired = true }
    }

    static let root = ProcessInfo.processInfo.environment["RELAY_HOME"].map { URL(fileURLWithPath: $0) }
        ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("Relay")

    // MARK: pairing

    func pair(_ p: Pairing) async throws {
        let a = API(p)
        guard await a.locate() != nil else { throw APIError.unreachable }
        let _: API.OK = try await a.get("ping")
        p.save()
        reset()
        api = a
        paired = true
        start()
    }

    func unpair() {
        Pairing.forget()
        reset()
        api = nil
        paired = false
    }

    private func reset() {
        stop()
        api?.shutDown()
        cache.wipe()
        files.clear()
        Style.shared.forgetChats()
        Glances.clear()
        Drafts.clear()
        chats = [:]; contacts = [:]; seq = 0; epoch = 0; state = nil; path = []; updates = []; places = []; recents = []; extra = [:]; uploads = [:]
        UserDefaults.standard.removeObject(forKey: "state")
        rebuild()
    }

    // MARK: connection

    func start() {
        guard loop == nil, paired else { return }
        loop = Task { [weak self] in
            var wait = 0.3
            while !Task.isCancelled {
                guard let self else { return }
                if self.connection != .online { self.connection = .connecting }
                if await self.session() { wait = 0.3 }
                if Task.isCancelled { return }
                self.synced = false
                self.connection = .offline
                try? await Task.sleep(nanoseconds: UInt64(wait * 1e9))
                wait = min(wait * 1.8, 12)
                _ = await self.api?.locate(fresh: true)
            }
        }
    }

    func stop() {
        loop?.cancel()
        loop = nil
        socket?.cancel(with: .goingAway, reason: nil)
        socket = nil
        synced = false
    }

    /// One socket's lifetime. Returns true if it ever got connected.
    private func session() async -> Bool {
        guard let api, let s = await api.socket(hidden: Style.shared.prefs.hideOnline), !Task.isCancelled else { return false }
        socket = s
        s.resume()
        let ping = Task { // notices a dead connection within seconds
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 15_000_000_000)
                let alive: Bool = await withCheckedContinuation { k in
                    let once = Once(k)
                    s.sendPing { once.finish($0 == nil) }
                    DispatchQueue.global().asyncAfter(deadline: .now() + 8) { once.finish(false) }
                }
                if !alive { s.cancel(with: .abnormalClosure, reason: nil); return }
            }
        }
        defer { ping.cancel(); s.cancel(with: .goingAway, reason: nil) }
        var ok = false
        while !Task.isCancelled {
            guard let m = try? await s.receive() else {
                if (s.response as? HTTPURLResponse)?.statusCode == 401 { toast = APIError.unpaired.errorDescription }
                break
            }
            ok = true
            let data: Data
            switch m {
            case .string(let t): data = Data(t.utf8)
            case .data(let d): data = d
            @unknown default: continue
            }
            await handle(data)
        }
        return ok
    }

    private struct Envelope: Decodable {
        var t: String
        var seq: Int64?, epoch: Int64?, urls: [String]?
        var chat: String?, sender: String?, on: Bool?, audio: Bool?
        var jid: String?, online: Bool?, lastSeen: Int64?
    }

    private func handle(_ d: Data) async {
        guard let e = try? JSONDecoder().decode(Envelope.self, from: d) else { return }
        switch e.t {
        case "hello":
            api?.learn(e.urls ?? [])
            if e.seq != seq || e.epoch != epoch { await sync() }
            synced = true
            connection = .online
            warmTop()
            Glances.touch()
            flushOutbox()
            for w in open.values { w.chat?.connected() }
            askToNotify()
            registerForPush()
            Calls.shared.register()
            MacWatch.seen()
            laterVersion += 1
        case "later": laterVersion += 1
        case "group": groupVersion += 1
        case "state":
            if let s = try? JSONDecoder().decode(ServerState.self, from: d) {
                state = s
                UserDefaults.standard.set(d, forKey: "state")
            }
        case "delta":
            guard let x = try? JSONDecoder().decode(Delta.self, from: d) else { return }
            if x.epoch != epoch { await sync(); return }
            apply(x, live: true)
        case "typing":
            guard let c = e.chat, let who = e.sender else { return }
            if e.on ?? false {
                let until = Date().addingTimeInterval(20)
                typing[c] = Typing(sender: who, audio: e.audio ?? false, until: until)
                DispatchQueue.main.asyncAfter(deadline: .now() + 20.5) { [weak self] in
                    if let t = self?.typing[c], t.until <= Date() { self?.typing[c] = nil }
                }
            } else if typing[c]?.sender == who { typing[c] = nil }
        case "presence":
            guard let j = e.jid else { return }
            presence[j] = Presence(online: e.online ?? false, lastSeen: e.lastSeen.map { Date(timeIntervalSince1970: Double($0) / 1000) })
        case "call":
            if let c = try? JSONDecoder().decode(LiveCall.self, from: d) { Calls.shared.update(c) }
        case "callReaction":
            struct Said: Decodable { var id: String; var sender: String; var emoji: String }
            if let s = try? JSONDecoder().decode(Said.self, from: d), Calls.shared.call?.id == s.id { Calls.shared.show(s.emoji, from: s.sender) }
        default: break
        }
    }

    func sync() async {
        guard let api, let d: Delta = try? await api.get("sync", ["since": "\(seq)", "epoch": "\(epoch)"]) else { return }
        apply(d, live: false)
        if d.reset ?? false {
            for w in open.values { w.chat?.reload() }
            prefetch()
        }
    }

    /// Fetches the first page of the busiest chats, so they open instantly.
    private func prefetch() {
        let top = list.prefix(15).map(\.jid)
        Task { for c in top { _ = await self.fetchPage(c, before: 0) } }
    }

    private func apply(_ d: Delta, live: Bool) {
        if d.reset ?? false { chats = [:]; contacts = [:] }
        for r in d.removed ?? [] where r.id == nil { chats[r.chat] = nil }
        for c in d.chats ?? [] { chats[c.jid] = c }
        for c in d.contacts ?? [] { contacts[c.jid] = c }
        (seq, epoch) = (d.seq, d.epoch)
        cache.apply(d)
        if !(d.contacts ?? []).isEmpty { namesVersion += 1 }
        if d.reset ?? false || d.chats != nil || d.contacts != nil || d.removed != nil { if live { withAnimation(.spring(response: 0.38, dampingFraction: 0.9)) { rebuild() } } else { rebuild() } }
        for w in open.values { w.chat?.changed(d.messages ?? [], removed: d.removed ?? []) }
        if (d.messages ?? []).contains(where: { $0.chat == statusChat }) || (d.removed ?? []).contains(where: { $0.chat == statusChat }) { statusVersion += 1 }
        if live { for m in d.messages ?? [] { announce(m) } }
    }

    private func rebuild() {
        let all = chats.values.sorted {
            let (a, b) = ($0.pinned ?? 0, $1.pinned ?? 0)
            return a != b ? a > b : ($0.ts, $0.jid) > ($1.ts, $1.jid)
        }
        list = all.filter { !$0.isArchived && !$0.isChannel && !$0.isCommunity && !$0.isPrivate }
        archived = all.filter { $0.isArchived && !$0.isChannel && !$0.isCommunity && !$0.isPrivate }
        hidden = all.filter(\.isPrivate)
        communities = all.filter(\.isCommunity).sorted { ($0.name ?? "").localizedCaseInsensitiveCompare($1.name ?? "") == .orderedAscending }
        channels = all.filter(\.isChannel)
        Glances.touch()
        UNUserNotificationCenter.current().setBadgeCount(list.reduce(0) { $0 + ($1.isMuted ? 0 : $1.unreadCount) }) { _ in }
    }

    // MARK: names

    func name(_ jid: String) -> String {
        if jid == me, !jid.isEmpty { return "You" }
        let n = Style.shared.prefs.nicknames[jid] ?? usual(jid)
        return Style.shared.prefs.touches[jid]?.emoji.map { n + " " + $0 } ?? n
    }

    /// Without your own nickname or emoji.
    func usual(_ jid: String) -> String {
        if let c = contacts[jid] {
            if let n = c.name, !n.isEmpty { return n }
            if let p = c.push, !p.isEmpty { return "~" + p }
        }
        if let n = chats[jid]?.name, !n.isEmpty { return n }
        let user = jid.prefix { $0 != "@" }
        if jid.hasSuffix("@s.whatsapp.net") { return Self.phone(String(user)) }
        return jid.hasSuffix("@g.us") ? "Group" : jid.hasSuffix("@lid") ? "WhatsApp user" : String(user)
    }

    /// A name only this phone uses. Empty goes back to the usual one.
    func rename(_ jid: String, _ name: String) {
        let n = String(name.trimmingCharacters(in: .whitespacesAndNewlines).prefix(40))
        guard Style.shared.prefs.nicknames[jid] != (n.isEmpty ? nil : n) else { return }
        Style.shared.prefs.nicknames[jid] = n.isEmpty ? nil : n
        namesVersion += 1
    }

    func title(_ jid: String) -> String {
        if jid.isThread { return "Replies" }
        if jid == me, !jid.isEmpty { return "Message yourself" }
        return chats[jid]?.isNews ?? false ? name(jid) + " · Announcements" : name(jid)
    }

    /// A community's groups you're in, announcements first.
    func groups(in community: String) -> [Chat] {
        chats.values.filter { $0.parent == community }.sorted { ($0.isNews ? 1 : 0, $0.ts, $0.jid) > ($1.isNews ? 1 : 0, $1.ts, $1.jid) }
    }

    static func phone(_ digits: String) -> String {
        guard digits.count > 6 else { return "+" + digits }
        if digits.count == 11, digits.first == "1" {
            let d = digits.dropFirst()
            return "+1 (\(d.prefix(3))) \(d.dropFirst(3).prefix(3))-\(d.suffix(4))"
        }
        let tail = digits.suffix(7)
        return "+\(digits.dropLast(7)) \(tail.prefix(3)) \(tail.suffix(4))"
    }

    /// A message's text with @numbers shown as names.
    func readable(_ text: String, _ mentions: [String]?) -> String {
        var t = text
        for j in mentions ?? [] {
            let n = name(j)
            t = t.replacingOccurrences(of: "@" + j.prefix { $0 != "@" }, with: "@" + (n.hasPrefix("~") ? String(n.dropFirst()) : n))
        }
        return t
    }

    /// System lines and previews name people as @number without a mention
    /// list. `at` keeps the @ sign, for text somebody wrote.
    func systemText(_ text: String, at: Bool = false) -> String {
        guard text.contains("@") else { return text }
        return text.split(separator: " ", omittingEmptySubsequences: false).map { w in
            guard w.first == "@" else { return String(w) }
            let digits = w.dropFirst().prefix(while: \.isNumber)
            guard digits.count > 5 else { return String(w) }
            let rest = w.dropFirst(1 + digits.count)
            for s in ["@s.whatsapp.net", "@lid"] where contacts[digits + s] != nil || digits + s == me { return (at ? "@" : "") + name(digits + s).drop { $0 == "~" && at } + rest }
            return at ? String(w) : Self.phone(String(digits)) + rest
        }.joined(separator: " ")
    }

    // MARK: messages

    /// Gets a page from the Mac and records how far back the cache now reaches.
    func fetchPage(_ chat: String, before: Int64, count: Int = 60) async -> [Message]? {
        guard let api, let p: [Message] = try? await api.get("messages", ["chat": chat, "before": "\(before)", "n": "\(count)"]) else { return nil }
        cache.store(chat, p, floor: p.count < count ? 0 : p.last?.ts ?? 0)
        return p
    }

    /// Gets the photos at the bottom of a chat ready, so they're sharp from the start. Only ones already on this phone.
    func warm(_ l: [Message]) {
        for m in l.prefix(14).filter({ $0.kind == "image" && !$0.once && !$0.isRevoked }).prefix(4) where files.has(m) {
            Task(priority: .userInitiated) { _ = try? await files.image(m, side: VisualView.side(m), nil) }
        }
    }

    /// The same for the chats at the top of the list, while nothing else is going on.
    func warmTop() {
        let top = list.prefix(6).map(\.jid)
        Task(priority: .utility) {
            try? await Task.sleep(nanoseconds: 600_000_000)
            for j in top { if let p = await cache.page(j, before: .max, count: 14) { warm(Array(p.prefix(8))) } }
        }
    }

    func watch(_ c: ChatModel) { open[ObjectIdentifier(c)] = Weak(chat: c) }
    func unwatch(_ c: ChatModel) { open[ObjectIdentifier(c)] = nil }

    func signal(_ t: String, _ chat: String, on: Bool = true, audio: Bool = false) {
        if t == "typing" && on && Style.shared.prefs.hideTyping { return }
        guard let socket, let d = try? JSONEncoder().encode(["t": JSON.s(t), "chat": .s(chat), "on": .b(on), "audio": .b(audio)]) else { return }
        socket.send(.string(String(decoding: d, as: UTF8.self))) { _ in }
    }

    func markRead(_ jid: String) {
        guard var c = chats[jid], c.hasUnread else { return }
        c.unread = 0; c.markedUnread = false; c.mentioned = false
        chats[jid] = c
        rebuild()
        UNUserNotificationCenter.current().getDeliveredNotifications { ns in
            let ids = ns.filter { $0.request.content.threadIdentifier == jid }.map(\.request.identifier)
            UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: ids)
        }
        let quiet = Style.shared.prefs.hideRead
        run { try await $0.act("read", ["chat": .s(jid), "quiet": .b(quiet)]) }
    }

    /// Changes a chat setting here at once, then everywhere.
    func set(_ c: Chat, _ action: String, _ value: Int64) {
        var n = c
        switch action {
        case "pin": n.pinned = value == 0 ? 0 : Int64(Date().timeIntervalSince1970 * 1000)
        case "archive": n.archived = value != 0; if value != 0 { n.pinned = 0 }
        case "mute": n.mutedUntil = value
        case "lock": n.private = value != 0
        case "unread": n.markedUnread = true
        case "ephemeral": n.ephemeral = Int(value)
        default: break
        }
        chats[c.jid] = action == "delete" ? nil : n
        withAnimation { rebuild() }
        guard let api else { return }
        Task {
            do { try await api.act("chat", ["chat": .s(c.jid), "action": .s(action), "value": .i(value)]) } catch {
                toast = error.localizedDescription
                chats[c.jid] = c
                rebuild()
            }
        }
    }

    /// Runs an action in the background and shows the reason if it fails.
    func run(_ f: @escaping (API) async throws -> Void) {
        guard let api else { return }
        Task {
            do { try await f(api) } catch is CancellationError {} catch { toast = error.localizedDescription }
        }
    }

    // MARK: sending

    /// Shows the message at once and hands it to the outbox, which survives
    /// losing signal or closing the app.
    func send(_ q: SendRequest, preview: Message? = nil, file: URL? = nil) {
        if q.at != nil { return schedule(q, file: file) }
        var m = preview ?? Message(id: q.id, chat: q.chat, sender: me, ts: 0, kind: "text", status: Status.pending, seq: 0)
        m.id = q.id; m.chat = q.chat; m.sender = me; m.fromMe = true; m.status = Status.pending
        m.ts = max(Int64(Date().timeIntervalSince1970 * 1000), (chats[q.chat]?.last?.ts ?? 0) + 1)
        m.text = q.text; m.mentions = q.mentions; m.everyone = q.everyone; m.viewOnce = q.once
        if let file, !m.once { files.share(file, with: m) }
        cache.queue(.init(req: q, file: file?.lastPathComponent))
        place(m)
        dispatch(.init(req: q, file: file?.lastPathComponent))
    }

    /// Shows a local version of a message until the Mac confirms it.
    private func place(_ m: Message) {
        cache.save(m)
        if m.chat == statusChat { statusVersion += 1; return }
        if m.chat.isThread { for w in open.values { w.chat?.changed([m], removed: []) }; return }
        var c = chats[m.chat] ?? Chat(jid: m.chat, group: m.chat.hasSuffix("@g.us"), ts: m.ts, seq: 0)
        c.ts = max(c.ts, m.ts)
        c.last = Last(id: m.id, sender: m.sender, fromMe: true, kind: m.kind, text: m.poll?.name ?? m.event?.name ?? m.text, file: m.media?.file, status: m.status, ts: m.ts)
        chats[m.chat] = c
        rebuild()
        for w in open.values { w.chat?.changed([m], removed: []) }
    }

    /// Texts go one after another per chat; attachments get their own lane so
    /// a long upload doesn't hold up what you type next.
    private func dispatch(_ o: Cache.Outgoing) {
        guard sending.insert(o.req.id).inserted else { return }
        let lane = o.req.chat + (o.file == nil ? "" : "|files"), prior = lanes[lane]
        let bg = Background("send")
        lanes[lane] = Task {
            await prior?.value
            // With no connection this waits its turn here, so nothing written
            // later can overtake it. A message deleted meanwhile isn't sent.
            var wait = 0.3
            while cache.holds(o.req.id), await !deliver(o) {
                bg.end()
                repeat { try? await Task.sleep(nanoseconds: UInt64(wait * 1e9)) } while connection != .online && cache.holds(o.req.id)
                wait = min(wait * 1.6, 5)
            }
            sending.remove(o.req.id)
            bg.end()
        }
    }

    /// False if there was no connection, and it should be tried again.
    private func deliver(_ o: Cache.Outgoing) async -> Bool {
        guard let api else { return false }
        do {
            let m: Message
            if let f = o.file {
                let id = o.req.id
                uploads[id] = 0
                defer { uploads[id] = nil }
                m = try await api.upload(o.req, file: files.outgoing(f)) { p in Task { @MainActor in if self.uploads[id] != nil { self.uploads[id] = p } } }
                files.dropOutgoing(f)
            } else {
                m = try await api.post("send", o.req)
            }
            cache.unqueue(o.req.id)
            settle(m)
        } catch APIError.server(let why) {
            cache.unqueue(o.req.id)
            toast = why
            await fail(o)
        } catch { return false }
        return true
    }

    /// The live update usually lands first and is newer, so never step back.
    private func settle(_ m: Message) {
        for w in open.values { w.chat?.changed([m], removed: []) }
        if var c = chats[m.chat], c.last?.id == m.id, (c.last?.status ?? 0) < m.status {
            c.last?.status = m.status
            chats[m.chat] = c
            rebuild()
        }
        if !synced { cache.save(m) }
    }

    private var failedRequests: [String: Cache.Outgoing] = [:]

    private func fail(_ o: Cache.Outgoing) async {
        failedRequests[o.req.id] = o
        let known = await cache.page(o.req.chat, before: .max, count: 200)?.first { $0.id == o.req.id }
        for w in open.values where w.chat?.jid == o.req.chat { w.chat?.markFailed(o.req.id) }
        if var m = known { m.status = Status.failed; cache.save(m) }
        if chats[o.req.chat]?.last?.id == o.req.id { chats[o.req.chat]?.last?.status = Status.failed; rebuild() }
    }

    func retry(_ m: Message) {
        var m = m
        m.status = Status.pending
        for w in open.values { w.chat?.changed([m], removed: [], force: true) }
        // The Mac keeps what it needs to resend; a full request is only
        // required if the message never reached it.
        let o = failedRequests[m.id] ?? .init(req: SendRequest(chat: m.chat, id: m.id, text: m.text, mentions: m.mentions), file: nil)
        cache.queue(o)
        dispatch(o)
    }

    private func flushOutbox() { for o in cache.queued() { dispatch(o) } }

    func discard(_ m: Message) {
        cache.unqueue(m.id)
        cache.remove(m.chat, m.id)
        for w in open.values { w.chat?.changed([], removed: [Removed(chat: m.chat, id: m.id)]) }
        if m.seq > 0 { run { try await $0.act("delete", ["chat": .s(m.chat), "id": .s(m.id)]) } }
    }

    // MARK: notifications

    var visibleChat: String? { open.values.compactMap { $0.chat }.first { $0.visible }?.jid }

    /// While the app is open the Mac sends no push, so alerts are shown here.
    private func announce(_ m: Message, late: Bool = false) {
        let call = m.id.hasPrefix("call-")
        if call && !late {
            // Calls ring by themselves. Only speak up if this one didn't, or was missed.
            if m.body.contains("Incoming ") {
                Task { try? await Task.sleep(nanoseconds: 6_000_000_000); if !Calls.shared.knows(String(m.id.dropFirst(5))) { announce(m, late: true) } }
                return
            }
            guard m.body.contains("Missed ") else { return }
        }
        guard !m.mine, m.kind != "system" || call, m.chat != statusChat, m.chat != visibleChat, !m.isRevoked, m.edited != true,
              let c = chats[m.chat], !c.isMuted || m.everyone ?? false || (m.mentions ?? []).contains(me) || m.quote?.sender == me, !c.isArchived, c.last?.id == m.id, abs(m.date.timeIntervalSinceNow) < (call ? 150 : 60), announced.insert(m.id).inserted else { return }
        let n = UNMutableNotificationContent()
        n.title = title(m.chat)
        let text = summary(m)
        n.body = c.isGroup ? "\(name(m.sender)): \(text)" : text
        if c.isPrivate { n.title = "Relay"; n.body = "New message" }
        n.sound = .default
        n.threadIdentifier = m.chat
        n.categoryIdentifier = "MESSAGE"
        n.userInfo = ["chat": m.chat, "id": m.id]
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: m.id, content: n, trigger: nil))
    }

    private var announced: Set<String> = []

    func summary(_ m: Message) -> String {
        m.hides && !m.isRevoked ? "🔒 Hidden, looks private" : describe(kind: m.kind, text: m.kind == "system" ? systemText(m.body) : m.poll?.name ?? m.event?.name ?? m.invite?.name ?? (m.once ? "View-once " + (m.kind == "image" ? "photo" : m.kind == "voice" ? "voice message" : m.kind == "video" ? "video" : "message") : readable(m.body, m.mentions)), file: m.media?.file, revoked: m.isRevoked)
    }

    /// Asked once there's something to be told about, not on the first screen.
    private func askToNotify() {
        #if !PREVIEW
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .badge, .sound]) { _, _ in }
        #endif
    }

    private func registerForPush() {
        guard state?.push ?? false else { return }
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .badge, .sound]) { ok, _ in
            if ok { DispatchQueue.main.async { UIApplication.shared.registerForRemoteNotifications() } }
        }
    }

    /// Hands a message to the Mac to send at its time.
    func schedule(_ q: SendRequest, file: URL? = nil, failed: @escaping () -> Void = {}) {
        guard let api else { return failed() }
        Task {
            do {
                let l: Later = file == nil ? try await api.post("send", q) : try await api.upload(q, file: file!) { _ in }
                if let file { try? FileManager.default.removeItem(at: file) }
                toast = "Your Mac will send this " + Clock.mid(l.date)
                laterVersion += 1
            } catch { toast = error.localizedDescription; failed() }
        }
    }

    func show(chat: String, message: String? = nil) {
        jumpTo = message
        if chats[chat]?.isChannel ?? false, Style.shared.prefs.tabs.contains(1) { tab = 1; updates = [.chat(chat)]; return }
        tab = 0
        path = [.chat(chat)]
    }
}

func describe(kind: String, text: String, file: String?, revoked: Bool) -> String {
    if revoked { return "This message was deleted" }
    let label: String
    switch kind {
    case "image": label = "📷 " + (text.isEmpty ? "Photo" : text)
    case "video": label = "🎥 " + (text.isEmpty ? "Video" : text)
    case "ptv": label = "🎥 Video note"
    case "voice": label = "🎤 Voice message"
    case "audio": label = "🎵 Audio"
    case "sticker": label = "💟 Sticker"
    case "document": label = "📄 " + (file ?? "Document")
    case "location": label = "📍 Location"
    case "contact": label = "👤 Contact"
    case "poll": label = "📊 " + text
    case "event": label = "📅 " + text
    case "invite": label = "✉️ Invitation to " + text
    case "unsupported": label = text.isEmpty ? "Unsupported message" : text
    case "text": label = Formatter.plain(text)
    default: label = text
    }
    return label
}

extension AppModel {
    /// Opens a page on whichever tab is showing.
    func push(_ r: Route) { if tab == 1 { updates.append(r) } else if tab == 3 { places.append(r) } else if tab == 4 { recents.append(r) } else if tab > 4 { extra[tab, default: []].append(r) } else { if tab != 0 { tab = 0 }; path.append(r) } }

    /// Sends prepared photos and videos, the caption on the first.
    func send(_ drafts: [Draft], caption: String, to chat: String) {
        for (i, d) in drafts.enumerated() {
            var q = SendRequest(chat: chat)
            if i == 0 && !caption.isEmpty { q.text = caption }
            q.kind = d.kind; q.name = d.name; q.mime = d.mime
            var m = Message(id: q.id, chat: chat, sender: me, ts: 0, kind: d.shown, status: Status.pending, seq: 0)
            m.media = d.media
            send(q, preview: m, file: d.url)
        }
    }
}

enum Route: Hashable { case chat(String), info(String), archived, starred, gallery(String), community(String), catchup, locked, calls, broadcasts, look(String) }

/// Resumes a continuation exactly once.
final class Once<T> {
    private var k: CheckedContinuation<T, Never>?
    private let lock = NSLock()
    init(_ k: CheckedContinuation<T, Never>) { self.k = k }
    func finish(_ v: T) { lock.withLock { let c = k; k = nil; return c }?.resume(returning: v) }
}

/// Asks iOS for time to finish something after the app is closed.
@MainActor
final class Background {
    private var id = UIBackgroundTaskIdentifier.invalid
    init(_ name: String) { id = UIApplication.shared.beginBackgroundTask(withName: name) { [weak self] in self?.end() } }
    func end() {
        guard id != .invalid else { return }
        UIApplication.shared.endBackgroundTask(id)
        id = .invalid
    }
}
