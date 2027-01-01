import EventKit
import EventKitUI
import SwiftUI

// Communities, and what groups have beyond plain messages.

// MARK: communities

struct CommunitiesView: View {
    @EnvironmentObject var app: AppModel
    @State private var making = false
    var body: some View {
        VStack(spacing: 0) {
            ConnectionBar()
            List {
                ForEach(app.communities) { c in
                    Section {
                        Button { app.push(.community(c.jid)) } label: {
                            HStack(spacing: 12) { Avatar(jid: c.jid, size: 46); Text(app.name(c.jid)).font(.headline); Spacer(); Image(systemName: "chevron.right").font(.footnote.weight(.semibold)).foregroundStyle(Theme.faint) }.contentShape(Rectangle())
                        }.buttonStyle(.press)
                        ForEach(app.groups(in: c.jid).prefix(4)) { GroupLine(c: $0) }
                        if app.groups(in: c.jid).count > 4 { Button("See all groups") { app.push(.community(c.jid)) }.font(.subheadline) }
                    }.listRowBackground(Theme.theirs)
                }
                if app.communities.isEmpty {
                    VStack(spacing: 10) {
                        Image(systemName: "person.3").font(.system(size: 40)).foregroundStyle(Theme.accent)
                        Text("Communities you're in show up here, with their announcements and groups.").foregroundStyle(Theme.faint).multilineTextAlignment(.center)
                    }.frame(maxWidth: .infinity).padding(.vertical, 40).listRowBackground(Color.clear)
                }
            }.listStyle(.insetGrouped)
        }
        .themed().header("Communities")
        .toolbar { ToolbarItem(placement: .primaryAction) { Button { making = true } label: { Image(systemName: "plus") }.accessibilityLabel("New community") } }
        .sheet(isPresented: $making) { NewCommunity().environmentObject(app) }
    }
}

struct GroupLine: View {
    let c: Chat
    @EnvironmentObject var app: AppModel
    var body: some View {
        Button { app.push(.chat(c.jid)) } label: {
            HStack(spacing: 12) {
                if c.isNews { Image(systemName: "megaphone.fill").foregroundStyle(Theme.accent).frame(width: 40, height: 40).background(Theme.accent.opacity(0.14), in: Circle()) } else { Avatar(jid: c.jid, size: 40) }
                VStack(alignment: .leading, spacing: 2) {
                    Text(c.isNews ? "Announcements" : app.name(c.jid)).font(.body.weight(.medium)).lineLimit(1)
                    if let l = c.last { Text((c.isNews || l.kind == "system" ? "" : app.name(l.sender) + ": ") + describe(kind: l.kind, text: app.systemText(l.text ?? "", at: l.kind != "system"), file: l.file, revoked: l.revoked ?? false)).font(.subheadline).foregroundStyle(Theme.faint).lineLimit(1) }
                }
                Spacer(minLength: 4)
                VStack(alignment: .trailing, spacing: 4) {
                    if c.last != nil { Text(Clock.list(Date(timeIntervalSince1970: Double(c.ts) / 1000))).font(.caption).foregroundStyle(Theme.faint) }
                    if c.hasUnread { Text(c.unreadCount > 0 ? "\(c.unreadCount)" : " ").font(.caption.weight(.bold)).foregroundStyle(Theme.onAccent).padding(.horizontal, 6).frame(minWidth: 21, minHeight: 21).background(c.isMuted ? Theme.faint : Theme.accent, in: Capsule()).accessibilityLabel("\(c.unreadCount) unread") }
                }
            }.contentShape(Rectangle())
        }.buttonStyle(.press)
    }
}

struct CommunityPage: View {
    let jid: String
    @EnvironmentObject var app: AppModel
    @State private var c: CommunityInfo?
    @State private var busy: String?
    @State private var waiting: Set<String> = []
    @State private var making = false
    @State private var linking = false
    @State private var link: String?
    @State private var removing: SubGroup?

