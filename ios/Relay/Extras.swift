import AVKit
import BackgroundTasks
import Network
import PhotosUI
import QuickLook
import Speech
import SwiftUI
import UniformTypeIdentifiers
import UserNotifications
#if canImport(Translation)
import Translation
#endif

// MARK: catching up

/// What needs you, across every chat.
struct CatchUpView: View {
    @EnvironmentObject var app: AppModel
    @State private var c: CatchUp?
    @State private var reminders: [Reminders.Item] = []
    var body: some View {
        List {
            if !reminders.isEmpty {
                Section("Reminders") {
                    ForEach(reminders) { r in
                        Button { app.push(.chat(r.chat)); app.jumpTo = r.message } label: { line(r.text, app.title(r.chat) + " · " + Clock.full(r.date), "alarm") }
                    }.onDelete { i in Reminders.cancel(i.map { reminders[$0].id }); reminders.remove(atOffsets: i) }
                }.listRowBackground(Theme.theirs)
            }
            if let c {
                section("For you", c.forYou, "at")
                section("Announcements", c.news, "megaphone")
                if !c.events.isEmpty { Section("Coming up") { ForEach(c.events, id: \.key) { m in Button { go(m) } label: { line(m.event?.name ?? "", Clock.full(m.event?.from ?? m.date) + " · " + app.title(m.chat), "calendar") } } }.listRowBackground(Theme.theirs) }
                section("Polls you haven't answered", c.polls, "chart.bar.xaxis")
                section("Waiting for your reply", c.waiting, "questionmark.bubble")
            }
        }
        .buttonStyle(.press).themed()
        .overlay {
            if c == nil { ProgressView() } else if reminders.isEmpty, let c, c.forYou.isEmpty, c.news.isEmpty, c.events.isEmpty, c.polls.isEmpty, c.waiting.isEmpty {
                VStack(spacing: 10) { Image(systemName: "checkmark.circle").font(.system(size: 44)).foregroundStyle(Theme.accent); Text("You're all caught up").foregroundStyle(Theme.faint) }
            }
        }
        .navigationTitle("Catch up").navigationBarTitleDisplayMode(.inline)
        .task(id: app.seq) { await load() }.refreshable { await load() }
    }
    private func load() async {
        reminders = await Reminders.all()
        do { c = try await app.api?.get("catchup") } catch is CancellationError {} catch { if c == nil { c = CatchUp(forYou: [], news: [], events: [], polls: [], waiting: []); app.toast = error.localizedDescription } }
    }
    private func go(_ m: Message) { app.jumpTo = m.id; app.push(.chat(m.chat)) }
    @ViewBuilder private func section(_ t: String, _ l: [Message], _ icon: String) -> some View {
        if !l.isEmpty { Section(t) { ForEach(l, id: \.key) { m in Button { go(m) } label: { line(app.summary(m), (m.chat.isGroup ? app.name(m.sender) + " · " : "") + app.title(m.chat) + " · " + Clock.list(m.date), icon) } } }.listRowBackground(Theme.theirs) }
    }
    private func line(_ a: String, _ b: String, _ icon: String) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: icon).foregroundStyle(Theme.accent).frame(width: 24).padding(.top, 2)
            VStack(alignment: .leading, spacing: 2) { Text(a).lineLimit(3); Text(b).font(.caption).foregroundStyle(Theme.faint).lineLimit(1) }
            Spacer(minLength: 0)
        }.contentShape(Rectangle())
    }
}

/// Reminders are ordinary iPhone notifications, so they come even if the Mac is off.
enum Reminders {
    struct Item: Identifiable { var id: String; var chat: String; var message: String; var text: String; var date: Date }

