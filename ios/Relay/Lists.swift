import SwiftUI

struct ConnectionBar: View {
    @EnvironmentObject var app: AppModel
    @State private var slow = false
    var body: some View {
        VStack(spacing: 0) { bar }.frame(maxWidth: .infinity).task(id: app.connection) {
            slow = false
            guard app.connection == .connecting else { return }
            try? await Task.sleep(nanoseconds: 2_000_000_000) // a normal connection needs no banner
            if !Task.isCancelled { slow = true }
        }
    }
    @ViewBuilder private var bar: some View {
        if let s = text {
            HStack(spacing: 8) { if app.connection != .offline { ProgressView().controlSize(.mini) }; Text(s) }
                .font(.footnote.weight(.medium)).foregroundStyle(Theme.faint).padding(.vertical, 6).frame(maxWidth: .infinity).background(Theme.chip.opacity(0.7))
        }
    }
    private var text: String? {
        switch app.connection {
        case .offline: return "Can't reach your Mac. Messages will send when it's back."
        case .connecting: return slow ? "Connecting…" : nil
        case .online:
            guard let s = app.state else { return nil }
            if let p = s.syncing, p > 0 { return "Importing your chat history, \(p)%" }
            switch s.wa {
            case "connected": return nil
            case "connecting": return "Your Mac is reconnecting to WhatsApp…"
            case "unlinked": return "WhatsApp isn't linked to your Mac"
            default: return s.detail
            }
        }
    }
}

struct ChatList: View {
    @EnvironmentObject var app: AppModel
    @State private var q = ""
    @State private var filter = "All"
    @State private var found: [Message] = []
    @State private var composing = false
    @State private var deleting: Chat?

    private var prefs: Prefs { Style.shared.prefs }
    private var chips: [(id: String, title: String)] { prefs.filters.map { ($0, $0) } + prefs.folders.map { ("list:" + $0.id, $0.name) } }

