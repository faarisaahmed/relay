import LocalAuthentication
import SwiftUI

struct ConnectionBar: View {
    @EnvironmentObject var app: AppModel
    @State private var slow = false
    var body: some View {
        VStack(spacing: 0) { bar.transition(.move(edge: .top).combined(with: .opacity)) }.frame(maxWidth: .infinity).clipped().animation(.easeInOut(duration: 0.25), value: text).task(id: app.connection) {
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
    @State private var kind = ""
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
                if q.isEmpty && kind.isEmpty { SearchStart(kind: $kind); browse } else { results }
            }
            .listStyle(.plain).lettered().ground(Style.shared.look.cards ? Theme.canvas : Theme.bar)
        }
        .searchable(text: $q, placement: .navigationBarDrawer(displayMode: prefs.searchBar ? .always : .automatic), prompt: "Search chats and messages")
        .task(id: q + "|" + kind) {
            try? await Task.sleep(nanoseconds: 180_000_000)
            guard !Task.isCancelled, q.count > 1 || !kind.isEmpty else { found = []; return }
            if let r: [Message] = try? await app.api?.get("search", ["q": q, "kind": kind]), !Task.isCancelled { found = r }
        }
        .header(prefs.label(0))
        .toolbar {
            ToolbarItem(placement: .primaryAction) { Button { app.push(.catchup) } label: { Image(systemName: "checklist") }.accessibilityLabel("Catch up") }
            ToolbarItem(placement: .primaryAction) { Menu { Button { app.push(.starred) } label: { Label("Starred messages", systemImage: "star") }; Button { app.list.filter(\.hasUnread).forEach { app.markRead($0.jid) } } label: { Label("Mark all as read", systemImage: "envelope.open") }.disabled(!app.list.contains(where: \.hasUnread)) } label: { Image(systemName: "ellipsis.circle") }.accessibilityLabel("More") }
            ToolbarItem(placement: .primaryAction) { Button { app.composing = true } label: { Image(systemName: "square.and.pencil") }.accessibilityLabel("New chat") }
        }
        .sheet(isPresented: $app.composing) { NewChat().environmentObject(app) }
        .confirmationDialog("Delete this chat?", isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }), titleVisibility: .visible, presenting: deleting) { c in
            Button("Delete chat", role: .destructive) { app.set(c, "delete", 1) }
        } message: { _ in Text("It's removed from all your devices.") }
    }

    @ViewBuilder private var browse: some View {
        if chips.count > 1 { ScrollView(.horizontal, showsIndicators: false) { HStack(spacing: 8) {
            ForEach(chips, id: \.id) { f, title in
                Button { withAnimation(.easeOut(duration: 0.15)) { filter = f } } label: {
                    Text(title).font(.subheadline.weight(.medium)).foregroundStyle(filter == f ? Theme.onAccent : .primary).padding(.horizontal, 14).padding(.vertical, 6).background(filter == f ? Theme.accent : Theme.chip, in: Pill(look: Style.shared.look))
                }.buttonStyle(.press).accessibilityAddTraits(filter == f ? .isSelected : [])
            }
        }.padding(.horizontal, 14) }.listRowInsets(EdgeInsets(top: 6, leading: 0, bottom: 6, trailing: 0)).listRowSeparator(.hidden).listRowBackground(Color.clear)
            .onChange(of: chips.map(\.id)) { if !$0.contains(filter) { filter = "All" } } }
        if filter == "All" && prefs.archivedRow && !app.archived.isEmpty {
            Button { app.push(.archived) } label: {
                HStack(spacing: 13) { Image(systemName: "archivebox").foregroundStyle(Theme.faint).frame(width: Style.shared.look.listAvatar); Text("Archived").font(.body.weight(.medium)); Spacer(); Text("\(app.archived.count)").font(.footnote).foregroundStyle(Theme.faint) }
            }.buttonStyle(.line).listRowInsets(EdgeInsets(top: 9, leading: 14, bottom: 9, trailing: 14)).listRowSeparator(.hidden).listRowBackground(Color.clear)
        }
        if filter == "All" && !app.hidden.isEmpty {
            Button { app.push(.locked) } label: { HStack(spacing: 13) { Image(systemName: "lock").foregroundStyle(Theme.faint).frame(width: Style.shared.look.listAvatar); Text("Locked chats").font(.body.weight(.medium)); Spacer(); if app.hidden.contains(where: \.hasUnread) { Circle().fill(Theme.accent).frame(width: 9, height: 9).accessibilityLabel("Unread") } } }.buttonStyle(.line).listRowInsets(EdgeInsets(top: 9, leading: 14, bottom: 9, trailing: 14)).listRowSeparator(.hidden).listRowBackground(Color.clear)
        }
        if app.fresh && app.list.isEmpty {
            ProgressView().frame(maxWidth: .infinity).padding(.top, 80).listRowSeparator(.hidden).listRowBackground(Color.clear)
        } else if shown.isEmpty {
            Text(filter.hasPrefix("list:") ? "Hold a chat to add it to this list." : filter == "Unread" ? "You're all caught up." : app.state?.wa == "connected" ? "Your chats will appear here." : "No chats yet.").foregroundStyle(Theme.faint).frame(maxWidth: .infinity).padding(.top, 60).listRowSeparator(.hidden).listRowBackground(Color.clear)
        }
        ForEach(shown) { c in ChatLink(c: c, deleting: $deleting) }
    }

    @ViewBuilder private var results: some View {
        KindChips(kind: $kind).listRowInsets(EdgeInsets(top: 6, leading: 0, bottom: 6, trailing: 0)).listRowSeparator(.hidden).listRowBackground(Color.clear)
        let chats = (app.list + app.archived + app.channels).filter { app.title($0.jid).localizedCaseInsensitiveContains(q) }
        let people = app.contacts.values.filter { app.chats[$0.jid] == nil && $0.name != nil && ($0.name!.localizedCaseInsensitiveContains(q) || app.name($0.jid).localizedCaseInsensitiveContains(q)) && !$0.jid.hasSuffix("@lid") }.sorted { $0.name! < $1.name! }.prefix(20)
        if kind.isEmpty && !chats.isEmpty { Section("Chats") { ForEach(chats) { ChatLink(c: $0, deleting: $deleting) } } }
        if kind.isEmpty && !people.isEmpty { Section("Contacts") { ForEach(people, id: \.jid) { p in Button { app.push(.chat(p.jid)) } label: { HStack { Avatar(jid: p.jid, size: 40); Text(app.name(p.jid)) } }.buttonStyle(.line).listRowBackground(Color.clear) } } }
        if !found.isEmpty {
            Section("Messages") {
                ForEach(found, id: \.key) { m in Button { app.jumpTo = m.id; app.push(.chat(m.chat)) } label: { FoundRow(m: m, title: app.title(m.chat)) }.buttonStyle(.line).listRowBackground(Color.clear) }
            }
        }
        if (!kind.isEmpty || chats.isEmpty && people.isEmpty) && found.isEmpty { Text("Nothing found").foregroundStyle(Theme.faint).listRowBackground(Color.clear) }
    }
}

