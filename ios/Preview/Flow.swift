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

extension Flow {
    /// Calls against the demo bridge, which answers and plays back what it hears.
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