    private var shown: [Chat] {
        switch filter {
        case "Unread": return app.list.filter(\.hasUnread)
        case "Groups": return app.list.filter(\.isGroup)
        case "People": return app.list.filter { !$0.isGroup }
        case let f where f.hasPrefix("list:"):
            let ids = Set(prefs.folders.first { "list:" + $0.id == f }?.chats ?? [])
            return (app.list + app.archived).filter { ids.contains($0.jid) }
        default: return app.list
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            ConnectionBar()
            List {
                if q.isEmpty { browse } else { results }
            }
            .listStyle(.plain).scrollContentBackground(.hidden).background(Theme.bar)
        }
        .searchable(text: $q, prompt: "Search chats and messages")
        .task(id: q) {
            try? await Task.sleep(nanoseconds: 180_000_000)
            guard !Task.isCancelled, q.count > 1 else { found = []; return }
            if let r: [Message] = try? await app.api?.get("search", ["q": q]), !Task.isCancelled { found = r }
        }
        .navigationTitle("Chats")
        .toolbar {
            ToolbarItem(placement: .navigationBarLeading) { Button { app.path.append(.starred) } label: { Image(systemName: "star") }.accessibilityLabel("Starred messages") }
            ToolbarItem(placement: .primaryAction) { Button { composing = true } label: { Image(systemName: "square.and.pencil") }.accessibilityLabel("New chat") }
        }
        .sheet(isPresented: $composing) { NewChat().environmentObject(app) }
        .confirmationDialog("Delete this chat?", isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }), titleVisibility: .visible, presenting: deleting) { c in
            Button("Delete chat", role: .destructive) { app.set(c, "delete", 1) }
        } message: { _ in Text("It's removed from all your devices.") }
    }

    @ViewBuilder private var browse: some View {
        if chips.count > 1 { ScrollView(.horizontal, showsIndicators: false) { HStack(spacing: 8) {
            ForEach(chips, id: \.id) { f, title in
                Button { withAnimation(.easeOut(duration: 0.15)) { filter = f } } label: {
                    Text(title).font(.subheadline.weight(.medium)).foregroundStyle(filter == f ? Theme.onAccent : .primary).padding(.horizontal, 14).padding(.vertical, 6).background(filter == f ? Theme.accent : Theme.chip, in: Capsule())
                }.buttonStyle(.plain).accessibilityAddTraits(filter == f ? .isSelected : [])
            }
        }.padding(.horizontal, 14) }.listRowInsets(EdgeInsets(top: 6, leading: 0, bottom: 6, trailing: 0)).listRowSeparator(.hidden).listRowBackground(Color.clear)
            .onChange(of: chips.map(\.id)) { if !$0.contains(filter) { filter = "All" } } }
        if filter == "All" && prefs.archivedRow && !app.archived.isEmpty {
            Button { app.path.append(.archived) } label: {
                HStack(spacing: 13) { Image(systemName: "archivebox").foregroundStyle(Theme.faint).frame(width: Style.shared.look.listAvatar); Text("Archived").font(.body.weight(.medium)); Spacer(); Text("\(app.archived.count)").font(.footnote).foregroundStyle(Theme.faint) }
            }.listRowBackground(Color.clear)
        }
        if shown.isEmpty {
            Text(filter.hasPrefix("list:") ? "Hold a chat to add it to this list." : filter == "Unread" ? "You're all caught up." : app.state?.wa == "connected" ? "Your chats will appear here." : "No chats yet.").foregroundStyle(Theme.faint).frame(maxWidth: .infinity).padding(.top, 60).listRowSeparator(.hidden).listRowBackground(Color.clear)
        }
        ForEach(shown) { c in ChatLink(c: c, deleting: $deleting) }
    }

    @ViewBuilder private var results: some View {
        let chats = (app.list + app.archived).filter { app.title($0.jid).localizedCaseInsensitiveContains(q) }
        let people = app.contacts.values.filter { app.chats[$0.jid] == nil && ($0.name ?? "").localizedCaseInsensitiveContains(q) && !$0.jid.hasSuffix("@lid") }.sorted { $0.name! < $1.name! }.prefix(20)
        if !chats.isEmpty { Section("Chats") { ForEach(chats) { ChatLink(c: $0, deleting: $deleting) } } }
        if !people.isEmpty { Section("Contacts") { ForEach(people, id: \.jid) { p in Button { app.path.append(.chat(p.jid)) } label: { HStack { Avatar(jid: p.jid, size: 40); Text(p.name ?? "") } }.buttonStyle(.plain).listRowBackground(Color.clear) } } }
        if !found.isEmpty {
            Section("Messages") {
                ForEach(found, id: \.key) { m in Button { app.jumpTo = m.id; app.path.append(.chat(m.chat)) } label: { FoundRow(m: m, title: app.title(m.chat)) }.buttonStyle(.plain).listRowBackground(Color.clear) }
            }
        }
        if chats.isEmpty && people.isEmpty && found.isEmpty { Text("Nothing found").foregroundStyle(Theme.faint).listRowBackground(Color.clear) }
    }
}

extension Message { var key: String { chat + id } }

struct ChatLink: View {
    let c: Chat
    @Binding var deleting: Chat?
    @EnvironmentObject var app: AppModel
    var body: some View {
        Button { app.path.append(.chat(c.jid)) } label: { ChatRow(c: c, title: app.title(c.jid), line: line, typing: app.typing[c.jid] != nil, draft: UserDefaults.standard.string(forKey: "draft|" + c.jid) != nil, look: Style.shared.version).equatable() }
            .buttonStyle(.plain).listRowInsets(EdgeInsets(top: 8, leading: 14, bottom: 8, trailing: 14))
            .listRowBackground(c.isPinned ? Theme.chip.opacity(0.35) : Color.clear)
            .listRowSeparator(Style.shared.look.dividers ? .automatic : .hidden)
            .swipeActions(edge: .leading, allowsFullSwipe: true) { swipes(Style.shared.prefs.swipeRight) }
            .swipeActions(edge: .trailing, allowsFullSwipe: Style.shared.prefs.swipeLeft.first != "delete") { swipes(Style.shared.prefs.swipeLeft) }
            .contextMenu {
                Button { app.set(c, "pin", c.isPinned ? 0 : 1) } label: { Label(c.isPinned ? "Unpin" : "Pin", systemImage: "pin") }
                Button { app.set(c, "archive", c.isArchived ? 0 : 1) } label: { Label(c.isArchived ? "Unarchive" : "Archive", systemImage: "archivebox") }
                MuteMenu(c: c)
                if !Style.shared.prefs.folders.isEmpty {
                    Menu {
                        ForEach(Style.shared.prefs.folders) { f in
                            Button { if let i = Style.shared.prefs.folders.firstIndex(where: { $0.id == f.id }) { if f.chats.contains(c.jid) { Style.shared.prefs.folders[i].chats.removeAll { $0 == c.jid } } else { Style.shared.prefs.folders[i].chats.append(c.jid) } } } label: {
                                if f.chats.contains(c.jid) { Label(f.name, systemImage: "checkmark") } else { Text(f.name) }
                            }
                        }
                    } label: { Label("Lists", systemImage: "folder") }
                }
                Button(role: .destructive) { deleting = c } label: { Label("Delete chat", systemImage: "trash") }
            }
    }