extension Message { var key: String { chat + id } }

struct ChatLink: View {
    let c: Chat
    @Binding var deleting: Chat?
    @EnvironmentObject var app: AppModel
    var body: some View {
        Button { app.push(.chat(c.jid)) } label: { ChatRow(c: c, title: c.isNews ? app.name(c.jid) : app.title(c.jid), parent: c.isNews ? "Announcements" : c.parent.flatMap { app.chats[$0] == nil ? nil : app.name($0) }, line: line, typing: app.typing[c.jid] != nil, draft: Drafts.get(c.jid) != nil, look: Style.shared.version).equatable() }
            .buttonStyle(.press).listRowInsets(cards ? EdgeInsets(top: 14, leading: 24, bottom: 14, trailing: 24) : EdgeInsets(top: 8, leading: 14, bottom: 8, trailing: 14))
            .listRowBackground(Group { if cards { RoundedRectangle(cornerRadius: 18, style: .continuous).fill(Theme.theirs).overlay(RoundedRectangle(cornerRadius: 18, style: .continuous).stroke(c.isPinned ? Theme.accent.opacity(0.45) : .clear)).padding(.horizontal, 12).padding(.vertical, 4) } else { c.isPinned ? Theme.chip.opacity(0.35) : Color.clear } })
            .listRowSeparator(Style.shared.look.dividers && !cards ? .automatic : .hidden)
            .swipeActions(edge: .leading, allowsFullSwipe: true) { swipes(allowed(Style.shared.prefs.swipeRight)) }
            .swipeActions(edge: .trailing, allowsFullSwipe: Style.shared.prefs.swipeLeft.first != "delete") { swipes(allowed(Style.shared.prefs.swipeLeft)) }
            .contextMenu {
                if c.isChannel {
                    Button { app.set(c, "mute", c.isMuted ? 0 : -1) } label: { Label(c.isMuted ? "Unmute" : "Mute", systemImage: c.isMuted ? "bell" : "bell.slash") }
                } else {
                    Button { app.set(c, "pin", c.isPinned ? 0 : 1) } label: { Label(c.isPinned ? "Unpin" : "Pin", systemImage: "pin") }
                    Button { app.set(c, "archive", c.isArchived ? 0 : 1) } label: { Label(c.isArchived ? "Unarchive" : "Archive", systemImage: "archivebox") }
                    MuteMenu(c: c)
                    if !c.isNews && c.jid != app.me { Button { app.push(.look(c.jid)) } label: { Label("Nickname and photo", systemImage: "person.text.rectangle") } }
                    Button { app.set(c, "lock", c.isPrivate ? 0 : 1); if !c.isPrivate { app.toast = "Moved to Locked chats." } } label: { Label(c.isPrivate ? "Unlock chat" : "Lock chat", systemImage: c.isPrivate ? "lock.open" : "lock") }
                }
                if !c.isChannel, !Style.shared.prefs.folders.isEmpty {
                    Menu {
                        ForEach(Style.shared.prefs.folders) { f in
                            Button { if let i = Style.shared.prefs.folders.firstIndex(where: { $0.id == f.id }) { if f.chats.contains(c.jid) { Style.shared.prefs.folders[i].chats.removeAll { $0 == c.jid } } else { Style.shared.prefs.folders[i].chats.append(c.jid) } } } label: {
                                if f.chats.contains(c.jid) { Label(f.name, systemImage: "checkmark") } else { Text(f.name) }
                            }
                        }
                    } label: { Label("Lists", systemImage: "folder") }
                }
                Button(role: .destructive) { deleting = c } label: { Label(c.isChannel ? "Unfollow" : "Delete chat", systemImage: c.isChannel ? "xmark" : "trash") }
            }
    }

