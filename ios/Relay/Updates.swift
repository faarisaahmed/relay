import PhotosUI
import SwiftUI

func followers(_ n: Int?) -> String? { n.map { $0 == 1 ? "1 follower" : $0.formatted(.number.notation(.compactName)) + " followers" } }

/// Statuses from people you know, and the channels you follow.
struct UpdatesView: View {
    @EnvironmentObject var app: AppModel
    @State private var all: [Message]?
    @State private var watching: Who?
    @State private var seen = Set(UserDefaults.standard.stringArray(forKey: "seen") ?? [])
    @State private var writing = false
    @State private var following = false
    @State private var camera = false
    @State private var showPhotos = false
    @State private var photos: [PhotosPickerItem] = []
    @State private var drafts: [Draft] = []
    @State private var busy = false
    @State private var deleting: Chat?
    struct Who: Identifiable { var id: String; var items: [Message] }

    private var mine: [Message] { (all ?? []).filter { $0.mine && !$0.isRevoked } }
    private var people: [Who] {
        Dictionary(grouping: (all ?? []).filter { !$0.mine && !$0.isRevoked }, by: \.sender).map { Who(id: $0, items: $1) }.sorted { (new($0) ? 1 : 0, $0.items.last!.ts) > (new($1) ? 1 : 0, $1.items.last!.ts) }
    }
    private func new(_ w: Who) -> Bool { w.items.contains { !seen.contains($0.id) } }