    private func swipes(_ l: [String]) -> some View {
        ForEach(Array(l.enumerated()), id: \.element) { i, a in
            Group {
                switch a {
                case "read": Button { if c.hasUnread { app.markRead(c.jid) } else { app.set(c, "unread", 1) } } label: { Label(c.hasUnread ? "Read" : "Unread", systemImage: c.hasUnread ? "envelope.open" : "envelope.badge") }
                case "pin": Button { app.set(c, "pin", c.isPinned ? 0 : 1) } label: { Label(c.isPinned ? "Unpin" : "Pin", systemImage: c.isPinned ? "pin.slash" : "pin") }
                case "archive": Button { app.set(c, "archive", c.isArchived ? 0 : 1) } label: { Label(c.isArchived ? "Unarchive" : "Archive", systemImage: "archivebox") }
                case "mute": Button { app.set(c, "mute", c.isMuted ? 0 : -1) } label: { Label(c.isMuted ? "Unmute" : "Mute", systemImage: c.isMuted ? "bell" : "bell.slash") }
                default: Button { deleting = c } label: { Label("Delete", systemImage: "trash") }
                }
            }.tint(a == "delete" ? .red : i == 0 ? Theme.accent : .gray)
        }
    }

    private var line: String {
        if let t = app.typing[c.jid] { return (c.isGroup ? app.name(t.sender) + " is " : "") + (t.audio ? "recording…" : "typing…") }
        if let d = UserDefaults.standard.string(forKey: "draft|" + c.jid) { return d }
        guard let l = c.last else { return "" }
        let text = l.kind == "system" ? app.systemText(l.text ?? "") : describe(kind: l.kind, text: app.systemText(l.text ?? "", at: true), file: l.file, revoked: l.revoked ?? false)
        return c.isGroup && l.kind != "system" && !(l.fromMe ?? false) ? app.name(l.sender) + ": " + text : text
    }
}

struct MuteMenu: View {
    let c: Chat
    @EnvironmentObject var app: AppModel
    var body: some View {
        if c.isMuted { Button { app.set(c, "mute", 0) } label: { Label("Unmute", systemImage: "bell") } } else {
            Menu {
                Button("8 hours") { app.set(c, "mute", Int64((Date().timeIntervalSince1970 + 8 * 3600) * 1000)) }
                Button("1 week") { app.set(c, "mute", Int64((Date().timeIntervalSince1970 + 7 * 86400) * 1000)) }
                Button("Always") { app.set(c, "mute", -1) }
            } label: { Label("Mute", systemImage: "bell.slash") }
        }
    }
}

