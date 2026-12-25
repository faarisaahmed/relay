import SwiftUI

struct ChatView: View {
    @StateObject private var chat: ChatModel
    @EnvironmentObject var app: AppModel
    @FocusState private var typing: Bool
    @State private var held: Held?
    @State private var away = false
    @State private var viewing: Message?
    @State private var document: Doc?
    @State private var forwarding: Message?
    @State private var info: Message?
    @State private var deleting: Message?
    @State private var searching = false
    @State private var showEmoji: Message?
    @State private var once: Message?
    @State private var pinning: Message?
    @State private var remind: Message?
    @State private var canceling: Message?
    @State private var forwardAll = false
    @State private var deleteAll = false
    @State private var translating: String?

    struct Held { var m: Message; var image: UIImage; var frame: CGRect }
    struct Doc: Identifiable { var id: String { url.path }; var url: URL; var title: String }

    init(jid: String, app: AppModel) { _chat = StateObject(wrappedValue: ChatModel(jid, app)) }

    private var record: Chat? { app.chats[chat.jid] }
    private var thread: Bool { chat.jid.isThread }

    var body: some View {
        dialogs
        .sheet(item: $forwarding) { m in Forward(list: chat.album(of: m)).environmentObject(app) }
        .sheet(item: $info) { m in MessageInfo(m: m).environmentObject(app) }
        .sheet(isPresented: $searching) { ChatSearch(chat: chat).environmentObject(app) }
        .sheet(item: $showEmoji) { m in EmojiPicker { chat.react(m, $0) } }
        .confirmationDialog(deleting.map { chat.album(of: $0).count > 1 } ?? false ? "Delete these photos?" : "Delete message?", isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }), titleVisibility: .visible, presenting: deleting) { m in
            let all = chat.album(of: m)
            if canRevoke(m) { Button("Delete for everyone", role: .destructive) { all.forEach { chat.delete($0, everyone: true) } } }
            Button("Delete for me", role: .destructive) { all.forEach { chat.delete($0, everyone: false) } }
        }
    }

    // Kept in parts so the compiler can check each quickly.
    private var screen: some View {
        VStack(spacing: 0) {
            if app.connection == .offline || (app.state.map { $0.wa != "connected" } ?? false) { ConnectionBar() }
            if thread { RootBar(jid: chat.jid) } else { PinBar(chat: chat) }
            ZStack(alignment: .bottomTrailing) {
                MessageTable(chat: chat) { m, i, f in typing = false; held = Held(m: m, image: i, frame: f) } onOpen: { open($0) } onAway: { a in withAnimation(.easeOut(duration: 0.15)) { away = a } }
                if !chat.loaded && chat.rows.isEmpty { ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity) }
                if chat.loaded && chat.rows.isEmpty { Text(thread ? "No replies yet" : "No messages yet. Say hello!").foregroundStyle(Theme.faint).frame(maxWidth: .infinity, maxHeight: .infinity) }
                if chat.loadingOlder { ProgressView().padding(8).background(.regularMaterial, in: Circle()).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top).padding(.top, 8) }
                if away { downButton }
            }
            if !thread && !chat.picking { StrangerCard(chat: chat); LaterBar(jid: chat.jid) }
            if chat.picking { pickBar } else if record?.readOnly ?? false {
                Text(record?.isChannel ?? false ? "Only this channel's admins can post." : record?.isNews ?? false ? "Only community admins can post here. You can reply to and react to announcements." : "Only admins can send messages here, or you're no longer in this group.").font(.footnote).foregroundStyle(Theme.faint).multilineTextAlignment(.center).padding(14).frame(maxWidth: .infinity).background(Theme.bar)
            } else { Composer(chat: chat, focus: $typing) }
        }
        .background(WallpaperView(w: Style.shared.wallpaper(chat.jid.group)).ignoresSafeArea())
        .navigationBarTitleDisplayMode(.inline)
        .toolbarBackground(Theme.bar, for: .navigationBar).toolbarBackground(.visible, for: .navigationBar)
        .toolbar(.hidden, for: .tabBar)
        .toolbar {
            ToolbarItem(placement: .principal) { header }
            if callable { ToolbarItem(placement: .primaryAction) { CallMenu(jid: chat.jid) } }
            if !thread { ToolbarItem(placement: .primaryAction) { Button { searching = true } label: { Image(systemName: "magnifyingglass") }.accessibilityLabel("Search this chat") } }
        }
    }

    private var live: some View {
        screen
        .onAppear { chat.visible = true }.onDisappear { chat.visible = false }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in chat.seen() }
        .onChange(of: app.namesVersion) { _ in chat.namesChanged() }
        .overlay { if let h = held { HoldMenu(held: h, chat: chat, close: { held = nil }, act: act).transition(.opacity) } }
        .animation(.easeOut(duration: 0.14), value: held?.m.id)
        .fullScreenCover(item: $viewing) { m in Viewer(items: chat.messages.reversed().filter { ["image", "video", "ptv"].contains($0.kind) && !$0.isRevoked && $0.viewOnce != true }, at: m.id).environmentObject(app) }
        .sheet(item: $document) { QuickLook(url: $0.url, title: $0.title).ignoresSafeArea() }
    }

    private var choosing: some View {
        live
        .translates($translating)
        .sheet(item: $chat.reactors) { m in Reactors(list: chat.album(of: m).flatMap { $0.reactions ?? [] }).environmentObject(app) }
        .sheet(isPresented: $forwardAll, onDismiss: { chat.pick(nil) }) { Forward(list: chat.picked).environmentObject(app) }
        .confirmationDialog("Delete \(chat.picks.count) messages?", isPresented: $deleteAll, titleVisibility: .visible) {
            let l = chat.picked
            if l.allSatisfy(canRevoke) { Button("Delete for everyone", role: .destructive) { chat.pick(nil); l.forEach { chat.delete($0, everyone: true) } } }
            Button("Delete for me", role: .destructive) { chat.pick(nil); l.forEach { chat.delete($0, everyone: false) } }
        }
    }

    private var dialogs: some View {
        choosing
        .fullScreenCover(item: $once) { m in OnceView(m: m).environmentObject(app) }
        .sheet(item: $remind) { m in TimePicker(title: "Remind me", button: "Set reminder") { d in Task { let ok = await Reminders.add(m, at: d, title: app.title(chat.jid.group), text: app.summary(m)); app.toast = ok ? "You'll be reminded " + Clock.full(d) : "Allow notifications for Relay in Settings to get reminders." } } }
        .confirmationDialog("Pin for everyone in this chat", isPresented: Binding(get: { pinning != nil }, set: { if !$0 { pinning = nil } }), titleVisibility: .visible, presenting: pinning) { m in Button("24 hours") { app.pin(m, days: 1) }; Button("7 days") { app.pin(m, days: 7) }; Button("30 days") { app.pin(m, days: 30) } }
        .confirmationDialog("Cancel this event? Everyone will see that it's off.", isPresented: Binding(get: { canceling != nil }, set: { if !$0 { canceling = nil } }), titleVisibility: .visible, presenting: canceling) { m in Button("Cancel event", role: .destructive) { app.run { try await $0.act("event/cancel", ["chat": .s(m.chat), "id": .s(m.id)]) } }; Button("Keep it", role: .cancel) {} }
    }

    private func canRevoke(_ m: Message) -> Bool { (m.mine && m.date.timeIntervalSinceNow > -60 * 3600 || chat.isGroup && chat.isAdmin) && !m.isRevoked && m.status > Status.pending }

    private var callable: Bool { Style.shared.prefs.callButton && chat.jid != app.me && record?.isChannel != true && record?.readOnly != true && record?.isNews != true && !thread }

    private var header: some View {
        Button { typing = false; if !thread { app.push(.info(chat.jid)) } } label: {
            HStack(spacing: 9) {
                Avatar(jid: chat.jid.group, size: 34)
                VStack(alignment: .leading, spacing: 0) {
                    Text(record?.isNews ?? false ? app.name(chat.jid) : app.title(chat.jid)).font(.subheadline.weight(.semibold)).foregroundStyle(Color.primary).lineLimit(1)
                    if let s = subtitle { Text(s).font(.caption2).foregroundStyle(app.typing[chat.jid] != nil ? Theme.accent : Theme.faint).lineLimit(1) }
                }
            }.frame(maxWidth: 240, alignment: .leading)
        }.accessibilityHint("Shows details")
    }

    private var subtitle: String? {
        if thread { return app.name(chat.jid.group) }
        if let t = app.typing[chat.jid] {
            let what = t.audio ? "recording…" : "typing…"
            return record?.isGroup ?? false ? "\(app.name(t.sender)) is \(what)" : what
        }
        if let p = app.presence[chat.jid] {
            if p.online { return "online" }
            if let l = p.lastSeen { return "last seen \(Clock.full(l))" }
        }
        if let c = record, c.isChannel { return followers(c.followers) }
        if record?.isNews ?? false { return "Announcements" }
        if let p = record?.parent, record?.isNews != true, let c = app.chats[p] { return app.name(c.jid) }
        return record?.isGroup ?? false ? "Tap for group details" : nil
    }

    private var pickBar: some View {
        let l = chat.picked, words = l.filter { !$0.body.isEmpty }
        return HStack(spacing: 18) {
            Button("Cancel") { chat.pick(nil) }.fixedSize()
            Spacer(minLength: 0)
            Text("\(l.count) selected").font(.subheadline).foregroundStyle(Theme.faint).fixedSize()
            Spacer(minLength: 0)
            Button { Reveal.shared.with(words) { Clip.copy(words.map { app.readable($0.body, $0.mentions) }.joined(separator: "\n"), secret: words.contains(where: \.hides)); chat.pick(nil) } } label: { Image(systemName: "doc.on.doc") }.accessibilityLabel("Copy").disabled(words.isEmpty)
            Button { l.filter { !$0.isStarred }.forEach(chat.star); chat.pick(nil) } label: { Image(systemName: "star") }.accessibilityLabel("Star").disabled(l.isEmpty)
            Button { forwardAll = true } label: { Image(systemName: "arrowshape.turn.up.right") }.accessibilityLabel("Forward").disabled(l.isEmpty || l.contains { $0.once || $0.isRevoked || ["poll", "event", "invite", "unsupported"].contains($0.kind) })
            Button { deleteAll = true } label: { Image(systemName: "trash") }.tint(.red).accessibilityLabel("Delete").disabled(l.isEmpty)
        }.tint(Theme.accent).padding(.horizontal, 16).frame(height: 52).background(Theme.bar.ignoresSafeArea(edges: .bottom))
    }

    private var downButton: some View {
        Button { if let f = chat.rows.first { chat.jump = .init(id: f.id, flash: false) } } label: {
            Image(systemName: "chevron.down").font(.body.weight(.semibold)).foregroundStyle(Theme.accent).frame(width: 40, height: 40).background(Theme.bar, in: Circle()).shadow(color: .black.opacity(0.18), radius: 4, y: 1)
                .overlay(alignment: .top) { if chat.missed > 0 { Text("\(chat.missed)").font(.caption2.weight(.bold)).foregroundStyle(Theme.onAccent).padding(.horizontal, 6).padding(.vertical, 2).background(Theme.accent, in: Capsule()).offset(y: -9) } }
        }.padding(12).accessibilityLabel("Go to newest message")
    }

    private func open(_ m: Message) {
        typing = false
        if m.once { once = m; return }
        if m.kind != "document" { viewing = m; return }
        Task { do { document = Doc(url: try await app.files.file(m, app.api), title: m.media?.file ?? "Document") } catch { app.toast = error.localizedDescription } }
    }

    private func act(_ a: HoldMenu.Action, _ m: Message) {
        held = nil
        switch a {
        case .reply: chat.answer(m)
        case .pin: if m.isPinned { app.pin(m, days: 0) } else { pinning = m }
        case .remind: remind = m
        case .cancel: canceling = m
        case .copy: Reveal.shared.with([m]) { Clip.copy(app.readable(m.body, m.mentions), secret: m.hides) }
        case .forward: forwarding = m
        case .edit: Reveal.shared.with([m]) { chat.reply = nil; chat.editing = m }
        case .star: chat.star(m)
        case .info: info = m
        case .delete: deleting = m
        case .retry: app.retry(m)
        case .privately: app.carry = m; app.push(.chat(m.sender))
        case .select: chat.pick(m)
        case .translate: Reveal.shared.with([m]) { translating = app.readable(m.body, m.mentions) }
        case .emoji: showEmoji = m
        }
    }
}