    private var admin: Bool { c?.admin ?? false }
    private var others: [SubGroup] { (c?.groups ?? []).filter { !($0.joined ?? false) && app.chats[$0.jid] == nil } }

    var body: some View {
        List {
            Section {
                Button { app.push(.info(jid)) } label: {
                    VStack(spacing: 8) {
                        Avatar(jid: jid, size: 92)
                        Text(app.name(jid)).font(.title2.weight(.semibold)).multilineTextAlignment(.center)
                        Text(["Community", c.map { "\(max($0.groups?.count ?? 0, 1)) groups" }, c.flatMap { ($0.people ?? 0) > 0 ? "\($0.people!) people" : nil }].compactMap { $0 }.joined(separator: " · ")).font(.subheadline).foregroundStyle(Theme.faint)
                        if let t = c?.topic, !t.isEmpty { Text(app.systemText(t)).font(.subheadline).multilineTextAlignment(.center) }
                    }.frame(maxWidth: .infinity).contentShape(Rectangle())
                }.buttonStyle(.press).accessibilityHint("Shows details and members")
            }.listRowBackground(Color.clear)
            Section("Your groups") {
                ForEach(app.groups(in: jid)) { g in
                    GroupLine(c: g).swipeActions { if admin && !g.isNews { Button("Take out") { removing = SubGroup(jid: g.jid, name: app.name(g.jid)) }.tint(.red) } }
                }
            }.listRowBackground(Theme.theirs)
            if !others.isEmpty {
                Section("Groups you can join") {
                    ForEach(others) { g in
                        HStack(spacing: 12) {
                            Avatar(jid: g.jid, size: 40, label: g.name)
                            Text(g.name).lineLimit(2)
                            Spacer()
                            if busy == g.jid { ProgressView() } else if waiting.contains(g.jid) { Text("Requested").font(.footnote).foregroundStyle(Theme.faint) } else { Button("Join") { join(g) }.buttonStyle(.borderless).font(.subheadline.weight(.semibold)) }
                        }
                    }
                }.listRowBackground(Theme.theirs)
            }
            Section {
                Button { app.push(.info(jid)) } label: { row("Details and members", "info.circle") }
                if admin {
                    Button { making = true } label: { row("New group in this community", "plus.bubble") }
                    Button { linking = true } label: { row("Add a group you run", "link.badge.plus") }
                    if let link { ShareLink(item: link) { row("Share \(link)", "square.and.arrow.up") } } else { Button { invite() } label: { row("Get invite link", "link") } }
                }
            }.listRowBackground(Theme.theirs)
        }
        .themed().navigationTitle("Community").navigationBarTitleDisplayMode(.inline)
        .task(id: app.groupVersion) { await load() }.refreshable { await load() }
        .sheet(isPresented: $making) { NavigationStack { NewGroup(parent: jid) { making = false }.toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { making = false } } } }.environmentObject(app) }
        .sheet(isPresented: $linking) { LinkGroups(community: jid) { Task { await load() } }.environmentObject(app) }
        .confirmationDialog("Take this group out of the community?", isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }), titleVisibility: .visible, presenting: removing) { g in
            Button("Take out", role: .destructive) { app.run { api in let _: API.OK = try await api.post("group", GroupRequest(jid: g.jid, action: "unlink", parent: jid)); await load() } }
        } message: { _ in Text("The group stays, but it's no longer listed here.") }
    }

    private func row(_ t: String, _ i: String) -> some View { Label { Text(t).foregroundStyle(Color.primary).lineLimit(1) } icon: { Image(systemName: i).foregroundStyle(Theme.accent) } }
    private func load() async { if let x: CommunityInfo = try? await app.api?.get("community", ["jid": jid]) { c = x } }
    private func invite() { app.run { api in let r: [String: String] = try await api.post("group", GroupRequest(jid: jid, action: "invite")); await MainActor.run { link = r["link"] } } }

    private func join(_ g: SubGroup) {
        guard let api = app.api else { return }
        busy = g.jid
        Task {
            defer { busy = nil }
            do {
                let r: [String: Bool]? = try await api.post("group", GroupRequest(jid: g.jid, action: "enter", parent: jid))
                if r?["waiting"] ?? false { waiting.insert(g.jid); app.toast = "An admin has to let you in first." } else { await load(); app.push(.chat(g.jid)) }
            } catch { app.toast = error.localizedDescription }
        }
    }
}