    private var cards: Bool { Style.shared.look.cards }
    private func allowed(_ l: [String]) -> [String] { c.isChannel ? l.filter { ["mute", "delete"].contains($0) || $0 == "read" && c.hasUnread } : l }

    private func swipes(_ l: [String]) -> some View {
        ForEach(Array(l.enumerated()), id: \.element) { i, a in
            Group {
                switch a {
                case "read": Button { if c.hasUnread { app.markRead(c.jid) } else { app.set(c, "unread", 1) } } label: { Label(c.hasUnread ? "Read" : "Unread", systemImage: c.hasUnread ? "envelope.open" : "envelope.badge") }
                case "pin": Button { app.set(c, "pin", c.isPinned ? 0 : 1) } label: { Label(c.isPinned ? "Unpin" : "Pin", systemImage: c.isPinned ? "pin.slash" : "pin") }
                case "archive": Button { app.set(c, "archive", c.isArchived ? 0 : 1) } label: { Label(c.isArchived ? "Unarchive" : "Archive", systemImage: "archivebox") }
                case "mute": Button { app.set(c, "mute", c.isMuted ? 0 : -1) } label: { Label(c.isMuted ? "Unmute" : "Mute", systemImage: c.isMuted ? "bell" : "bell.slash") }
                default: Button { deleting = c } label: { Label(c.isChannel ? "Unfollow" : "Delete", systemImage: c.isChannel ? "xmark" : "trash") }
                }
            }.tint(a == "delete" ? .red : i == 0 ? Theme.accent : .gray)
        }
    }