/// Reactions and actions around a message you're holding.
struct HoldMenu: View {
    enum Action { case reply, copy, forward, edit, star, info, delete, retry, privately, emoji, pin, remind, cancel, select, translate }
    let held: ChatView.Held
    @ObservedObject var chat: ChatModel
    let close: () -> Void
    let act: (Action, Message) -> Void
    @EnvironmentObject var app: AppModel

    private var items: [(Action, String, String)] {
        let m = held.m
        if m.status == Status.failed && m.mine { return [(.retry, "Try again", "arrow.clockwise"), (.copy, "Copy", "doc.on.doc"), (.delete, "Delete", "trash")] }
        if m.isRevoked || m.kind == "unsupported" { return [(.delete, "Delete", "trash")] }
        if m.post != nil {
            return (m.body.isEmpty ? [] : [(.copy, "Copy", "doc.on.doc")]) + (m.kind == "poll" ? [] : [(.forward, "Forward", "arrowshape.turn.up.right")]) + (m.mine ? [(.delete, "Delete", "trash")] : [])
        }
        let c = chat.record, news = c?.isNews ?? false
        var out: [(Action, String, String)] = c?.readOnly != true || news ? [(.reply, "Reply", "arrowshape.turn.up.left")] : []
        if chat.isGroup && !m.mine { out.append((.privately, "Reply privately", "person")) }
        if !m.body.isEmpty { out.append((.copy, "Copy", "doc.on.doc")) }
        if !m.once && !["poll", "event", "invite"].contains(m.kind) { out.append((.forward, "Forward", "arrowshape.turn.up.right")) }
        if m.mine && ["text", "image", "video", "document"].contains(m.kind) && m.date.timeIntervalSinceNow > -15 * 60 && m.status > 0 { out.append((.edit, "Edit", "pencil")) }
        if !m.body.isEmpty, Translate.works { out.append((.translate, "Translate", "character.bubble")) }
        out.append((.star, m.isStarred ? "Unstar" : "Star", m.isStarred ? "star.slash" : "star"))
        if !chat.jid.isThread, m.seq > 0, c?.readOnly != true { out.append((.pin, m.isPinned ? "Unpin" : "Pin", m.isPinned ? "pin.slash" : "pin")) }
        out.append((.remind, "Remind me", "alarm"))
        if m.mine, m.event != nil, m.event?.canceled != true { out.append((.cancel, "Cancel event", "calendar.badge.minus")) }
        if m.mine { out.append((.info, "Info", "info.circle")) }
        out.append((.select, "Select", "checkmark.circle"))
        out.append((.delete, "Delete", "trash"))
        return out
    }

