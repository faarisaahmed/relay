import SwiftUI
import UserNotifications

@main
struct RelayApp: App {
    @UIApplicationDelegateAdaptor(Delegate.self) var delegate
    @StateObject private var app = AppModel.shared
    @StateObject private var style = Style.shared
    @Environment(\.scenePhase) var phase
    @ObservedObject private var shield = Shield.shared

    var body: some Scene {
        WindowGroup {
            Root().environmentObject(app).tint(Theme.accent).font(Theme.base).fontDesign(Theme.menus)
                .onAppear { shield.start(); if UIApplication.shared.applicationState != .background { app.start() } } // a system prompt can keep it "inactive" for as long as it's up
                .preferredColorScheme(["light": .light, "dark": .dark][style.prefs.mode])
                #if PREVIEW
                .task { await Task { await Preview.run(app) }.value } // its own task, so covering this view doesn't cancel it
                #endif
                .onOpenURL { u in if u.isFileURL { app.receive(u) } }
                .sheet(item: $app.shared) { SharedFile(url: $0.url).environmentObject(app) }
                .sheet(item: $app.invitation) { InviteSheet(ref: $0).environmentObject(app) }
                .alert("Join this call?", isPresented: Binding(get: { app.joining != nil }, set: { if !$0 { app.joining = nil } }), presenting: app.joining) { l in
                    Button("Join") { Calls.shared.join(l) }
                    Button("Cancel", role: .cancel) {}
                } message: { _ in Text("Whoever made the link can be on it. Your microphone will be on and your camera off.") }
                .overlay { CallCover().environmentObject(app) }
                .overlay(alignment: .top) { Toast(text: $app.toast) }
                .overlay { if shield.locked { Theme.canvas.ignoresSafeArea() } } // until the shield is up
        }
        .onChange(of: phase) { p in
            switch p {
            case .active, .inactive: app.start()
            case .background:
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
    @ObservedObject private var style = Style.shared
    @ObservedObject private var cover = MenuCover.shared
    @State private var round = 0 // a new number takes Settings back to its first page
    private var floating: Bool { style.prefs.menuStyle == "floating" }
    private var routes: [Int: [Route]] { [0: app.path, 1: app.updates, 3: app.places, 4: app.recents, 5: app.extra[5] ?? [], 6: app.extra[6] ?? []] }
    private var chatting: Bool { covered(app.tab) }
    private func covered(_ t: Int) -> Bool { if case .chat = routes[t]?.last { return true }; return t == app.tab && !cover.up.isEmpty }
    var body: some View {
        if !app.paired { PairView() } else {
            VStack(spacing: 0) {
                CallBar()
                // Apple's bar always does the layout. For the floating menu it's empty and see-through, with ours on top.
                TabView(selection: $app.tab) {
                    ForEach(style.prefs.tabs, id: \.self) { t in
                        page(t)
                            .toolbar(covered(t) ? .hidden : .automatic, for: .tabBar) // said here too, or changing the style brings it back inside an open chat
                            .toolbarBackground(Theme.bar, for: .tabBar).toolbarBackground(floating ? .hidden : .visible, for: .tabBar)
                            .tabItem { if floating { Text("") } else { Image(systemName: style.prefs.icon(t)).accessibilityLabel(style.prefs.label(t)); if style.prefs.menuLabels { Text(style.prefs.label(t)) } } }.tag(t).badge(floating ? 0 : app.badge(t))
                    }
                }
                .overlay(alignment: .bottom) { if floating && !chatting { FloatingMenu(again: again).ignoresSafeArea(edges: .bottom).transition(.move(edge: .bottom).combined(with: .opacity)) } }
                .ignoresSafeArea(.keyboard, edges: floating && !chatting ? .bottom : [])
                .animation(.easeOut(duration: 0.22), value: chatting)
            }
            .onChange(of: style.prefs.tabs) { if !$0.contains(app.tab) { app.tab = 0 } }
        }
    }

    @ViewBuilder private func page(_ t: Int) -> some View {
        switch t {
        case 0: stack($app.path) { if app.state?.wa == "unlinked" && app.list.isEmpty { LinkView() } else { ChatList() } }
        case 1: stack($app.updates) { UpdatesView() }
        case 4: stack($app.recents) { CallsView() }
        case 3: stack($app.places) { CommunitiesView() }
        case 5: stack(extra(5)) { CatchUpView().header("Catch up") }
        case 6: stack(extra(6)) { Starred().header("Starred") }
        default: NavigationStack { SettingsView() }.id(round)
        }
    }
    private func extra(_ t: Int) -> Binding<[Route]> { Binding(get: { app.extra[t] ?? [] }, set: { app.extra[t] = $0 }) }
    private func stack<V: View>(_ p: Binding<[Route]>, @ViewBuilder _ v: () -> V) -> some View { NavigationStack(path: p) { Group(content: v).navigationDestination(for: Route.self) { Page(route: $0) } } }

    /// Tapping the page you're on goes back to its start, as Apple's bar does.
    private func again(_ t: Int) {
        let deep = routes[t]?.isEmpty == false
        switch t {
        case 0: app.path = []
        case 1: app.updates = []
        case 3: app.places = []
        case 4: app.recents = []
        case 2: round += 1
        default: app.extra[t] = []
        }
        if !deep && t != 2 { Self.top() }
    }
    private static func top() {
        func find(_ v: UIView) -> UIScrollView? {
            guard !v.isHidden, v.window != nil, v.alpha > 0 else { return nil }
            if let s = v as? UIScrollView, s.contentSize.height > s.bounds.height, s.bounds.height > 300 { return s }
            for x in v.subviews.reversed() { if let s = find(x) { return s } }
            return nil
        }
        guard let w = (UIApplication.shared.connectedScenes.first as? UIWindowScene)?.windows.first(where: \.isKeyWindow), let s = find(w) else { return }
        s.setContentOffset(CGPoint(x: 0, y: -s.adjustedContentInset.top), animated: true)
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
        case .look(let j): PersonLook(jid: j)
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

@MainActor
final class Delegate: NSObject, UIApplicationDelegate, UNUserNotificationCenterDelegate {
    func application(_ a: UIApplication, didFinishLaunchingWithOptions o: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        let c = UNUserNotificationCenter.current()
        c.delegate = self
        Calls.shared.listen()
        MacWatch.register()
        Arrivals.shared.resume()
        let reply = UNTextInputNotificationAction(identifier: "REPLY", title: "Reply", options: [.authenticationRequired], textInputButtonTitle: "Send", textInputPlaceholder: "Message")
        let read = UNNotificationAction(identifier: "READ", title: "Mark as read", options: [.authenticationRequired])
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