/// Groups you're an admin of that can be added to a community.
struct LinkGroups: View {
    let community: String
    let done: () -> Void
    @EnvironmentObject var app: AppModel
    @Environment(\.dismiss) var dismiss
    var body: some View {
        NavigationStack {
            List((app.list + app.archived).filter { $0.isGroup && $0.parent == nil && $0.readOnly != true }) { g in
                Button {
                    app.run { api in let _: API.OK = try await api.post("group", GroupRequest(jid: g.jid, action: "link", parent: community)); await MainActor.run { done(); dismiss() } }
                } label: { HStack { Avatar(jid: g.jid, size: 40); Text(app.name(g.jid)); Spacer(); Image(systemName: "plus.circle").foregroundStyle(Theme.accent) }.contentShape(Rectangle()) }.buttonStyle(.line)
            }.listStyle(.plain).lettered().ground(Theme.bar).navigationTitle("Add a group").navigationBarTitleDisplayMode(.inline).toolbar { Button("Done") { dismiss() } }
        }
    }
}

struct NewCommunity: View {
    @EnvironmentObject var app: AppModel
    @Environment(\.dismiss) var dismiss
    @State private var name = ""
    @State private var about = ""
    @State private var busy = false
    var body: some View {
        NavigationStack {
            Form { Group {
                Section { TextField("Name", text: $name); TextField("What is it for?", text: $about, axis: .vertical) } footer: { Text("It comes with an announcements group for messages to everyone. You can add your groups afterwards.").font(.footnote) }
            }.listRowBackground(Theme.theirs) }.themed().tint(Theme.accent).navigationTitle("New community").navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                    ToolbarItem(placement: .confirmationAction) { if busy { ProgressView() } else { Button("Create", action: create).disabled(name.trimmingCharacters(in: .whitespaces).isEmpty) } }
                }
        }
    }
    private func create() {
        guard let api = app.api else { return }
        busy = true
        Task {
            defer { busy = false }
            do {
                let c: Chat = try await api.post("group", GroupRequest(action: "createcommunity", name: name.trimmingCharacters(in: .whitespaces)))
                let text = about.trimmingCharacters(in: .whitespacesAndNewlines)
                if !text.isEmpty { let _: GroupInfo = try await api.post("group", GroupRequest(jid: c.jid, action: "topic", name: text)) }
                dismiss()
                app.push(.community(c.jid))
            } catch { app.toast = error.localizedDescription }
        }
    }
}

// MARK: links and invitations

@MainActor
enum Links {
    /// Group invitations open here instead of in WhatsApp.
    static func action(_ app: AppModel) -> OpenURLAction {
        OpenURLAction { u in
            if u.absoluteString.isCallLink { app.joining = u.absoluteString; return .handled }
            // Messages come from others, so they may not reach into other apps.
            guard ["http", "https", "tel", "mailto"].contains(u.scheme?.lowercased() ?? "") else { return .discarded }
            guard u.host == "chat.whatsapp.com" else { return .systemAction }
            app.invitation = .init(code: u.absoluteString)
            return .handled
        }
    }
}

struct InviteRef: Identifiable, Equatable { var code = "", chat = "", id = ""; var key: String { code + chat + id } }