    var body: some View {
        GeometryReader { g in
            let origin = g.frame(in: .global).origin, rowH: CGFloat = min(42, max(30, (g.size.height - 210) / CGFloat(items.count))), menuH = CGFloat(items.count) * rowH, canReact = !held.m.isRevoked && held.m.status > 0
            let h = min(held.frame.height, max(80, g.size.height - menuH - 110)), wanted = held.frame.minY - origin.y
            let y = min(max(wanted, canReact ? 66 : 12), g.size.height - menuH - h - 24)
            ZStack(alignment: .topLeading) {
                Rectangle().fill(.ultraThinMaterial).overlay(Color.black.opacity(0.12)).ignoresSafeArea().onTapGesture(perform: close).accessibilityLabel("Close menu").accessibilityAddTraits(.isButton)
                Image(uiImage: held.image).resizable().frame(width: held.frame.width, height: held.frame.height).frame(height: h, alignment: .top).clipped().offset(x: held.frame.minX - origin.x, y: y).allowsHitTesting(false)
                VStack(alignment: held.m.mine ? .trailing : .leading, spacing: 0) {
                    if canReact { reactions.frame(height: 50).padding(.bottom, 8) } else { Color.clear.frame(width: 1, height: 58) }
                    Color.clear.frame(height: h).allowsHitTesting(false)
                    menu(rowH).padding(.top, 8)
                }
                .frame(maxWidth: .infinity, alignment: held.m.mine ? .trailing : .leading).padding(.horizontal, 12).offset(y: y - 58)
            }
        }
    }

