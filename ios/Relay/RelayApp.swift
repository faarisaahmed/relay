import LocalAuthentication
import SwiftUI
import UserNotifications

@main
struct RelayApp: App {
    @UIApplicationDelegateAdaptor(Delegate.self) var delegate
    @StateObject private var app = AppModel.shared
    @StateObject private var style = Style.shared
    @Environment(\.scenePhase) var phase
    @AppStorage("lock") private var lock = false
    @State private var locked = UserDefaults.standard.bool(forKey: "lock")

    var body: some Scene {
        WindowGroup {
            Root().environmentObject(app).tint(Theme.accent).fontDesign(Theme.design)
                .onAppear { if UIApplication.shared.applicationState != .background { app.start() } } // a system prompt can keep it "inactive" for as long as it's up
                .preferredColorScheme(["light": .light, "dark": .dark][style.prefs.mode])
                #if PREVIEW
                .task { await Task { await Preview.run(app) }.value } // its own task, so covering this view doesn't cancel it
                #endif
                .overlay { if lock && (locked || phase != .active) { LockScreen(locked: $locked) } }
                .onOpenURL { u in if u.isFileURL { app.receive(u) } }
                .sheet(item: $app.shared) { SharedFile(url: $0.url).environmentObject(app) }
                .sheet(item: $app.invitation) { InviteSheet(ref: $0).environmentObject(app) }
                .overlay { CallCover().environmentObject(app) }
                .overlay(alignment: .top) { Toast(text: $app.toast) }
        }
        .onChange(of: phase) { p in
            switch p {
            case .active, .inactive: app.start()
            case .background:
                if lock { locked = true }
                if Calls.shared.call == nil { app.stop() } // so the Mac knows to send notifications
                app.cache.flush()
                MacWatch.plan()
                style.save()
            default: break
            }
        }
    }
}

struct Root: View {
    @EnvironmentObject var app: AppModel
    var body: some View {
        if !app.paired { PairView() } else {
            VStack(spacing: 0) {
            CallBar()
            TabView(selection: $app.tab) {
                Group {
                NavigationStack(path: $app.path) {
                    Group { if app.state?.wa == "unlinked" && app.list.isEmpty { LinkView() } else { ChatList() } }
                        .navigationDestination(for: Route.self) { Page(route: $0) }
                }
                .tabItem { Label("Chats", systemImage: "bubble.left.and.bubble.right") }.tag(0).badge(app.list.filter { $0.hasUnread && !$0.isMuted }.count)
                if Style.shared.prefs.statusTab { NavigationStack(path: $app.updates) { UpdatesView().navigationDestination(for: Route.self) { Page(route: $0) } }.tabItem { Label("Updates", systemImage: "circle.dashed") }.tag(1) }
                if Style.shared.prefs.callsTab { NavigationStack(path: $app.recents) { CallsView().navigationDestination(for: Route.self) { Page(route: $0) } }.tabItem { Label("Calls", systemImage: "phone") }.tag(4) }
                if Style.shared.prefs.communityTab { NavigationStack(path: $app.places) { CommunitiesView().navigationDestination(for: Route.self) { Page(route: $0) } }.tabItem { Label("Communities", systemImage: "person.3") }.tag(3).badge(app.communities.flatMap { app.groups(in: $0.jid) }.filter { $0.isNews && $0.hasUnread && !$0.isMuted }.count) }
                NavigationStack { SettingsView() }.tabItem { Label("Settings", systemImage: "gearshape") }.tag(2)
                }.toolbarBackground(Theme.bar, for: .tabBar).toolbarBackground(.visible, for: .tabBar)
            }
            }
        }
    }
}

struct CallCover: View {
    @ObservedObject private var calls = Calls.shared
    var body: some View {
        ZStack { if calls.open { CallScreen().transition(.move(edge: .bottom)) } }.animation(.easeOut(duration: 0.25), value: calls.open)
    }
}

struct Page: View {
    let route: Route
    @EnvironmentObject var app: AppModel
    var body: some View {
        switch route {
        case .chat(let j): ChatView(jid: j, app: app).id(j)
        case .info(let j): if j.hasSuffix("@newsletter") { ChannelPage(jid: j) } else { InfoView(jid: j) }
        case .archived: Archived()
        case .starred: Starred()
        case .gallery(let j): Gallery(jid: j)
        case .community(let j): CommunityPage(jid: j)
        case .catchup: CatchUpView()
        case .locked: LockedChats()
        case .calls: CallsView()
        case .broadcasts: BroadcastsView()
        }
    }
}