    static func add(_ m: Message, at: Date, title: String, text: String) async -> Bool {
        let c = UNUserNotificationCenter.current()
        guard (try? await c.requestAuthorization(options: [.alert, .badge, .sound])) ?? false else { return false }
        let n = UNMutableNotificationContent()
        n.title = "⏰ " + title; n.body = text; n.sound = .default
        n.userInfo = ["chat": m.chat, "id": m.id, "remind": true, "text": text]
        let t = UNCalendarNotificationTrigger(dateMatching: Calendar.current.dateComponents([.year, .month, .day, .hour, .minute, .second], from: at), repeats: false)
        return (try? await c.add(UNNotificationRequest(identifier: "remind-\(m.chat)-\(m.id)", content: n, trigger: t))) != nil
    }

    static func all() async -> [Item] {
        await UNUserNotificationCenter.current().pendingNotificationRequests().compactMap { r in
            let u = r.content.userInfo
            guard r.identifier.hasPrefix("remind-"), let c = u["chat"] as? String, let m = u["id"] as? String, let d = (r.trigger as? UNCalendarNotificationTrigger)?.nextTriggerDate() else { return nil }
            return Item(id: r.identifier, chat: c, message: m, text: u["text"] as? String ?? r.content.body, date: d)
        }.sorted { $0.date < $1.date }
    }

    static func cancel(_ ids: [String]) { UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: ids) }
}

// MARK: choosing a time

struct TimePicker: View {
    let title: String
    let button: String
    let done: (Date) -> Void
    @State private var date = Date().addingTimeInterval(3600)
    @Environment(\.dismiss) var dismiss

    static func ideas(_ now: Date = Date()) -> [(String, Date)] {
        let c = Calendar.current, day = c.startOfDay(for: now)
        func at(_ days: Int, _ hour: Int) -> Date { c.date(bySettingHour: hour, minute: 0, second: 0, of: c.date(byAdding: .day, value: days, to: day)!)! }
        var out = [("In an hour", now.addingTimeInterval(3600))]
        if now < at(0, 17) { out.append(("This evening", at(0, 19))) }
        out.append(("Tomorrow morning", at(1, 9)))
        if let m = c.nextDate(after: at(1, 12), matching: DateComponents(hour: 9, weekday: 2), matchingPolicy: .nextTime) { out.append(("Monday morning", m)) }
        return out
    }

    var body: some View {
        NavigationStack {
            Form { Group {
                Section { ForEach(Self.ideas(), id: \.0) { t, d in Button { done(d); dismiss() } label: { LabeledContent(t, value: Clock.full(d)) }.foregroundStyle(Color.primary) } }
                Section { DatePicker("Another time", selection: $date, in: Date().addingTimeInterval(60)...Date().addingTimeInterval(365 * 86400)); Button(button) { done(date); dismiss() }.font(.body.weight(.semibold)) }
            }.listRowBackground(Theme.theirs) }.themed().navigationTitle(title).navigationBarTitleDisplayMode(.inline).toolbar { Button("Cancel") { dismiss() } }.tint(Theme.accent)
        }.presentationDetents([.medium, .large])
    }
}

// MARK: scheduled messages

struct LaterBar: View {
    let jid: String
    @EnvironmentObject var app: AppModel
    @State private var list: [Later] = []
    @State private var showing = false
    var body: some View {
        VStack(spacing: 0) {
            if let f = list.first {
                let bad = list.contains { $0.error != nil }
                Button { showing = true } label: {
                    HStack(spacing: 8) {
                        Image(systemName: bad ? "exclamationmark.triangle.fill" : "clock").foregroundStyle(bad ? .red : Theme.accent)
                        Text(bad ? "A scheduled message wasn't sent" : list.count == 1 ? "Scheduled for \(Clock.mid(f.date))" : "\(list.count) scheduled messages").foregroundStyle(Color.primary)
                        Spacer(); Image(systemName: "chevron.right").foregroundStyle(Theme.faint)
                    }.font(.footnote.weight(.medium)).padding(.horizontal, 14).padding(.vertical, 8).background(Theme.bar).contentShape(Rectangle())
                }.buttonStyle(.press)
            }
        }
        .task(id: app.laterVersion) { if let l: [Later] = try? await app.api?.get("later", ["chat": jid]) { list = l } }
        .sheet(isPresented: $showing) { LaterView(jid: jid).environmentObject(app) }
    }
}