    private var reactions: some View {
        let mine = held.m.reactions?.first { $0.sender == app.me }?.emoji
        return HStack(spacing: 2) {
            ForEach(Array(Style.shared.prefs.quick.enumerated()), id: \.offset) { _, e in
                Button { chat.react(held.m, e); close() } label: { Text(e).font(.system(size: 27)).frame(width: 42, height: 42).background(mine == e ? Theme.accent.opacity(0.25) : .clear, in: Circle()) }.buttonStyle(.plain)
            }
            Button { act(.emoji, held.m) } label: { Image(systemName: "plus").font(.body.weight(.semibold)).foregroundStyle(Theme.faint).frame(width: 38, height: 38).background(Theme.chip, in: Circle()) }.buttonStyle(.plain).accessibilityLabel("More reactions")
        }.padding(.horizontal, 6).background(Theme.bar, in: Capsule()).shadow(color: .black.opacity(0.15), radius: 10, y: 3)
    }

    private func menu(_ h: CGFloat) -> some View {
        VStack(spacing: 0) {
            ForEach(Array(items.enumerated()), id: \.offset) { i, x in
                Button { act(x.0, held.m) } label: { HStack { Text(x.1); Spacer(); Image(systemName: x.2) }.padding(.horizontal, 15).frame(height: h).contentShape(Rectangle()) }
                    .buttonStyle(.plain).foregroundStyle(x.0 == .delete ? Color.red : .primary)
                if i < items.count - 1 { Divider() }
            }
        }.frame(width: 232).background(Theme.bar, in: RoundedRectangle(cornerRadius: 13)).shadow(color: .black.opacity(0.15), radius: 10, y: 3)
    }
}