struct InviteSheet: View {
    let ref: InviteRef
    @EnvironmentObject var app: AppModel
    @Environment(\.dismiss) var dismiss
    @State private var i: Invitation?
    @State private var error: String?
    @State private var busy = false
    var body: some View {
        VStack(spacing: 14) {
            if let i {
                Avatar(jid: i.jid, size: 84, label: i.name).padding(.top, 26)
                Text(i.name).font(.title2.weight(.semibold)).multilineTextAlignment(.center)
                Text((i.community ?? false ? "Community" : "Group") + (i.people.map { $0 > 0 ? " · \($0) people" : "" } ?? "")).foregroundStyle(Theme.faint)
                if let a = i.about, !a.isEmpty { Text(a).multilineTextAlignment(.center).lineLimit(6) }
                Button { join(i) } label: { Group { if busy { ProgressView() } else { Text(i.joined ?? false ? "Open" : i.approval ?? false ? "Ask to join" : "Join") } }.font(.headline).frame(maxWidth: .infinity).padding(.vertical, 6) }.buttonStyle(.borderedProminent).foregroundStyle(Theme.onAccent).disabled(busy)
                if i.approval ?? false, i.joined != true { Text("An admin has to let you in.").font(.footnote).foregroundStyle(Theme.faint) }
            } else if let error { Text(error).foregroundStyle(Theme.faint).multilineTextAlignment(.center).padding(.top, 40) } else { ProgressView().padding(.top, 60) }
            Button("Not now") { dismiss() }.foregroundStyle(Theme.faint)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 26).presentationDetents([.medium]).presentationDragIndicator(.visible)
        .task { do { i = try await app.api?.get("invite", ["code": ref.code, "chat": ref.chat, "id": ref.id]) } catch is CancellationError {} catch { self.error = error.localizedDescription } }
    }
    private func join(_ i: Invitation) {
        if i.joined ?? false { dismiss(); app.show(chat: i.jid); return }
        guard let api = app.api else { return }
        busy = true
        Task {
            defer { busy = false }
            do {
                let r: [String: String] = try await api.post("join", ["text": ref.code, "chat": ref.chat, "id": ref.id])
                dismiss()
                if let j = r["jid"], !j.isEmpty { app.show(chat: j) } else { app.toast = "You asked to join. An admin has to let you in." }
            } catch { app.toast = error.localizedDescription }
        }
    }
}

struct InviteView: View {
    let m: Message
    @EnvironmentObject var app: AppModel
    @Environment(\.ink) var ink
    var body: some View {
        if let i = m.invite {
            let old = (i.expires ?? 0) > 0 && Double(i.expires!) / 1000 < Date().timeIntervalSince1970
            VStack(alignment: .leading, spacing: 9) {
                HStack(spacing: 10) {
                    Avatar(jid: i.jid, size: 42, label: i.name)
                    VStack(alignment: .leading, spacing: 1) { Text(i.name).font(.subheadline.weight(.semibold)).lineLimit(2); Text(i.community ?? false ? "Community invitation" : "Group invitation").font(.caption).foregroundStyle(ink?.faint ?? Theme.faint) }
                    Spacer(minLength: 0)
                }
                if !m.body.isEmpty { Text(m.body).font(.subheadline) }
                HStack {
                    if old { Text("Expired").font(.footnote).foregroundStyle(ink?.faint ?? Theme.faint) } else if !m.mine { Button("View invitation") { app.invitation = .init(chat: m.chat, id: m.id) }.font(.subheadline.weight(.semibold)).buttonStyle(.borderless).foregroundStyle(ink?.accent ?? Theme.accent) }
                    Spacer()
                    Meta(m: m)
                }
            }.frame(width: 246)
        }
    }
}

// MARK: events

struct EventView: View {
    let m: Message
    @EnvironmentObject var app: AppModel
    @Environment(\.ink) var ink
    @State private var people = false
    @State private var adding = false
    private var faint: Color { ink?.faint ?? Theme.faint }
    private var tint: Color { ink?.accent ?? Theme.accent }

