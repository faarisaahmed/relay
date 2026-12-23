import PhotosUI
import SwiftUI

/// Details of a person or group.
struct InfoView: View {
    let jid: String
    @EnvironmentObject var app: AppModel
    @State private var group: GroupInfo?
    @State private var person: Person?
    @State private var photo: UIImage?
    @State private var bigPhoto = false
    @State private var adding = false
    @State private var editing: String?
    @State private var draft = ""
    @State private var ask: Ask?
    @State private var link: String?
    @State private var nick = false
    @State private var find = ""
    @State private var newPhoto: PhotosPickerItem?
    @State private var tagging = false
    @State private var grouping = false
    @State private var document: ChatView.Doc?
    enum Ask: String, Identifiable { case leave, delete, block; var id: String { rawValue } }

    private var chat: Chat? { app.chats[jid] }
    private var isGroup: Bool { jid.hasSuffix("@g.us") }
    private var admin: Bool { group?.members?.first { $0.jid == app.me }?.admin ?? false }
    private var canEdit: Bool { isGroup && (admin || !(group?.locked ?? false)) && chat?.readOnly != true }

    var body: some View {
        screens
        .alert(editing == "name" ? "Group name" : "Description", isPresented: Binding(get: { editing != nil }, set: { if !$0 { editing = nil } })) {
            TextField("", text: $draft)
            Button("Save") { if let e = editing { act(e, name: draft) } }
            Button("Cancel", role: .cancel) {}
        }
        .alert("Name on this phone", isPresented: $nick) {
            TextField("Name", text: $draft)
            Button("Save") { app.rename(jid, draft) }
            if Style.shared.prefs.nicknames[jid] != nil { Button("Use their usual name") { app.rename(jid, "") } }
            Button("Cancel", role: .cancel) {}
        } message: { Text("Only you see this, and only in Relay.") }
        .confirmationDialog("", isPresented: Binding(get: { ask != nil }, set: { if !$0 { ask = nil } }), presenting: ask) { a in
            switch a {
            case .leave: Button(community ? "Leave community and its groups" : "Leave group", role: .destructive) { act("leave") }
            case .delete: Button("Delete chat", role: .destructive) { if let c = chat { app.set(c, "delete", 1); app.path = []; app.places = [] } }
            case .block: Button(person?.blocked ?? false ? "Unblock" : "Block", role: .destructive) { block() }
            }
        } message: { a in Text(a == .leave ? community ? "You'll leave all of its groups too." : "You'll stop getting messages from this group." : a == .delete ? "It's removed from all your devices." : "They won't be told.") }
    }

    private var screens: some View {
        listing
        .fullScreenCover(isPresented: $bigPhoto) { ZStack { Color.black.ignoresSafeArea(); if let p = photo { ZoomPhoto.Zoom(image: p) { bigPhoto = false }.ignoresSafeArea() } } }
        .sheet(isPresented: $adding) { AddPeople(hide: Set(group?.members?.map(\.jid) ?? [])) { act("add", members: $0); if $1 { app.catchUp($0, on: jid) } }.environmentObject(app) }
    }

