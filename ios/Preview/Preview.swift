import SwiftUI

/// Runs the real app on the Mac at iPhone size and photographs it. Only
/// built by preview.sh, never part of the iPhone app.
@MainActor
enum Preview {
    private static var started = false
    static func run(_ app: AppModel) async {
        guard !started else { return } // the main view appears again after every full-screen page
        started = true
        setvbuf(stdout, nil, _IOLBF, 0) // so a run that is cut off still shows what happened
        guard let dir = ProcessInfo.processInfo.environment["RELAY_SNAP"] else { return }
        Style.shared.look = Look(); Style.shared.prefs = Prefs()
        let steps = (ProcessInfo.processInfo.environment["RELAY_STEPS"] ?? "list").split(separator: ",").map(String.init)
        let scene = UIApplication.shared.connectedScenes.first as? UIWindowScene
        let size = CGSize(width: 393, height: 852)
        scene?.sizeRestrictions?.minimumSize = size
        scene?.sizeRestrictions?.maximumSize = size
        scene?.windows.first?.overrideUserInterfaceStyle = ProcessInfo.processInfo.environment["RELAY_DARK"] == nil ? .light : .dark
        let t0 = Double(ProcessInfo.processInfo.environment["RELAY_T0"] ?? "") ?? Date().timeIntervalSince1970
        func since() -> Int { Int((Date().timeIntervalSince1970 - t0) * 1000) }
        print("window up after", since(), "ms with", app.list.count, "chats from the cache")
        for _ in 0..<100 where app.list.isEmpty { await wait(0.1) }
        for _ in 0..<500 where app.connection != .online { await wait(0.02) }
        print("online after", since(), "ms")
        await wait(1.2)
        for s in steps {
            let p = s.split(separator: "=", maxSplits: 1).map(String.init)
            switch p[0] {
            case "chat": app.tab = 0; app.path = [.chat(p[1])]
            case "info": app.tab = 0; app.path = [.info(p[1])]
            case "gallery": app.tab = 0; app.path = [.gallery(p[1])]
            case "tab": app.path = []; app.tab = Int(p[1]) ?? 0
            case "send": app.send(SendRequest(chat: app.visibleChat ?? "", text: p[1]))
            case "calls": await Flow(app).calls(); continue
            case "dial": Calls.shared.start(p[1], video: false)
            case "film": Calls.shared.start(p[1], video: true)
            case "rung": Task { try? await app.api?.act("call", ["action": "ring", "chat": .s(p[1]), "on": false]) }
            case "answer": Calls.shared.answer()
            case "shrink": Calls.shared.open = false
            case "hangup": Calls.shared.hangUp()
            case "wait": await wait(Double(p[1]) ?? 1); continue
            case "scroll": if let t = table() { t.setContentOffset(CGPoint(x: 0, y: CGFloat(Double(p[1]) ?? 0)), animated: false) }
            case "fps": await fps(); continue
            case "updates": await Flow(app).updates(); continue
            case "news": app.tab = 1; app.updates = [.chat(p[1])]
            case "newsinfo": app.tab = 1; app.updates = [.info(p[1])]
            case "calls2": app.tab = 4
            case "broadcast": Style.shared.prefs.broadcasts = [Broadcast(name: "Neighbours", people: ["15550100000@s.whatsapp.net", "15550100001@s.whatsapp.net", "15550100002@s.whatsapp.net"])]; app.tab = 0; app.path = [.broadcasts]
            case "nobody": Calls.shared.start("15550100002@s.whatsapp.net", video: false); await wait(0.4); if var c = Calls.shared.call { c.phase = "ended"; c.reason = "unanswered"; Calls.shared.update(c) }
            case "party": await Flow(app).party()
            case "fourth": await Flow(app).fourth(); continue
            case "safety": await Flow(app).safety(); continue
            case "cover": Shield.shared.cover()
            case "more": await Flow(app).more(); continue
            case "groups": await Flow(app).groups(); continue
            case "place": app.tab = 3; app.places = [.community(p[1])]
            case "placeinfo": app.tab = 3; app.places = [.info(p[1])]
            case "catchup": app.tab = 0; app.path = [.catchup]
            case "invite": app.invitation = .init(code: "https://chat.whatsapp.com/abc"); await wait(2); if let v = window()?.rootViewController?.presentedViewController { print("sheet:", v.view.bounds.size, "in front:", v.view.window != nil) }
            case "later": app.schedule(SendRequest(chat: p[1], text: "Happy birthday! 🎂", at: Int64(Date().timeIntervalSince1970 * 1000) + 86_400_000)); await wait(0.8)
            case "say": app.send(SendRequest(chat: app.visibleChat ?? "", event: Event(name: p[1], start: Int64(Date().timeIntervalSince1970 * 1000) + 200_000_000, place: "Pier 4")))
            case "custom": await Flow(app).custom(); continue
            case "flow": await Flow(app).run(); continue
            case "offline": await Flow(app).offline(dir); continue
            case "hold": hold()
            case "times": // how long the app itself waits for each request
                for r in ["ping", "health", "catchup", "starred", "later", "health"] {
                    let t = Date()
                    var why = "ok"
                    do { _ = try await app.api?.download(r, [:], to: FileManager.default.temporaryDirectory.appendingPathComponent("t")) } catch { why = "\(error) cancelled=\(Task.isCancelled)" }
                    print("time", r, why, Int(Date().timeIntervalSince(t) * 1000), "ms")
                }
                continue
            case "once":
                let l: [Message]? = try? await app.api?.get("messages", ["chat": p[1], "n": "50"])
                guard let m = l?.first(where: { $0.once }) else { print("no view-once message"); continue }
                onceShown = m
                page("once", app)
                await wait(1.5)
                let after: [Message]? = try? await app.api?.get("messages", ["chat": p[1], "n": "50"])
                print("once: recorded", UIScreen.main.isCaptured, "used up", after?.first { $0.id == m.id }?.opened ?? false)
            case "album":
                for h in [0.05, 0.3, 0.55, 0.8, 0.95] {
                    let u = app.files.newOutgoing("jpg"), q = SendRequest(chat: app.visibleChat ?? "", kind: "image", name: "a.jpg", mime: "image/jpeg")
                    try? UIGraphicsImageRenderer(size: CGSize(width: 400, height: 300)).image { c in UIColor(hue: h, saturation: 0.45, brightness: 0.8, alpha: 1).setFill(); c.fill(CGRect(x: 0, y: 0, width: 400, height: 300)) }.jpegData(compressionQuality: 0.8)?.write(to: u)
                    var m = Message(id: q.id, chat: q.chat, sender: app.me, ts: 0, kind: "image", status: 0, seq: 0)
                    m.media = Media(mime: "image/jpeg", w: 400, h: 300)
                    app.send(q, preview: m, file: u)
                }
                await wait(2)
            case "pick": (table()?.delegate as? TableController)?.previewPick()
            case "theme": if let t = Look.presets.first(where: { $0.name == p[1] }) { Style.shared.look = Style.shared.look.applying(t) }
            case "page": app.tab = 0; app.path = []; page(p[1], app)
            case "feel": if let f = Feel.all.first(where: { $0.look.name == p[1] }) { Style.shared.wear(f); scene?.windows.first?.overrideUserInterfaceStyle = f.mode == "dark" ? .dark : f.mode == "light" ? .light : ProcessInfo.processInfo.environment["RELAY_DARK"] == nil ? .light : .dark }
            case "font": Style.shared.look.font = p[1]
            case "float": Style.shared.prefs.menuStyle = "floating"; Style.shared.prefs.menuLabels = p.count < 2; if p.count > 1 { Style.shared.prefs.menu = [0, 5, 4, 6, 2] }
            case "cards": Style.shared.look.cards = true
            case "pet": let j = "15550100000@s.whatsapp.net"; app.rename(j, "Mayday"); Style.shared.touch(j) { $0.emoji = "🌻"; $0.color = 1 }
            case "odd": Style.shared.look.groupAvatars = true; Style.shared.look.oneSide = true; Style.shared.look.textScale = 1.2; Style.shared.look.avatars = "rounded"
            default: app.path = []; app.tab = 0
            }
            await wait(1.6)
            snap(dir + "/" + s.filter { $0.isLetter || $0.isNumber }.prefix(24) + ".png")
            // With a file called "shoot" in the folder, each screen stays until something outside has photographed it.
            let shot = dir + "/" + s.filter { $0.isLetter || $0.isNumber }.prefix(24) + ".ok"
            if FileManager.default.fileExists(atPath: dir + "/shoot") { for _ in 0..<100 where !FileManager.default.fileExists(atPath: shot) { await wait(0.1) } }
        }
        print("messages loaded:", table()?.numberOfRows(inSection: 0) ?? 0)
        exit(0)
    }