struct EmojiPicker: View {
    var title = "React"
    let pick: (String) -> Void
    @Environment(\.dismiss) var dismiss
    private static let all: [String] = [(0x1F600, 0x1F64F), (0x1F910, 0x1F92F), (0x1F970, 0x1F97A), (0x1F440, 0x1F4A9), (0x1F380, 0x1F393), (0x1F947, 0x1F94F), (0x1F330, 0x1F37F), (0x1F400, 0x1F43E), (0x1F680, 0x1F6A4)]
        .flatMap { r in (r.0...r.1).compactMap { UnicodeScalar($0) }.filter { $0.properties.isEmojiPresentation && !$0.properties.isEmojiModifier }.map { String($0) } }
    var body: some View {
        NavigationStack {
            ScrollView {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 44))], spacing: 6) {
                    ForEach(["🔥", "🎉", "💯", "✅", "👏", "🤝", "💪", "🫶"] + Self.all.filter { !["🔥", "🎉", "💯", "👏", "💪"].contains($0) }, id: \.self) { e in Button { pick(e); dismiss() } label: { Text(e).font(.system(size: 32)) }.buttonStyle(.plain) }
                }.padding()
            }.navigationTitle(title).navigationBarTitleDisplayMode(.inline).toolbar { Button("Cancel") { dismiss() } }
        }.presentationDetents([.medium, .large])
    }
}

