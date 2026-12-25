import SwiftUI

/// Everyone in a group call, with their picture if their camera is on.
struct PartyGrid: View {
    let c: LiveCall
    @ObservedObject var media: CallMedia
    @EnvironmentObject var app: AppModel
    var body: some View {
        GeometryReader { g in
            // A shared screen gets all the room, with everyone else on other tiles below.
            let people = (c.people ?? []).sorted { ($0.jid == c.sharing ? 0 : 1) < ($1.jid == c.sharing ? 0 : 1) }, cols = c.sharing != nil || people.count < 3 ? 1 : people.count < 9 ? 2 : 3
            let shown = Int((Double(people.count) / Double(cols)).rounded(.up)), rows = min(shown, 4)
            let h = (g.size.height - CGFloat(rows - 1) * 8) / CGFloat(max(rows, 1))
            ScrollView {
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 8), count: cols), spacing: 8) {
                    ForEach(people) { p in tile(p).frame(height: h) }
                }
            }.scrollDisabled(shown <= rows)
        }.padding(.horizontal, 10)
    }

    private func tile(_ p: Talker) -> some View {
        let live = p.stream.map { $0 > 0 && media.watching.contains($0) } ?? false
        return ZStack {
            Color.white.opacity(0.08)
            if let n = p.stream, n > 0 { PictureView(layer: media.layer(n), whole: c.sharing == p.jid).opacity(live ? 1 : 0) }
            if !live { Avatar(jid: p.jid, size: 76).opacity(p.on ? 1 : 0.5) }
        }
        .overlay(alignment: .bottomLeading) { Text(p.on ? app.name(p.jid) : "\(app.name(p.jid)) · Ringing…").font(.caption.weight(.medium)).lineLimit(1).padding(.horizontal, 9).padding(.vertical, 5).background(.black.opacity(0.45), in: Capsule()).padding(8) }
        .overlay(alignment: .topTrailing) { if p.hand ?? false { Text("✋").font(.title2).padding(8) } }
        .clipShape(RoundedRectangle(cornerRadius: 16))
        .accessibilityElement(children: .ignore).accessibilityLabel("\(app.name(p.jid))\(p.on ? "" : ", ringing")\(p.hand ?? false ? ", hand raised" : "")")
    }
}

/// Reactions drifting up over a call.
struct Cheers: View {
    let list: [Calls.Cheer]
    @EnvironmentObject var app: AppModel
    var body: some View {
        GeometryReader { g in ForEach(list) { c in Floating(c: c, name: app.name(c.who), size: g.size) } }.allowsHitTesting(false)
    }
    struct Floating: View {
        let c: Calls.Cheer
        let name: String
        let size: CGSize
        @State private var up = false
        var body: some View {
            VStack(spacing: 2) { Text(c.emoji).font(.system(size: 44)); Text(name).font(.caption2.weight(.medium)).padding(.horizontal, 7).padding(.vertical, 3).background(.black.opacity(0.4), in: Capsule()) }
                .position(x: size.width * c.x, y: up ? size.height * 0.3 : size.height * 0.78).opacity(up ? 0 : 1)
                .onAppear { withAnimation(.easeOut(duration: 2.8)) { up = true } }
        }
    }
}

/// Recent calls, new group calls and call links.
struct CallsView: View {
    @EnvironmentObject var app: AppModel
    @State private var list: [Message]?
    @State private var picking = false
    @State private var picked: [String] = []
    @State private var making = false
    @State private var link: MadeLink?
    @State private var joining = false
    @State private var typed = ""
    struct MadeLink: Identifiable { var id: String { url }; var url: String }

