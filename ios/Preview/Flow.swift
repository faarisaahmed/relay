import CoreLocation
import PDFKit
import AVFoundation
import SwiftUI
import VideoToolbox

/// Uses the app's own code to send and change messages against a demo bridge,
/// then asks the bridge what it stored.
@MainActor
struct Flow {
    let app: AppModel
    let jid = "15550100000@s.whatsapp.net"
    init(_ a: AppModel) { app = a }

    func check(_ name: String, _ ok: Bool, _ detail: String = "") { print(ok ? "PASS" : "FAIL", name, detail) }

    func stored(_ id: String) async -> Message? {
        let l: [Message]? = try? await app.api?.get("messages", ["chat": jid])
        return l?.first { $0.id == id }
    }

    /// A busy Mac needs longer. This stretches the limits, not what must happen.
    static let patience = Double(ProcessInfo.processInfo.environment["RELAY_PATIENCE"] ?? "") ?? 1

    func until(_ seconds: Double = 8, _ f: () async -> Bool) async -> Bool {
        let end = Date().addingTimeInterval(seconds * Self.patience)
        while Date() < end { if await f() { return true }; await Preview.wait(0.1) }
        return false
    }

    func run() async {
        let chat = ChatModel(jid, app)
        _ = await until { chat.loaded }

        let t0 = Date(), text = SendRequest(chat: jid, text: "flow text")
        app.send(text)
        check("text shows at once", await until(1) { chat.message(text.id) != nil })
        check("text accepted", await until { (chat.message(text.id)?.status ?? 0) >= 1 }, String(format: "%.0f ms", Date().timeIntervalSince(t0) * 1000))

        let first = chat.messages.first { !$0.mine && $0.kind == "text" }!
        let reply = SendRequest(chat: jid, text: "flow reply", quote: Ref(chat: first.chat, id: first.id))
        app.send(reply)
        check("reply keeps its quote", await until { await stored(reply.id)?.quote?.id == first.id })

        let big = UIGraphicsImageRenderer(size: CGSize(width: 1600, height: 1000)).image { c in
            UIColor.systemTeal.setFill(); c.fill(CGRect(x: 0, y: 0, width: 1600, height: 1000)); UIColor.orange.setFill(); c.cgContext.fillEllipse(in: CGRect(x: 500, y: 200, width: 600, height: 600))
        }
        if let d = await Prepare.photo(big.jpegData(compressionQuality: 0.95)!, app.files) {
            var q = SendRequest(chat: jid, text: "flow photo"); q.kind = "image"; q.name = d.name; q.mime = d.mime
            var m = Message(id: q.id, chat: jid, sender: app.me, ts: 0, kind: "image", status: 0, seq: 0)
            m.media = Media(mime: d.mime, w: Int(d.size.width), h: Int(d.size.height))
            app.send(q, preview: m, file: d.url)
            check("photo accepted", await until(20) { await stored(q.id)?.status ?? 0 >= 1 })
            if let s = await stored(q.id) {
                check("photo size and caption", s.media?.w ?? 0 > 1000 && s.media?.thumb != nil && s.text == "flow photo", "\(s.media?.w ?? 0)x\(s.media?.h ?? 0)")
                try? FileManager.default.removeItem(at: app.files.path(s))
                let back = try? await app.files.file(s, app.api)
                check("photo downloads again", back.flatMap { UIImage(contentsOfFile: $0.path) } != nil)
            }
        } else { check("photo prepared", false) }

        if let v = ProcessInfo.processInfo.environment["RELAY_VOICE"] {
            let u = app.files.newOutgoing("m4a")
            try? FileManager.default.copyItem(atPath: v, toPath: u.path)
            let q = SendRequest(chat: jid, kind: "voice", mime: "audio/mp4")
            var m = Message(id: q.id, chat: jid, sender: app.me, ts: 0, kind: "voice", status: 0, seq: 0)
            m.media = Media(mime: "audio/mp4", duration: 3)
            app.send(q, preview: m, file: u)
            check("voice note accepted", await until(20) { await stored(q.id)?.status ?? 0 >= 1 })
            let s = await stored(q.id)
            check("voice note has length and waveform", s?.media?.duration ?? 0 > 0 && s?.media?.wave?.count == 64, "\(s?.media?.duration ?? 0)s, \(s?.media?.wave?.count ?? 0) bars")
        }

        let poll = SendRequest(chat: jid, poll: Poll(name: "flow poll", multi: false, options: [.init(name: "a"), .init(name: "b")]))
        app.send(poll)
        _ = await until { (chat.message(poll.id)?.status ?? 0) >= 1 }
        if let p = chat.message(poll.id) { chat.vote(p, "b") }
        check("poll and vote", await until { await stored(poll.id)?.poll?.options.last?.voters?.contains(app.me) ?? false })

        chat.react(first, "🔥")
        check("reaction", await until { await stored(first.id)?.reactions?.contains { $0.emoji == "🔥" && $0.sender == app.me } ?? false })
        chat.star(first)
        check("star", await until { await stored(first.id)?.isStarred ?? false })
        try? await app.api?.act("edit", ["chat": .s(jid), "id": .s(text.id), "text": .s("flow edited"), "mentions": .a([])])
        check("edit reaches the open chat", await until { chat.message(text.id)?.text == "flow edited" && chat.message(text.id)?.edited == true })
        if let r = chat.message(reply.id) { chat.delete(r, everyone: true) }
        check("delete for everyone", await until { chat.message(reply.id)?.isRevoked ?? false })
        if let r = chat.message(poll.id) { chat.delete(r, everyone: false) }
        check("delete for me", await until { chat.message(poll.id) == nil })
        let hits: [Message]? = try? await app.api?.get("search", ["q": "flow edi"])
        check("search finds the edited text", hits?.contains { $0.id == text.id } ?? false)
        check("nothing left in the outbox", app.cache.queued().isEmpty, "\(app.cache.queued().count)")
    }

