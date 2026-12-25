import CoreLocation
import ImageIO
import MapKit
import SwiftUI
import UserNotifications

// MARK: GIFs

struct GifPicker: View {
    let pick: (URL, Gif) -> Void
    @EnvironmentObject var app: AppModel
    @Environment(\.dismiss) var dismiss
    @State private var q = ""
    @State private var found: Gifs?
    @State private var key = ""
    @State private var error: String?
    @State private var busy: String?

    var body: some View {
        NavigationStack {
            Group {
                if found?.ready == false { setup } else {
                    ScrollView {
                        if let error { Text(error).foregroundStyle(Theme.faint).padding(30) }
                        LazyVGrid(columns: [GridItem(.flexible(), spacing: 6), GridItem(.flexible())], spacing: 6) {
                            ForEach(found?.list ?? []) { g in
                                Button { send(g) } label: { Moving(g: g).overlay { if busy == g.id { ZStack { Color.black.opacity(0.4); ProgressView().tint(.white) } } } }.buttonStyle(.plain).disabled(busy != nil).accessibilityLabel(g.title ?? "GIF")
                            }
                        }.padding(6)
                        Text("Powered by GIPHY").font(.caption.weight(.medium)).foregroundStyle(Theme.faint).padding(.bottom, 12)
                    }.searchable(text: $q, placement: .navigationBarDrawer(displayMode: .always), prompt: "Search GIPHY")
                }
            }
            .overlay { if found == nil && error == nil { ProgressView() } }
            .task(id: q) { if !q.isEmpty { try? await Task.sleep(nanoseconds: 600_000_000) }; if !Task.isCancelled { await load() } } // GIPHY's free key allows 100 searches an hour
            .navigationTitle("GIFs").navigationBarTitleDisplayMode(.inline).toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } } }
        }.tint(Theme.accent).presentationDetents([.medium, .large])
    }

    private var setup: some View {
        Form { Group {
            Section { Text("GIF search needs a free key from GIPHY, once. Sign in at developers.giphy.com, create an app with the API option, and paste its key here."); Link("Open developers.giphy.com", destination: URL(string: "https://developers.giphy.com/dashboard/")!) }
            Section { TextField("Key", text: $key).textInputAutocapitalization(.never).autocorrectionDisabled().font(.body.monospaced()); Button("Save", action: save).disabled(key.count < 10) } footer: { Text(error ?? "Your Mac does the searching, so GIPHY sees what you search for but not your iPhone or your chats.").font(.footnote).foregroundStyle(error == nil ? Theme.faint : .red) }
        }.listRowBackground(Theme.theirs) }.themed()
    }

    private func load() async {
        do { error = nil; let r: Gifs? = try await app.api?.get("gifs", ["q": q]); found = r } catch is CancellationError {} catch { if !Task.isCancelled { self.error = error.localizedDescription } }
    }
    private func save() { Task { do { try await app.api?.act("gifs/key", ["text": .s(key)]); found = nil; await load() } catch { self.error = error.localizedDescription } } }
    private func send(_ g: Gif) {
        busy = g.id
        Task {
            defer { busy = nil }
            let u = app.files.newOutgoing("mp4")
            do { guard try await app.api?.download("gifs/file", ["u": g.video], to: u) ?? false else { return }; pick(u, g); dismiss() } catch { app.toast = error.localizedDescription }
        }
    }
}