    var body: some View {
        if let e = m.event {
            let gone = e.canceled ?? false, over = max(e.to ?? e.from, e.from.addingTimeInterval(7200)) < Date()
            let mine = (e.going ?? []).contains(app.me) ? "going" : (e.maybe ?? []).contains(app.me) ? "maybe" : (e.no ?? []).contains(app.me) ? "no" : ""
            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .top, spacing: 11) {
                    VStack(spacing: 0) {
                        Text(e.from.formatted(.dateTime.month(.abbreviated))).font(.caption2.weight(.bold)).textCase(.uppercase).foregroundStyle(tint)
                        Text(e.from.formatted(.dateTime.day())).font(.title2.weight(.semibold))
                    }.frame(width: 46, height: 48).background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 10))
                    VStack(alignment: .leading, spacing: 2) {
                        Text(e.name).font(.body.weight(.semibold)).strikethrough(gone)
                        Text(when(e)).font(.caption).foregroundStyle(faint)
                        if let p = e.place, !p.isEmpty { (Text(Image(systemName: "mappin.and.ellipse")) + Text(" " + p)).font(.caption).foregroundStyle(faint).lineLimit(2) }
                    }
                }
                if let d = e.desc, !d.isEmpty { Text(d).font(.subheadline) }
                if let l = e.link, let u = URL(string: l), u.scheme == "https" { Link("Join online", destination: u).font(.subheadline.weight(.semibold)).foregroundStyle(tint) }
                if gone { Text("Canceled").font(.footnote.weight(.semibold)).foregroundStyle(.red) } else if !over {
                    HStack(spacing: 6) { answer("Going", "going", mine); answer("Maybe", "maybe", mine); answer("Can't", "no", mine) }
                    if e.guests ?? false, ["going", "maybe"].contains(mine) {
                        let k = e.extra?[app.me] ?? 0
                        Stepper(value: Binding(get: { k }, set: { app.rsvp(m, mine, guests: $0) }), in: 0...10) { Text(k == 0 ? "Bringing anyone?" : "Bringing \(k)").font(.footnote).foregroundStyle(faint) }
                    }
                }
                HStack(spacing: 12) {
                    let n = (e.going ?? []).reduce(0) { $0 + 1 + (e.extra?[$1] ?? 0) }, k = (e.maybe ?? []).count
                    Button { people = true } label: { Text(n + k == 0 ? "No replies yet" : "\(n) going" + (k > 0 ? ", \(k) maybe" : "")) }.font(.footnote.weight(.medium)).buttonStyle(.borderless).foregroundStyle(tint).disabled(n + k + (e.no ?? []).count == 0)
                    if !gone && !over { Button { adding = true } label: { Image(systemName: "calendar.badge.plus") }.buttonStyle(.borderless).foregroundStyle(tint).accessibilityLabel("Add to calendar") }
                    Spacer()
                    Meta(m: m)
                }
            }
            .frame(width: 250)
            .sheet(isPresented: $people) {
                NavigationStack {
                    List { group("Going", e.going); group("Maybe", e.maybe); group("Can't come", e.no) }
                        .navigationTitle(e.name).navigationBarTitleDisplayMode(.inline).toolbar { Button("Done") { people = false } }
                }.environmentObject(app)
            }
            .sheet(isPresented: $adding) { CalendarSheet(e: e).ignoresSafeArea() }
        }
    }

    private func when(_ e: Event) -> String {
        let s = Clock.full(e.from)
        guard let t = e.to else { return s }
        return s + " – " + (Calendar.current.isDate(t, inSameDayAs: e.from) ? Clock.time(t) : Clock.full(t))
    }

    private func answer(_ t: String, _ a: String, _ mine: String) -> some View {
        Button { Haptic.pick(); app.rsvp(m, a, guests: m.event?.extra?[app.me] ?? 0) } label: {
            Text(t).font(.footnote.weight(.semibold)).frame(maxWidth: .infinity).padding(.vertical, 7).foregroundStyle(mine == a ? ink?.onAccent ?? Theme.onAccent : tint).background(mine == a ? tint : tint.opacity(0.12), in: RoundedRectangle(cornerRadius: 9))
        }.buttonStyle(.press).accessibilityAddTraits(mine == a ? .isSelected : [])
    }

    @ViewBuilder private func group(_ t: String, _ l: [String]?) -> some View {
        if let l, !l.isEmpty { Section("\(t) (\(l.count))") { ForEach(l, id: \.self) { v in HStack { Avatar(jid: v, size: 34); Text(app.name(v)); if let x = m.event?.extra?[v] { Spacer(); Text("+\(x)").foregroundStyle(Theme.faint) } } } } }
    }
}

