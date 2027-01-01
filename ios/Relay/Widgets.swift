import SwiftUI
import WidgetKit

/// Keeps the widgets up to date. They can't reach the Mac or your messages;
/// they only see what is written here.
@MainActor
enum Glances {
    private static var pending: Task<Void, Never>?
    private static var last = Glance.load()

    /// Soon, once things have settled.
    static func touch() {
        pending?.cancel()
        pending = Task { try? await Task.sleep(nanoseconds: 1_200_000_000); if !Task.isCancelled { await write() } }
    }

    static func clear() {
        pending?.cancel()
        last = Glance()
        Glance.erase()
        WidgetCenter.shared.reloadAllTimelines()
    }

    /// The chats picked in widgets, which stay in even when they go quiet.
    private static func chosen() async -> Set<String> {
        guard #available(iOS 17.0, *) else { return [] }
        let l: [WidgetInfo] = await withCheckedContinuation { k in WidgetCenter.shared.getCurrentConfigurations { k.resume(returning: (try? $0.get()) ?? []) } }
        return Set(l.flatMap { w -> [String] in
            (w.widgetConfigurationIntent(of: ChoosePeople.self)?.people ?? []).map(\.id) + [w.widgetConfigurationIntent(of: ChoosePerson.self)?.person?.id].compactMap { $0 }
        })
    }

    static func write() async {
        let app = AppModel.shared, style = Style.shared
        guard app.paired, !app.fresh, Glance.folder != nil else { return }
        let picked = await chosen()
        func allowed(_ c: Chat) -> Bool { !c.isPrivate && !c.isChannel && !c.isCommunity }
        let list = Array(app.list.prefix(80)), more = picked.compactMap { app.chats[$0] }.filter { c in allowed(c) && !list.contains { $0.jid == c.jid } }
        var g = Glance(), faces = Set<String>()
        for (n, c) in (list + more).enumerated() {
            var i = Glance.Item(id: c.jid, name: app.title(c.jid))
            i.unread = c.unreadCount > 0 ? c.unreadCount : c.hasUnread ? -1 : 0
            i.muted = c.isMuted; i.pinned = c.isPinned; i.group = c.isGroup
            i.at = Date(timeIntervalSince1970: Double(c.ts) / 1000)
            if style.prefs.widgetWords, let l = c.last {
                let w = Formatter.plain(describe(kind: l.kind, text: l.text ?? "", file: l.file, revoked: l.revoked ?? false)).replacingOccurrences(of: "\n", with: " ")
                i.words = String(((l.fromMe ?? false) ? "You: " : c.isGroup && !l.sender.isEmpty ? app.name(l.sender) + ": " : "") + w.prefix(140))
            }
            let t = UIColor(Theme.color(for: c.jid))
            i.tint = [UIUserInterfaceStyle.light, .dark].map { Color(uiColor: t.resolvedColor(with: UITraitCollection(userInterfaceStyle: $0))).hex }
            i.face = await face(c, big: picked.contains(c.jid), fetch: n < 30 || picked.contains(c.jid))
            if let f = i.face { faces.insert(f) }
            if Task.isCancelled { return }
            g.items.append(i)
        }
        func paint(_ p: Palette) -> Glance.Paint { .init(accent: p.accent, back: p.bar, onAccent: Theme.on(p.accent)) }
        g.light = paint(style.look.light); g.dark = paint(style.look.dark); g.shape = style.look.avatars
        guard app.paired else { return } // disconnected meanwhile
        var same = g; same.at = last.at
        let news = same != last
        g.at = app.connection == .online || last.at == .distantPast ? Date() : last.at
        guard news || g.at.timeIntervalSince(last.at) > 900 else { return }
        last = g
        g.save()
        if let d = Glance.face(""), let l = try? FileManager.default.contentsOfDirectory(atPath: d.path) { for f in l where !faces.contains(f) { try? FileManager.default.removeItem(at: d.appendingPathComponent(f)) } }
        WidgetCenter.shared.reloadAllTimelines()
    }