    private var line: String {
        if let t = app.typing[c.jid] { return (c.isGroup ? app.name(t.sender) + " is " : "") + (t.audio ? "recording…" : "typing…") }
        if let d = Drafts.get(c.jid) { return d }
        guard let l = c.last else { return "" }
        let text = l.kind == "system" ? app.systemText(l.text ?? "") : describe(kind: l.kind, text: app.systemText(l.text ?? "", at: true), file: l.file, revoked: l.revoked ?? false)
        if c.isChannel { return text }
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
            if !c.isChannel { Button { app.set(c, "highlights", c.highlights ?? false ? 0 : 1) } label: { Label(c.highlights ?? false ? "Notify me about everything" : "Only notify me about highlights", systemImage: c.highlights ?? false ? "bell" : "bell.badge") } }
        }
    }
}

struct ChatRow: View, Equatable {
    let c: Chat
    let title: String
    var parent: String?
    let line: String
    let typing: Bool
    @MainActor private var lines: Int { Style.shared.look.listLines }
    let draft: Bool
    let look: Int // redraws when the style changes
    var body: some View {
        HStack(spacing: 13) {
            Avatar(jid: c.jid, size: Style.shared.look.listAvatar)
            VStack(alignment: .leading, spacing: 3) {
                if let parent { Text(parent).font(.caption).foregroundStyle(Theme.faint).lineLimit(1).padding(.bottom, -2) }
                HStack(alignment: .firstTextBaseline) {
                    Text(title).font(.body.weight(.semibold)).lineLimit(1)
                    Spacer()
                    if c.ts > 0 { Text(Clock.list(Date(timeIntervalSince1970: Double(c.ts) / 1000))).font(.caption).foregroundStyle(c.unreadCount > 0 && !c.isMuted ? Theme.accent : Theme.faint) }
                }
                HStack(alignment: .top, spacing: 4) {
                    if lines == 0 && !typing { Spacer() } else {
                    if !typing && draft { Text("Draft:").font(.subheadline).foregroundStyle(.red) } else if !typing, let l = c.last, l.fromMe ?? false, l.kind != "system" { Ticks(status: l.status).font(.caption).foregroundStyle(Theme.faint).padding(.top, 4) }
                    Text(line).font(.subheadline).foregroundStyle(typing ? Theme.accent : Theme.faint).lineLimit(max(1, Style.shared.look.listLines)).frame(maxWidth: .infinity, minHeight: Style.shared.look.listLines == 2 && parent == nil ? 38 : 0, alignment: .topLeading)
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
        List(app.archived) { ChatLink(c: $0, deleting: $deleting) }.listStyle(.plain).lettered().ground(Theme.bar).navigationTitle("Archived").navigationBarTitleDisplayMode(.inline)
            .overlay { if app.archived.isEmpty { Text("No archived chats").foregroundStyle(Theme.faint) } }
            .confirmationDialog("Delete this chat?", isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }), titleVisibility: .visible, presenting: deleting) { c in Button("Delete chat", role: .destructive) { app.set(c, "delete", 1) } }
    }
}

/// Chats that need Face ID each time.
struct LockedChats: View {
    @EnvironmentObject var app: AppModel
    @State private var deleting: Chat?
    @State private var open = false
    @Environment(\.scenePhase) var phase
    var body: some View {
        Group {
            if open {
                List(app.hidden) { ChatLink(c: $0, deleting: $deleting) }.listStyle(.plain).lettered().scrollContentBackground(.hidden)
                    .overlay { if app.hidden.isEmpty { Text("No locked chats").foregroundStyle(Theme.faint) } }
            } else { VStack(spacing: 16) { Image(systemName: "lock.fill").font(.system(size: 40)).foregroundStyle(Theme.accent); Button("Unlock", action: unlock).buttonStyle(.borderedProminent).foregroundStyle(Theme.onAccent) }.frame(maxWidth: .infinity, maxHeight: .infinity) }
        }
        .background(Theme.bar).navigationTitle("Locked chats").navigationBarTitleDisplayMode(.inline)
        .onAppear { if !open { unlock() } }
        .onChange(of: phase) { if $0 == .background { open = false; app.path.removeAll { $0 != .locked } } }
        .confirmationDialog("Delete this chat?", isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }), titleVisibility: .visible, presenting: deleting) { c in Button("Delete chat", role: .destructive) { app.set(c, "delete", 1) } }
    }
    private func unlock() { LAContext().evaluatePolicy(.deviceOwnerAuthentication, localizedReason: "Open your locked chats") { ok, _ in if ok { DispatchQueue.main.async { open = true } } } }
}