    var body: some View {
        VStack(spacing: 0) {
            ConnectionBar()
            List {
                Section { myStatus; ForEach(people) { w in person(w) } } header: { Text("Status") }
                Section {
                    ForEach(app.channels) { ChatLink(c: $0, deleting: $deleting) }
                    if app.channels.isEmpty { Text("Channels you follow appear here.").foregroundStyle(Theme.faint).listRowBackground(Color.clear) }
                    Button { following = true } label: { Label("Follow a channel", systemImage: "plus") }.listRowBackground(Color.clear)
                } header: { Text("Channels") }
            }
            .listStyle(.plain).lettered().ground(Theme.bar).refreshable { await load() }
        }
        .header("Updates")
        .toolbar { ToolbarItem(placement: .primaryAction) { if busy { ProgressView() } else { add { Image(systemName: "plus") } } } }
        .task(id: app.statusVersion) { await load() }
        .sheet(isPresented: $following) { FollowChannel().environmentObject(app) }
        .sheet(isPresented: $camera) { Camera { shot($0) }.ignoresSafeArea() }
        .photosPicker(isPresented: $showPhotos, selection: $photos, maxSelectionCount: 10, matching: .any(of: [.images, .videos]), preferredItemEncoding: .compatible)
        .onChange(of: photos) { p in if !p.isEmpty { photos = []; prepare(p) } }
        .fullScreenCover(isPresented: $writing) { StatusWriter().environmentObject(app) }
        .fullScreenCover(isPresented: Binding(get: { !drafts.isEmpty }, set: { if !$0 { drafts = [] } })) {
            DraftView(drafts: drafts, title: "your status") { l, caption in drafts = []; app.send(l, caption: caption, to: statusChat) }.environmentObject(app)
        }
        .fullScreenCover(item: $watching) { w in
            StatusView(who: w, start: w.items.first?.mine ?? false ? 0 : w.items.firstIndex { !seen.contains($0.id) } ?? 0) { m in
                guard !m.mine, seen.insert(m.id).inserted else { return }
                UserDefaults.standard.set(Array(seen.intersection(Set((all ?? []).map(\.id)))), forKey: "seen")
                if !Style.shared.prefs.hideRead { Task { try? await app.api?.act("seen", ["id": .s(m.id)]) } }
            }.environmentObject(app)
        }
        .confirmationDialog("Stop following this channel?", isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }), titleVisibility: .visible, presenting: deleting) { c in
            Button("Unfollow", role: .destructive) { app.set(c, "delete", 1) }
        }
    }

    private func add<L: View>(@ViewBuilder label: () -> L) -> some View {
        Menu {
            Button { writing = true } label: { Label("Text", systemImage: "textformat") }
            Button { showPhotos = true } label: { Label("Photos and videos", systemImage: "photo.on.rectangle") }
            Button { camera = true } label: { Label("Camera", systemImage: "camera") }
        } label: { label() }.accessibilityLabel("New status")
    }

    @ViewBuilder private var myStatus: some View {
        let face = Avatar(jid: app.me, size: 50).padding(4)
        Group {
            if let last = mine.last {
                Button { watching = Who(id: app.me, items: mine) } label: {
                    HStack(spacing: 13) {
                        face.overlay(Circle().stroke(last.status == Status.failed ? .red : Theme.accent, lineWidth: 2.5))
                        VStack(alignment: .leading) { Text("My status").font(.body.weight(.semibold)); Text(last.status == Status.failed ? "Not sent. Open it to try again." : last.status == Status.pending ? "Sending…" : "\(Clock.full(last.date)) · \(mine.count)").font(.subheadline).foregroundStyle(Theme.faint) }
                        Spacer()
                    }.contentShape(Rectangle())
                }
            } else {
                add {
                    HStack(spacing: 13) {
                        face.overlay(alignment: .bottomTrailing) { Image(systemName: "plus.circle.fill").font(.title3).foregroundStyle(Theme.onAccent, Theme.accent) }
                        VStack(alignment: .leading) { Text("My status").font(.body.weight(.semibold)); Text("Share something for 24 hours").font(.subheadline).foregroundStyle(Theme.faint) }
                        Spacer()
                    }.contentShape(Rectangle())
                }
            }
        }.buttonStyle(.plain).foregroundStyle(Color.primary).listRowBackground(Color.clear)
    }

    private func person(_ w: Who) -> some View {
        Button { watching = w } label: {
            HStack(spacing: 13) {
                Avatar(jid: w.id, size: 50).padding(4).overlay(Circle().stroke(new(w) ? Theme.accent : Theme.chip, lineWidth: 2.5))
                VStack(alignment: .leading) { Text(app.name(w.id)).font(.body.weight(.semibold)); Text("\(Clock.full(w.items.last!.date)) · \(w.items.count)").font(.subheadline).foregroundStyle(Theme.faint) }
                Spacer()
            }.contentShape(Rectangle())
        }.buttonStyle(.press).listRowBackground(Color.clear)
    }

    private func load() async { if let l: [Message] = try? await app.api?.get("status") { all = l } else if all == nil { all = [] } }

    private func prepare(_ items: [PhotosPickerItem]) {
        busy = true
        Task {
            let out = await Prepare.items(items, app.files)
            busy = false
            if out.count < items.count { app.toast = "Some items couldn't be loaded." }
            drafts = out
        }
    }

    private func shot(_ c: Camera.Result) {
        camera = false
        busy = true
        Task {
            try? await Task.sleep(nanoseconds: 500_000_000) // let the camera close before the next screen opens
            switch c {
            case .photo(let i): if let b = i.jpegData(compressionQuality: 0.95), let d = await Prepare.photo(b, app.files) { drafts = [d] }
            case .video(let u): if let d = await Prepare.video(u, app.files) { drafts = [d] }
            }
            busy = false
        }
    }
}