    static var onceShown: Message?

    /// Shows a settings page on its own, over the app.
    static func page(_ n: String, _ app: AppModel) {
        let v: AnyView
        switch n {
        case "look": v = AnyView(LookView())
        case "feels": v = AnyView(FeelsView())
        case "font": v = AnyView(FontView())
        case "menu": v = AnyView(MenuSettings())
        case "nicks": v = AnyView(NicknamesView())
        case "nick": v = AnyView(PersonLook(jid: "15550100000@s.whatsapp.net"))
        case "settings": v = AnyView(SettingsView())
        case "colours": v = AnyView(ColoursView())
        case "wallpaper": v = AnyView(WallpaperEditor(title: "Wallpaper", w: Binding(get: { Style.shared.look.wallpaper }, set: { Style.shared.look.wallpaper = $0 })))
        case "bubbles": v = AnyView(BubblesView())
        case "icons": v = AnyView(IconsView())
        case "list": v = AnyView(ListSettings())
        case "write": v = AnyView(StatusWriter())
        case "follow": v = AnyView(FollowChannel())
        case "mystatus": v = AnyView(StatusPreview())
        case "join": v = AnyView(InviteSheet(ref: .init(code: "x")))
        case "once": v = AnyView(OnceView(m: onceShown!))
        case "code": v = AnyView(MyCode())
        case "gifs": v = AnyView(GifPicker { _, _ in })
        case "trip": v = AnyView(ArrivalMaker(chat: "15550100000@s.whatsapp.net"))
        case "follow2": v = AnyView(FollowChannel())
        case "newchat": v = AnyView(NewChat())
        case "link": v = AnyView(LinkSheet(url: "https://call.whatsapp.com/video/demo123"))
        case "mac": v = AnyView(MacView())
        case "profile": v = AnyView(ProfileView())
        case "event": v = AnyView(EventMaker { _ in })
        case "poll": v = AnyView(PollMaker { _ in })
        case "time": v = AnyView(TimePicker(title: "Send later", button: "Schedule") { _ in })
        case "scheduled": v = AnyView(LaterView())
        case "requests": v = AnyView(Requests(jid: "120363000000000012@g.us"))
        case "privacy": v = AnyView(PrivacySettings())
        case "secrets": v = AnyView(SecretsView())
        case "mac": v = AnyView(MacView())
        default: v = AnyView(ChattingSettings())
        }
        let c = UIHostingController(rootView: NavigationStack { v }.environmentObject(app))
        c.modalPresentationStyle = .fullScreen
        let w = window()
        let root = w?.rootViewController
        if root?.presentedViewController != nil { root?.dismiss(animated: false) { root?.present(c, animated: false) } } else { root?.present(c, animated: false) }
    }