struct LaterView: View {
    var jid = ""
    @EnvironmentObject var app: AppModel
    @Environment(\.dismiss) var dismiss
    @State private var list: [Later]?
    @State private var moving: Later?
    var body: some View {
        NavigationStack {
            List(list ?? []) { l in
                VStack(alignment: .leading, spacing: 5) {
                    if jid.isEmpty { Text(app.title(l.chat)).font(.subheadline.weight(.semibold)) }
                    Text(describe(kind: l.kind, text: app.systemText(l.text ?? "", at: true), file: nil, revoked: false)).lineLimit(4)
                    if let e = l.error { Text("Not sent: " + e).font(.footnote).foregroundStyle(.red) }
                    HStack(spacing: 18) {
                        Text(Clock.full(l.date)).foregroundStyle(Theme.faint)
                        Spacer()
                        Button("Send now") { act(l, "now") }
                        Button("Change time") { moving = l }
                    }.font(.footnote.weight(.medium)).buttonStyle(.borderless)
                }.padding(.vertical, 3).swipeActions { Button("Cancel it", role: .destructive) { act(l, "cancel") } }
                    .contextMenu { Button(role: .destructive) { act(l, "cancel") } label: { Label("Cancel it", systemImage: "trash") } }
            }
            .overlay { if list?.isEmpty ?? false { Text("Nothing scheduled").foregroundStyle(Theme.faint) } }
            .safeAreaInset(edge: .bottom) { Text("Your Mac sends these, even with this phone off.").font(.footnote).foregroundStyle(Theme.faint).padding(10) }
            .navigationTitle("Scheduled").navigationBarTitleDisplayMode(.inline).toolbar { Button("Done") { dismiss() } }.tint(Theme.accent)
            .task(id: app.laterVersion) { list = (try? await app.api?.get("later", ["chat": jid])) ?? list ?? [] }
            .sheet(item: $moving) { l in TimePicker(title: "Send later", button: "Change time") { act(l, "move", $0) } }
        }
    }
    private func act(_ l: Later, _ a: String, _ at: Date = Date()) { app.run { try await $0.act("later", ["id": .s(l.id), "action": .s(a), "value": .i(Int64(at.timeIntervalSince1970 * 1000))]) } }
}

// MARK: view-once

struct OnceCard: View {
    let m: Message
    let open: (Message) -> Void
    @EnvironmentObject var app: AppModel
    @Environment(\.ink) var ink
    var body: some View {
        let what = m.kind == "image" ? "Photo" : ["voice", "audio"].contains(m.kind) ? "Voice message" : "Video", done = m.opened ?? false
        Button { if !done && !m.mine { open(m) } } label: {
            HStack(spacing: 10) {
                if app.uploads[m.id] != nil { ProgressView().frame(width: 26) } else { Image(systemName: done ? "circle.dashed" : "1.circle.fill").font(.title2).foregroundStyle(done ? ink?.faint ?? Theme.faint : ink?.accent ?? Theme.accent) }
                VStack(alignment: .leading, spacing: 1) { Text(done ? "Opened" : what).font(.subheadline.weight(.medium)); if !done { Text(m.mine ? "Can be opened once" : "Tap to open once").font(.caption).foregroundStyle(ink?.faint ?? Theme.faint) } }
                Spacer(minLength: 12)
                Meta(m: m)
            }.frame(minWidth: 190).padding(.vertical, 3).contentShape(Rectangle())
        }.buttonStyle(.press)
    }
}

