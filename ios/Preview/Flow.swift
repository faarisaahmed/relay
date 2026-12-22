import SwiftUI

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

    func until(_ seconds: Double = 8, _ f: () async -> Bool) async -> Bool {
        let end = Date().addingTimeInterval(seconds)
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

        style.prefs.hideRead = true
        app.send(SendRequest(chat: jid, text: "ping")) // the demo answers, which makes the chat unread
        check("unread arrives", await until { app.chats[jid]?.hasUnread ?? false })
        app.markRead(jid)
        check("quiet reading clears the badge", await until { let c: Delta? = try? await app.api?.get("sync", ["since": "0", "epoch": "0"]); return c?.chats?.first { $0.jid == jid }?.unreadCount == 0 })
        style.look = Look(); style.prefs = Prefs(); style.save()
    }

    /// The script stops the bridge after "ready" appears and restarts it after "sent".
    func offline(_ dir: String) async {
        func mark(_ s: String) { FileManager.default.createFile(atPath: dir + "/" + s, contents: nil) }
        let chat = ChatModel(jid, app)
        check("connected first", await until { chat.loaded && app.connection == .online })
        mark("ready")
        check("notices the bridge is gone", await until(20) { app.connection != .online })
        let ids = (1...3).map { n -> String in let q = SendRequest(chat: jid, text: "offline \(n)"); app.send(q); return q.id }
        await Preview.wait(1.5)
        check("waiting in the outbox", app.cache.queued().map(\.req.id) == ids, "\(app.cache.queued().count)")
        mark("sent")
        let t = Date()
        check("delivered after reconnecting", await until(30) { app.cache.queued().isEmpty && ids.allSatisfy { (chat.message($0)?.status ?? 0) >= 1 } }, String(format: "%.1f s", Date().timeIntervalSince(t)))
        let l: [Message] = (try? await app.api?.get("messages", ["chat": jid])) ?? []
        check("once each, in order", l.filter { $0.text?.hasPrefix("offline ") ?? false }.reversed().map(\.id) == ids)
    }
}