/// A small GIF, playing.
struct Moving: View {
    let g: Gif
    @EnvironmentObject var app: AppModel
    @State private var image: UIImage?
    var body: some View {
        Color.clear.aspectRatio(CGFloat(max(g.w, 1)) / CGFloat(max(g.h, 1)), contentMode: .fit).background(Theme.chip)
            .overlay { if let image { Player(image: image) } }.clipShape(RoundedRectangle(cornerRadius: 8))
            .task(id: g.id) {
                let u = FileManager.default.temporaryDirectory.appendingPathComponent("gif-\(UUID().uuidString)")
                defer { try? FileManager.default.removeItem(at: u) }
                guard (try? await app.api?.download("gifs/file", ["u": g.small], to: u) ?? false) == true, let d = try? Data(contentsOf: u) else { return }
                image = await Task.detached { Self.frames(d) }.value
            }
    }
    struct Player: UIViewRepresentable {
        let image: UIImage
        func makeUIView(context: Context) -> UIImageView { let v = UIImageView(image: image); v.contentMode = .scaleAspectFill; v.clipsToBounds = true; v.setContentCompressionResistancePriority(.defaultLow, for: .horizontal); v.setContentCompressionResistancePriority(.defaultLow, for: .vertical); return v }
        func updateUIView(_ v: UIImageView, context: Context) { if v.image !== image { v.image = image } }
    }
    nonisolated static func frames(_ d: Data) -> UIImage? {
        guard let s = CGImageSourceCreateWithData(d as CFData, nil) else { return nil }
        let n = min(CGImageSourceGetCount(s), 60)
        var out: [UIImage] = [], time = 0.0
        for i in 0..<n {
            guard let c = CGImageSourceCreateImageAtIndex(s, i, nil) else { continue }
            out.append(UIImage(cgImage: c))
            let p = (CGImageSourceCopyPropertiesAtIndex(s, i, nil) as? [CFString: Any])?[kCGImagePropertyGIFDictionary] as? [CFString: Any]
            time += max(p?[kCGImagePropertyGIFUnclampedDelayTime] as? Double ?? 0.1, 0.02)
        }
        return out.count > 1 ? UIImage.animatedImage(with: out, duration: time) : out.first
    }
}

// MARK: broadcast lists

/// People who each get their own private copy of what you send.
struct Broadcast: Codable, Equatable, Identifiable {
    var id = UUID().uuidString
    var name: String
    var people: [String] = []
    var sent: [Sent] = []
    struct Sent: Codable, Equatable, Identifiable { var id = UUID().uuidString; var text: String; var at: Date; var count: Int }
}

struct BroadcastsView: View {
    @ObservedObject private var style = Style.shared
    @EnvironmentObject var app: AppModel
    @State private var naming = false
    @State private var name = ""
    var body: some View {
        List {
            Section {
                ForEach($style.prefs.broadcasts) { $b in NavigationLink { BroadcastPage(b: $b) } label: { VStack(alignment: .leading, spacing: 2) { Text(b.name); Text(b.people.isEmpty ? "Nobody yet" : b.people.prefix(4).map(app.name).joined(separator: ", ") + (b.people.count > 4 ? " and \(b.people.count - 4) more" : "")).font(.footnote).foregroundStyle(Theme.faint).lineLimit(1) } } }
                    .onDelete { style.prefs.broadcasts.remove(atOffsets: $0) }
                Button("New list") { name = ""; naming = true }
            } footer: { Text("Everyone on a list gets the message in their own chat with you, and can't see who else did. Answers come back to those chats.").font(.footnote) }.listRowBackground(Theme.theirs)
        }.themed().tint(Theme.accent).navigationTitle("Broadcast lists").navigationBarTitleDisplayMode(.inline)
            .alert("Name the list", isPresented: $naming) { TextField("Family, team, neighbours", text: $name); Button("Create") { let n = name.trimmingCharacters(in: .whitespaces); if !n.isEmpty { style.prefs.broadcasts.append(Broadcast(name: n)) } }; Button("Cancel", role: .cancel) {} }
    }
}