    static func wait(_ s: Double) async { try? await Task.sleep(nanoseconds: UInt64(s * 1e9)) }

    static func window() -> UIWindow? { (UIApplication.shared.connectedScenes.first as? UIWindowScene)?.windows.first }

    static func snap(_ path: String) {
        guard let w = window() else { return print("no window") }
        let i = UIGraphicsImageRenderer(bounds: w.bounds).image { _ in w.drawHierarchy(in: w.bounds, afterScreenUpdates: true) }
        try? i.pngData()?.write(to: URL(fileURLWithPath: path))
        print("saved", path)
    }

    static func table() -> UITableView? { find(window()) }

    static func find(_ v: UIView?) -> UITableView? {
        if let t = v as? UITableView, t.transform.d == -1 { return t }
        for s in v?.subviews ?? [] { if let t = find(s) { return t } }
        return nil
    }

    static func hold() {
        guard let t = table(), let c = t.cellForRow(at: IndexPath(row: 1, section: 0)), let vc = t.delegate as? TableController else { return }
        vc.previewHold(c)
    }

    /// Scrolls the open chat hard and reports how long frames take.
    static func fps() async {
        guard let t = table() else { return print("no table") }
        let m = Meter()
        let end = Date().addingTimeInterval(4)
        while Date() < end { t.contentOffset.y = min(t.contentOffset.y + 45, max(0, t.contentSize.height - t.bounds.height)); await m.frame() }
        print(m.report())
    }

    final class Meter {
        private var k: CheckedContinuation<Void, Never>?
        private var link: CADisplayLink?
        private var last = 0.0, gaps: [Double] = []
        init() { link = CADisplayLink(target: self, selector: #selector(tick)); link?.add(to: .main, forMode: .common) }
        @objc func tick(_ l: CADisplayLink) { if last > 0 { gaps.append(l.timestamp - last) }; last = l.timestamp; k?.resume(); k = nil }
        func frame() async { await withCheckedContinuation { k = $0 } }
        func report() -> String { link?.invalidate(); let s = gaps.sorted(); return String(format: "scroll: %d frames, median %.1f ms, 95th %.1f ms, worst %.1f ms", s.count, s[s.count / 2] * 1000, s[s.count * 95 / 100] * 1000, (s.last ?? 0) * 1000) }
    }
}

/// Shows your own status without a tap.
struct StatusPreview: View {
    @EnvironmentObject var app: AppModel
    @State private var mine: [Message] = []
    var body: some View {
        ZStack { Color.black; if !mine.isEmpty { StatusView(who: .init(id: app.me, items: mine), start: 0) { _ in } } }
            .task {
                do { let l: [Message] = try await app.api!.get("status"); mine = l.filter { $0.mine && !$0.isRevoked }; print("own statuses:", mine.count, mine.map(\.kind)) } catch { print("status failed:", error) }
            }.toolbar(.hidden, for: .navigationBar)
    }
}