/// Shows a view-once message, which the Mac and this phone then erase.
struct OnceView: View {
    let m: Message
    @EnvironmentObject var app: AppModel
    @Environment(\.dismiss) var dismiss
    @State private var file: URL?
    @State private var image: UIImage?
    @State private var player: AVPlayer?
    @State private var error: String?
    @State private var watched = UIScreen.main.isCaptured
    @State private var taken = false
    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            if watched { Label("Hidden while the screen is being recorded", systemImage: "eye.slash").foregroundStyle(.white) } else if let image {
                Shielded { Image(uiImage: image).resizable().scaledToFit() }.ignoresSafeArea()
            } else if let player { Shielded { VideoPlayer(player: player) }.ignoresSafeArea(edges: .bottom).padding(.top, 50) } else if let error { Text(error).foregroundStyle(.white).multilineTextAlignment(.center).padding(30) } else { ProgressView().tint(.white) }
        }
        .overlay(alignment: .topLeading) { Button { dismiss() } label: { Image(systemName: "xmark").font(.headline).foregroundStyle(.white).frame(width: 44, height: 44).background(.black.opacity(0.4), in: Circle()) }.padding().accessibilityLabel("Close") }
        .onReceive(NotificationCenter.default.publisher(for: UIScreen.capturedDidChangeNotification)) { _ in watched = UIScreen.main.isCaptured; if watched { player?.pause() } }
        .task(id: watched) {
            // Only used up once it can really be seen.
            guard !watched, !taken else { if !watched { player?.play() }; return }
            taken = true
            do {
                let u = try await app.files.takeOnce(m, app.api)
                file = u
                try await app.api?.act("opened", ["chat": .s(m.chat), "id": .s(m.id)])
                if m.kind == "image" { // all in memory first, as the file goes at once
                    guard let i = (try? Data(contentsOf: u)).flatMap({ UIImage(data: $0) }) else { throw CocoaError(.fileReadCorruptFile) }
                    image = i
                    erase()
                } else { let p = AVPlayer(url: u); player = p; p.play() }
            } catch { self.error = error.localizedDescription; if file == nil { taken = false } }
        }
        .onDisappear { player?.pause(); erase() }
    }
    private func erase() { if let f = file { try? FileManager.default.removeItem(at: f); file = nil } }
}

/// Content that iOS leaves out of screenshots, as it does for passwords.
struct Shielded<C: View>: UIViewRepresentable {
    @ViewBuilder let content: () -> C
    func makeCoordinator() -> K { K() }
    final class K { var field: UITextField?; var host: UIHostingController<C>? }
    func makeUIView(context: Context) -> UIView {
        let f = UITextField(), h = UIHostingController(rootView: content())
        f.isSecureTextEntry = true
        let box = f.subviews.first ?? UIView()
        box.subviews.forEach { $0.removeFromSuperview() }
        box.isUserInteractionEnabled = true
        h.view.backgroundColor = .clear
        h.view.frame = box.bounds
        h.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        box.addSubview(h.view)
        (context.coordinator.field, context.coordinator.host) = (f, h)
        return box
    }
    func updateUIView(_ v: UIView, context: Context) { context.coordinator.host?.rootView = content() }
}

// MARK: voice messages as text

@MainActor
final class Transcripts: ObservableObject {
    static let shared = Transcripts()
    @Published private(set) var text: [String: String] = [:]
    @Published private(set) var busy: String?

    /// Listens on the phone itself; nothing is sent to Apple or anyone else.
    func make(_ m: Message, _ app: AppModel) {
        guard busy == nil else { return }
        busy = m.id
        Task {
            defer { busy = nil }
            do {
                let ok: Bool = await withCheckedContinuation { k in SFSpeechRecognizer.requestAuthorization { k.resume(returning: $0 == .authorized) } }
                guard ok else { throw APIError.server("Allow speech recognition for Relay in Settings to read voice messages.") }
                guard let r = SFSpeechRecognizer(), r.isAvailable, r.supportsOnDeviceRecognition else { throw APIError.server("This iPhone can't turn your language into text by itself.") }
                let q = SFSpeechURLRecognitionRequest(url: try await app.files.file(m, app.api))
                q.requiresOnDeviceRecognition = true
                q.shouldReportPartialResults = false
                q.addsPunctuation = true
                let s: String? = await withCheckedContinuation { k in
                    let once = Once(k)
                    r.recognitionTask(with: q) { x, e in if let x, x.isFinal { once.finish(x.bestTranscription.formattedString) } else if e != nil { once.finish(nil) } }
                }
                text[m.id] = s.flatMap { $0.isEmpty ? nil : $0 } ?? "No words recognized."
            } catch { app.toast = error.localizedDescription }
        }
    }
}