struct BroadcastPage: View {
    static let most = 50 // sending to more people at once looks like spam to WhatsApp
    @Binding var b: Broadcast
    @EnvironmentObject var app: AppModel
    @State private var picking = false
    @State private var picked: [String] = []
    @State private var text = ""
    @State private var asking = false
    var body: some View {
        VStack(spacing: 0) {
            List {
                Section {
                    ForEach(b.people, id: \.self) { j in HStack { Avatar(jid: j, size: 34); Text(app.name(j)) } }.onDelete { b.people.remove(atOffsets: $0) }
                    Button(b.people.isEmpty ? "Add people" : "Change people") { picked = b.people; picking = true }
                } header: { Text("\(b.people.count) people").font(.footnote) } footer: { Text("Only add people who expect to hear from you. Accounts that message many strangers get restricted.").font(.footnote) }.listRowBackground(Theme.theirs)
                if !b.sent.isEmpty { Section("Sent") { ForEach(b.sent.reversed()) { s in VStack(alignment: .leading, spacing: 3) { Text(s.text); Text("\(Clock.full(s.at)) · \(s.count) people").font(.caption).foregroundStyle(Theme.faint) } } }.listRowBackground(Theme.theirs) }
            }.themed()
            HStack(alignment: .bottom, spacing: 8) {
                TextField("Message everyone on this list", text: $text, axis: .vertical).lineLimit(1...6).padding(.horizontal, 13).padding(.vertical, 8).background(Theme.theirs, in: RoundedRectangle(cornerRadius: 19))
                Button { asking = true } label: { Image(systemName: "arrow.up.circle.fill").font(.system(size: 32)) }.disabled(b.people.isEmpty || text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty).accessibilityLabel("Send")
            }.padding(8).background(Theme.bar)
        }.tint(Theme.accent).navigationTitle(b.name).navigationBarTitleDisplayMode(.inline).hidesMenu()
            .confirmationDialog("Send this to \(b.people.count) people?", isPresented: $asking, titleVisibility: .visible) { Button("Send") { app.broadcast(text.trimmingCharacters(in: .whitespacesAndNewlines), to: b); text = "" } }
            .sheet(isPresented: $picking) { NavigationStack { PeoplePicker(picked: $picked, limit: Self.most, hide: [app.me]).navigationTitle(b.name).navigationBarTitleDisplayMode(.inline).toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { picking = false } }; ToolbarItem(placement: .confirmationAction) { Button("Done") { b.people = picked; picking = false } } } }.environmentObject(app) }
    }
}

extension AppModel {
    func broadcast(_ text: String, to b: Broadcast) {
        for j in b.people { send(SendRequest(chat: j, text: text)) } // the outbox sends them one after another
        if let i = Style.shared.prefs.broadcasts.firstIndex(where: { $0.id == b.id }) { Style.shared.prefs.broadcasts[i].sent = (b.sent + [.init(text: text, at: Date(), count: b.people.count)]).suffix(50) }
        toast = "On its way to \(b.people.count) people."
    }
}

// MARK: strangers