    private var listing: some View {
        List { top; about; calling; options; adminPart; people; ending }
        .themed()
        .navigationTitle(community ? "Community" : isGroup ? "Group" : "Contact").navigationBarTitleDisplayMode(.inline)
        .task(id: app.groupVersion) { await load() }
        .onChange(of: newPhoto) { p in Task { if let b = try? await p?.loadTransferable(type: Data.self) { await app.setPhoto(jid, b); await load() } } }
        .sheet(item: $document) { QuickLook(url: $0.url, title: $0.title).ignoresSafeArea() }
        .sheet(isPresented: $grouping) { NavigationStack { NewGroup(start: isGroup ? (group?.members ?? []).map(\.jid).filter { $0 != app.me } : [jid]) { grouping = false }.toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { grouping = false } } } }.environmentObject(app) }
        .alert("Your tag in this group", isPresented: $tagging) { TextField("Coach, Treasurer, Ana's dad…", text: $draft); Button("Save") { act("tag", name: String(draft.prefix(30))) }; Button("Cancel", role: .cancel) {} } message: { Text("Everyone here sees it next to your name.") }
    }

    @ViewBuilder private var top: some View {
            Section {
                VStack(spacing: 8) {
                    Button { bigPhoto = photo != nil } label: { Group { if let p = photo { Image(uiImage: p).resizable().scaledToFill().frame(width: 116, height: 116).clipShape(Circle()) } else { Avatar(jid: jid, size: 116) } } }.buttonStyle(.plain).accessibilityLabel("Profile photo")
                    if canEdit { PhotosPicker(selection: $newPhoto, matching: .images) { Text("Change photo").font(.footnote) }.buttonStyle(.borderless) }
                    HStack { Text(app.title(jid)).font(.title2.weight(.semibold)).multilineTextAlignment(.center); if canEdit { Button { draft = group?.name ?? ""; editing = "name" } label: { Image(systemName: "pencil") }.buttonStyle(.borderless).accessibilityLabel("Rename group") } else if !isGroup && jid != app.me { Button { draft = Style.shared.prefs.nicknames[jid] ?? app.name(jid); nick = true } label: { Image(systemName: "pencil") }.buttonStyle(.borderless).accessibilityLabel("Change name on this phone") } }
                    if jid.hasSuffix("@lid"), let u = app.contacts[jid]?.push, u.hasPrefix("@") { Text(u).foregroundStyle(Theme.faint).textSelection(.enabled) }
                    if let p = app.contacts[jid]?.phone { Text(AppModel.phone(String(p.dropFirst()))).foregroundStyle(Theme.faint).textSelection(.enabled) } else if isGroup { Text("\(community ? "Community" : "Group") · \(group?.members?.count ?? 0) members").foregroundStyle(Theme.faint) }
                }.frame(maxWidth: .infinity)
            }.listRowBackground(Color.clear)
    }

    @ViewBuilder private var about: some View {
            if let a = person?.about, !a.isEmpty { Section("About") { Text(a) } }
            if let p = chat?.parent, app.chats[p] != nil { Section("Part of") { Button { app.push(.community(p)) } label: { HStack { Avatar(jid: p, size: 34); Text(app.name(p)).foregroundStyle(Color.primary) } } } }
            if isGroup, canEdit || !(group?.topic ?? "").isEmpty {
                Section("Description") {
                    Text(group?.topic?.isEmpty ?? true ? "No description" : app.systemText(group!.topic!)).foregroundStyle(group?.topic?.isEmpty ?? true ? Theme.faint : .primary)
                    if canEdit { Button("Edit description") { draft = group?.topic ?? ""; editing = "topic" } }
                }
            }
            if !isGroup, jid != app.me { Section { TextField("Birthday, how you met, anything", text: Binding(get: { Style.shared.prefs.notes[jid] ?? "" }, set: { Style.shared.prefs.notes[jid] = $0.isEmpty ? nil : $0 }), axis: .vertical) } header: { Text("Private note") } footer: { Text("Only on this phone.") } }
    }

    @ViewBuilder private var calling: some View {
            if jid != app.me && chat?.readOnly != true && !community && chat?.isNews != true {
                Section {
                    Button { Calls.shared.start(jid, video: false) } label: { row(isGroup ? "Call everyone in this group" : "Voice call", "phone") }
                    Button { Calls.shared.start(jid, video: true) } label: { row(isGroup ? "Video call everyone" : "Video call", "video") }
                }
            }
    }

    @ViewBuilder private var options: some View {
            if !community { Section {
                Button { app.push(.gallery(jid)) } label: { row("Media, documents and links", "photo.on.rectangle") }
                NavigationLink {
                    WallpaperEditor(title: "Wallpaper for this chat", w: Binding(get: { Style.shared.wallpaper(jid) }, set: { Style.shared.prefs.wallpapers[jid] = $0 }), clear: { Style.shared.prefs.wallpapers[jid] = nil })
                } label: { row("Wallpaper", "photo") }
                if let c = chat {
                    HStack { row("Mute", "bell.slash"); Spacer(); Menu(c.isMuted ? ((c.mutedUntil ?? 0) == -1 ? "Always" : "Until " + Clock.full(Date(timeIntervalSince1970: Double(c.mutedUntil ?? 0) / 1000))) : "Off") { MuteMenu(c: c) } }
                    Picker(selection: Binding(get: { c.ephemeral ?? 0 }, set: { app.set(c, "ephemeral", Int64($0)) })) {
                        Text("Off").tag(0); Text("24 hours").tag(86400); Text("7 days").tag(604800); Text("90 days").tag(7776000)
                        if ![0, 86400, 604800, 7776000].contains(c.ephemeral ?? 0) { Text("Custom").tag(c.ephemeral ?? 0) }
                    } label: { row("Disappearing messages", "timer") }.disabled(isGroup && !canEdit)
                }
                if chat != nil { Button { export() } label: { row("Export chat as text", "square.and.arrow.up") } }
                if jid != app.me, chat?.isNews != true { Button { grouping = true } label: { row(isGroup ? "New group with these people" : "New group with \(app.name(jid))", "person.2.badge.plus") } }
            } }
    }

    @ViewBuilder private var adminPart: some View {
            if isGroup, admin {
                Section("Admin") {
                    if !community { Toggle("Only admins can send messages", isOn: Binding(get: { group?.announce ?? false }, set: { act("announce", on: $0) })) }
                    Toggle("Only admins can edit details", isOn: Binding(get: { group?.locked ?? false }, set: { act("locked", on: $0) }))
                    if !community { Toggle("Members can add people", isOn: Binding(get: { group?.addAll ?? false }, set: { act("addall", on: $0) })) }
                    Toggle("Approve new members", isOn: Binding(get: { group?.approval ?? false }, set: { act("approval", on: $0) }))
                    NavigationLink { Requests(jid: jid) } label: { row("Requests to join", "person.crop.circle.badge.questionmark") }
                    if let link { ShareLink(item: link) { row("Share \(link)", "square.and.arrow.up") } } else { Button { invite() } label: { row("Get invite link", "link") } }
                }.tint(Theme.accent)
            }
    }

    @ViewBuilder private var people: some View {
            if let ms = group?.members {
                Section("Members") {
                    if ms.count > 8 { TextField("Find a member", text: $find) }
                    if !community, let me = ms.first(where: { $0.jid == app.me }) { Button { draft = me.tag ?? ""; tagging = true } label: { HStack { row("Your tag here", "tag"); Spacer(); Text(me.tag ?? "None").foregroundStyle(Theme.faint) } } }
                    if admin || group?.addAll ?? false { Button { adding = true } label: { row("Add people", "person.badge.plus") } }
                    ForEach(ms.filter { find.isEmpty || app.name($0.jid).localizedCaseInsensitiveContains(find) || ($0.tag ?? "").localizedCaseInsensitiveContains(find) }.sorted { ($0.jid == app.me ? 0 : $0.admin ?? false ? 1 : 2, app.name($0.jid)) < ($1.jid == app.me ? 0 : $1.admin ?? false ? 1 : 2, app.name($1.jid)) }) { m in member(m) }
                }
            }
    }

    @ViewBuilder private var ending: some View {
            if let gs = person?.groups, !gs.isEmpty { Section("Groups in common") { ForEach(gs, id: \.self) { g in Button { app.push(.chat(g)) } label: { HStack { Avatar(jid: g, size: 34); Text(app.name(g)) } }.buttonStyle(.plain) } } }
            Section {
                if isGroup { if chat?.readOnly != true || admin { Button(community ? "Leave community" : "Leave group", role: .destructive) { ask = .leave } } } else if jid != app.me { Button(person?.blocked ?? false ? "Unblock" : "Block", role: .destructive) { ask = .block } }
                if chat != nil, !community { Button("Delete chat", role: .destructive) { ask = .delete } }
            }
    }

    private func row(_ t: String, _ i: String) -> some View { Label { Text(t).foregroundStyle(Color.primary).lineLimit(1) } icon: { Image(systemName: i).foregroundStyle(Theme.accent) } }

    @ViewBuilder private func member(_ m: Member) -> some View {
        Menu {
            if m.jid != app.me {
                Button { app.push(.chat(m.jid)) } label: { Label("Message", systemImage: "message") }
                Button { app.push(.info(m.jid)) } label: { Label("Details", systemImage: "info.circle") }
                if admin && !(m.owner ?? false) {
                    Button { act(m.admin ?? false ? "demote" : "promote", members: [m.jid]) } label: { Label(m.admin ?? false ? "Remove as admin" : "Make admin", systemImage: "person.badge.key") }
                    Button(role: .destructive) { act("remove", members: [m.jid]) } label: { Label(community ? "Remove from the community" : "Remove from group", systemImage: "person.badge.minus") }
                }
            }
        } label: { HStack { Avatar(jid: m.jid, size: 38); VStack(alignment: .leading, spacing: 0) { Text(app.name(m.jid)).foregroundStyle(Color.primary); if let t = m.tag, !t.isEmpty { Text(t).font(.caption).foregroundStyle(Theme.faint) } }; Spacer(); if m.admin ?? false { Text("Admin").font(.caption).foregroundStyle(Theme.faint) } } }
    }

    private func load() async {
        guard let api = app.api else { return }
        if isGroup { group = try? await api.get("group", ["jid": jid]) }
        photo = await app.files.avatar(jid, version: chat?.avatar, full: true, api)
        if !isGroup { person = try? await api.get("person", ["jid": jid]) }
    }

    private func act(_ a: String, name: String? = nil, members: [String]? = nil, on: Bool? = nil) {
        app.run { api in
            if a == "leave" { let _: API.OK = try await api.post("group", GroupRequest(jid: jid, action: a)); await MainActor.run { if community { app.path = []; app.updates = []; app.places = [] } }; await load(); return }
            let g: GroupInfo = try await api.post("group", GroupRequest(jid: jid, action: a, name: name, members: members, on: on))
            await MainActor.run { group = g }
        }
    }

    private var community: Bool { chat?.isCommunity ?? group?.community ?? false }

    private func export() {
        app.run { api in
            let u = FileManager.default.temporaryDirectory.appendingPathComponent(await app.title(jid).filter { $0.isLetter || $0.isNumber || $0 == " " } + ".txt")
            if try await api.download("export", ["chat": jid], to: u) { await MainActor.run { document = .init(url: u, title: u.lastPathComponent) } }
        }
    }

    private func invite() { app.run { api in let r: [String: String] = try await api.post("group", GroupRequest(jid: jid, action: "invite")); await MainActor.run { link = r["link"] } } }

    private func block() {
        let on = !(person?.blocked ?? false)
        app.run { api in try await api.act("block", ["chat": .s(jid), "on": .b(on)]); await MainActor.run { person?.blocked = on } }
    }
}