    var body: some View {
        VStack(spacing: 0) {
            ConnectionBar()
            List {
                Section {
                    Button { picked = []; picking = true } label: { Label("New call", systemImage: "phone.badge.plus") }
                    Menu { Button { make(true) } label: { Label("Video", systemImage: "video") }; Button { make(false) } label: { Label("Voice only", systemImage: "phone") } } label: { HStack { Label("Create a call link", systemImage: "link"); if making { Spacer(); ProgressView() } } }
                    Button { typed = UIPasteboard.general.hasURLs ? UIPasteboard.general.string.flatMap { $0.isCallLink ? $0 : nil } ?? "" : ""; joining = true } label: { Label("Join with a link", systemImage: "arrow.right.circle") }
                }.listRowBackground(Theme.theirs)
                Section("Recent") {
                    if let list, list.isEmpty { Text("No calls yet").foregroundStyle(Theme.faint) }
                    ForEach(list ?? []) { m in row(m) }
                }.listRowBackground(Theme.theirs)
            }.themed()
        }
        .tint(Theme.accent).header("Calls")
        .task(id: app.connection) { await load() }.onAppear { Task { await load() } }.refreshable { await load() }
        .onReceive(Calls.shared.$ending) { _ in Task { try? await Task.sleep(nanoseconds: 600_000_000); await load() } }
        .sheet(isPresented: $picking) {
            NavigationStack {
                PeoplePicker(picked: $picked, limit: 31, hide: [app.me]).navigationTitle(picked.isEmpty ? "New call" : "\(picked.count) selected").navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) { Button("Cancel") { picking = false } }
                        ToolbarItemGroup(placement: .primaryAction) {
                            Button { call(false) } label: { Image(systemName: "phone") }.accessibilityLabel("Voice call").disabled(picked.isEmpty)
                            Button { call(true) } label: { Image(systemName: "video") }.accessibilityLabel("Video call").disabled(picked.isEmpty)
                        }
                    }
            }.environmentObject(app)
        }
        .sheet(item: $link) { l in LinkSheet(url: l.url).environmentObject(app).presentationDetents([.medium]) }
        .alert("Join a call", isPresented: $joining) { TextField("https://call.whatsapp.com/…", text: $typed).textInputAutocapitalization(.never); Button("Join") { let t = typed.trimmingCharacters(in: .whitespacesAndNewlines); if t.isCallLink { Calls.shared.join(t) } else { app.toast = "That isn't a WhatsApp call link." } }; Button("Cancel", role: .cancel) {} }
    }

    private func row(_ m: Message) -> some View {
        let video = m.body.hasPrefix("📹"), missed = m.body.contains("Missed"), text = m.body.split(separator: " ", maxSplits: 1).last.map(String.init) ?? m.body
        return HStack(spacing: 12) {
            Avatar(jid: m.chat, size: 44)
            VStack(alignment: .leading, spacing: 2) {
                Text(app.name(m.chat)).foregroundStyle(missed ? Color.red : .primary).lineLimit(1)
                HStack(spacing: 5) { Image(systemName: m.mine ? "arrow.up.right" : "arrow.down.left").font(.caption2.weight(.bold)); Text(text).lineLimit(1) }.font(.footnote).foregroundStyle(Theme.faint)
            }.layoutPriority(1)
            Spacer(minLength: 4)
            Text(Clock.list(m.date)).font(.footnote).foregroundStyle(Theme.faint).lineLimit(1).minimumScaleFactor(0.8)
            Button { Calls.shared.start(m.chat, video: video) } label: { Image(systemName: video ? "video" : "phone").frame(width: 34, height: 40) }.buttonStyle(.borderless).accessibilityLabel(video ? "Video call back" : "Call back")
        }.contentShape(Rectangle()).onTapGesture { app.push(.info(m.chat)) }
    }

    private func load() async { if let l: [Message] = try? await app.api?.get("calls") { list = l.filter { app.chats[$0.chat]?.isPrivate != true } } }
    private func call(_ video: Bool) { let p = picked; picking = false; Calls.shared.start(people: p, video: video) }
    private func make(_ video: Bool) {
        making = true
        Task {
            defer { making = false }
            do { let r: [String: String] = try await app.api?.post("call/link", ["on": video]) ?? [:]; if let u = r["link"] { link = .init(url: u) } } catch { app.toast = error.localizedDescription }
        }
    }
}

struct LinkSheet: View {
    let url: String
    @EnvironmentObject var app: AppModel
    @Environment(\.dismiss) var dismiss
    @State private var sending = false
    @State private var picked: [String] = []
    var body: some View {
        NavigationStack {
            List {
                Section { Text(url).font(.callout.monospaced()).textSelection(.enabled) } footer: { Text("Anyone with this link can join. It keeps working for later calls.").font(.footnote) }
                Section {
                    Button { sending = true } label: { Label("Send in a chat", systemImage: "paperplane") }
                    Button { UIPasteboard.general.string = url; app.toast = "Link copied." } label: { Label("Copy", systemImage: "doc.on.doc") }
                    if let u = URL(string: url) { ShareLink(item: u) { Label("Share", systemImage: "square.and.arrow.up") } }
                    Button { dismiss(); Calls.shared.join(url) } label: { Label("Join now", systemImage: "phone.arrow.up.right") }
                }
            }.navigationTitle("Call link").navigationBarTitleDisplayMode(.inline).toolbar { Button("Done") { dismiss() } }
                .sheet(isPresented: $sending) {
                    NavigationStack {
                        PeoplePicker(picked: $picked, chats: true, limit: 10).navigationTitle("Send link").navigationBarTitleDisplayMode(.inline)
                            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { sending = false } }; ToolbarItem(placement: .confirmationAction) { Button("Send") { picked.forEach { app.send(SendRequest(chat: $0, text: "Join my call: " + url)) }; sending = false; app.toast = "Sent." }.disabled(picked.isEmpty) } }
                    }.environmentObject(app)
                }
        }.tint(Theme.accent)
    }
}