struct MessageInfo: View {
    let m: Message
    @EnvironmentObject var app: AppModel
    @Environment(\.dismiss) var dismiss
    @State private var list: [ReceiptInfo]?
    var body: some View {
        NavigationStack {
            List {
                Section { Text(app.summary(m)).lineLimit(4); LabeledContent("Sent", value: Clock.full(m.date)) }
                if let list {
                    let read = list.filter { ($0.read ?? 0) > 0 }, got = list.filter { ($0.read ?? 0) == 0 }
                    if !read.isEmpty { Section(m.chat == statusChat ? "Viewed" : "Read by") { ForEach(read) { row($0, $0.read) } } }
                    if !got.isEmpty { Section("Delivered to") { ForEach(got) { row($0, $0.delivered) } } }
                    if list.isEmpty { Text(m.chat == statusChat ? "Nobody has seen this yet." : "No delivery details for this message.").foregroundStyle(Theme.faint) }
                } else { ProgressView() }
            }.navigationTitle(m.chat == statusChat ? "Seen by" : "Message info").navigationBarTitleDisplayMode(.inline).toolbar { Button("Done") { dismiss() } }
        }.task { list = (try? await app.api?.get("receipts", ["chat": m.chat, "id": m.id])) ?? [] }
    }
    private func row(_ r: ReceiptInfo, _ t: Int64?) -> some View {
        HStack { Avatar(jid: r.user, size: 34); Text(app.name(r.user)); Spacer(); if let t, t > 0 { Text(Clock.full(Date(timeIntervalSince1970: Double(t) / 1000))).font(.caption).foregroundStyle(Theme.faint) } }
    }
}

struct ChatSearch: View {
    let chat: ChatModel
    @EnvironmentObject var app: AppModel
    @Environment(\.dismiss) var dismiss
    @State private var q = ""
    @State private var found: [Message] = []
    @State private var kind = ""
    @State private var day = Date()
    var body: some View {
        NavigationStack {
            List(found) { m in Button { dismiss(); chat.go(to: m.id) } label: { FoundRow(m: m, title: app.name(m.sender)) }.buttonStyle(.plain) }
                .listStyle(.plain).overlay { if found.isEmpty && (q.count > 1 || !kind.isEmpty) { Text("Nothing found").foregroundStyle(Theme.faint) } }
                .safeAreaInset(edge: .top) { KindChips(kind: $kind).padding(.vertical, 8).background(.bar) }
                .safeAreaInset(edge: .bottom) { if q.isEmpty && kind.isEmpty { HStack { DatePicker("Go to a day", selection: $day, in: ...Date(), displayedComponents: .date); Button("Go", action: jump).buttonStyle(.borderedProminent).foregroundStyle(Theme.onAccent) }.padding(14).background(Theme.bar) } }
                .searchable(text: $q, placement: .navigationBarDrawer(displayMode: .always), prompt: "Search \(app.title(chat.jid))")
                .task(id: q + "|" + kind) {
                    try? await Task.sleep(nanoseconds: 180_000_000)
                    guard !Task.isCancelled, q.count > 1 || !kind.isEmpty else { found = []; return }
                    if let r: [Message] = try? await app.api?.get("search", ["q": q, "chat": chat.jid, "kind": kind]), !Task.isCancelled { found = r }
                }
                .navigationTitle("Search").navigationBarTitleDisplayMode(.inline).toolbar { Button("Done") { dismiss() } }
        }
    }
}