    /// Communities, groups, and the extras, all through the app's own code.
    func groups() async {
        let town = "120363000000000010@g.us", news = "120363000000000011@g.us", yard = "120363000000000012@g.us", now = Int64(Date().timeIntervalSince1970 * 1000)
        func get(_ chat: String, _ id: String) async -> Message? { let l: [Message]? = try? await app.api?.get("messages", ["chat": chat]); return l?.first { $0.id == id } }
        check("community has its own place", app.communities.map(\.jid) == [town] && !app.list.contains { $0.isCommunity } && app.groups(in: town).first?.jid == news)
        let c: CommunityInfo? = try? await app.api?.get("community", ["jid": town])
        check("community lists groups to join", c?.admin == true && (c?.groups ?? []).contains { $0.joined != true }, "\(c?.groups?.count ?? 0) groups")
        if let g = c?.groups?.first(where: { $0.joined != true }) {
            app.run { let _: API.OK = try await $0.post("group", GroupRequest(jid: g.jid, action: "enter", parent: town)) }
            check("joining a community group", await until { app.chats[g.jid]?.parent == town })
        }

        let hall = ChatModel(news, app)
        _ = await until { hall.loaded }
        let root = hall.messages.first { ($0.replies ?? 0) > 0 }
        check("announcements show replies", root != nil && hall.rows.contains { $0.news })
        if let root {
            let t = news + "/" + root.id, thread = ChatModel(t, app)
            _ = await until { thread.loaded }
            let had = thread.messages.count, q = SendRequest(chat: t, text: "thread reply")
            app.send(q)
            check("reply lands in the thread", await until { thread.message(q.id)?.status ?? 0 >= 1 && hall.message(root.id)?.replies == had + 1 }, "\(had) before")
            check("and nowhere else", app.chats[t] == nil && hall.message(q.id) == nil && !app.list.contains { $0.jid.isThread })
        }

        let garden = ChatModel(yard, app)
        _ = await until { garden.loaded && !garden.members.isEmpty }
        check("tags beside names", await until { garden.rows.contains { $0.tag == "Treasurer" } })
        if let m = garden.messages.first(where: { $0.kind == "text" && !$0.isPinned }) {
            let v = garden.pinVersion
            app.pin(m, days: 1)
            check("pin", await until { garden.message(m.id)?.isPinned ?? false && garden.pinVersion > v })
            let pins: [Message]? = try? await app.api?.get("pins", ["chat": yard])
            check("pins are listed", pins?.contains { $0.id == m.id } ?? false, "\(pins?.count ?? 0)")
            app.pin(m, days: 0)
            check("unpin", await until { garden.message(m.id)?.isPinned == false })
        }
        if let e = garden.messages.first(where: { $0.event != nil }) {
            app.rsvp(e, "going")
            check("say you're going", await until { garden.message(e.id)?.event?.going?.contains(app.me) ?? false })
            app.rsvp(e, "no")
            check("change your mind", await until { garden.message(e.id)?.event?.no?.contains(app.me) ?? false && garden.message(e.id)?.event?.going?.contains(app.me) == false })
        }
        let party = SendRequest(chat: yard, event: Event(name: "flow party", start: now + 86_400_000))
        app.send(party)
        _ = await until { garden.message(party.id)?.status ?? 0 >= 1 }
        try? await app.api?.act("event/cancel", ["chat": .s(yard), "id": .s(party.id)])
        check("make and cancel an event", await until { garden.message(party.id)?.event?.canceled ?? false })
        let all = SendRequest(chat: yard, text: "@all tea?", everyone: true)
        app.send(all)
        check("@all", await until { await get(yard, all.id)?.everyone ?? false })
        let poll = SendRequest(chat: yard, poll: Poll(name: "p", multi: false, options: [.init(name: "a"), .init(name: "b")], end: now + 3_600_000, hide: true))
        app.send(poll)
        check("private poll that closes", await until { let p = await get(yard, poll.id)?.poll; return p?.hide == true && p?.end == now + 3_600_000 && p?.ended == false })
        let g: GroupInfo? = try? await app.api?.post("group", GroupRequest(jid: yard, action: "tag", name: "Shed keeper"))
        check("your own tag", g?.members?.first { $0.jid == app.me }?.tag == "Shed keeper")
        let ask: [JoinRequest]? = try? await app.api?.post("group", GroupRequest(jid: yard, action: "requests"))
        let left: [JoinRequest]? = try? await app.api?.post("group", GroupRequest(jid: yard, action: "approve", members: ask?.map(\.jid)))
        check("let someone in", ask?.count == 1 && left?.isEmpty ?? false)
        let i: Invitation? = try? await app.api?.get("invite", ["code": "https://chat.whatsapp.com/x"])
        check("look at an invitation first", i?.people == 23)

        // Four photos in a row become one grid, and stay reachable one by one.
        let pics = ChatModel("15550100004@s.whatsapp.net", app)
        _ = await until { pics.loaded }
        var ids: [String] = []
        for _ in 0..<4 {
            let u = app.files.newOutgoing("jpg"), q = SendRequest(chat: pics.jid, kind: "image", name: "a.jpg", mime: "image/jpeg")
            try? UIGraphicsImageRenderer(size: CGSize(width: 400, height: 300)).image { c in UIColor.systemPink.setFill(); c.fill(CGRect(x: 0, y: 0, width: 400, height: 300)) }.jpegData(compressionQuality: 0.8)?.write(to: u)
            var m = Message(id: q.id, chat: pics.jid, sender: app.me, ts: 0, kind: "image", status: 0, seq: 0)
            m.media = Media(mime: "image/jpeg", w: 400, h: 300)
            app.send(q, preview: m, file: u)
            ids.append(q.id)
        }
        check("photos form a grid", await until(20) { ids.allSatisfy { (pics.message($0)?.status ?? 0) >= 1 } && pics.rows.contains { if case .album(let l) = $0.kind { return l.map(\.id) == ids }; return false } })
        pics.go(to: ids[2])
        check("jumping to a photo finds its grid", pics.jump.map { j in pics.rows.contains { $0.id == j.id } } ?? false)

        // View-once, both ways.
        let once = ChatModel("15550100008@s.whatsapp.net", app)
        _ = await until { once.loaded }
        if let m = once.messages.first(where: { $0.once }) {
            let u = try? await app.files.takeOnce(m, app.api)
            check("view-once opens", u.flatMap { UIImage(contentsOfFile: $0.path) } != nil && !app.files.has(m))
            try? await app.api?.act("opened", ["chat": .s(m.chat), "id": .s(m.id)])
            check("and is then gone", await until { once.message(m.id)?.opened ?? false })
            check("for good", (try? await app.files.takeOnce(m, app.api)) == nil)
        } else { check("view-once message", false) }
        let u = app.files.newOutgoing("jpg"), q = SendRequest(chat: once.jid, kind: "image", name: "a.jpg", mime: "image/jpeg", once: true)
        try? UIGraphicsImageRenderer(size: CGSize(width: 400, height: 300)).image { _ in }.jpegData(compressionQuality: 0.8)?.write(to: u)
        app.send(q, preview: Message(id: q.id, chat: once.jid, sender: app.me, ts: 0, kind: "image", status: 0, seq: 0), file: u)
        check("sending view-once keeps no copy", await until(20) { once.message(q.id)?.status ?? 0 >= 1 && once.message(q.id)?.once == true && !app.files.has(once.message(q.id)!) && !FileManager.default.fileExists(atPath: u.path) })

        // Sent by the Mac at its time, and cancelable until then.
        let soon = SendRequest(chat: jid, text: "flow later", at: Int64(Date().timeIntervalSince1970 * 1000) + 2500), never = SendRequest(chat: jid, text: "flow never", at: now + 3_600_000)
        app.send(soon); app.send(never)
        check("scheduled messages wait", await until { ((try? await app.api?.get("later", ["chat": jid]) as [Later]?) ?? [])?.count == 2 } && app.cache.queued().isEmpty)
        try? await app.api?.act("later", ["id": .s(never.id), "action": "cancel"])
        check("sent at their time", await until(12) { await stored(soon.id)?.status ?? 0 >= 1 })
        let rest: [Later]? = try? await app.api?.get("later")
        let nothing = await stored(never.id) == nil
        check("canceled ones aren't", rest?.isEmpty ?? false && nothing)

        let cu: CatchUp? = try? await app.api?.get("catchup")
        check("catching up", (cu?.news.count ?? 0) > 0 && (cu?.forYou.count ?? 0) > 0 && (cu?.polls.count ?? 0) > 0, "\(cu?.forYou.count ?? -1) for you, \(cu?.waiting.count ?? -1) waiting")
        let h: Health? = try? await app.api?.get("health")
        check("the Mac's own report", h?.wa == "connected" && h?.free ?? 0 > 0, "battery \(h?.battery ?? 0)")
        await app.setPhoto(yard, UIGraphicsImageRenderer(size: CGSize(width: 800, height: 500)).image { c in UIColor.systemGreen.setFill(); c.fill(CGRect(x: 0, y: 0, width: 800, height: 500)) }.jpegData(compressionQuality: 0.8))
        let face = await app.files.avatar(yard, version: app.chats[yard]?.avatar, full: true, app.api)
        check("group photo", face.map { $0.size.width == $0.size.height } ?? false, "\(face?.size ?? .zero)")
        let txt = FileManager.default.temporaryDirectory.appendingPathComponent("flow.txt")
        let ok = (try? await app.api?.download("export", ["chat": yard], to: txt)) ?? false
        check("export", ok && (try? String(contentsOf: txt).contains("@all tea?")) ?? false)

        // Several at once, private replies, locked chats.
        let some = garden.messages.filter { $0.kind == "text" }.prefix(2)
        some.forEach { garden.pick($0) }
        check("choose several", garden.picking && garden.picked.count == 2 && garden.rows.filter { $0.picked == true }.count == 2)
        garden.pick(nil)
        check("and stop choosing", !garden.picking && garden.rows.allSatisfy { $0.picked == nil })
        app.carry = garden.messages.first { !$0.mine && $0.kind == "text" }
        let dm = ChatModel(jid, app)
        check("reply privately keeps the quote", dm.reply?.chat == yard && app.carry == nil)
        if let r = dm.reply {
            let q = SendRequest(chat: jid, text: "about that", quote: Ref(chat: r.chat, id: r.id))
            app.send(q)
            check("and sends it", await until { await stored(q.id)?.quote?.id == r.id })
        }
        if let c = app.chats[jid] {
            app.set(c, "lock", 1)
            check("locked chats leave the list", !app.list.contains { $0.jid == jid } && app.hidden.map(\.jid) == [jid])
            check("and the search", await until { ((try? await app.api?.get("search", ["q": "about that"]) as [Message]?) ?? [])?.isEmpty ?? false })
            app.set(app.chats[jid]!, "lock", 0)
            check("and come back", await until { app.list.contains { $0.jid == jid } && app.hidden.isEmpty })
        }
        for s in ["Hi", "A much longer sticker with several words", "Donaudampfschifffahrt"] {
            let i = TextSticker.draw(s, 0x0F7A5A).flatMap { UIImage(data: $0) }
            check("text sticker", i?.size == CGSize(width: 512, height: 512), s)
        }
        check("marks stay out of previews", Formatter.plain("The *quay path* is _closed_, 2*3*4") == "The quay path is closed, 2*3*4")

        let d = Date(), old = d.addingTimeInterval(-7200)
        check("quiet unless the Mac is really gone", MacWatch.shouldWarn(on: true, anywhere: true, online: true, warned: false, seen: old) && !MacWatch.shouldWarn(on: true, anywhere: false, online: true, warned: false, seen: old) && !MacWatch.shouldWarn(on: true, anywhere: true, online: false, warned: false, seen: old) && !MacWatch.shouldWarn(on: true, anywhere: true, online: true, warned: true, seen: old) && !MacWatch.shouldWarn(on: true, anywhere: true, online: true, warned: false, seen: d))
        check("home addresses aren't reachable away", MacWatch.anywhere(["https://100.101.2.3:8787"]) && !MacWatch.anywhere(["https://192.168.1.4:8787", "https://mac.local:8787"]) && MacWatch.anywhere(["https://mac.tail1.ts.net"]))
        check("suggested times are ahead", TimePicker.ideas().allSatisfy { $0.1 > d } && TimePicker.ideas().count >= 3)
        check("nothing left waiting", await until { app.cache.queued().isEmpty })
    }