struct CalendarSheet: UIViewControllerRepresentable {
    let e: Event
    @Environment(\.dismiss) var dismiss
    func makeCoordinator() -> C { C { dismiss() } }
    func makeUIViewController(context: Context) -> EKEventEditViewController {
        let v = EKEventEditViewController(), s = EKEventStore(), x = EKEvent(eventStore: s)
        x.title = e.name; x.startDate = e.from; x.endDate = e.to ?? e.from.addingTimeInterval(3600)
        x.location = e.place; x.notes = e.desc; x.url = e.link.flatMap { URL(string: $0) }
        v.eventStore = s; v.event = x
        v.editViewDelegate = context.coordinator
        if #unavailable(iOS 17) { s.requestAccess(to: .event) { _, _ in } } // later versions ask by themselves
        return v
    }
    func updateUIViewController(_ v: EKEventEditViewController, context: Context) {}
    final class C: NSObject, EKEventEditViewDelegate {
        let done: () -> Void
        init(_ d: @escaping () -> Void) { done = d }
        func eventEditViewController(_ c: EKEventEditViewController, didCompleteWith a: EKEventEditViewAction) { done() }
    }
}

struct EventMaker: View {
    let done: (Event) -> Void
    @State private var name = ""
    @State private var desc = ""
    @State private var place = ""
    @State private var link = ""
    @State private var start = Calendar.current.date(bySetting: .minute, value: 0, of: Date().addingTimeInterval(3600)) ?? Date()
    @State private var ends = false
    @State private var guests = false
    @State private var linking = false
    @EnvironmentObject var app: AppModel
    @State private var end = Date()
    @Environment(\.dismiss) var dismiss
    var body: some View {
        NavigationStack {
            Form { Group {
                Section { TextField("What's happening?", text: $name); TextField("Details", text: $desc, axis: .vertical) }
                Section {
                    DatePicker("Starts", selection: $start, in: Date()...)
                    Toggle("Set an end time", isOn: $ends.animation()).onChange(of: ends) { if $0 { end = start.addingTimeInterval(3600) } }
                    if ends { DatePicker("Ends", selection: $end, in: start...) }
                }
                Section { TextField("Place", text: $place); TextField("Link to join online", text: $link).textInputAutocapitalization(.never).keyboardType(.URL).autocorrectionDisabled()
                    if link.isEmpty { Button { addCall() } label: { HStack { Label("Add a WhatsApp call", systemImage: "video"); if linking { Spacer(); ProgressView() } } }.disabled(linking) }
                }
                Section { Toggle("People can bring guests", isOn: $guests) }
            }.listRowBackground(Theme.theirs) }.themed()
            .navigationTitle("New event").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) { Button("Send") { send() }.disabled(name.trimmingCharacters(in: .whitespaces).isEmpty) }
            }
        }.tint(Theme.accent)
    }
    private func addCall() {
        linking = true
        Task {
            defer { linking = false }
            do { let r: [String: String] = try await app.api?.post("call/link", ["on": true]) ?? [:]; link = r["link"] ?? "" } catch { app.toast = error.localizedDescription }
        }
    }
    private func send() {
        func some(_ s: String) -> String? { let t = s.trimmingCharacters(in: .whitespacesAndNewlines); return t.isEmpty ? nil : t }
        done(Event(name: some(name) ?? "", desc: some(desc), start: Int64(start.timeIntervalSince1970) * 1000, end: ends && end > start ? Int64(end.timeIntervalSince1970) * 1000 : nil, place: some(place), link: some(link), guests: guests))
        dismiss()
    }
}