struct Toast: View {
    @Binding var text: String?
    var body: some View {
        Group {
            if let t = text {
                Text(t).font(.subheadline.weight(.medium)).multilineTextAlignment(.center).padding(.horizontal, 16).padding(.vertical, 11).background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14)).shadow(color: .black.opacity(0.15), radius: 8, y: 2).padding(.horizontal, 24).padding(.top, 6)
                    .transition(.move(edge: .top).combined(with: .opacity)).onTapGesture { text = nil }
                    .task(id: t) { try? await Task.sleep(nanoseconds: 3_500_000_000); if !Task.isCancelled { text = nil } }
            }
        }.animation(.spring(response: 0.3), value: text)
    }
}

struct LockScreen: View {
    @Binding var locked: Bool
    @Environment(\.scenePhase) var phase
    var body: some View {
        ZStack {
            Theme.canvas.ignoresSafeArea()
            VStack(spacing: 18) { Image(systemName: "lock.fill").font(.system(size: 44)).foregroundStyle(Theme.accent); if locked { Button("Unlock", action: unlock).buttonStyle(.borderedProminent) } }
        }.onAppear(perform: unlock).onChange(of: phase) { if $0 == .active { unlock() } }
    }
    private func unlock() {
        guard locked, phase == .active else { return }
        LAContext().evaluatePolicy(.deviceOwnerAuthentication, localizedReason: "Unlock your chats") { ok, _ in if ok { DispatchQueue.main.async { locked = false } } }
    }
}

@MainActor
final class Delegate: NSObject, UIApplicationDelegate, UNUserNotificationCenterDelegate {
    func application(_ a: UIApplication, didFinishLaunchingWithOptions o: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        let c = UNUserNotificationCenter.current()
        c.delegate = self
        Calls.shared.listen()
        MacWatch.register()
        Arrivals.shared.resume()
        let reply = UNTextInputNotificationAction(identifier: "REPLY", title: "Reply", options: [], textInputButtonTitle: "Send", textInputPlaceholder: "Message")
        let read = UNNotificationAction(identifier: "READ", title: "Mark as read", options: [])
        c.setNotificationCategories([UNNotificationCategory(identifier: "MESSAGE", actions: [reply, read], intentIdentifiers: [])])
        return true
    }

    func application(_ a: UIApplication, didRegisterForRemoteNotificationsWithDeviceToken t: Data) {
        let hex = t.map { String(format: "%02x", $0) }.joined()
        let dev = Self.development
        Task { @MainActor in try? await AppModel.shared.api?.act("device", ["token": .s(hex), "sandbox": .b(dev)]) }
    }

    /// Builds installed directly use Apple's test push service.
    static let development = Bundle.main.path(forResource: "embedded", ofType: "mobileprovision").flatMap { try? String(contentsOfFile: $0, encoding: .isoLatin1) }?.contains("<string>development</string>") ?? false

    func userNotificationCenter(_ c: UNUserNotificationCenter, willPresent n: UNNotification) async -> UNNotificationPresentationOptions {
        let chat = n.request.content.userInfo["chat"] as? String
        let showing = AppModel.shared.visibleChat
        return chat != nil && chat == showing ? [] : [.banner, .sound, .list]
    }

    func userNotificationCenter(_ c: UNUserNotificationCenter, didReceive r: UNNotificationResponse) async {
        guard let chat = r.notification.request.content.userInfo["chat"] as? String else { return }
        let app = AppModel.shared
        switch r.actionIdentifier {
        case "REPLY":
            guard let t = (r as? UNTextInputNotificationResponse)?.userText, !t.isEmpty, let api = app.api else { return }
            let bg = Background("reply")
            do {
                let _: Message = try await api.post("send", SendRequest(chat: chat, text: t))
                try await api.act("read", ["chat": .s(chat), "quiet": .b(Style.shared.prefs.hideRead)])
            } catch {
                let n = UNMutableNotificationContent()
                n.title = "Reply not sent"
                n.body = error.localizedDescription
                n.userInfo = ["chat": chat]
                try? await c.add(UNNotificationRequest(identifier: UUID().uuidString, content: n, trigger: nil))
            }
            bg.end()
        case "READ":
            let bg = Background("read")
            try? await app.api?.act("read", ["chat": .s(chat), "quiet": .b(Style.shared.prefs.hideRead)])
            bg.end()
        default: app.show(chat: chat.group, message: r.notification.request.content.userInfo["remind"] != nil ? r.notification.request.content.userInfo["id"] as? String : nil)
        }
    }
}