    /// Settings, themes and the choices that change how chats behave.
    func custom() async {
        let style = Style.shared
        var l = Look.presets[7]
        l.textScale = 1.3; l.light.mineText = 0x123456; l.wallpaper = Wallpaper(kind: "photo", photo: "secret.jpg")
        let back = Look(code: l.code)
        check("shared theme survives a round trip", back?.light == l.light && back?.textScale == 1.3 && back?.font == l.font)
        check("shared theme leaves photos out", back?.wallpaper.kind == "plain" && back?.wallpaper.photo == nil)
        check("junk theme codes are refused", Look(code: "relay-theme:zzzz") == nil && Look(code: "hello") == nil)
        var wild = Look(); wild.corner = 9e9; wild.listLines = -4; wild.textScale = 0
        let tame = Look(code: wild.code)
        check("extreme values are limited", tame?.corner == 24 && tame?.listLines == 0 && tame?.textScale == 0.8)
        let old = Saved.read(Prefs(), Data(#"{"mode":"dark","nicknames":{"a":"b"}}"#.utf8))
        check("older settings fill in defaults", old?.mode == "dark" && old?.nicknames["a"] == "b" && old?.quick.count == 6)
        style.look = l; style.prefs.quick[0] = "🚀"; style.save()
        let d = UserDefaults.standard
        check("settings are saved", Saved.read(Look(), d.data(forKey: "look")) == l && Saved.read(Prefs(), d.data(forKey: "prefs"))?.quick[0] == "🚀")
        app.rename(jid, "  Best friend ")
        check("nickname", app.name(jid) == "Best friend")
        app.rename(jid, "")
        check("nickname removed", app.name(jid) == "Maya Okafor")

        for t in Look.presets { for (dark, p) in [(false, t.light), (true, t.dark)] {
            for (n, fill) in [("mine", p.mine), ("theirs", p.theirs)] {
                let i = Theme.contrast(fill, Theme.isDark(fill) ? 0xFFFFFF : 0x111111)
                if i < 4.5 { check("\(t.name) \(dark ? "dark" : "light") \(n) text is readable", false, String(format: "%.1f", i)) }
            }
            if Theme.contrast(p.accent, p.bar) < 3 { check("\(t.name) accent shows on bars", false) }
            if Theme.isDark(p.bar) != dark || Theme.isDark(p.canvas) != dark { check("\(t.name) backgrounds match the mode", false) }
        } }
        check("checked colours of \(Look.presets.count) themes", true)

        for f in Feel.all { for (dark, p) in [(false, f.look.light), (true, f.look.dark)] {
            for fill in [p.mine, p.theirs] where Theme.contrast(fill, Theme.isDark(fill) ? 0xFFFFFF : 0x111111) < 4.5 { check("\(f.id) \(dark ? "dark" : "light") text is readable", false) }
            if Theme.contrast(p.accent, p.bar) < 3 || Theme.contrast(p.accent, p.canvas) < 3 { check("\(f.id) \(dark ? "dark" : "light") accent shows", false) }
            if Theme.isDark(p.bar) != dark || Theme.isDark(p.canvas) != dark || Theme.isDark(p.theirs) != dark { check("\(f.id) backgrounds match the mode", false) }
        } }
        check("checked colours of \(Feel.all.count) styles", Set(Feel.all.map(\.id)).count == Feel.all.count)
        check("every listed font is on the iPhone", Fonts.groups.flatMap(\.list).allSatisfy { Fonts.designs[$0.id] != nil || Fonts.family($0.id) != nil }, Fonts.groups.flatMap(\.list).filter { Fonts.designs[$0.id] == nil && Fonts.family($0.id) == nil }.map(\.id).joined(separator: ", "))
        check("a missing font falls back", Fonts.family("No Such Font") == nil)
        style.look = l; style.look.textScale = 1.2; style.prefs.menuLabels = true
        let mine = style.look, how = style.prefs.mode
        style.wear(Feel.all[1]); style.wear(Feel.all[2])
        check("a style changes the look but not your text size", style.look.font == Feel.all[2].look.font && style.look.textScale == 1.2 && style.prefs.mode == Feel.all[2].mode && style.prefs.menuStyle == Feel.all[2].menu)
        style.undress()
        check("undo goes back past every style tried", style.look == mine && style.prefs.mode == how && style.prefs.before == nil)
        check("the menu always works", Tab.clean([]) == [0, 2] && Tab.clean([2, 9, 4, 4, 0]) == [2, 4, 0] && Tab.clean([1, 4, 3, 5, 6]) == [0, 1, 4, 3, 2])
        var early = Prefs(); early.callsTab = false
        check("menu choices from before still count", early.tabs == [0, 1, 3, 2] && Prefs().tabs == [0, 1, 4, 3, 2])
        style.prefs.menu = [0, 4, 2]; app.show(chat: "120363300000000001@newsletter")
        check("channels open without an Updates tab", app.tab == 0 && app.path.count == 1)
        app.path = []; style.prefs.menu = []
        style.touch(jid) { $0.emoji = "🌻"; $0.color = 2 }
        check("emoji beside a name", app.name(jid) == "Maya Okafor 🌻" && app.usual(jid) == "Maya Okafor" && Theme.color(for: jid) == Theme.people[2])
        style.touch(jid) { $0 = Touch() }
        check("and gone again", style.prefs.touches.isEmpty && app.name(jid) == "Maya Okafor")
        if let n = await style.add(photo: UIGraphicsImageRenderer(size: CGSize(width: 900, height: 900)).image { c in UIColor.systemTeal.setFill(); c.fill(CGRect(x: 0, y: 0, width: 900, height: 900)) }.pngData()!, side: 720) {
            style.touch(jid) { $0.photo = n }; style.prune()
            let kept = style.photo(n) != nil && FileManager.default.fileExists(atPath: style.folder.appendingPathComponent(n).path)
            style.touch(jid) { $0.photo = nil }; style.prune()
            check("your photo of someone is kept, then deleted", kept && !FileManager.default.fileExists(atPath: style.folder.appendingPathComponent(n).path))
        } else { check("your photo of someone", false) }

        style.prefs.hideRead = true
        app.send(SendRequest(chat: jid, text: "ping")) // the demo answers, which makes the chat unread
        check("unread arrives", await until { app.chats[jid]?.hasUnread ?? false })
        app.markRead(jid)
        check("quiet reading clears the badge", await until { let c: Delta? = try? await app.api?.get("sync", ["since": "0", "epoch": "0"]); return c?.chats?.first { $0.jid == jid }?.unreadCount == 0 })
        style.look = Look(); style.prefs = Prefs(); style.save()
    }

    /// Statuses and channels.
    func updates() async {
        func statuses() async -> [Message] { (try? await app.api?.get("status")) ?? [] }
        let q = SendRequest(chat: statusChat, text: "flow status", color: 0xFF2D6CB5)
        var p = Message(id: q.id, chat: statusChat, sender: app.me, ts: 0, kind: "text", status: 0, seq: 0); p.color = q.color
        let before = app.statusVersion
        app.send(q, preview: p)
        check("text status posted with its color", await until { await statuses().contains { $0.id == q.id && $0.color == 0xFF2D6CB5 && $0.mine } })
        check("status list refreshes", app.statusVersion > before)
        check("status isn't a chat", app.chats[statusChat] == nil && !app.list.contains { $0.jid == statusChat })
        let pic = UIGraphicsImageRenderer(size: CGSize(width: 900, height: 1400)).image { c in UIColor.systemIndigo.setFill(); c.fill(CGRect(x: 0, y: 0, width: 900, height: 1400)) }
        if let d = await Prepare.photo(pic.jpegData(compressionQuality: 0.9)!, app.files) {
            app.send([d], caption: "flow photo status", to: statusChat)
            check("photo status posted", await until(20) { await statuses().contains { $0.kind == "image" && $0.text == "flow photo status" && $0.media?.thumb != nil } })
        } else { check("photo status prepared", false) }
        try? await app.api?.act("delete", ["chat": .s(statusChat), "id": .s(q.id), "everyone": .b(true)])
        check("status deleted", await until { await statuses().first { $0.id == q.id }?.isRevoked ?? true })

        let ch = "120363300000000001@newsletter"
        check("channels stay out of the chat list", app.channels.count == 2 && !app.list.contains { $0.isChannel })
        let c = ChatModel(ch, app)
        check("channel posts load", await until { c.messages.count == 3 })
        if let m = c.messages.first {
            let n = m.counts?["😮"] ?? 0
            c.react(m, "😮")
            check("reaction counts at once", c.message(m.id)?.counts?["😮"] == n + 1)
            check("the Mac agrees", await until { let l: [Message]? = try? await app.api?.get("messages", ["chat": ch]); return l?.first?.counts?["😮"] == n + 1 })
        }
        let i: ChannelInfo? = try? await app.api?.get("channel", ["q": ch])
        check("channel details", i?.name == "Harbour Weather" && i?.followers == 48210)
        app.set(app.chats[ch]!, "mute", -1)
        check("channel muted", await until { let d: Delta? = try? await app.api?.get("sync", ["since": "0", "epoch": "0"]); return d?.chats?.first { $0.jid == ch }?.isMuted ?? false })
        app.set(app.chats[ch]!, "delete", 1)
        check("unfollowed", await until { let d: Delta? = try? await app.api?.get("sync", ["since": "0", "epoch": "0"]); return d.map { !($0.chats ?? []).contains { $0.jid == ch } } ?? false })
        app.show(chat: "120363300000000002@newsletter")
        check("a channel alert opens the Updates tab", app.tab == 1 && app.updates.count == 1 && app.path.isEmpty)
        app.updates = []
    }

    /// The script stops the bridge after "ready" appears and restarts it after "sent".
    func offline(_ dir: String) async {
        func mark(_ s: String) { FileManager.default.createFile(atPath: dir + "/" + s, contents: nil) }
        let chat = ChatModel(jid, app)
        check("connected first", await until { chat.loaded && app.connection == .online })
        mark("ready")
        check("notices the bridge is gone", await until(20) { app.connection != .online })
        let ids = (1...5).map { n -> String in let q = SendRequest(chat: jid, text: "offline \(n)"); app.send(q); return q.id }
        let gone = SendRequest(chat: jid, text: "offline deleted")
        app.send(gone)
        if let m = chat.message(gone.id) { app.discard(m) }
        await Preview.wait(1.5)
        check("waiting in the outbox", app.cache.queued().map(\.req.id) == ids, "\(app.cache.queued().count)")
        mark("sent")
        let t = Date()
        check("delivered after reconnecting", await until(30) { app.cache.queued().isEmpty && ids.allSatisfy { (chat.message($0)?.status ?? 0) >= 1 } }, String(format: "%.1f s", Date().timeIntervalSince(t)))
        let l: [Message] = (try? await app.api?.get("messages", ["chat": jid])) ?? []
        check("once each, in order", l.filter { $0.text?.hasPrefix("offline ") ?? false }.reversed().map(\.id) == ids, l.compactMap(\.text).filter { $0.hasPrefix("offline ") }.reversed().joined(separator: ", "))
        check("a deleted one never goes", !l.contains { $0.id == gone.id })
    }
}

extension Flow {
    /// Calls against the demo bridge, which answers and plays back what it hears.
    /// Starts a group video call with pictures in it, and leaves it on screen.
    func party() async {
        let c = Calls.shared, film = Film(c.media.pipe)
        c.start("120363000000000012@g.us", video: true)
        _ = await until { c.call?.answered == true && c.media.pipe.sent >= 0 }
        await Preview.wait(0.6)
        for i in 0..<40 { film.feed(Self.picture(i), at: CMTime(value: CMTimeValue(i), timescale: 24)); await Preview.wait(0.04) }
        c.raiseHand(true)
        c.cheer("🎉")
        await Preview.wait(0.5)
    }

    /// Privacy, search by kind, open polls, guests, highlights, scans and codes.
    func safety() async {
        let chat = ChatModel(jid, app)
        _ = await until { chat.loaded }
        let q = SendRequest(chat: jid, text: "The password is Bluefish77!"), plainly = SendRequest(chat: jid, text: "Shall we say Tuesday?")
        app.send(q); app.send(plainly)
        check("a password is spotted", await until { chat.message(q.id)?.hides == true })
        check("an ordinary message isn't", await until { (chat.message(plainly.id)?.status ?? 0) > 0 } && chat.message(plainly.id)?.hides == false)
        if let m = chat.message(q.id) {
            check("hidden in previews", !app.summary(m).contains("Bluefish"), app.summary(m))
            Reveal.shared.show(m)
            check("shown after a tap", await until { Reveal.shared.shown.contains(m.key) })
            Reveal.shared.hide(m)
        }
        let last = SendRequest(chat: jid, text: "PIN: 4821")
        app.send(last)
        check("hidden in the chat list", await until { app.chats[jid]?.last?.id == last.id && app.chats[jid]?.last?.text?.contains("Hidden") == true })
        var l: [Message] = (try? await app.api?.get("secrets")) ?? []
        check("listed", l.contains { $0.id == q.id } && l.contains { $0.id == last.id } && !l.contains { $0.id == plainly.id }, "\(l.count)")
        if let m = l.first(where: { $0.id == last.id }) { app.trust(m) }
        check("your word counts", await until { chat.message(last.id)?.hides == false })
        try? await app.api?.act("delete", ["chat": .s(jid), "id": .s(q.id)])
        l = (try? await app.api?.get("secrets")) ?? []
        check("deleted", !l.contains { $0.id == q.id } && !l.contains { $0.id == last.id })

        Drafts.set(jid, "half a thought")
        check("drafts are kept", Drafts.get(jid) == "half a thought")
        Drafts.set(jid, nil)
        check("chats stay out of backups", (try? AppModel.root.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup) == true)
        if var p = Pairing.load() {
            p.f = String(repeating: "0", count: 64)
            check("another Mac's certificate is refused", await API(p).locate() == nil)
        }
        Shield.shared.cover()
        check("the shield covers everything", Shield.shared.covering)
        Shield.shared.uncover()
    }

    func fourth() async {
        let yard = "120363000000000012@g.us", garden = ChatModel("120363000000000012@g.us", app)
        _ = await until { garden.loaded }
        let p: PrivacyInfo? = try? await app.api?.get("privacy")
        check("privacy settings", p?.settings.count == 8 && p?.settings["last"] == "all")
        try? await app.api?.act("privacy", ["action": "last", "text": "contacts"])
        let p2: PrivacyInfo? = try? await app.api?.get("privacy")
        check("and changing one", p2?.settings["last"] == "contacts")

        func fits(_ m: Message, _ k: String) -> Bool {
            switch k {
            case "photos": return m.kind == "image"
            case "links": return m.body.contains("://")
            case "docs": return m.kind == "document"
            default: return m.poll != nil || m.event != nil
            }
        }
        for k in ["photos", "links", "docs", "polls"] {
            let l: [Message]? = try? await app.api?.get("search", ["q": "", "kind": k])
            check("search \(k)", l?.isEmpty == false && l!.allSatisfy { fits($0, k) }, "\(l?.count ?? 0)")
        }

        let poll = SendRequest(chat: yard, poll: Poll(name: "Cake?", options: [.init(name: "Lemon"), .init(name: "Plum")], open: true))
        app.send(poll)
        _ = await until { garden.message(poll.id)?.status ?? 0 >= 1 }
        try? await app.api?.act("poll/add", ["chat": .s(yard), "id": .s(poll.id), "text": "Fig"])
        check("add a poll option", await until { garden.message(poll.id)?.poll?.options.map(\.name) == ["Lemon", "Plum", "Fig"] })

        let event = SendRequest(chat: yard, event: Event(name: "Supper", start: Int64(Date().timeIntervalSince1970 * 1000) + 86_400_000, guests: true))
        app.send(event)
        _ = await until { garden.message(event.id)?.status ?? 0 >= 1 }
        if let m = garden.message(event.id) { app.rsvp(m, "going", guests: 3) }
        check("bring guests", await until { garden.message(event.id)?.event?.extra?[app.me] == 3 })

        if let c = app.chats[yard] { app.set(c, "highlights", 1) }
        check("highlights only", await until { app.chats[yard]?.highlights == true })

        let l: [String: String]? = try? await app.api?.get("contactlink")
        var read: String?
        if let link = l?["link"], let code = MyCode.draw(link), let i = CIImage(image: code) {
            let white = CIImage(color: .white).cropped(to: CGRect(x: 0, y: 0, width: 600, height: 600))
            let framed = i.transformed(by: CGAffineTransform(translationX: 40, y: 40)).composited(over: white)
            let found = CIDetector(ofType: CIDetectorTypeQRCode, context: nil, options: nil)?.features(in: framed) ?? []
            read = (found.first as? CIQRCodeFeature)?.messageString
        }
        check("contact code scans back", read != nil && read == l?["link"], read ?? "nothing")

        let page = UIGraphicsImageRenderer(size: CGSize(width: 1200, height: 1700)).image { c in UIColor.white.setFill(); c.fill(CGRect(x: 0, y: 0, width: 1200, height: 1700)) }
        let u = DocScanner.pdf([page, page]), doc = u.flatMap { PDFDocument(url: $0) }
        check("scans become one PDF", doc?.pageCount == 2 && u?.pathExtension == "pdf")

        app.catchUp([jid], on: yard)
        check("history for new members", await until(12) { let l: [Message]? = try? await app.api?.get("messages", ["chat": jid]); return l?.contains { $0.kind == "document" && $0.media?.file?.hasPrefix("Community garden") == true && $0.status ?? 0 >= 1 } == true })

        Style.shared.prefs.photos = "small"
        let big = UIGraphicsImageRenderer(size: CGSize(width: 1500, height: 1000)).image { c in UIColor.orange.setFill(); c.fill(CGRect(x: 0, y: 0, width: 1500, height: 1000)) }.jpegData(compressionQuality: 0.9)!
        let small = await Prepare.photo(big, app.files)
        Style.shared.prefs.photos = "best"
        let best = await Prepare.photo(big, app.files)
        let (a, z) = (small?.size ?? .zero, best?.size ?? .zero)
        check("photo quality", max(a.width, a.height) == 1600 && max(z.width, z.height) >= 3000, "\(a) \(z)")
        Style.shared.prefs.photos = "good"

        Style.shared.prefs.loading = "tap"
        check("photos can wait for a tap", Saver.shared.holdsBack)
        Style.shared.prefs.loading = "always"
        check("or not", !Saver.shared.holdsBack)
    }

    func more() async {
        let c = Calls.shared
        await party()
        let people = c.call?.people ?? []
        check("group video call", c.call?.isGroup == true && c.call?.video == true && people.count == 3 && people.allSatisfy(\.on))
        check("a picture for each camera", c.media.watching.count == 2, "\(c.media.watching)")
        check("hands go up", await until { c.call?.hand == true && c.call?.people?.contains { $0.hand == true } == true })
        check("reactions come from others too", await until { c.cheers.contains { $0.who != app.me } })
        c.add(["15550100005@s.whatsapp.net"])
        check("add someone", await until { c.call?.people?.count == 4 })
        check("a camera that goes off leaves the grid", await until(8) { c.media.watching.isEmpty })
        c.setCamera(true)
        check("own camera in a group", await until { c.call?.camera == true })
        c.hangUp()
        check("hung up", await until { c.call == nil })
        await Preview.wait(2)

        c.start(jid, video: false)
        _ = await until { c.call?.answered == true }
        c.add(["15550100005@s.whatsapp.net"])
        check("an ordinary call grows", await until { c.call?.isGroup == true && c.call?.people?.count == 2 })
        c.hangUp()
        await Preview.wait(2)

        let l: [String: String]? = try? await app.api?.post("call/link", ["on": true])
        check("call link", l?["link"]?.isCallLink == true)
        c.join(l?["link"] ?? "")
        check("joining by link", await until { c.call?.answered == true && c.call?.chat == "" && c.call?.title == "Call link" })
        c.hangUp()
        await Preview.wait(2)
        let log: [Message]? = try? await app.api?.get("calls")
        check("recent calls", (log?.count ?? 0) >= 2 && log?.first?.chat == jid, "\(log?.count ?? 0)")

        // Usernames and channels.
        let f: FoundUser? = try? await app.api?.get("username/find", ["q": "@night.owl", "key": ""])
        check("find by username", f?.jid?.isEmpty == false)
        let k: FoundUser? = try? await app.api?.get("username/find", ["q": "locked.one", "key": ""])
        check("asks for a key", k?.key == true)
        let u: Username? = try? await app.api?.post("username", ["text": "sam.rivers"])
        let now: Username? = try? await app.api?.get("username")
        check("own username", u?.name == "sam.rivers" && now == u)
        let ch: [ChannelInfo]? = try? await app.api?.get("channels", ["q": "sky"])
        check("search channels", ch?.count == 1)

        // GIFs: off until there's a key.
        let g: Gifs? = try? await app.api?.get("gifs", ["q": "hi"])
        try? await app.api?.act("gifs/key", ["text": "0123456789abcdef"])
        let h: Gifs? = try? await app.api?.get("gifs", ["q": "hi"])
        check("GIF search", g?.ready == false && h?.ready == true && h?.list?.isEmpty == false)

        // A GIF from Photos leaves as a silent video that plays like one.
        func sample(_ n: Int) -> Data {
            let d = NSMutableData(), o = CGImageDestinationCreateWithData(d, "com.compuserve.gif" as CFString, n, nil)!
            for i in 0..<n {
                let p = UIGraphicsImageRenderer(size: CGSize(width: 101, height: 75), format: { $0.scale = 1; return $0 }(UIGraphicsImageRendererFormat())).image { c in UIColor(hue: CGFloat(i) / 8, saturation: 1, brightness: 1, alpha: 1).setFill(); c.fill(CGRect(x: 0, y: 0, width: 101, height: 75)) }
                CGImageDestinationAddImage(o, p.cgImage!, [kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFDelayTime: 0.2]] as CFDictionary)
            }
            CGImageDestinationFinalize(o)
            return d as Data
        }
        let moving = await Prepare.gif(sample(8), app.files), still = await Prepare.gif(sample(1), app.files)
        let long = moving == nil ? 0 : (try? await AVURLAsset(url: moving!.url).load(.duration).seconds) ?? 0
        check("GIF from Photos", moving?.kind == "gif" && moving?.shown == "video" && moving?.media.gif == true && moving?.size == CGSize(width: 100, height: 74) && abs(long - 1.6) < 0.1 && still == nil)
        if let moving {
            app.send([moving], caption: "", to: "15550100006@s.whatsapp.net")
            var sent: Message?
            for _ in 0..<50 where sent == nil { await Preview.wait(0.2); let l: [Message]? = try? await app.api?.get("messages", ["chat": "15550100006@s.whatsapp.net"]); sent = l?.first { $0.mine && $0.kind == "video" && $0.status > Status.pending } }
            check("and is sent as one", sent?.media?.gif == true)
        }

        // Broadcasts go out one by one, to private chats.
        let to = ["15550100001@s.whatsapp.net", "15550100002@s.whatsapp.net"]
        let b = Broadcast(name: "Test", people: to)
        Style.shared.prefs.broadcasts = [b]
        app.broadcast("Street party on Sunday", to: b)
        check("broadcast", await until(12) { for j in to { let l: [Message]? = try? await app.api?.get("messages", ["chat": j]); if l?.contains(where: { $0.body == "Street party on Sunday" && $0.mine }) != true { return false } }; return true })
        check("and remembers it", Style.shared.prefs.broadcasts.first?.sent.first?.count == 2)

        // Arrivals.
        let a = Arrivals.shared, home = Arrival(chat: jid, name: "the pier", lat: 51.5, lng: -0.12, text: "Made it to the pier", every: 10, until: Date().addingTimeInterval(3600))
        a.add(home)
        func at(_ lat: Double) -> CLLocation { CLLocation(coordinate: .init(latitude: lat, longitude: -0.12), altitude: 0, horizontalAccuracy: 20, verticalAccuracy: 0, timestamp: Date()) }
        func said(_ f: @escaping (Message) -> Bool) async -> Int { let l: [Message]? = try? await app.api?.get("messages", ["chat": jid]); return l?.filter(f).count ?? 0 }
        a.moved(to: at(51.6)); a.moved(to: at(51.59))
        check("one position on the way, not two", await until { await said { $0.location?.name == "On the way to the pier" } == 1 })
        a.moved(to: at(51.5005)); a.moved(to: at(51.5)); a.arrived(home.id)
        check("says when you arrive", await until { await said { $0.body == "Made it to the pier" } >= 1 })
        await Preview.wait(0.6)
        check("only once", await said { $0.body == "Made it to the pier" } == 1 && Style.shared.prefs.arrivals.isEmpty)
        var old = home; old.id = "old"; old.until = Date().addingTimeInterval(-5)
        a.add(old); a.moved(to: at(51.5)); await Preview.wait(0.5)
        check("never after it ran out", await said { $0.body == "Made it to the pier" } == 1 && Style.shared.prefs.arrivals.isEmpty)

        // Strangers.
        let who = app.chats.values.first { c in !c.isGroup && app.contacts[c.jid]?.name == nil && c.jid != app.me && !c.isChannel }
        if let who {
            let m = ChatModel(who.jid, app)
            _ = await until { m.loaded }
            let fresh = !m.messages.contains { $0.mine } && !m.messages.isEmpty
            check("stranger warning", StrangerCard.unknown(m, app) == fresh, who.jid)
        }
        let known = ChatModel(jid, app)
        _ = await until { known.loaded }
        check("not for people you know", !StrangerCard.unknown(known, app))
    }

    func calls() async {
        let c = Calls.shared
        // Sound: from a 48 kHz stereo microphone to the wire and back to the speaker.
        let mic = AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 2)!, conv = Sound.converter(mic)!
        var said = Data(), t = 0.0
        for _ in 0..<50 {
            let b = AVAudioPCMBuffer(pcmFormat: mic, frameCapacity: 960)!
            b.frameLength = 960
            for i in 0..<960 { let v = Float(sin(t * 2 * .pi * 440) * 0.5); b.floatChannelData![0][i] = v; b.floatChannelData![1][i] = 0; t += 1 / 48000 }
            if let d = Sound.convert(b, conv) { said += d }
        }
        let back = Sound.buffer(said)!, n = Int(back.frameLength)
        var ups = 0, peak: Float = 0
        for i in 1..<n { let a = back.floatChannelData![0]; if a[i - 1] < 0 && a[i] >= 0 { ups += 1 }; peak = max(peak, abs(a[i])) }
        check("microphone sound converts", abs(n - 16000) < 400 && abs(ups - 440) < 12 && abs(peak - 0.5) < 0.05, "\(n) samples, \(ups) Hz, peak \(peak)")

        // Placing a call.
        c.start(jid, video: true)
        check("call screen opens at once", await until(1) { c.open && c.call != nil })
        check("it rings", await until { c.call?.phase == "ringing" })
        check("they answer", await until { c.call?.answered == true })
        let sound = c.media.sound, before = sound.played
        for i in 0..<34 { c.media.sound.heard(said.subdata(in: (i * 960 % 28000)..<(i * 960 % 28000 + 1920))); await Preview.wait(0.06) }
        check("sound comes back", await until(2) { sound.played > before + 20 }, "\(sound.played - before) frames")
        check("the call counts as active", c.call?.phase == "active" && c.call?.quiet == false)
        c.start("15550100001@s.whatsapp.net", video: false)
        check("a second call isn't placed", c.call?.chat == jid)

        // Video: a drawn picture through the real encoder, the Mac and the real decoder.
        let film = Film(c.media.pipe)
        for i in 0..<48 { film.feed(Self.picture(i), at: CMTime(value: CMTimeValue(i), timescale: 24)); await Preview.wait(0.04) }
        check("video comes back", await until(3) { c.media.showing }, "\(film.made) pictures sent")
        check("video decodes", await Self.decodes())
        c.setCamera(true)
        check("camera on", await until { c.call?.camera == true && c.call?.peerVideo == true })
        c.setCamera(false)
        check("camera off", await until { c.call?.camera == false && !c.media.showing }, "camera \(c.call?.camera ?? false), theirs \(c.call?.peerVideo ?? false), showing \(c.media.showing)")
        for i in 0..<9 { c.setCamera(i % 2 == 0); c.setCamera(false) }
        await Preview.wait(1)
        check("quick taps end up right", c.call?.camera == false)
        c.setMuted(true)
        check("muted here at once", c.call?.muted == true && c.media.muted)
        let now: LiveCall? = await poll { $0.muted }
        check("the Mac knows", now?.muted == true)
        c.open = false
        await Preview.wait(0.3)
        c.hangUp()
        check("hung up here at once", c.call == nil)
        let over: LiveCall? = await poll { $0.phase == "ended" }
        check("hung up there", over?.phase == "ended")
        check("the chat notes it", await until { await latest(jid)?.body.hasPrefix("📹 Video call · ") == true }, await latest(jid)?.body ?? "")

        // Being called.
        try? await app.api?.act("call", ["action": "ring", "chat": .s(jid), "on": false])
        check("it rings here", await until { c.open && c.call?.incoming == true && c.call?.answered == false })
        c.answer()
        check("answered", await until { c.call?.answered == true })
        let id = c.call?.id ?? ""
        try? await app.api?.act("call", ["action": "hangup", "id": .s(id)]) // as if they had
        check("they hang up", await until { c.call == nil && c.ending == "Call ended" })
        check("the screen closes", await until(4) { !c.open })
        try? await app.api?.act("call", ["action": "ring", "chat": .s(jid), "on": false])
        _ = await until { c.call != nil }
        c.hangUp()
        check("declined", await until { await latest(jid)?.body == "📞 Declined voice call" }, await latest(jid)?.body ?? "")
    }