struct Starred: View {
    @EnvironmentObject var app: AppModel
    @State private var list: [Message]?
    var body: some View {
        List(list ?? [], id: \.key) { m in Button { app.jumpTo = m.id; app.push(.chat(m.chat)) } label: { FoundRow(m: m, title: "\(app.name(m.sender)) · \(app.title(m.chat))") }.buttonStyle(.line).listRowBackground(Color.clear) }
            .listStyle(.plain).lettered().ground(Theme.bar).navigationTitle("Starred").navigationBarTitleDisplayMode(.inline)
            .overlay { if let list, list.isEmpty { Text("Hold a message and tap Star to keep it here.").foregroundStyle(Theme.faint) } }
            .task { do { let l: [Message]? = try await app.api?.get("starred"); list = l?.filter { app.chats[$0.chat.group]?.isPrivate != true } } catch is CancellationError {} catch { app.toast = error.localizedDescription } }
    }
}

struct NewChat: View {
    @EnvironmentObject var app: AppModel
    @Environment(\.dismiss) var dismiss
    @State private var q = ""
    @State private var busy = false
    @State private var error: String?
    @State private var group = false
    @State private var asking = false
    @State private var scanning = false
    @State private var key = ""
    var body: some View {
        NavigationStack {
            let people = app.contacts.values.filter { $0.name != nil && !$0.jid.hasSuffix("@lid") && (q.isEmpty || $0.name!.localizedCaseInsensitiveContains(q) || app.name($0.jid).localizedCaseInsensitiveContains(q) || (!q.filter(\.isNumber).isEmpty && $0.jid.contains(q.filter(\.isNumber)))) }.sorted { $0.name!.localizedCaseInsensitiveCompare($1.name!) == .orderedAscending }
            List {
                Group {
                if q.isEmpty { NavigationLink { NewGroup { dismiss() } } label: { Label("New group", systemImage: "person.2") } }
                if q.isEmpty {
                    Button { dismiss(); app.show(chat: .metaAI) } label: { Label("Ask Meta AI", systemImage: "sparkles") }
                    Button { scanning = true } label: { Label("Scan a contact code", systemImage: "qrcode.viewfinder") }
                    Button { dismiss(); app.push(.broadcasts) } label: { Label("Broadcast lists", systemImage: "megaphone") }
                }
                if isUsername { Button { find("") } label: { HStack { Label("Find @\(handle)", systemImage: "at"); if busy { Spacer(); ProgressView() } } } }
                if q.filter(\.isNumber).count > 6 && !isUsername { Button { lookup() } label: { HStack { Label("Message \(q)", systemImage: "phone"); if busy { Spacer(); ProgressView() } } } }
                if let error { Text(error).font(.footnote).foregroundStyle(.red) }
                ForEach(people, id: \.jid) { p in Button { go(p.jid) } label: { HStack { Avatar(jid: p.jid, size: 40); Text(app.name(p.jid)) } }.buttonStyle(.line) }
                }.listRowBackground(Color.clear)
            }.listStyle(.plain).lettered().ground(Theme.bar)
                .searchable(text: $q, placement: .navigationBarDrawer(displayMode: .always), prompt: "Name, number or @username").textInputAutocapitalization(.never)
                .sheet(isPresented: $scanning) { NavigationStack { Scanner { s in scanning = false; opened(s) }.ignoresSafeArea().navigationTitle("Scan a contact code").navigationBarTitleDisplayMode(.inline).toolbar { Button("Cancel") { scanning = false } } } }
                .alert("@\(handle) uses a key", isPresented: $asking) { TextField("Key", text: $key).textInputAutocapitalization(.characters); Button("Continue") { find(key) }; Button("Cancel", role: .cancel) {} } message: { Text("Ask them for the short code people need to write to them.") }
                .navigationTitle("New chat").navigationBarTitleDisplayMode(.inline).toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } } }
        }.tint(Theme.accent)
    }
    private func opened(_ s: String) { Task { do { let r: [String: String] = try await app.api?.get("contactlink/open", ["link": s]) ?? [:]; if let j = r["jid"] { go(j) } } catch { self.error = error.localizedDescription } } }
    private func go(_ j: String) { dismiss(); app.show(chat: j) }
    private var handle: String { let t = q.trimmingCharacters(in: .whitespaces); return t.hasPrefix("@") ? String(t.dropFirst()) : t }
    private var isUsername: Bool { q.trimmingCharacters(in: .whitespaces).hasPrefix("@") && handle.count > 2 }
    private func find(_ k: String) {
        busy = true
        error = nil
        Task {
            defer { busy = false; key = "" }
            do {
                guard let r: FoundUser = try await app.api?.get("username/find", ["q": handle, "key": k]) else { return }
                if let j = r.jid, !j.isEmpty { go(j) } else if r.key ?? false { asking = true }
            } catch { self.error = error.localizedDescription }
        }
    }
    private func lookup() {
        busy = true
        error = nil
        Task {
            defer { busy = false }
            do { let r: [String: String] = try await app.api?.get("lookup", ["phone": q]) ?? [:]; if let j = r["jid"] { go(j) } } catch { self.error = error.localizedDescription }
        }
    }
}

struct GroupRequest: Encodable { var jid: String?; var action: String; var name: String?; var members: [String]?; var on: Bool?; var parent: String? }

struct NewGroup: View {
    var parent: String?
    var start: [String] = []
    let done: () -> Void
    @EnvironmentObject var app: AppModel
    @State private var picked: [String] = []
    @State private var name = ""
    @State private var naming = false
    @State private var busy = false
    var body: some View {
        PeoplePicker(picked: $picked).onAppear { if picked.isEmpty { picked = start } }.navigationTitle(picked.isEmpty ? "Add people" : "\(picked.count) selected").navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { if busy { ProgressView() } else { Button("Next") { naming = true }.disabled(picked.isEmpty) } } }
            .alert("Name the group", isPresented: $naming) { TextField("Group name", text: $name); Button("Create", action: create); Button("Cancel", role: .cancel) {} }
    }
    private func create() {
        guard !name.trimmingCharacters(in: .whitespaces).isEmpty, let api = app.api else { return }
        busy = true
        Task {
            defer { busy = false }
            do { let c: Chat = try await api.post("group", GroupRequest(action: "create", name: name, members: picked, parent: parent)); done(); app.show(chat: c.jid) } catch { app.toast = error.localizedDescription }
        }
    }
}
