import LocalAuthentication
import SwiftUI

// MARK: the lock

enum Unlock {
    #if PREVIEW || TAPS
    static let byDefault = false
    #else
    static let byDefault = true
    #endif
    static var on: Bool { UserDefaults.standard.object(forKey: "lock") as? Bool ?? byDefault }

    /// Face ID, or the passcode. An iPhone without either has nothing to ask for.
    static func ask(_ why: String) async -> Bool {
        #if PREVIEW || TAPS
        return true
        #else
        let c = LAContext()
        var e: NSError?
        guard c.canEvaluatePolicy(.deviceOwnerAuthentication, error: &e) else { return e?.code == LAError.passcodeNotSet.rawValue }
        return (try? await c.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: why)) ?? false
        #endif
    }
}

/// Covers the app in a window of its own, above any open photo, document or
/// menu. It is up while locked, and in the picture iOS takes for the app switcher.
@MainActor
final class Shield: NSObject, ObservableObject {
    static let shared = Shield()
    @Published private(set) var locked = Unlock.on
    private var window: UIWindow?
    private var asked = false, started = false

    func start() {
        guard !started else { return }
        started = true
        let n = NotificationCenter.default
        n.addObserver(self, selector: #selector(leaving), name: UIApplication.willResignActiveNotification, object: nil)
        n.addObserver(self, selector: #selector(left), name: UIApplication.didEnterBackgroundNotification, object: nil)
        n.addObserver(self, selector: #selector(back), name: UIApplication.didBecomeActiveNotification, object: nil)
        if locked { cover() }
        if UIApplication.shared.applicationState == .active { back() }
    }

    @objc private func leaving() { if Unlock.on { cover() } }

    @objc private func left() {
        asked = false
        if Unlock.on { locked = true }
        cover()
    }

    @objc private func back() {
        guard locked else { window?.isHidden = true; return }
        cover()
        if !asked { asked = true; unlock() } // the prompt itself makes the app inactive for a moment, so ask by ourselves only once
    }

    func unlock() { Task { if await Unlock.ask("Unlock your chats") { locked = false; if UIApplication.shared.applicationState == .active { window?.isHidden = true } } } }

    #if PREVIEW
    var covering: Bool { window?.isHidden == false }
    func uncover() { window?.isHidden = true }
    #endif

    func cover() {
        if window == nil, let s = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first {
            let w = UIWindow(windowScene: s)
            w.windowLevel = .alert + 1
            w.rootViewController = UIHostingController(rootView: ShieldView().environmentObject(AppModel.shared))
            window = w
        }
        for w in window?.windowScene?.windows ?? [] where w !== window { w.endEditing(true) }
        window?.isHidden = false
        window?.layoutIfNeeded()
    }
}

struct ShieldView: View {
    @ObservedObject private var shield = Shield.shared
    @ObservedObject private var calls = Calls.shared
    var body: some View {
        if calls.open { CallScreen() } else { // a call you're on stays usable, and nothing else
            ZStack {
                Theme.canvas.ignoresSafeArea()
                VStack(spacing: 18) {
                    Glyph(back: 0x0E5C45, far: 0x5CCBA3, near: 0xF6F3EA).scaleEffect(1.25).frame(width: 93, height: 93).clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous)).shadow(color: .black.opacity(0.15), radius: 14, y: 6)
                    if shield.locked {
                        VStack(spacing: 5) { Text("Relay is locked").font(.title2.weight(.bold)); Text("Your chats are hidden.").font(.subheadline).foregroundStyle(Theme.faint) }.padding(.top, 8)
                        Button { shield.unlock() } label: { Label("Unlock", systemImage: "faceid").font(.headline).foregroundStyle(Theme.onAccent).padding(.horizontal, 26).padding(.vertical, 13).background(Theme.accent, in: Capsule()) }.buttonStyle(.press).padding(.top, 10)
                    }
                }
            }
        }
    }
}

// MARK: messages that look private

extension Message {
    /// The Mac thinks this holds a password, code or card number.
    var hides: Bool { !(secret ?? "").isEmpty && secret != "file" }
    static func label(_ kind: String?) -> String {
        ["password": "a password", "code": "a code", "card": "a card number", "bank": "a bank account", "id": "an ID number", "key": "a secret key", "file": "a file with passwords or keys"][kind ?? ""] ?? "something private"
    }
}

/// Which hidden messages are showing right now. Each hides again by itself.
@MainActor
final class Reveal: ObservableObject {
    static let shared = Reveal()
    @Published private(set) var shown: Set<String> = []