struct ChatRow: View, Equatable {
    let c: Chat
    let title: String
    let line: String
    let typing: Bool
    @MainActor private var lines: Int { Style.shared.look.listLines }
    let draft: Bool
    let look: Int // redraws when the style changes
    var body: some View {
        HStack(spacing: 13) {
            Avatar(jid: c.jid, size: Style.shared.look.listAvatar)
            VStack(alignment: .leading, spacing: 3) {
                HStack(alignment: .firstTextBaseline) {
                    Text(title).font(.body.weight(.semibold)).lineLimit(1)
                    Spacer()
                    if c.ts > 0 { Text(Clock.list(Date(timeIntervalSince1970: Double(c.ts) / 1000))).font(.caption).foregroundStyle(c.unreadCount > 0 && !c.isMuted ? Theme.accent : Theme.faint) }
                }
                HStack(alignment: .top, spacing: 4) {
                    if lines == 0 && !typing { Spacer() } else {
                    if !typing && draft { Text("Draft:").font(.subheadline).foregroundStyle(.red) } else if !typing, let l = c.last, l.fromMe ?? false, l.kind != "system" { Ticks(status: l.status).font(.caption).foregroundStyle(Theme.faint).padding(.top, 4) }
                    Text(line).font(.subheadline).foregroundStyle(typing ? Theme.accent : Theme.faint).lineLimit(max(1, Style.shared.look.listLines)).frame(maxWidth: .infinity, minHeight: Style.shared.look.listLines == 2 ? 38 : 0, alignment: .topLeading)
                    }
                    HStack(spacing: 5) {
                        if c.isMuted { Image(systemName: "bell.slash.fill").font(.caption2).foregroundStyle(Theme.faint).accessibilityLabel("Muted") }
                        if c.isPinned { Image(systemName: "pin.fill").font(.caption2).foregroundStyle(Theme.faint).accessibilityLabel("Pinned") }
                        if c.mentioned ?? false { Text("@").font(.caption.weight(.bold)).foregroundStyle(Theme.accent).accessibilityLabel("You were mentioned") }
                        if c.hasUnread {
                            Text(c.unreadCount > 0 ? "\(c.unreadCount)" : " ").font(.caption.weight(.bold)).foregroundStyle(Theme.onAccent).padding(.horizontal, 6).frame(minWidth: 21, minHeight: 21).background(c.isMuted ? Theme.faint : Theme.accent, in: Capsule()).accessibilityLabel("\(c.unreadCount) unread")
                        }
                    }.padding(.top, 1)
                }
            }
        }.contentShape(Rectangle())
    }
}

struct Archived: View {
    @EnvironmentObject var app: AppModel
    @State private var deleting: Chat?
    var body: some View {
        List(app.archived) { ChatLink(c: $0, deleting: $deleting) }.listStyle(.plain).scrollContentBackground(.hidden).background(Theme.bar).navigationTitle("Archived").navigationBarTitleDisplayMode(.inline)
            .overlay { if app.archived.isEmpty { Text("No archived chats").foregroundStyle(Theme.faint) } }
            .confirmationDialog("Delete this chat?", isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }), titleVisibility: .visible, presenting: deleting) { c in Button("Delete chat", role: .destructive) { app.set(c, "delete", 1) } }
    }
}

struct Starred: View {
    @EnvironmentObject var app: AppModel
    @State private var list: [Message]?
    var body: some View {
        List(list ?? [], id: \.key) { m in Button { app.jumpTo = m.id; app.path.append(.chat(m.chat)) } label: { FoundRow(m: m, title: "\(app.name(m.sender)) · \(app.title(m.chat))") }.buttonStyle(.plain) }
            .listStyle(.plain).navigationTitle("Starred").navigationBarTitleDisplayMode(.inline)
            .overlay { if let list, list.isEmpty { Text("Hold a message and tap Star to keep it here.").foregroundStyle(Theme.faint) } }
            .task { do { list = try await app.api?.get("starred") } catch { app.toast = error.localizedDescription } }
    }
}

struct NewChat: View {
    @EnvironmentObject var app: AppModel
    @Environment(\.dismiss) var dismiss
    @State private var q = ""
    @State private var busy = false
    @State private var error: String?
    @State private var group = false
    var body: some View {
        NavigationStack {
            let people = app.contacts.values.filter { $0.name != nil && !$0.jid.hasSuffix("@lid") && (q.isEmpty || $0.name!.localizedCaseInsensitiveContains(q) || (!q.filter(\.isNumber).isEmpty && $0.jid.contains(q.filter(\.isNumber)))) }.sorted { $0.name!.localizedCaseInsensitiveCompare($1.name!) == .orderedAscending }
            List {
                if q.isEmpty { NavigationLink { NewGroup { dismiss() } } label: { Label("New group", systemImage: "person.2") } }
                if q.filter(\.isNumber).count > 6 { Button { lookup() } label: { HStack { Label("Message \(q)", systemImage: "phone"); if busy { Spacer(); ProgressView() } } } }
                if let error { Text(error).font(.footnote).foregroundStyle(.red) }
                ForEach(people, id: \.jid) { p in Button { go(p.jid) } label: { HStack { Avatar(jid: p.jid, size: 40); Text(p.name ?? "") } }.buttonStyle(.plain) }
            }.listStyle(.plain)
                .searchable(text: $q, placement: .navigationBarDrawer(displayMode: .always), prompt: "Name, or number with country code")
                .navigationTitle("New chat").navigationBarTitleDisplayMode(.inline).toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } } }
        }
    }
    private func go(_ j: String) { dismiss(); app.show(chat: j) }
    private func lookup() {
        busy = true
        error = nil
        Task {
            defer { busy = false }
            do { let r: [String: String] = try await app.api?.get("lookup", ["phone": q]) ?? [:]; if let j = r["jid"] { go(j) } } catch { self.error = error.localizedDescription }
        }
    }
}