// MARK: the Mac

struct MacView: View {
    @EnvironmentObject var app: AppModel
    @ObservedObject private var style = Style.shared
    @State private var h: Health?
    @State private var error: String?
    var body: some View {
        Form { Group {
            if let h {
                Section {
                    line("WhatsApp", h.wa == "connected", h.wa == "connected" ? "Connected" : "Not connected")
                    line("Running", true, "Since " + Clock.full(Date(timeIntervalSince1970: Double(h.since) / 1000)))
                    line("Power", h.battery < 0, h.battery < 0 ? "Plugged in" : "On battery, \(h.battery)%")
                    line("Free space", h.free > 5 << 30, fileSize(h.free))
                }
                Section {
                    line("Reachable away from home", h.tailscale, h.tailscale ? "Yes, with Tailscale" : "Not set up")
                    if !h.tailscale { Text("Install Tailscale on the Mac and this iPhone, then sign in to both with the same account. Relay finds it by itself.").font(.footnote).foregroundStyle(Theme.faint) }
                    line("Notifications when closed", h.push, h.push ? "On" : "Not set up")
                    if !h.push { Text("On the Mac, run ./relay.sh push with a key from your Apple developer account.").font(.footnote).foregroundStyle(Theme.faint) }
                }
                Section {
                    line("Chats on the Mac", h.vault ?? false, h.vault ?? false ? "Encrypted" : "Not encrypted")
                    line("Rest of its disk", h.fileVault ?? false, h.fileVault ?? false ? "Encrypted" : "Not encrypted")
                    if h.fileVault != true { Text("On the Mac, turn on FileVault in System Settings > Privacy & Security.").font(.footnote).foregroundStyle(Theme.faint) }
                }
                Section {
                    line("Newest backup", h.backup != nil, h.backup.map { Clock.full(Date(timeIntervalSince1970: Double($0) / 1000)) } ?? "None yet")
                } footer: { Text("The Mac keeps the last three days' copies of your messages, so they're still yours whatever happens to the account. To save a chat as text, open its details and tap Export.").font(.footnote) }
            } else if let error { Text(error).foregroundStyle(Theme.faint) } else { ProgressView() }
            Section { Toggle("Tell me if my Mac stops answering", isOn: $style.prefs.watchMac) } footer: { Text("iOS decides how often Relay may check in the background, usually a few times a day. This needs Tailscale, so that being away from home doesn't look like a problem.").font(.footnote) }
        }.listRowBackground(Theme.theirs) }.themed().tint(Theme.accent).navigationTitle("Your Mac").navigationBarTitleDisplayMode(.inline)
            .task { await load() }.refreshable { await load() }
    }
    private func load() async { do { h = try await app.api?.get("health"); error = nil } catch is CancellationError {} catch { self.error = error.localizedDescription } }
    private func line(_ t: String, _ ok: Bool, _ v: String) -> some View { HStack { Image(systemName: ok ? "checkmark.circle.fill" : "exclamationmark.circle.fill").foregroundStyle(ok ? Theme.accent : .orange); Text(t); Spacer(); Text(v).foregroundStyle(Theme.faint).multilineTextAlignment(.trailing) } }
}

/// Now and then checks from the background that the Mac still answers.
enum MacWatch {
    private static let id = (Bundle.main.object(forInfoDictionaryKey: "BGTaskSchedulerPermittedIdentifiers") as? [String])?.first
    private static let store = UserDefaults.standard