    func show(_ m: Message) {
        Task {
            guard await allowed() else { return }
            shown.insert(m.key)
            try? await Task.sleep(nanoseconds: 30_000_000_000)
            shown.remove(m.key)
        }
    }
    func hide(_ m: Message) { shown.remove(m.key) }
    func allowed() async -> Bool { if Unlock.on { return await Unlock.ask("Show a hidden message") }; return true }

    /// Runs f at once, or after Face ID if any of these is hidden.
    func with(_ l: [Message], _ f: @escaping () -> Void) {
        guard l.contains(where: { $0.hides && !shown.contains($0.key) }) else { return f() }
        Task { if await allowed() { f() } }
    }
}

enum Clip {
    /// A copied secret stays on this iPhone and is forgotten after a minute.
    static func copy(_ t: String, secret: Bool) {
        if secret { UIPasteboard.general.setItems([["public.utf8-plain-text": t]], options: [.localOnly: true, .expirationDate: Date().addingTimeInterval(60)]) } else { UIPasteboard.general.string = t }
    }
}

/// Everything that looks like a password, to delete what shouldn't be there.
struct SecretsView: View {
    @EnvironmentObject var app: AppModel
    @ObservedObject private var reveal = Reveal.shared
    @State private var list: [Message]?
    @State private var failed: String?
    @State private var all = false
    @State private var busy = false
    var body: some View {
        List {
            Section { EmptyView() } footer: { Text("Relay finds these by how they look, so it can miss some: photos, voice messages, and passwords made of plain words. Delete a message here and it also goes from the Mac's backups. If someone else has the chat, they may still have their copy, so change passwords that matter.").font(.footnote) }
            if let list, !list.isEmpty {
                Section { ForEach(list, id: \.key) { row($0) } }.listRowBackground(Theme.theirs)
                Section { Button("Delete all \(list.count) for me", role: .destructive) { all = true }.disabled(busy) }.listRowBackground(Theme.theirs)
            }
        }
        .themed().tint(Theme.accent)
        .overlay { if let failed, list == nil { VStack(spacing: 10) { Image(systemName: "exclamationmark.shield").font(.system(size: 44)).foregroundStyle(.orange); Text("Couldn't check your chats").font(.headline); Text(failed).font(.footnote).foregroundStyle(Theme.faint).multilineTextAlignment(.center); Button("Try again") { Task { await load() } } }.padding(.horizontal, 40) } else if list == nil || busy { ProgressView() } else if list?.isEmpty == true { VStack(spacing: 10) { Image(systemName: "checkmark.shield").font(.system(size: 44)).foregroundStyle(Theme.accent); Text("Nothing found").foregroundStyle(Theme.faint) } } }
        .navigationTitle("Passwords in chats").navigationBarTitleDisplayMode(.inline)
        .confirmationDialog("Delete all of these for you? You can't undo this.", isPresented: $all, titleVisibility: .visible) { Button("Delete \(list?.count ?? 0) messages", role: .destructive) { delete(list ?? [], everyone: false) } }
        .task(id: app.seq) { if !busy { await load() } }.refreshable { await load() }
    }