struct AddPeople: View {
    let hide: Set<String>
    let done: ([String], Bool) -> Void
    @State private var picked: [String] = []
    @State private var history = false
    @Environment(\.dismiss) var dismiss
    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                PeoplePicker(picked: $picked, hide: hide)
                Toggle(isOn: $history) { VStack(alignment: .leading, spacing: 2) { Text("Send them recent messages"); Text("The last two weeks, up to 100, as a file in your chat with them.").font(.footnote).foregroundStyle(Theme.faint) } }.tint(Theme.accent).padding(14).background(Theme.bar)
            }.navigationTitle("Add people").navigationBarTitleDisplayMode(.inline)
                .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }; ToolbarItem(placement: .confirmationAction) { Button("Add") { done(picked, history); dismiss() }.disabled(picked.isEmpty) } }
        }
    }
}

struct Gallery: View {
    let jid: String
    @EnvironmentObject var app: AppModel
    @State private var tab = "media"
    @State private var items: [String: [Message]] = [:]
    @State private var ended: Set<String> = []
    @State private var viewing: Message?
    @State private var document: ChatView.Doc?
    @Environment(\.openURL) var openURL

    var body: some View {
        let list = items[tab] ?? []
        ScrollView {
            if tab == "media" {
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 2), count: 3), spacing: 2) { ForEach(list) { m in Tile(m: m).onTapGesture { viewing = m }.onAppear { if m.id == list.last?.id { Task { await load() } } } } }
            } else {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(list) { m in
                        Button { tap(m) } label: { FoundRow(m: m, title: tab == "docs" ? m.media?.file ?? "Document" : m.link?.title ?? app.name(m.sender)).padding(.horizontal).padding(.vertical, 5) }.buttonStyle(.plain).onAppear { if m.id == list.last?.id { Task { await load() } } }
                        Divider().padding(.leading)
                    }
                }
            }
        }
        .overlay { if items[tab]?.isEmpty ?? false { Text("Nothing here yet").foregroundStyle(Theme.faint) } }
        .safeAreaInset(edge: .top) { Picker("", selection: $tab) { Text("Media").tag("media"); Text("Documents").tag("docs"); Text("Links").tag("links") }.pickerStyle(.segmented).padding(10).background(Theme.bar) }
        .navigationTitle(app.title(jid)).navigationBarTitleDisplayMode(.inline)
        .task(id: tab) { if items[tab] == nil { await load() } }
        .fullScreenCover(item: $viewing) { m in Viewer(items: (items["media"] ?? []).reversed(), at: m.id).environmentObject(app) }
        .sheet(item: $document) { QuickLook(url: $0.url, title: $0.title).ignoresSafeArea() }
    }
    private func load() async {
        let t = tab
        guard !ended.contains(t), let p: [Message] = try? await app.api?.get("gallery", ["chat": jid, "tab": t, "before": "\(items[t]?.last?.ts ?? 0)"]) else { return }
        items[t, default: []] += p.filter { n in !(items[t] ?? []).contains { $0.id == n.id } }
        if p.count < 90 { ended.insert(t) }
    }
    private func tap(_ m: Message) {
        if tab == "links" { if let w = m.body.split(whereSeparator: \.isWhitespace).first(where: { $0.hasPrefix("http") }), let u = URL(string: String(w)) { openURL(u) }; return }
        Task { do { document = .init(url: try await app.files.file(m, app.api), title: m.media?.file ?? "") } catch { app.toast = error.localizedDescription } }
    }
    private struct Tile: View {
        let m: Message
        @EnvironmentObject var app: AppModel
        @State private var image: UIImage?
        var body: some View {
            Theme.chip.aspectRatio(1, contentMode: .fit)
                .overlay { if let i = image ?? app.files.thumb(m.id, m.media?.thumb) { Image(uiImage: i).resizable().scaledToFill().allowsHitTesting(false) } }
                .overlay(alignment: .bottomLeading) { if m.kind == "video" { Label(Clock.length(m.media?.duration ?? 0), systemImage: "video.fill").font(.caption2).foregroundStyle(.white).padding(5).shadow(radius: 2) } }
                .clipped().contentShape(Rectangle())
                .task { if m.kind == "image" { image = try? await app.files.image(m, side: 400, app.api) } }
                .accessibilityLabel(m.kind == "video" ? "Video" : "Photo")
        }
    }
}