    static func seen() { store.set(Date(), forKey: "macSeen"); store.set(false, forKey: "macWarned") }

    static func register() {
        guard let id else { return }
        BGTaskScheduler.shared.register(forTaskWithIdentifier: id, using: nil) { t in
            let work = Task { await check(); t.setTaskCompleted(success: true) }
            t.expirationHandler = { work.cancel() }
            plan()
        }
    }

    static func plan() {
        guard let id else { return }
        let r = BGAppRefreshTaskRequest(identifier: id)
        r.earliestBeginDate = Date().addingTimeInterval(45 * 60)
        try? BGTaskScheduler.shared.submit(r)
    }

    /// Whether any of the Mac's addresses works away from home.
    static func anywhere(_ urls: [String]) -> Bool {
        urls.contains { u in
            guard let h = URL(string: u)?.host else { return false }
            let p = h.split(separator: ".").compactMap { Int($0) }
            if p.count == 4 { return p[0] == 100 && (64...127).contains(p[1]) }
            return !h.hasSuffix(".local") && h.contains(".")
        }
    }

    /// Only a Mac that was fine recently and should be reachable is worth an alert, once.
    static func shouldWarn(on: Bool, anywhere: Bool, online: Bool, warned: Bool, seen: Date?, now: Date = Date()) -> Bool {
        on && anywhere && online && !warned && seen.map { now.timeIntervalSince($0) > 30 * 60 } ?? false
    }

    @MainActor static func check() async {
        guard let api = AppModel.shared.api else { return }
        if await api.locate(fresh: true) != nil {
            await AppModel.shared.sync() // so the widgets show what's new
            await Glances.write()
            if let h: Health = try? await api.get("health"), ["unlinked", "banned", "outdated"].contains(h.wa), !store.bool(forKey: "macWarned") { say("WhatsApp is disconnected", "Your Mac is on, but it's no longer linked to WhatsApp. Open Relay to fix it."); return }
            return seen()
        }
        let up: Bool = await withCheckedContinuation { k in
            let m = NWPathMonitor(), once = Once(k)
            m.pathUpdateHandler = { once.finish($0.status == .satisfied); m.cancel() }
            m.start(queue: .global())
        }
        if shouldWarn(on: Style.shared.prefs.watchMac, anywhere: anywhere(api.pairing.u), online: up, warned: store.bool(forKey: "macWarned"), seen: store.object(forKey: "macSeen") as? Date) { say("Your Mac isn't answering", "WhatsApp can't reach you until it's back. Check that it's on, awake and online.") }
    }

    @MainActor private static func say(_ title: String, _ text: String) {
        store.set(true, forKey: "macWarned")
        let n = UNMutableNotificationContent()
        n.title = title; n.body = text; n.sound = .default
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: "mac", content: n, trigger: nil))
    }
}

// MARK: your profile

struct ProfileView: View {
    @EnvironmentObject var app: AppModel
    @State private var name = ""
    @State private var about = ""
    @State private var was = ""
    @State private var photo: PhotosPickerItem?
    @State private var busy = false
    var body: some View {
        Form { Group {
            Section { VStack(spacing: 10) { ZStack { Avatar(jid: app.me, size: 110); if busy { ProgressView() } }; PhotosPicker(selection: $photo, matching: .images) { Text("Change photo") } }.frame(maxWidth: .infinity) }.listRowBackground(Color.clear)
            Section { HStack { TextField("Your name", text: $name); if name != app.state?.name ?? "" && !name.isEmpty { Button("Save") { save("name", name) }.buttonStyle(.borderless) } } } header: { Text("Name").font(.footnote) } footer: { Text("People you message see this if they haven't saved your number.").font(.footnote) }
            Section("About") { HStack { TextField("About", text: $about, axis: .vertical); if about != was { Button("Save") { save("about", about); was = about }.buttonStyle(.borderless) } } }
            UsernameSection()
            Section { NavigationLink { MyCode() } label: { Label("My contact code", systemImage: "qrcode") } }
            Section { LabeledContent("Number", value: AppModel.phone(String(app.me.prefix { $0 != "@" }))) }
        }.listRowBackground(Theme.theirs) }.themed().tint(Theme.accent).navigationTitle("Profile").navigationBarTitleDisplayMode(.inline)
            .task { name = app.state?.name ?? ""; if let p: Person = try? await app.api?.get("person", ["jid": app.me]) { about = p.about ?? ""; was = about } }
            .onChange(of: photo) { p in Task { if let b = try? await p?.loadTransferable(type: Data.self) { busy = true; await app.setPhoto(app.me, b); busy = false } } }
    }
    private func save(_ what: String, _ text: String) { app.run { try await $0.act("profile", ["action": .s(what), "text": .s(text)]) } }
}