// MARK: pins and threads

struct Hairline: View { var body: some View { Rectangle().fill(Theme.faint.opacity(0.3)).frame(height: 0.5) } }

/// Pinned messages, one at a time; tapping goes to it and shows the next.
struct PinBar: View {
    @ObservedObject var chat: ChatModel
    @EnvironmentObject var app: AppModel
    @State private var pins: [Message] = []
    @State private var at = 0
    var body: some View {
        VStack(spacing: 0) {
            if let m = pins.indices.contains(at) ? pins[at] : pins.first {
                Button { chat.go(to: m.id); withAnimation { at = (at + 1) % max(pins.count, 1) } } label: {
                    HStack(spacing: 10) {
                        if pins.count > 1 { VStack(spacing: 2) { ForEach(pins.indices, id: \.self) { i in Capsule().fill(i == at ? Theme.accent : Theme.faint.opacity(0.35)).frame(width: 3) } }.frame(height: 30) } else { Image(systemName: "pin.fill").font(.footnote).foregroundStyle(Theme.accent) }
                        VStack(alignment: .leading, spacing: 1) { Text(app.name(m.sender)).font(.caption.weight(.semibold)).foregroundStyle(Theme.accent); Text(app.summary(m)).font(.footnote).foregroundStyle(Color.primary).lineLimit(1) }
                        Spacer()
                    }.padding(.horizontal, 14).padding(.vertical, 7).background(Theme.bar).overlay(alignment: .bottom) { Hairline() }.contentShape(Rectangle())
                }.buttonStyle(.press).accessibilityLabel("Pinned message: " + app.summary(m))
            }
        }.task(id: chat.pinVersion) { if !chat.jid.isThread, let l: [Message] = try? await app.api?.get("pins", ["chat": chat.jid]) { pins = l; at = min(at, max(0, l.count - 1)) } }
    }
}

/// The announcement a thread belongs to.
struct RootBar: View {
    let jid: String
    @EnvironmentObject var app: AppModel
    @State private var m: Message?
    @State private var whole = false
    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            if let m {
                HStack { Text(app.name(m.sender)).font(.footnote.weight(.semibold)).foregroundStyle(Theme.color(for: m.sender)); Spacer(); Text(Clock.full(m.date)).font(.caption).foregroundStyle(Theme.faint) }
                Text(Formatter.rich(app.summary(m), names: [], key: "root|\(m.id)|\(m.body.hashValue)|\(Style.shared.version)", accent: Theme.accent)).font(.subheadline).lineLimit(whole ? 20 : 4)
            }
        }.frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 14).padding(.vertical, m == nil ? 0 : 9).background(Theme.bar).overlay(alignment: .bottom) { if m != nil { Hairline() } }
            .contentShape(Rectangle()).onTapGesture { withAnimation { whole.toggle() } }
            .task {
                let l: [Message]? = try? await app.api?.get("messages", ["chat": jid.group, "from": jid.root])
                m = l?.first { $0.id == jid.root }
            }
    }
}