/// A status made of words on a coloured page.
struct StatusWriter: View {
    @EnvironmentObject var app: AppModel
    @Environment(\.dismiss) var dismiss
    @State private var text = ""
    @State private var color = UInt32(UserDefaults.standard.object(forKey: "statusColor") as? Int ?? 0x1F6F5C)
    @FocusState private var typing: Bool
    static let colors: [UInt32] = [0x1F6F5C, 0x2D6CB5, 0x7A4B9A, 0xB23A5B, 0xA8501F, 0x4A5A2C, 0x37474F, 0x15181C]
    private var trimmed: String { text.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        ZStack {
            Color(hex: color).ignoresSafeArea().onTapGesture { typing = true }
            TextField("", text: $text, prompt: Text("Type a status").foregroundColor(.white.opacity(0.6)), axis: .vertical).focused($typing)
                .font(.system(size: text.count > 200 ? 20 : text.count > 80 ? 26 : 34, weight: .medium)).multilineTextAlignment(.center).padding(28)
            VStack {
                HStack {
                    Button { dismiss() } label: { Image(systemName: "xmark").font(.title3).frame(width: 44, height: 44) }.accessibilityLabel("Close")
                    Spacer()
                    Button { send() } label: { Text("Share").font(.headline).padding(.horizontal, 18).padding(.vertical, 9).background(.white.opacity(trimmed.isEmpty ? 0.2 : 0.95), in: Capsule()).foregroundStyle(trimmed.isEmpty ? .white : Color(hex: color)) }.disabled(trimmed.isEmpty)
                }
                Spacer()
                HStack(spacing: 10) {
                    ForEach(Self.colors, id: \.self) { c in
                        Button { color = c; UserDefaults.standard.set(Int(c), forKey: "statusColor") } label: { Circle().fill(Color(hex: c)).frame(width: 30, height: 30).overlay(Circle().stroke(.white, lineWidth: c == color ? 3 : 1)) }.accessibilityLabel("Background color").accessibilityAddTraits(c == color ? .isSelected : [])
                    }
                }
                Text("Your contacts can see it for 24 hours, following your WhatsApp status privacy.").font(.caption).multilineTextAlignment(.center).opacity(0.85).padding(.top, 6)
            }.padding(14)
        }
        .foregroundStyle(.white).tint(.white).onAppear { typing = true }
    }

    private func send() {
        let q = SendRequest(chat: statusChat, text: trimmed, color: color | 0xFF00_0000)
        var m = Message(id: q.id, chat: statusChat, sender: app.me, ts: 0, kind: "text", status: Status.pending, seq: 0)
        m.color = q.color
        app.send(q, preview: m)
        dismiss()
    }
}

/// Finds a channel by its link, since WhatsApp's own directory isn't open to other apps.
struct FollowChannel: View {
    @EnvironmentObject var app: AppModel
    @Environment(\.dismiss) var dismiss
    @State private var link = ""
    @State private var found: ChannelInfo?
    @State private var error: String?
    @State private var busy = false
    var body: some View {
        NavigationStack {
            Form { Group {
                ChannelSearch { found = $0 }
                Section {
                    TextField("https://whatsapp.com/channel/…", text: $link).textInputAutocapitalization(.never).autocorrectionDisabled().keyboardType(.URL).onSubmit(look)
                    if UIPasteboard.general.hasURLs || UIPasteboard.general.hasStrings { Button("Paste link") { link = UIPasteboard.general.string ?? link; look() } }
                } footer: { Text("Or paste a channel's link.").font(.footnote) }
                if let error { Text(error).foregroundStyle(.red) }
                if let f = found {
                    Section {
                        VStack(alignment: .leading, spacing: 6) {
                            HStack { Text(f.name).font(.headline); if f.verified ?? false { Image(systemName: "checkmark.seal.fill").foregroundStyle(Theme.accent).accessibilityLabel("Verified") } }
                            if let n = followers(f.followers) { Text(n).font(.subheadline).foregroundStyle(Theme.faint) }
                            if let a = f.about, !a.isEmpty { Text(a).font(.subheadline) }
                        }
                        Button(f.following ? "Open" : "Follow") { follow(f) }.font(.headline)
                    }
                }
            }.listRowBackground(Theme.theirs) }.themed().tint(Theme.accent)
            .overlay { if busy { ProgressView() } }.disabled(busy)
            .navigationTitle("Follow a channel").navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }; ToolbarItem(placement: .confirmationAction) { Button("Find", action: look).disabled(link.isEmpty) } }
        }
    }
    private func attempt(_ f: @escaping (API) async throws -> Void) {
        guard let api = app.api else { return }
        busy = true
        error = nil
        Task {
            defer { busy = false }
            do { try await f(api) } catch { self.error = error.localizedDescription }
        }
    }
    private func look() { found = nil; attempt { found = try await $0.get("channel", ["q": link]) } }
    private func follow(_ c: ChannelInfo) {
        attempt { api in
            if !c.following { try await api.act("channel/follow", ["chat": .s(c.jid), "on": .b(true)]) }
            dismiss()
            app.tab = 1
            app.updates = [.chat(c.jid)]
        }
    }
}