/// Shown under a chat somebody you don't know has started.
struct StrangerCard: View {
    @ObservedObject var chat: ChatModel
    @EnvironmentObject var app: AppModel
    @ObservedObject private var style = Style.shared
    @State private var person: Person?
    @State private var asking = false
    static func unknown(_ chat: ChatModel, _ app: AppModel) -> Bool {
        let j = chat.jid
        guard Style.shared.prefs.strangers, chat.loaded, !j.isGroup, !j.hasSuffix("@newsletter"), j != app.me, j != .metaAI, !Style.shared.prefs.trusted.contains(j), app.contacts[j]?.name == nil, Style.shared.prefs.nicknames[j] == nil else { return false }
        let real = chat.messages.filter { $0.kind != "system" }
        return !real.isEmpty && !real.contains(where: \.mine)
    }
    var body: some View {
        if Self.unknown(chat, app) {
            VStack(alignment: .leading, spacing: 9) {
                Label("You don't know this person", systemImage: "person.fill.questionmark").font(.subheadline.weight(.semibold))
                Text(facts).font(.footnote).foregroundStyle(Theme.faint)
                HStack(spacing: 10) {
                    Button("Block") { asking = true }.tint(.red)
                    Button("Archive") { if let c = app.chats[chat.jid] { app.set(c, "archive", 1) }; app.path.removeAll() }
                    Spacer()
                    Button("They're fine") { withAnimation { _ = style.prefs.trusted.insert(chat.jid) } }.buttonStyle(.borderedProminent).foregroundStyle(Theme.onAccent)
                }.font(.subheadline.weight(.medium)).buttonStyle(.bordered).controlSize(.small)
            }.padding(14).frame(maxWidth: .infinity, alignment: .leading).background(Theme.bar)
                .task { person = try? await app.api?.get("person", ["jid": chat.jid]) }
                .confirmationDialog("Block \(app.name(chat.jid))?", isPresented: $asking, titleVisibility: .visible) { Button("Block", role: .destructive) { app.run { try await $0.act("block", ["chat": .s(chat.jid), "on": true]) }; if let c = app.chats[chat.jid] { app.set(c, "archive", 1) }; app.path.removeAll() } }
        }
    }
    private var facts: String {
        var out: [String] = []
        if let p = app.contacts[chat.jid]?.phone { out.append(AppModel.phone(String(p.dropFirst())) + ".") } else { out.append("Their number is hidden.") }
        if let p = person { let g = p.groups ?? []; out.append(g.isEmpty ? "You have no groups in common." : "You're both in \(g.prefix(2).map(app.name).joined(separator: " and "))\(g.count > 2 ? " and \(g.count - 2) more" : "").") }
        if chat.messages.contains(where: { $0.body.range(of: "https?://", options: .regularExpression) != nil }) { out.append("They sent a link. Don't open it unless you expected it.") }
        out.append("Never share a code you got by text message.")
        return out.joined(separator: " ")
    }
}

// MARK: usernames and channels

struct UsernameSection: View {
    @EnvironmentObject var app: AppModel
    @State private var now: Username?
    @State private var text = ""
    @State private var others: [String] = []
    @State private var note: String?
    @State private var busy = false
    var body: some View {
        Section {
            HStack(spacing: 1) {
                Text("@").foregroundStyle(Theme.faint)
                TextField("username", text: $text).textInputAutocapitalization(.never).autocorrectionDisabled()
                if busy { ProgressView() } else if now != nil && text != now?.name { Button(text.isEmpty ? "Remove" : "Save") { save(text) }.buttonStyle(.borderless) }
            }
            if !others.isEmpty { ScrollView(.horizontal, showsIndicators: false) { HStack { ForEach(others, id: \.self) { o in Button("@" + o) { text = o; save(o) }.buttonStyle(.bordered).controlSize(.small) } } } }
        } header: { Text("Username").font(.footnote) } footer: { Text(note ?? (now?.reserved ?? false ? "Held for you. It isn't in use until WhatsApp opens usernames where you are." : "People can find you by it without your number.")).font(.footnote) }
            .task { do { let u: Username? = try await app.api?.get("username"); now = u; text = u?.name ?? "" } catch { note = error.localizedDescription } }
    }
    private func save(_ s: String) {
        busy = true
        others = []
        Task {
            defer { busy = false }
            do {
                guard let u: Username = try await app.api?.post("username", ["text": s]) else { return }
                if s.isEmpty || !u.name.isEmpty { now = u; text = u.name; note = s.isEmpty ? "Removed." : "Saved." } else { others = u.others ?? []; note = "That one's taken." + (others.isEmpty ? "" : " These are free:") }
            } catch { note = error.localizedDescription }
        }
    }
}