    private func latest(_ chat: String) async -> Message? {
        let l: [Message]? = try? await app.api?.get("messages", ["chat": chat, "n": "8"])
        return l?.first { $0.id.hasPrefix("call-") }
    }

    private func poll(_ f: (LiveCall) -> Bool) async -> LiveCall? {
        var c: LiveCall?
        _ = await until(4) { c = try? await app.api?.get("call"); return c.map(f) ?? false }
        return c
    }

    static func picture(_ i: Int) -> CVPixelBuffer {
        var p: CVPixelBuffer?
        CVPixelBufferCreate(nil, 480, 640, kCVPixelFormatType_32BGRA, [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &p)
        CVPixelBufferLockBaseAddress(p!, [])
        let g = CGContext(data: CVPixelBufferGetBaseAddress(p!), width: 480, height: 640, bitsPerComponent: 8, bytesPerRow: CVPixelBufferGetBytesPerRow(p!), space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)!
        g.setFillColor(UIColor.systemTeal.cgColor); g.fill(CGRect(x: 0, y: 0, width: 480, height: 640))
        g.setFillColor(UIColor.orange.cgColor); g.fillEllipse(in: CGRect(x: 40 + i * 5, y: 220, width: 180, height: 180))
        CVPixelBufferUnlockBaseAddress(p!, [])
        return p!
    }

    /// Encodes and decodes a few pictures and compares a color in the result.
    static func decodes() async -> Bool {
        let out = Collector()
        var streams: [Data] = []
        var s: VTCompressionSession?
        VTCompressionSessionCreate(allocator: nil, width: 480, height: 640, codecType: kCMVideoCodecType_H264, encoderSpecification: nil, imageBufferAttributes: nil, compressedDataAllocator: nil, outputCallback: nil, refcon: nil, compressionSessionOut: &s)
        VTSessionSetProperty(s!, key: kVTCompressionPropertyKey_AllowFrameReordering, value: false as CFTypeRef)
        for i in 0..<6 { VTCompressionSessionEncodeFrame(s!, imageBuffer: picture(i), presentationTimeStamp: CMTime(value: CMTimeValue(i), timescale: 24), duration: .invalid, frameProperties: nil, infoFlagsOut: nil) { _, _, b in if let b, let d = H264.stream(b) { out.add(d) } } }
        VTCompressionSessionCompleteFrames(s!, untilPresentationTimeStamp: .invalid)
        streams = out.all
        let dec = PictureDecoder(nil)
        var good = 0, session: VTDecompressionSession?
        for d in streams {
            guard let b = dec.sample(d) else { return false }
            if session == nil { VTDecompressionSessionCreate(allocator: nil, formatDescription: CMSampleBufferGetFormatDescription(b)!, decoderSpecification: nil, imageBufferAttributes: [kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA] as CFDictionary, outputCallback: nil, decompressionSessionOut: &session) }
            VTDecompressionSessionDecodeFrame(session!, sampleBuffer: b, flags: [], infoFlagsOut: nil) { status, _, img, _, _ in
                guard status == noErr, let img else { return }
                CVPixelBufferLockBaseAddress(img, .readOnly)
                let q = CVPixelBufferGetBaseAddress(img)!.advanced(by: CVPixelBufferGetBytesPerRow(img) * 320 + 130 * 4).assumingMemoryBound(to: UInt8.self)
                if q[2] > 200 && q[0] < 90 { good += 1 } // orange
                CVPixelBufferUnlockBaseAddress(img, .readOnly)
            }
        }
        if let session { VTDecompressionSessionWaitForAsynchronousFrames(session) }
        return streams.count == 6 && good == 6
    }

    final class Collector { let pipe = Pipe(); private let l = NSLock(); private var d: [Data] = []; func add(_ x: Data) { l.withLock { d.append(x) } }; var all: [Data] { l.withLock { d } } }
}