extension AppModel {
    /// Changes your photo, or a group's.
    func setPhoto(_ jid: String, _ b: Data?) async {
        guard let api else { return }
        do {
            var body = Data()
            if let b {
                guard let d = await Prepare.photo(b, files), let j = try? Data(contentsOf: d.url) else { throw APIError.server("That photo can't be used.") }
                try? FileManager.default.removeItem(at: d.url)
                body = j
            }
            try await api.photo(jid, body)
            files.forgetAvatar(jid, version: chats[jid]?.avatar)
            objectWillChange.send()
        } catch { toast = error.localizedDescription }
    }
}

// MARK: translation

enum Translate {
    /// Apple's own translator, on the phone. It came with iOS 17.4.
    static var works: Bool {
        #if canImport(Translation)
        if #available(iOS 17.4, *) { return true }
        #endif
        return false
    }
}

extension View {
    @ViewBuilder func translates(_ text: Binding<String?>) -> some View {
        #if canImport(Translation)
        if #available(iOS 17.4, *) { translationPresentation(isPresented: Binding(get: { text.wrappedValue != nil }, set: { if !$0 { text.wrappedValue = nil } }), text: text.wrappedValue ?? "") } else { self }
        #else
        self
        #endif
    }
}

// MARK: editing before sending

/// The system's editor: draw, crop, rotate and add text to photos, or trim videos.
struct Markup: UIViewControllerRepresentable {
    let url: URL
    let changed: () -> Void
    @Environment(\.dismiss) var dismiss
    func makeCoordinator() -> C { C(self) }
    func makeUIViewController(context: Context) -> UINavigationController {
        let q = QLPreviewController()
        q.dataSource = context.coordinator; q.delegate = context.coordinator
        q.navigationItem.leftBarButtonItem = UIBarButtonItem(systemItem: .done, primaryAction: UIAction { _ in q.dismiss(animated: true) })
        return UINavigationController(rootViewController: q)
    }
    func updateUIViewController(_ c: UINavigationController, context: Context) {}
    final class C: NSObject, QLPreviewControllerDataSource, QLPreviewControllerDelegate {
        let p: Markup
        init(_ p: Markup) { self.p = p }
        func numberOfPreviewItems(in c: QLPreviewController) -> Int { 1 }
        func previewController(_ c: QLPreviewController, previewItemAt i: Int) -> QLPreviewItem { p.url as NSURL }
        func previewController(_ c: QLPreviewController, editingModeFor i: QLPreviewItem) -> QLPreviewItemEditingMode { .updateContents }
        func previewController(_ c: QLPreviewController, didUpdateContentsOf i: QLPreviewItem) { p.changed() }
        func previewControllerDidDismiss(_ c: QLPreviewController) { p.dismiss() }
    }
}