struct GroupRequest: Encodable { var jid: String?; var action: String; var name: String?; var members: [String]?; var on: Bool? }

struct NewGroup: View {
    let done: () -> Void
    @EnvironmentObject var app: AppModel
    @State private var picked: [String] = []
    @State private var name = ""
    @State private var naming = false
    @State private var busy = false
    var body: some View {
        PeoplePicker(picked: $picked).navigationTitle(picked.isEmpty ? "Add people" : "\(picked.count) selected").navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { if busy { ProgressView() } else { Button("Next") { naming = true }.disabled(picked.isEmpty) } } }
            .alert("Name the group", isPresented: $naming) { TextField("Group name", text: $name); Button("Create", action: create); Button("Cancel", role: .cancel) {} }
    }
    private func create() {
        guard !name.trimmingCharacters(in: .whitespaces).isEmpty, let api = app.api else { return }
        busy = true
        Task {
            defer { busy = false }
            do { let c: Chat = try await api.post("group", GroupRequest(action: "create", name: name, members: picked)); done(); app.show(chat: c.jid) } catch { app.toast = error.localizedDescription }
        }
    }
}

// MARK: status

struct StatusList: View {
    @EnvironmentObject var app: AppModel
    @State private var all: [Message]?
    @State private var watching: Who?
    @State private var seen = Set(UserDefaults.standard.stringArray(forKey: "seen") ?? [])
    struct Who: Identifiable { var id: String; var items: [Message] }

    private var people: [Who] {
        Dictionary(grouping: all ?? [], by: \.sender).map { Who(id: $0, items: $1) }.sorted { (new($0) ? 1 : 0, $0.items.last!.ts) > (new($1) ? 1 : 0, $1.items.last!.ts) }
    }
    private func new(_ w: Who) -> Bool { w.items.contains { !seen.contains($0.id) } }

    var body: some View {
        List(people) { w in
            Button { watching = w } label: {
                HStack(spacing: 13) {
                    Avatar(jid: w.id, size: 50).padding(4).overlay(Circle().stroke(new(w) ? Theme.accent : Theme.chip, lineWidth: 2.5))
                    VStack(alignment: .leading) { Text(app.name(w.id)).font(.body.weight(.semibold)); Text("\(Clock.full(w.items.last!.date)) · \(w.items.count)").font(.subheadline).foregroundStyle(Theme.faint) }
                }.contentShape(Rectangle())
            }.buttonStyle(.plain).listRowBackground(Color.clear)
        }
        .listStyle(.plain).scrollContentBackground(.hidden).background(Theme.bar).navigationTitle("Status")
        .overlay { if let all, all.isEmpty { Text("No updates in the last 24 hours").foregroundStyle(Theme.faint) } else if all == nil { ProgressView() } }
        .task { await load() }.refreshable { await load() }
        .fullScreenCover(item: $watching) { w in
            StatusView(who: w, start: w.items.firstIndex { !seen.contains($0.id) } ?? 0) { m in
                guard seen.insert(m.id).inserted else { return }
                UserDefaults.standard.set(Array(seen.intersection(Set((all ?? []).map(\.id)))), forKey: "seen")
                if !Style.shared.prefs.hideRead { Task { try? await app.api?.act("seen", ["id": .s(m.id)]) } }
            }.environmentObject(app)
        }
    }
    private func load() async { if let l: [Message] = try? await app.api?.get("status") { all = l } else if all == nil { all = [] } }
}

struct StatusView: View {
    let who: StatusList.Who
    @State var at: Int
    let seen: (Message) -> Void
    @EnvironmentObject var app: AppModel
    @Environment(\.dismiss) var dismiss
    @State private var part = 0.0
    @State private var reply = ""
    @FocusState private var typing: Bool
    private let tick = Timer.publish(every: 0.05, on: .main, in: .common).autoconnect()