    /// A small copy of a chat's photo.
    private static func face(_ c: Chat, big: Bool, fetch: Bool) async -> String? {
        let app = AppModel.shared, own = Style.shared.prefs.touches[c.jid]?.photo, gray = Style.shared.look.tone == "gray"
        let n = Files.hash("\(c.jid)|\(own ?? c.avatar ?? "")|\(big)|\(gray)") + ".jpg"
        guard let u = Glance.face(n) else { return nil }
        if FileManager.default.fileExists(atPath: u.path) { return n }
        var i = own.flatMap { Style.shared.photo($0) }
        if i == nil { i = await app.files.avatar(c.jid, version: c.avatar, full: big, fetch ? app.api : nil) }
        guard let i else { return nil }
        let side: CGFloat = big ? 264 : 150
        let ok = await Task.detached(priority: .utility) { () -> Bool in
            let f = UIGraphicsImageRendererFormat(); f.scale = 1; f.opaque = true
            let k = max(side / max(i.size.width, 1), side / max(i.size.height, 1)), s = CGSize(width: i.size.width * k, height: i.size.height * k)
            let d = UIGraphicsImageRenderer(size: CGSize(width: side, height: side), format: f).jpegData(withCompressionQuality: 0.85) { _ in
                i.draw(in: CGRect(x: (side - s.width) / 2, y: (side - s.height) / 2, width: s.width, height: s.height), blendMode: gray ? .luminosity : .normal, alpha: 1)
            }
            return (try? d.write(to: u, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])) != nil
        }.value
        return ok ? n : nil
    }
}

extension AppModel {
    /// Where a tap on a widget leads.
    func go(_ p: Glance.Place) {
        guard paired else { return }
        switch p {
        case .chat(let j): if let c = chats[j], !c.isPrivate { if path != [.chat(j)] || tab != 0 { show(chat: j) } } else { tab = 0 }
        case .tab(let t): if Style.shared.prefs.tabs.contains(t) { tab = t; if t == 0 { path = [] } } else if t == 4 { tab = 0; path = [.calls] } else { tab = 0 }
        case .starred: tab = 0; path = [.starred]
        case .new: tab = 0; path = []; composing = true
        }
    }
}

struct WidgetSettings: View {
    @ObservedObject private var style = Style.shared
    var body: some View {
        Form { Group {
            Section {
                line("person.2", "People", "Two, four or eight people you pick. Tap one to open the chat.")
                line("person.crop.circle", "One person", "A single chat, also for the Lock Screen.")
                line("list.bullet", "Chats", "Recent, unread or pinned chats.")
                line("message", "Unread", "How many chats are waiting, also for the Lock Screen.")
                line("square.grid.2x2", "Shortcuts", "New chat, updates, calls and starred messages.")
            } header: { Text("What there is") } footer: { Text("Hold an empty spot on your Home Screen, tap Edit, then Add Widget, and search for Relay. To pick people, hold the widget and choose Edit Widget. Needs iOS 17 or later.").font(.footnote) }
            Section { Toggle("Show messages in widgets", isOn: $style.prefs.widgetWords) } footer: { Text("Off, widgets only show names, photos and unread counts. On, the Chats widget also shows the last message, to anyone who can see your screen. Locked chats never appear. Widgets use your theme's colors, and update while Relay is open and now and then in the background.").font(.footnote) }
        }.listRowBackground(Theme.theirs) }.themed().navigationTitle("Widgets").navigationBarTitleDisplayMode(.inline).tint(Theme.accent)
        .onChange(of: style.prefs.widgetWords) { _ in Glances.touch() }
    }
    private func line(_ i: String, _ t: String, _ d: String) -> some View {
        HStack(spacing: 14) { Image(systemName: i).font(.title3).foregroundStyle(Theme.accent).frame(width: 30); VStack(alignment: .leading, spacing: 2) { Text(t); Text(d).font(.footnote).foregroundStyle(Theme.faint) } }
    }
}