struct ChannelPage: View {
    let jid: String
    @EnvironmentObject var app: AppModel
    @State private var info: ChannelInfo?
    @State private var leaving = false
    var body: some View {
        List {
            VStack(spacing: 8) {
                Avatar(jid: jid, size: 116)
                HStack { Text(app.title(jid)).font(.title2.weight(.semibold)).multilineTextAlignment(.center); if info?.verified ?? false { Image(systemName: "checkmark.seal.fill").foregroundStyle(Theme.accent).accessibilityLabel("Verified") } }
                if let n = followers(info?.followers ?? app.chats[jid]?.followers) { Text(n).foregroundStyle(Theme.faint) }
            }.frame(maxWidth: .infinity).listRowBackground(Color.clear)
            if let a = info?.about, !a.isEmpty { Section("About") { Text(a) }.listRowBackground(Theme.theirs) }
            Section {
                Button { app.push(.gallery(jid)) } label: { Label("Media, documents and links", systemImage: "photo.on.rectangle") }
                if let c = app.chats[jid] { Toggle(isOn: Binding(get: { c.isMuted }, set: { app.set(c, "mute", $0 ? -1 : 0) })) { Label("Mute", systemImage: "bell.slash") } }
                if let l = info?.link, let u = URL(string: l) { ShareLink(item: u) { Label("Share channel link", systemImage: "square.and.arrow.up") } }
            }.listRowBackground(Theme.theirs)
            Section { Button("Unfollow", role: .destructive) { leaving = true } }.listRowBackground(Theme.theirs)
        }
        .tint(Theme.accent).lettered().scrollContentBackground(.hidden).background(Theme.canvas).navigationTitle("Channel").navigationBarTitleDisplayMode(.inline)
        .task { info = try? await app.api?.get("channel", ["q": jid]) }
        .confirmationDialog("Stop following this channel?", isPresented: $leaving, titleVisibility: .visible) {
            Button("Unfollow", role: .destructive) { if let c = app.chats[jid] { app.updates = []; app.path = []; app.set(c, "delete", 1) } }
        }
    }
}

struct StatusView: View {
    let who: UpdatesView.Who
    @State var at: Int
    let seen: (Message) -> Void
    @EnvironmentObject var app: AppModel
    @Environment(\.dismiss) var dismiss
    @State private var part = 0.0
    @State private var reply = ""
    @State private var info: Message?
    @State private var deleting = false
    @FocusState private var typing: Bool
    private let tick = Timer.publish(every: 0.05, on: .main, in: .common).autoconnect()

    init(who: UpdatesView.Who, start: Int, seen: @escaping (Message) -> Void) { self.who = who; _at = State(initialValue: start); self.seen = seen }