    private func row(_ m: Message) -> some View {
        let open = reveal.shown.contains(m.key), icon = ["card": "creditcard", "bank": "building.columns", "id": "person.text.rectangle", "file": "doc", "code": "number"][m.secret ?? ""] ?? "key"
        return HStack(alignment: .top, spacing: 12) {
            Image(systemName: icon).foregroundStyle(Theme.accent).frame(width: 24).padding(.top, 2)
            VStack(alignment: .leading, spacing: 3) {
                if m.secret == "file" { Text(m.media?.file ?? "Document").lineLimit(2) } else if open { Text(m.body).textSelection(.enabled) } else { Text("Looks like " + Message.label(m.secret)) }
                Text((m.mine ? "You" : app.name(m.sender)) + " · " + app.title(m.chat.group) + " · " + Clock.list(m.date)).font(.caption).foregroundStyle(Theme.faint).lineLimit(1)
            }
            Spacer(minLength: 0)
            Menu {
                if m.hides { Button { open ? reveal.hide(m) : reveal.show(m) } label: { Label(open ? "Hide" : "Show", systemImage: open ? "eye.slash" : "eye") } }
                Button { app.jumpTo = m.id; app.push(.chat(m.chat.group)) } label: { Label("Go to chat", systemImage: "bubble.left") }
                Button { app.trust(m); list?.removeAll { $0.key == m.key } } label: { Label("This isn't private", systemImage: "checkmark") }
                Button(role: .destructive) { delete([m], everyone: false) } label: { Label("Delete for me", systemImage: "trash") }
                if m.mine { Button(role: .destructive) { delete([m], everyone: true) } label: { Label("Delete for everyone", systemImage: "trash.slash") } }
            } label: { Image(systemName: "ellipsis.circle").font(.title3).frame(width: 40, height: 36).contentShape(Rectangle()) }.accessibilityLabel("Options")
        }.contentShape(Rectangle()).onTapGesture { if m.hides { open ? reveal.hide(m) : reveal.show(m) } }
    }

    private func load() async { 
        guard let api = app.api else { return failed = "Your Mac isn't connected." }
        // Never "Nothing found" unless the Mac really looked.
        do { list = try await api.get("secrets"); failed = nil } catch is CancellationError {} catch { failed = error.localizedDescription; if list != nil { app.toast = failed } }
    }

    private func delete(_ l: [Message], everyone: Bool) {
        busy = true
        Task {
            for m in l {
                do {
                    try await app.api?.act("delete", ["chat": .s(m.chat), "id": .s(m.id), "everyone": .b(everyone)])
                    list?.removeAll { $0.key == m.key }
                } catch { app.toast = error.localizedDescription; break }
            }
            busy = false
            await load()
        }
    }
}

extension AppModel {
    func trust(_ m: Message) { run { try await $0.act("secret", ["chat": .s(m.chat), "id": .s(m.id), "on": .b(false)]) } }
}

/// The switches for what leaves the Mac.
struct SafetySettings: View {
    @EnvironmentObject var app: AppModel
    var body: some View {
        Section { NavigationLink { SecretsView() } label: { Label("Find passwords in chats", systemImage: "key.viewfinder") } } footer: { Text("Messages that look like passwords, codes or card numbers stay hidden until you tap them.").font(.footnote) }
        if app.state?.push ?? false {
            Section { Toggle("Names and text in notifications", isOn: Binding(get: { app.state?.previews ?? false }, set: { on in app.run { try await $0.act("alerts", ["on": .b(on)]) } })) } footer: { Text("Off, notifications only say “New message”. On, their text passes through Apple's servers to reach you.").font(.footnote) }
        }
    }
}

/// Unsent text, kept with the chats and out of device backups.
@MainActor
enum Drafts {
    private static let file = AppModel.root.appendingPathComponent("drafts.json")
    private static var all: [String: String] = (try? Data(contentsOf: file)).flatMap { try? JSONDecoder().decode([String: String].self, from: $0) } ?? [:]
    static func get(_ chat: String) -> String? { all[chat] }
    static func set(_ chat: String, _ t: String?) {
        guard all[chat] != t else { return }
        all[chat] = t
        try? JSONEncoder().encode(all).write(to: file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }
    static func clear() { all = [:]; try? FileManager.default.removeItem(at: file) }
}