/// Searches WhatsApp's channel directory.
struct ChannelSearch: View {
    let pick: (ChannelInfo) -> Void
    @EnvironmentObject var app: AppModel
    @State private var q = ""
    @State private var list: [ChannelInfo] = []
    @State private var note: String?
    var body: some View {
        Section(q.isEmpty ? "Popular channels" : "Channels") {
            TextField("Search channels", text: $q).autocorrectionDisabled()
            if let note { Text(note).font(.footnote).foregroundStyle(Theme.faint) }
            ForEach(list, id: \.jid) { c in
                Button { pick(c) } label: { HStack { VStack(alignment: .leading, spacing: 2) { HStack(spacing: 4) { Text(c.name).foregroundStyle(Color.primary); if c.verified ?? false { Image(systemName: "checkmark.seal.fill").font(.footnote).foregroundStyle(Theme.accent) } }; if let n = followers(c.followers) { Text(n).font(.footnote).foregroundStyle(Theme.faint) } }; Spacer(); if c.following { Text("Following").font(.footnote).foregroundStyle(Theme.faint) } } }
            }
        }.task(id: q) {
            if !q.isEmpty { try? await Task.sleep(nanoseconds: 450_000_000) }
            guard !Task.isCancelled else { return }
            do { list = try await app.api?.get("channels", ["q": q]) ?? []; note = list.isEmpty ? "Nothing found" : nil } catch { if !Task.isCancelled { note = error.localizedDescription } }
        }
    }
}

// MARK: telling people where you are

/// Someone to tell when you get somewhere, or keep posted on the way.
struct Arrival: Codable, Equatable, Identifiable {
    var id = UUID().uuidString
    var chat: String
    var name: String
    var lat = 0.0
    var lng = 0.0
    var text = ""
    var every = 0           // minutes between positions on the way, 0 for none
    var until = Date()      // gives up after this
    var last = Date.distantPast
    var place: CLLocationCoordinate2D { .init(latitude: lat, longitude: lng) }
}

/// Watches for arrivals in the background. iOS wakes the app for these.
@MainActor
final class Arrivals: NSObject, ObservableObject, CLLocationManagerDelegate {
    static let shared = Arrivals()
    static let near = 150.0 // metres
    #if PREVIEW
    static let real = false // don't ask this Mac where it is
    #else
    static let real = true
    #endif
    private lazy var m: CLLocationManager = { let m = CLLocationManager(); m.delegate = self; m.desiredAccuracy = kCLLocationAccuracyHundredMeters; m.distanceFilter = 80; m.pausesLocationUpdatesAutomatically = false; return m }()
    private var list: [Arrival] { get { Style.shared.prefs.arrivals } set { Style.shared.prefs.arrivals = newValue; Style.shared.save() } }

    func add(_ a: Arrival) {
        if Self.real { m.requestAlwaysAuthorization() }
        list.append(a)
        resume()
    }
    func remove(_ id: String) { list.removeAll { $0.id == id }; resume() }

    /// Also runs at launch, including when iOS starts the app for an arrival.
    func resume() {
        if list.contains(where: { $0.until < Date() }) { list.removeAll { $0.until < Date() } }
        guard Self.real else { return }
        if list.isEmpty { if used { m.monitoredRegions.forEach(m.stopMonitoring); m.stopUpdatingLocation() }; return }
        used = true
        let ids = Set(list.map(\.id))
        for r in m.monitoredRegions where !ids.contains(r.identifier) { m.stopMonitoring(for: r) }
        for a in list { let r = CLCircularRegion(center: a.place, radius: Self.near, identifier: a.id); r.notifyOnExit = false; m.startMonitoring(for: r) }
        if list.contains(where: { $0.every > 0 }) { m.allowsBackgroundLocationUpdates = true; m.showsBackgroundLocationIndicator = true; m.startUpdatingLocation() } else { m.stopUpdatingLocation(); m.requestLocation() }
    }
    private var used = false

    /// Decides what to say at a position. Kept apart from iOS so it can be checked.
    func moved(to l: CLLocation, now: Date = Date()) {
        for a in list {
            if a.until < now { list.removeAll { $0.id == a.id }; continue }
            if l.distance(from: CLLocation(latitude: a.lat, longitude: a.lng)) <= Self.near + min(l.horizontalAccuracy, 100) { arrived(a.id) } else if a.every > 0, now.timeIntervalSince(a.last) >= Double(a.every) * 60 - 5, let i = list.firstIndex(where: { $0.id == a.id }) {
                list[i].last = now
                AppModel.shared.send(SendRequest(chat: a.chat, location: Location(lat: l.coordinate.latitude, lng: l.coordinate.longitude, name: "On the way to \(a.name)")))
            }
        }
    }