enum TextSticker {
    /// Bold words with a white edge, as large as fits the square.
    static func draw(_ s: String, _ rgb: UInt32) -> Data? {
        let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return nil }
        let side: CGFloat = 512, room = CGSize(width: side - 48, height: side - 48), p = NSMutableParagraphStyle()
        p.alignment = .center
        var size: CGFloat = 200, box = CGRect.zero
        func text(_ extra: [NSAttributedString.Key: Any]) -> NSAttributedString {
            let f = UIFont.systemFont(ofSize: size, weight: .heavy), round = f.fontDescriptor.withDesign(.rounded).map { UIFont(descriptor: $0, size: size) } ?? f
            return NSAttributedString(string: t, attributes: [.font: round, .paragraphStyle: p].merging(extra) { $1 })
        }
        while size > 18 {
            box = text([:]).boundingRect(with: CGSize(width: room.width, height: .greatestFiniteMagnitude), options: .usesLineFragmentOrigin, context: nil)
            let word = t.split(whereSeparator: \.isWhitespace).map { NSAttributedString(string: String($0), attributes: text([:]).attributes(at: 0, effectiveRange: nil)).size().width }.max() ?? 0
            if box.height <= room.height && word <= room.width { break }
            size -= 6
        }
        let at = CGRect(x: 24, y: (side - box.height) / 2, width: room.width, height: box.height)
        let c = UIColor(red: CGFloat(rgb >> 16 & 255) / 255, green: CGFloat(rgb >> 8 & 255) / 255, blue: CGFloat(rgb & 255) / 255, alpha: 1)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        return UIGraphicsImageRenderer(size: CGSize(width: side, height: side), format: format).pngData { _ in
            text([.strokeColor: UIColor.white, .strokeWidth: 16]).draw(with: at, options: .usesLineFragmentOrigin, context: nil)
            text([.foregroundColor: c]).draw(with: at, options: .usesLineFragmentOrigin, context: nil)
        }
    }
}

// MARK: files from other apps

extension AppModel {
    /// "Open in Relay" from the share sheet of another app.
    func receive(_ u: URL) {
        let ok = u.startAccessingSecurityScopedResource()
        defer { if ok { u.stopAccessingSecurityScopedResource() } }
        let to = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true).appendingPathComponent(u.lastPathComponent)
        do {
            try FileManager.default.createDirectory(at: to.deletingLastPathComponent(), withIntermediateDirectories: true)
            try FileManager.default.copyItem(at: u, to: to)
            shared = .init(url: to, title: u.lastPathComponent)
        } catch { toast = "Couldn't read \(u.lastPathComponent)." }
    }
}

struct SharedFile: View {
    let url: URL
    @EnvironmentObject var app: AppModel
    @Environment(\.dismiss) var dismiss
    @State private var picked: [String] = []
    @State private var busy = false
    var body: some View {
        NavigationStack {
            PeoplePicker(picked: $picked, chats: true, limit: 5).navigationTitle("Send \(url.lastPathComponent)").navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                    ToolbarItem(placement: .confirmationAction) { if busy { ProgressView() } else { Button("Send") { send() }.disabled(picked.isEmpty) } }
                }
        }.onDisappear { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    }
    private func send() {
        busy = true
        Task {
            for j in picked { if let d = await Prepare.file(url, app.files) { app.send([d], caption: "", to: j) } else { app.toast = "Couldn't read that file." } }
            dismiss()
        }
    }
}

extension Prepare {
    static func file(_ u: URL, _ files: Files) async -> Draft? {
        let t = UTType(filenameExtension: u.pathExtension)
        if t?.conforms(to: .image) ?? false, let b = try? Data(contentsOf: u), let d = await photo(b, files) { return d }
        let copy = files.newOutgoing(u.pathExtension.isEmpty ? "bin" : u.pathExtension)
        guard (try? FileManager.default.copyItem(at: u, to: copy)) != nil else { return nil }
        if t?.conforms(to: .movie) ?? false, let d = await video(copy, files) { return d }
        guard FileManager.default.fileExists(atPath: copy.path) || (try? FileManager.default.copyItem(at: u, to: copy)) != nil else { return nil }
        return Draft(kind: t?.conforms(to: .audio) ?? false ? "audio" : "document", url: copy, name: u.lastPathComponent, mime: t?.preferredMIMEType ?? "application/octet-stream")
    }
}