    var body: some View {
        let m = who.items[at]
        ZStack {
            Color.black.ignoresSafeArea()
            Group {
                switch m.kind {
                case "image": StatusPhoto(m: m).id(m.id)
                case "video", "ptv": VideoPage(m: m, showing: true).id(m.id)
                case "voice", "audio": ZStack { back(m).ignoresSafeArea(); VoiceView(m: m).padding(14).background(Theme.theirs, in: RoundedRectangle(cornerRadius: 18)).foregroundStyle(Color.primary).padding(.horizontal, 40) }
                default: ZStack { back(m); Text(m.body.isEmpty ? app.summary(m) : m.body).font(.title.weight(.medium)).foregroundStyle(.white).multilineTextAlignment(.center).padding(30) }.ignoresSafeArea()
                }
            }
            HStack(spacing: 0) {
                Color.clear.contentShape(Rectangle()).onTapGesture { typing ? (typing = false) : step(-1) }.accessibilityLabel("Previous").accessibilityAddTraits(.isButton)
                Color.clear.contentShape(Rectangle()).onTapGesture { typing ? (typing = false) : step(1) }.accessibilityLabel("Next").accessibilityAddTraits(.isButton)
            }.padding(.vertical, 90)
            VStack(spacing: 10) {
                HStack(spacing: 4) { ForEach(who.items.indices, id: \.self) { i in GeometryReader { g in ZStack(alignment: .leading) { Capsule().fill(.white.opacity(0.35)); Capsule().fill(.white).frame(width: g.size.width * (i < at ? 1 : i == at ? part : 0)) } }.frame(height: 3) } }
                HStack { Avatar(jid: who.id, size: 36).background(Theme.bar, in: Circle()); VStack(alignment: .leading) { Text(app.name(who.id)).font(.subheadline.weight(.semibold)); Text(Clock.full(m.date)).font(.caption).opacity(0.8) }; Spacer(); Button { dismiss() } label: { Image(systemName: "xmark").frame(width: 44, height: 44) }.accessibilityLabel("Close") }
                Spacer()
                if m.kind != "text" && !m.body.isEmpty { Text(m.body).multilineTextAlignment(.center).padding(10).background(.black.opacity(0.45), in: RoundedRectangle(cornerRadius: 10)) }
                if m.mine {
                    HStack {
                        Button { if m.status == Status.failed { app.retry(m); dismiss() } else { info = m } } label: { Label(m.status == Status.failed ? "Try again" : "Seen by", systemImage: m.status == Status.failed ? "arrow.clockwise" : "eye").padding(.horizontal, 18).padding(.vertical, 11).background(.black.opacity(0.4), in: Capsule()) }
                        Spacer()
                        Button { deleting = true } label: { Image(systemName: "trash").frame(width: 44, height: 44).background(.black.opacity(0.4), in: Circle()) }.accessibilityLabel("Delete this status")
                    }
                } else {
                    HStack {
                        TextField("", text: $reply, prompt: Text("Reply").foregroundColor(.white.opacity(0.7))).focused($typing).padding(.horizontal, 16).padding(.vertical, 11).background(.black.opacity(0.4), in: Capsule()).overlay(Capsule().stroke(.white.opacity(0.5)))
                        if !reply.isEmpty { Button { send(m) } label: { Image(systemName: "arrow.up").font(.headline).foregroundStyle(Theme.onAccent).frame(width: 42, height: 42).background(Theme.accent, in: Circle()) }.accessibilityLabel("Send") }
                    }
                }
            }.foregroundStyle(.white).padding(12)
        }
        .onAppear { seen(m) }
        .sheet(item: $info) { MessageInfo(m: $0).environmentObject(app) }
        .confirmationDialog("Delete this status?", isPresented: $deleting, titleVisibility: .visible) {
            Button("Delete for everyone", role: .destructive) { app.run { try await $0.act("delete", ["chat": .s(statusChat), "id": .s(m.id), "everyone": .b(true)]) }; dismiss() }
        }
        .onReceive(tick) { _ in
            guard !typing, info == nil, !deleting else { return }
            part += 0.05 / Double(["video", "voice", "audio"].contains(m.kind) ? max(m.media?.duration ?? 10, 3) + 1 : 6)
            if part >= 1 { step(1) }
        }
    }
    private func back(_ m: Message) -> Color { m.color.map { Color(hex: $0 & 0xFFFFFF) } ?? Theme.color(for: m.id).opacity(0.55) }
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