extension ChatSearch {
    /// The first message of the chosen day, or the closest before it.
    private func jump() {
        let c = Calendar.current, from = c.startOfDay(for: day), to = c.date(byAdding: .day, value: 1, to: from)!
        app.run { api in
            let l: [Message] = try await api.get("messages", ["chat": chat.jid, "before": "\(Int64(to.timeIntervalSince1970 * 1000))", "n": "200"])
            await MainActor.run {
                guard let m = l.last(where: { $0.date >= from }) ?? l.first else { app.toast = "Nothing that far back is on your Mac."; return }
                dismiss()
                chat.go(to: m.id)
            }
        }
    }
}

struct FoundRow: View {
    let m: Message
    let title: String
    @EnvironmentObject var app: AppModel
    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack { Text(title).font(.subheadline.weight(.semibold)).lineLimit(1); Spacer(); Text(Clock.list(m.date)).font(.caption).foregroundStyle(Theme.faint) }
            Text((m.mine ? "You: " : "") + app.summary(m)).font(.subheadline).foregroundStyle(Theme.faint).lineLimit(2)
        }.padding(.vertical, 3).contentShape(Rectangle())
    }
}

struct Forward: View {
    let list: [Message]
    @EnvironmentObject var app: AppModel
    @Environment(\.dismiss) var dismiss
    @State private var picked: [String] = []
    var body: some View {
        NavigationStack {
            PeoplePicker(picked: $picked, chats: true, limit: 5)
                .navigationTitle("Forward to").navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                    ToolbarItem(placement: .confirmationAction) { Button("Send") { send() }.disabled(picked.isEmpty) }
                }
        }
    }
    private func send() {
        for j in picked { for m in list {
            let q = SendRequest(chat: j, text: m.text, forward: Ref(chat: m.chat, id: m.id))
            var p = m
            p.id = q.id; p.reactions = nil; p.quote = nil; p.starred = nil; p.edited = nil; p.forwarded = true; p.seq = 0
            app.files.copy(m, to: j, id: q.id)
            app.send(q, preview: p)
        } }
        dismiss()
    }
}

/// Choose people, and optionally existing chats.
struct PeoplePicker: View {
    @Binding var picked: [String]
    var chats = false
    var limit = 1000
    var hide: Set<String> = []
    @EnvironmentObject var app: AppModel
    @State private var q = ""
    var body: some View {
        let match = { (j: String) in q.isEmpty || app.name(j).localizedCaseInsensitiveContains(q) || j.hasPrefix(q.filter(\.isNumber).isEmpty ? "\0" : q.filter(\.isNumber)) }
        let recent = chats ? (app.list + app.archived).filter { $0.readOnly != true }.map(\.jid).filter(match) : []
        let people = app.contacts.values.filter { $0.name != nil && !$0.jid.hasSuffix("@lid") && !hide.contains($0.jid) && !recent.contains($0.jid) && match($0.jid) }.sorted { $0.name!.localizedCaseInsensitiveCompare($1.name!) == .orderedAscending }.map(\.jid)
        List {
            if !recent.isEmpty { Section("Chats") { ForEach(recent, id: \.self, content: row) } }
            if !people.isEmpty { Section("Contacts") { ForEach(people, id: \.self, content: row) } }
        }.listStyle(.plain).lettered().scrollContentBackground(.hidden).background(Backdrop(Theme.bar)).searchable(text: $q, placement: .navigationBarDrawer(displayMode: .always))
    }
    private func row(_ j: String) -> some View {
        Button { if let i = picked.firstIndex(of: j) { picked.remove(at: i) } else if picked.count < limit { picked.append(j) } else { app.toast = "You can pick up to \(limit)." } } label: {
            HStack { Avatar(jid: j, size: 40); Text(app.title(j)); Spacer(); Image(systemName: picked.contains(j) ? "checkmark.circle.fill" : "circle").foregroundStyle(picked.contains(j) ? Theme.accent : Theme.faint) }.contentShape(Rectangle())
        }.buttonStyle(.plain)
    }
}