    init(who: StatusList.Who, start: Int, seen: @escaping (Message) -> Void) { self.who = who; _at = State(initialValue: start); self.seen = seen }

    var body: some View {
        let m = who.items[at]
        ZStack {
            Color.black.ignoresSafeArea()
            Group {
                switch m.kind {
                case "image": StatusPhoto(m: m).id(m.id)
                case "video", "ptv": VideoPage(m: m, showing: true).id(m.id)
                default: ZStack { Theme.color(for: m.id).opacity(0.55); Text(m.body.isEmpty ? app.summary(m) : m.body).font(.title.weight(.medium)).multilineTextAlignment(.center).padding(30) }.ignoresSafeArea()
                }
            }
            HStack(spacing: 0) {
                Color.clear.contentShape(Rectangle()).onTapGesture { typing ? (typing = false) : step(-1) }.accessibilityLabel("Previous").accessibilityAddTraits(.isButton)
                Color.clear.contentShape(Rectangle()).onTapGesture { typing ? (typing = false) : step(1) }.accessibilityLabel("Next").accessibilityAddTraits(.isButton)
            }.padding(.vertical, 90)
            VStack(spacing: 10) {
                HStack(spacing: 4) { ForEach(who.items.indices, id: \.self) { i in GeometryReader { g in ZStack(alignment: .leading) { Capsule().fill(.white.opacity(0.35)); Capsule().fill(.white).frame(width: g.size.width * (i < at ? 1 : i == at ? part : 0)) } }.frame(height: 3) } }
                HStack { Avatar(jid: who.id, size: 36); VStack(alignment: .leading) { Text(app.name(who.id)).font(.subheadline.weight(.semibold)); Text(Clock.full(m.date)).font(.caption).opacity(0.8) }; Spacer(); Button { dismiss() } label: { Image(systemName: "xmark").frame(width: 44, height: 44) }.accessibilityLabel("Close") }
                Spacer()
                if m.kind != "text" && !m.body.isEmpty { Text(m.body).multilineTextAlignment(.center).padding(10).background(.black.opacity(0.45), in: RoundedRectangle(cornerRadius: 10)) }
                if !m.mine {
                    HStack {
                        TextField("", text: $reply, prompt: Text("Reply").foregroundColor(.white.opacity(0.7))).focused($typing).padding(.horizontal, 16).padding(.vertical, 11).background(.black.opacity(0.4), in: Capsule()).overlay(Capsule().stroke(.white.opacity(0.5)))
                        if !reply.isEmpty { Button { send(m) } label: { Image(systemName: "arrow.up").font(.headline).foregroundStyle(Theme.onAccent).frame(width: 42, height: 42).background(Theme.accent, in: Circle()) }.accessibilityLabel("Send") }
                    }
                }
            }.foregroundStyle(.white).padding(12)
        }
        .onAppear { seen(m) }
        .onReceive(tick) { _ in
            guard !typing else { return }
            part += 0.05 / Double(m.kind == "video" ? max(m.media?.duration ?? 10, 3) + 1 : 6)
            if part >= 1 { step(1) }
        }
    }
    private func step(_ d: Int) {
        part = 0
        if at + d >= who.items.count { return dismiss() }
        at = max(0, at + d)
        seen(who.items[at])
    }
    private func send(_ m: Message) {
        let q = SendRequest(chat: who.id, text: reply, quote: Ref(chat: statusChat, id: m.id))
        var p = Message(id: q.id, chat: who.id, sender: app.me, ts: 0, kind: "text", status: 0, seq: 0)
        p.quote = Quote(id: m.id, sender: m.sender, kind: m.kind, text: app.summary(m), chat: statusChat)
        app.send(q, preview: p)
        reply = ""
        typing = false
        app.toast = "Reply sent"
    }
    private struct StatusPhoto: View {
        let m: Message
        @EnvironmentObject var app: AppModel
        @State private var image: UIImage?
        var body: some View {
            Group { if let i = image ?? app.files.thumb(m.id, m.media?.thumb) { Image(uiImage: i).resizable().scaledToFit().blur(radius: image == nil ? 10 : 0) } else { ProgressView().tint(.white) } }
                .task { image = try? await app.files.image(m, side: 2400, app.api) }
        }
    }
}