/// Photos sent together, as a grid.
struct AlbumView: View {
    let items: [Message]
    let open: (Message) -> Void
    private let side: CGFloat = 130
    var body: some View {
        LazyVGrid(columns: [GridItem(.fixed(side), spacing: 3), GridItem(.fixed(side))], spacing: 3) {
            ForEach(Array(items.prefix(4).enumerated()), id: \.element.id) { i, m in
                AlbumTile(m: m, side: side).overlay { if i == 3 && items.count > 4 { ZStack { Color.black.opacity(0.5); Text("+\(items.count - 4)").font(.title.weight(.medium)).foregroundStyle(.white) }.allowsHitTesting(false) } }
                    .onTapGesture { open(m) }
            }
        }
        .frame(width: side * 2 + 3).clipShape(RoundedRectangle(cornerRadius: 13))
        .overlay(alignment: .bottomTrailing) { if let m = items.last { Meta(m: m, light: true).padding(.horizontal, 7).padding(.vertical, 3).background(.black.opacity(0.35), in: Capsule()).padding(5) } }
        .accessibilityLabel("\(items.count) photos")
    }
}

struct AlbumTile: View {
    let m: Message
    let side: CGFloat
    @EnvironmentObject var app: AppModel
    @State private var image: UIImage?
    var body: some View {
        ZStack {
            Theme.chip
            if let t = app.files.thumb(m.id, m.media?.thumb) { Image(uiImage: t).resizable().scaledToFill().blur(radius: 5) }
            if let i = image ?? app.files.cached("\(m.chat)|\(m.id)|\(Int(side * 3))") { Image(uiImage: i).resizable().scaledToFill().transition(.opacity) }
            if let p = app.uploads[m.id] { ProgressView(value: p).progressViewStyle(.circular).tint(.white) } else if m.kind == "video" { Image(systemName: "play.fill").foregroundStyle(.white).padding(10).background(.black.opacity(0.45), in: Circle()) }
        }
        .frame(width: side, height: side).clipped().contentShape(Rectangle())
        .task(id: m.id) { if m.kind == "image" { let i = try? await app.files.image(m, side: side * 3, app.api); withAnimation(.easeOut(duration: 0.25)) { image = i } } }
    }
}

// MARK: actions

extension AppModel {
    func rsvp(_ m: Message, _ answer: String, guests: Int = 0) { run { try await $0.act("rsvp", ["chat": .s(m.chat), "id": .s(m.id), "action": .s(answer), "value": .i(Int64(guests))]) } }
    func pin(_ m: Message, days: Int64) { run { try await $0.act("pin", ["chat": .s(m.chat), "id": .s(m.id), "value": .i(days * 86400)]) } }
}

/// People waiting for an admin.
struct Requests: View {
    let jid: String
    @EnvironmentObject var app: AppModel
    @State private var list: [JoinRequest]?
    var body: some View {
        List {
            ForEach(list ?? []) { r in
                HStack(spacing: 12) {
                    Avatar(jid: r.jid, size: 40)
                    VStack(alignment: .leading) { Text(app.name(r.jid)); if let t = r.at, t > 0 { Text(Clock.full(Date(timeIntervalSince1970: Double(t) / 1000))).font(.caption).foregroundStyle(Theme.faint) } }
                    Spacer()
                    Button { act("reject", r) } label: { Image(systemName: "xmark.circle").font(.title2) }.foregroundStyle(.red).accessibilityLabel("Decline")
                    Button { act("approve", r) } label: { Image(systemName: "checkmark.circle.fill").font(.title2) }.accessibilityLabel("Let in")
                }.buttonStyle(.borderless)
            }.listRowBackground(Theme.theirs)
        }
        .themed().overlay { if list?.isEmpty ?? false { Text("Nobody is waiting").foregroundStyle(Theme.faint) } else if list == nil { ProgressView() } }
        .navigationTitle("Requests to join").navigationBarTitleDisplayMode(.inline)
        .task(id: app.groupVersion) { await load() }
    }
    private func load() async { do { list = try await app.api?.post("group", GroupRequest(jid: jid, action: "requests")) } catch is CancellationError {} catch { list = list ?? []; app.toast = error.localizedDescription } }
    private func act(_ a: String, _ r: JoinRequest) { app.run { api in let l: [JoinRequest] = try await api.post("group", GroupRequest(jid: jid, action: a, members: [r.jid])); await MainActor.run { list = l } } }
}