    func arrived(_ id: String) {
        guard let a = list.first(where: { $0.id == id }) else { return }
        list.removeAll { $0.id == id } // first, so it can never be sent twice
        let bg = Background("arrived"), app = AppModel.shared
        app.send(SendRequest(chat: a.chat, text: a.text))
        app.toast = "Told \(app.name(a.chat)) you're there."
        Task { try? await Task.sleep(nanoseconds: 20_000_000_000); bg.end() } // time for the outbox
        if used { resume() }
    }

    nonisolated func locationManager(_ m: CLLocationManager, didEnterRegion r: CLRegion) { Task { @MainActor in self.arrived(r.identifier) } }
    nonisolated func locationManager(_ m: CLLocationManager, didUpdateLocations l: [CLLocation]) { Task { @MainActor in if let x = l.last, x.horizontalAccuracy >= 0, x.horizontalAccuracy < 500, x.timestamp.timeIntervalSinceNow > -60 { self.moved(to: x) } } }
    nonisolated func locationManager(_ m: CLLocationManager, didFailWithError e: Error) {}
    nonisolated func locationManagerDidChangeAuthorization(_ m: CLLocationManager) { let s = m.authorizationStatus; Task { @MainActor in if s == .denied, !self.list.isEmpty { AppModel.shared.toast = "Allow location for Relay in Settings, or nobody will be told." } } }
}

struct ArrivalMaker: View {
    let chat: String
    @EnvironmentObject var app: AppModel
    @ObservedObject private var style = Style.shared
    @Environment(\.dismiss) var dismiss
    @State private var place: Location?
    @State private var choosing = false
    @State private var text = ""
    @State private var every = 0
    var body: some View {
        NavigationStack {
            Form { Group {
                Section("Where") { Button { choosing = true } label: { Label(place?.name ?? (place == nil ? "Choose a place" : "Chosen place"), systemImage: "mappin.and.ellipse") } }
                Section("Message when I arrive") { TextField("I'm here", text: $text) }
                Section { Picker("On the way", selection: $every) { Text("Nothing").tag(0); Text("Where I am, every 10 minutes").tag(10); Text("Every 20 minutes").tag(20); Text("Every 30 minutes").tag(30) } } footer: { Text("Works with the app closed if you allow location \u{201C}Always\u{201D} and your Mac is reachable. It stops when you arrive, or after 8 hours.").font(.footnote) }
                let mine = style.prefs.arrivals.filter { $0.chat == chat && $0.until > Date() }
                if !mine.isEmpty { Section("Already on") { ForEach(mine) { a in HStack { Text(a.name); Spacer(); Button("Stop") { Arrivals.shared.remove(a.id) }.buttonStyle(.borderless) } } } }
            }.listRowBackground(Theme.theirs) }.themed().tint(Theme.accent).navigationTitle("Tell \(app.name(chat))").navigationBarTitleDisplayMode(.inline)
                .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }; ToolbarItem(placement: .confirmationAction) { Button("Start", action: start).disabled(place == nil) } }
                .sheet(isPresented: $choosing) { PlacePicker { place = $0 } }
        }
    }
    private func start() {
        guard let p = place else { return }
        let n = p.name ?? "the place", t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        Arrivals.shared.add(Arrival(chat: chat, name: n, lat: p.lat, lng: p.lng, text: t.isEmpty ? "I'm here" : t, every: every, until: Date().addingTimeInterval(8 * 3600)))
        app.toast = "\(app.name(chat)) will hear when you're there."
        dismiss()
    }
}
