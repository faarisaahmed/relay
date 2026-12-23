import AVFoundation
import CallKit
import CryptoKit
import PushKit
import SwiftUI

/// The call the Mac is carrying for this iPhone (server/calls.go).
struct LiveCall: Codable, Equatable {
    var id: String
    var chat: String
    var incoming = false
    var group: Bool?
    var video = false
    var phase = "calling" // calling, ringing, connecting, active, ended
    var reason: String?
    var since: Int64?
    var muted = false
    var camera = false
    var peerMuted = false
    var peerVideo = false
    var quiet = false
    var title: String?
    var link: String?
    var people: [Talker]?
    var hand: Bool?
    var waiting: Bool?
    var asking: [String]?
    var sharing: String? // whose screen is in the picture

    var isGroup: Bool { group ?? false }
    var answered: Bool { (since ?? 0) > 0 }
}

/// Someone else in a group call.
struct Talker: Codable, Equatable, Identifiable { var jid: String; var on: Bool; var hand: Bool?; var stream: Int?; var id: String { jid } }

/// Makes calls behave like any other on the iPhone: they ring on the lock
/// screen, show in Control Center and pause music.
@MainActor
final class Calls: NSObject, ObservableObject {
    static let shared = Calls()

    @Published private(set) var call: LiveCall?
    @Published private(set) var ending: String? // why it ended, shown briefly
    @Published var open = false                 // the call screen, or the small bar
    @Published var speaker = false { didSet { if speaker != oldValue { route() } } }
    @Published private(set) var unanswered: LiveCall? // offers to leave a message
    @Published private(set) var cheers: [Cheer] = [] // reactions floating up
    struct Cheer: Identifiable { let id = UUID(); var who: String; var emoji: String; var x = Double.random(in: 0.15...0.85) }
    let media = CallMedia()

    private var uuid: UUID?
    private var seen: Set<String> = []          // calls this iPhone has rung for or finished
    private var token: String?
    private var last: Task<Void, Never>?
    private var filming = false
    private var wanted: Wanted?
    struct Wanted { var chat = ""; var video: Bool; var people: [String] = []; var link: String? }
    #if PREVIEW
    private let system = false // the Mac's own call screen would get in the way
    #else
    private let system = true
    #endif
    private lazy var controller = CXCallController()
    private lazy var provider: CXProvider = {
        let c = CXProviderConfiguration()
        c.supportsVideo = true
        c.maximumCallGroups = 1
        c.maximumCallsPerCallGroup = 1
        c.supportedHandleTypes = [.generic]
        c.includesCallsInRecents = false // tapping one there couldn't call back
        let p = CXProvider(configuration: c)
        p.setDelegate(self, queue: nil)
        return p
    }()
    private var registry: PKPushRegistry?
    private var app: AppModel { .shared }

    /// Has to run at every launch: iOS may be starting the app because of a call.
    func listen() {
        guard system else { return }
        _ = provider
        let r = PKPushRegistry(queue: .main)
        r.delegate = self
        r.desiredPushTypes = [.voIP]
        registry = r
    }

    /// Tells the Mac where to ring, once it can send notifications.
    func register() {
        guard let token, app.state?.push ?? false else { return }
        let dev = Delegate.development
        Task { try? await app.api?.act("device", ["token": .s(token), "sandbox": .b(dev), "calls": true]) }
    }

    func knows(_ id: String) -> Bool { seen.contains(id) }

    private static func uuid(_ id: String) -> UUID {
        let b = Array(SHA256.hash(data: Data(id.utf8)))
        return UUID(uuid: (b[0], b[1], b[2], b[3], b[4], b[5], b[6], b[7], b[8], b[9], b[10], b[11], b[12], b[13], b[14], b[15]))
    }

    // MARK: news from the Mac

    func update(_ c: LiveCall) {
        if c.phase == "ended" {
            // With no id it means "nothing going on", said on every connection.
            if let now = call, c.id == now.id || c.id.isEmpty && !now.id.isEmpty { finish(c.id.isEmpty ? "hangup" : c.reason ?? "hangup") }
            return
        }
        if call == nil {
            if c.incoming && !c.answered {
                guard !seen.contains(c.id) else { return }
                ring(c, name: nil)
                return
            }
            return // left over from before a restart; the Mac ends it soon
        }
        guard call == nil || call?.id == c.id || call?.id == "" else { return }
        let was = call
        call = c
        seen.insert(c.id)
        media.muted = c.muted
        media.peerVideo(c.peerVideo)
        if c.answered && was?.answered != true {
            if system, !c.incoming, let uuid { provider.reportOutgoingCall(with: uuid, connectedAt: nil) }
            open = true
            Haptic.tap(.medium)
        }
        if (was?.id ?? "").isEmpty && !c.incoming { connect(c) }
        media.camera(on: c.camera && UIApplication.shared.applicationState != .background)
    }

    private func ring(_ c: LiveCall, name: String?, done: (() -> Void)? = nil) {
        seen.insert(c.id)
        call = c
        let id = Self.uuid(c.id)
        uuid = id
        (speaker, ending) = (c.video, nil)
        guard system else { open = true; done?(); return }
        provider.reportNewIncomingCall(with: id, update: described(c, name)) { error in
            Task { @MainActor in
                // Focus or a blocked list keeps it quiet; it shows up as missed.
                if error != nil, self.call?.id == c.id, self.call?.answered != true { self.call = nil; self.uuid = nil }
                done?()
            }
        }
    }

    private func described(_ c: LiveCall, _ name: String?) -> CXCallUpdate {
        let u = CXCallUpdate()
        u.remoteHandle = CXHandle(type: .generic, value: c.chat)
        let known = c.chat.isEmpty ? c.title ?? "Group call" : app.name(c.chat)
        u.localizedCallerName = known == "WhatsApp user" ? name ?? known : known
        u.hasVideo = c.video
        (u.supportsHolding, u.supportsGrouping, u.supportsUngrouping, u.supportsDTMF) = (false, false, false, false)
        return u
    }

    /// Joins the call's sound and picture.
    private func connect(_ c: LiveCall) {
        guard let api = app.api else { return }
        media.connect(c.id, api)
        if !system { media.startSound() }
    }

    private func finish(_ why: String) {
        guard let c = call else { return }
        seen.insert(c.id)
        media.stop()
        if system, let uuid {
            let r: CXCallEndedReason = ["elsewhere": .answeredElsewhere, "missed": .unanswered, "unanswered": .unanswered, "failed": .failed, "lost": .failed][why] ?? .remoteEnded
            provider.reportCall(with: uuid, endedAt: nil, reason: r)
        }
        if !system { try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation) }
        (uuid, wanted, cheers) = (nil, nil, [])
        ending = ["declined": c.incoming ? "Call declined" : "They declined", "unanswered": "No answer", "failed": "The call didn't go through", "lost": "The connection was lost", "elsewhere": "Answered on another device"][why] ?? "Call ended"
        call = nil
        if !(open && (c.answered || !c.incoming)) { open = false }
        unanswered = open && !c.incoming && !c.answered && ["declined", "unanswered"].contains(why) && !c.chat.isEmpty && !c.isGroup ? c : nil
        let stay: UInt64 = unanswered == nil ? 1_600_000_000 : 9_000_000_000 // long enough to leave a message
        Task {
            try? await Task.sleep(nanoseconds: stay)
            if call == nil { open = false; ending = nil; unanswered = nil }
        }
        if UIApplication.shared.applicationState == .background { app.stop() }
    }

    // MARK: what you do

    func start(_ chat: String, video: Bool) { start(Wanted(chat: chat, video: video)) }
    func start(people: [String], video: Bool) { if people.count == 1 { start(people[0], video: video) } else if !people.isEmpty { start(Wanted(video: video, people: people)) } }
    func join(_ link: String) { start(Wanted(video: link.contains("/video/"), link: link)) }

    /// After a call nobody picked up: opens the chat, recording at once if asked.
    func leave(_ c: LiveCall?, speak: Bool) {
        (open, ending, unanswered) = (false, nil, nil)
        guard let c else { return }
        app.speakIn = speak ? c.chat : nil
        app.show(chat: c.chat)
    }

    /// Emoji everyone in the call sees for a moment.
    func cheer(_ emoji: String) { show(emoji, from: app.me); group("react", ["emoji": .s(emoji)]) }
    func raiseHand(_ on: Bool) { call?.hand = on; group("hand", ["on": .b(on)]) }
    func add(_ people: [String]) { for p in people { group("add", ["text": .s(p)]) } }
    func admit(_ who: String, _ yes: Bool) { group(yes ? "admit" : "deny", ["text": .s(who)]) }

    private func group(_ action: String, _ more: [String: JSON]) {
        guard let c = call, !c.id.isEmpty else { return }
        app.run { try await $0.act("call", more.merging(["action": .s(action), "id": .s(c.id)]) { a, _ in a }) }
    }

    func show(_ emoji: String, from who: String) {
        let c = Cheer(who: who, emoji: emoji)
        cheers = cheers.suffix(11) + [c]
        Task { try? await Task.sleep(nanoseconds: 3_000_000_000); cheers.removeAll { $0.id == c.id } }
    }

    private func start(_ w: Wanted) {
        guard call == nil, wanted == nil else { open = true; return }
        let (chat, video) = (w.chat, w.video)
        wanted = w
        Task {
            guard await allowed(video) else { wanted = nil; return }
            Player.shared.stop()
            (call, open, ending, speaker) = (LiveCall(id: "", chat: chat, group: chat.isEmpty || chat.isGroup, video: video, camera: video, title: w.link != nil ? "Call link" : "Group call", people: w.people.map { Talker(jid: $0, on: false) }), true, nil, video)
            let id = UUID()
            uuid = id
            guard system else { place(w) {}; return }
            let a = CXStartCallAction(call: id, handle: CXHandle(type: .generic, value: chat.isEmpty ? "group" : chat))
            a.isVideo = video
            do { try await controller.request(CXTransaction(action: a)) } catch { app.toast = "The iPhone didn't allow the call."; finish("failed") }
        }
    }

    private func place(_ w: Wanted, failed: @escaping () -> Void) {
        guard let api = app.api else { failed(); return }
        Task {
            do {
                let c: LiveCall = try await api.post("call", ["action": JSON.s("start"), "chat": .s(w.chat), "on": .b(w.video), "text": .s(w.link ?? ""), "options": .a(w.people)])
                if wanted == nil { try? await api.act("call", ["action": "hangup", "id": .s(c.id)]); return } // hung up meanwhile
                if c.phase == "ended" { finish("failed") } else if call?.id == "" { update(c) }
                wanted = nil
            } catch {
                app.toast = error.localizedDescription
                failed()
                finish("failed")
            }
        }
    }

    func answer() {
        guard let c = call, c.incoming, !c.answered else { return }
        if system, let uuid { controller.request(CXTransaction(action: CXAnswerCallAction(call: uuid))) { _ in } } else { Task { await pickUp() } }
    }

    @discardableResult
    private func pickUp() async -> Bool {
        guard let c = call, let api = app.api else { return false }
        Player.shared.stop()
        do {
            try await api.act("call", ["action": "answer", "id": .s(c.id)])
            guard call?.id == c.id else { return false }
            // The call goes on top of whatever was open.
            for s in UIApplication.shared.connectedScenes { (s as? UIWindowScene)?.windows.first?.rootViewController?.dismiss(animated: false) }
            open = true
            connect(c)
            if c.video, await allowed(true) { setCamera(true) }
            return true
        } catch {
            app.toast = error.localizedDescription
            finish("failed")
            return false
        }
    }

    func hangUp() {
        guard call != nil else { open = false; return }
        if system, let uuid { controller.request(CXTransaction(action: CXEndCallAction(call: uuid))) { e in if e != nil { Task { @MainActor in self.putDown() } } } } else { putDown() }
    }

    private func putDown() {
        guard let c = call else { return }
        if !c.id.isEmpty {
            let bg = Background("hang up")
            let action = c.incoming && !c.answered ? "decline" : "hangup"
            Task { try? await app.api?.act("call", ["action": .s(action), "id": .s(c.id)]); bg.end() }
        }
        uuid = nil // the system already knows
        finish("hangup")
    }

    func setMuted(_ on: Bool) {
        if system, let uuid { controller.request(CXTransaction(action: CXSetMutedCallAction(call: uuid, muted: on))) { _ in } } else { tell("mute", on) }
    }

    func setCamera(_ on: Bool) {
        filming = on
        guard on else { tell("camera", false); return }
        Task {
            guard await allowed(true), filming else { return } // switched off again while iOS was asking
            speaker = true
            tell("camera", true)
        }
    }

    private func tell(_ action: String, _ on: Bool) {
        guard let c = call, !c.id.isEmpty else { return }
        if action == "mute" { call?.muted = on; media.muted = on }
        guard let api = app.api else { return }
        // One after another: two quick taps must not arrive the wrong way round.
        let before = last
        last = Task {
            await before?.value
            do { try await api.act("call", ["action": .s(action), "id": .s(c.id), "on": .b(on)]) } catch { if call?.id == c.id { app.toast = error.localizedDescription } }
        }
    }

    private func allowed(_ video: Bool) async -> Bool {
        #if PREVIEW
        return true
        #else
        guard await withCheckedContinuation({ k in AVAudioSession.sharedInstance().requestRecordPermission { k.resume(returning: $0) } }) else {
            app.toast = "Allow the microphone for Relay in Settings to make calls."
            return false
        }
        if video, !(await AVCaptureDevice.requestAccess(for: .video)) {
            app.toast = "Allow the camera for Relay in Settings to use video."
            return false
        }
        return true
        #endif
    }

    private func prepareSound() {
        let s = AVAudioSession.sharedInstance()
        try? s.setCategory(.playAndRecord, mode: call?.video ?? false ? .videoChat : .voiceChat, options: [.allowBluetooth, .allowBluetoothA2DP])
        try? s.setPreferredIOBufferDuration(0.01)
    }

    private func route() { if call != nil { try? AVAudioSession.sharedInstance().overrideOutputAudioPort(speaker ? .speaker : .none) } }
}

// MARK: the iPhone's own call controls

extension Calls: CXProviderDelegate {
    nonisolated func providerDidReset(_ p: CXProvider) { Task { @MainActor in self.putDown() } }

    nonisolated func provider(_ p: CXProvider, perform a: CXStartCallAction) {
        Task { @MainActor in
            guard let w = self.wanted else { a.fail(); return }
            self.prepareSound()
            if let c = self.call { p.reportCall(with: a.callUUID, updated: self.described(c, nil)) }
            p.reportOutgoingCall(with: a.callUUID, startedConnectingAt: nil)
            a.fulfill()
            self.place(w) {}
        }
    }

    nonisolated func provider(_ p: CXProvider, perform a: CXAnswerCallAction) {
        Task { @MainActor in
            self.prepareSound()
            if await self.pickUp() { a.fulfill() } else { a.fail() }
        }
    }

    nonisolated func provider(_ p: CXProvider, perform a: CXEndCallAction) {
        Task { @MainActor in self.putDown(); a.fulfill() }
    }

    nonisolated func provider(_ p: CXProvider, perform a: CXSetMutedCallAction) {
        Task { @MainActor in self.tell("mute", a.isMuted); a.fulfill() }
    }

    nonisolated func provider(_ p: CXProvider, didActivate s: AVAudioSession) {
        Task { @MainActor in self.route(); self.media.startSound() }
    }

    nonisolated func provider(_ p: CXProvider, didDeactivate s: AVAudioSession) {
        Task { @MainActor in self.media.stopSound() }
    }
}

extension Calls: PKPushRegistryDelegate {
    nonisolated func pushRegistry(_ r: PKPushRegistry, didUpdate c: PKPushCredentials, for t: PKPushType) {
        let hex = c.token.map { String(format: "%02x", $0) }.joined()
        Task { @MainActor in self.token = hex; self.register() }
    }

    /// iOS insists that every one of these rings, so a call that's already
    /// over is reported and ended at once.
    nonisolated func pushRegistry(_ r: PKPushRegistry, didReceiveIncomingPushWith p: PKPushPayload, for t: PKPushType, completion done: @escaping () -> Void) {
        let d = p.dictionaryPayload["call"] as? [String: Any]
        let c = LiveCall(id: d?["id"] as? String ?? UUID().uuidString, chat: d?["chat"] as? String ?? "", incoming: true, video: d?["video"] as? Bool ?? false, phase: "ringing")
        let name = d?["name"] as? String
        dispatchPrecondition(condition: .onQueue(.main))
        MainActor.assumeIsolatedCompat {
            if self.call?.id == c.id { self.provider.reportCall(with: Self.uuid(c.id), updated: self.described(c, name)); done(); return }
            if self.call != nil || self.seen.contains(c.id) || !self.app.paired {
                let id = UUID()
                self.provider.reportNewIncomingCall(with: id, update: self.described(c, name)) { _ in done() }
                self.provider.reportCall(with: id, endedAt: nil, reason: .unanswered)
                return
            }
            self.ring(c, name: name, done: done)
            self.app.start() // hears from the Mac if the caller gives up
        }
    }
}

// MARK: screens

/// Shown while a call is on but you're elsewhere in the app.
struct CallBar: View {
    @ObservedObject private var calls = Calls.shared
    @EnvironmentObject var app: AppModel
    var body: some View {
        if let c = calls.call, !calls.open, c.answered || !c.incoming {
            Button { withAnimation(.easeOut(duration: 0.2)) { calls.open = true } } label: {
                HStack(spacing: 7) { Image(systemName: c.video ? "video.fill" : "phone.fill"); Text(c.chat.isEmpty ? c.title ?? "Group call" : app.name(c.chat)).lineLimit(1); CallTime(c: c) }
                    .font(.footnote.weight(.semibold)).foregroundStyle(Theme.onAccent).padding(.vertical, 9).frame(maxWidth: .infinity).background(Theme.accent)
            }.buttonStyle(.plain).accessibilityHint("Returns to the call")
        }
    }
}

struct CallTime: View {
    let c: LiveCall
    var body: some View {
        switch c.phase {
        case _ where c.waiting ?? false: Text("Waiting for someone to let you in…")
        case "calling": Text("Calling…")
        case "ringing": Text(c.incoming ? (c.video ? "WhatsApp video call" : "WhatsApp voice call") : "Ringing…")
        case "connecting": Text("Connecting…")
        default:
            TimelineView(.periodic(from: Date(timeIntervalSince1970: Double(c.since ?? 0) / 1000), by: 1)) { t in
                Text(Clock.length(max(0, Int(t.date.timeIntervalSince1970 - Double(c.since ?? 0) / 1000)))).monospacedDigit()
            }
        }
    }
}

struct CallScreen: View {
    @ObservedObject private var calls = Calls.shared
    @ObservedObject private var media = Calls.shared.media
    @EnvironmentObject var app: AppModel
    @State private var last: LiveCall?
    @State private var bare = false // controls hidden during video
    @State private var zoom = 1.0
    @GestureState private var pinch = 1.0
    @State private var adding = false
    @State private var picked: [String] = []
    @State private var reacting = false

    private var video: Bool { calls.call?.peerVideo ?? false && media.showing }
    private func party(_ c: LiveCall) -> Bool { calls.call != nil && c.isGroup && c.answered && !(c.people ?? []).isEmpty }

    var body: some View {
        if let c = calls.call ?? last {
            ZStack {
                LinearGradient(colors: [Color(hex: 0x1F3A36), Color(hex: 0x0C1413)], startPoint: .top, endPoint: .bottom).ignoresSafeArea()
                if party(c) { PartyGrid(c: c, media: media).padding(.top, 104).padding(.bottom, 132).onTapGesture { withAnimation { bare.toggle() } } }
                if calls.call != nil && c.peerVideo && !c.isGroup { PictureView(layer: media.screen, whole: c.sharing != nil).ignoresSafeArea().scaleEffect(min(max(zoom * pinch, 1), 5)).gesture(MagnificationGesture().updating($pinch) { v, s, _ in s = v }.onEnded { zoom = min(max(zoom * $0, 1), 5) }).opacity(media.showing ? 1 : 0).onTapGesture { withAnimation { bare.toggle() } } }
                VStack(spacing: 0) {
                    HStack {
                        Button { withAnimation(.easeOut(duration: 0.2)) { calls.open = false } } label: { Image(systemName: "chevron.down").font(.title3.weight(.semibold)).frame(width: 44, height: 44) }.accessibilityLabel("Back to chats").opacity(c.answered || !c.incoming ? 1 : 0)
                        Spacer()
                        if calls.call != nil && c.answered { Button { picked = []; adding = true } label: { Image(systemName: "person.badge.plus").font(.title3.weight(.semibold)).frame(width: 44, height: 44) }.accessibilityLabel("Add people") }
                    }.padding(.horizontal, 10)
                    VStack(spacing: 8) {
                        if !video && !party(c) { Avatar(jid: c.chat, size: 128).padding(.top, 46).padding(.bottom, 12) }
                        Text(c.chat.isEmpty ? c.title ?? "Group call" : app.name(c.chat)).font(video || party(c) ? .headline : .largeTitle.weight(.semibold)).multilineTextAlignment(.center).lineLimit(2)
                        Group { if let e = calls.ending, calls.call == nil { Text(e) } else { CallTime(c: c) } }.font(video || party(c) ? .subheadline : .title3).opacity(0.8)
                        if let n = note(c) { Text(n).font(.footnote.weight(.medium)).multilineTextAlignment(.center).padding(.horizontal, 14).padding(.vertical, 9).background(.white.opacity(0.14), in: RoundedRectangle(cornerRadius: 13)).padding(.top, 10) }
                    }.padding(.horizontal, 30).padding(.top, party(c) ? -40 : 0).shadow(color: .black.opacity(video ? 0.5 : 0), radius: 5)
                    ForEach(calls.call?.asking ?? [], id: \.self) { j in
                        HStack(spacing: 14) { Text("\(app.name(j)) wants to join").font(.subheadline).lineLimit(1); Spacer(); Button("No") { calls.admit(j, false) }; Button("Let in") { calls.admit(j, true) }.fontWeight(.semibold) }.padding(.horizontal, 16).padding(.vertical, 11).background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 14)).padding(.horizontal, 16).padding(.top, 8)
                    }
                    Spacer()
                    if c.camera && media.filming { HStack { Spacer(); PictureView(layer: media.preview).frame(width: 104, height: 139).background(.black).clipShape(RoundedRectangle(cornerRadius: 14)).shadow(radius: 6).onTapGesture { media.flip() }.accessibilityLabel("Your camera. Tap to switch cameras.") }.padding(.trailing, 18).padding(.bottom, 18) }
                    if calls.call != nil { if c.incoming && !c.answered { answering(c) } else { controls(c) } } else if let u = calls.unanswered {
                        HStack(spacing: 14) {
                            round("Voice message", "mic.fill") { calls.leave(u, speak: true) }
                            round("Message", "text.bubble.fill") { calls.leave(u, speak: false) }
                            round("Call again", "phone.fill", color: .green) { calls.leave(nil, speak: false); calls.start(u.chat, video: u.video) }
                            round("Close", "xmark") { calls.leave(nil, speak: false) }
                        }.padding(.bottom, 20)
                    }
                }.padding(.bottom, 26).opacity(bare && video ? 0 : 1)
            }
            .overlay { Cheers(list: calls.cheers) }
            .foregroundStyle(.white).environment(\.colorScheme, .dark)
            .sheet(isPresented: $adding) {
                NavigationStack {
                    PeoplePicker(picked: $picked, limit: 31 - (c.people?.count ?? 1), hide: Set((c.people ?? []).map(\.jid) + [c.chat, app.me])).navigationTitle("Add to the call").navigationBarTitleDisplayMode(.inline)
                        .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { adding = false } }; ToolbarItem(placement: .confirmationAction) { Button("Add") { calls.add(picked); adding = false }.disabled(picked.isEmpty) } }
                }.environmentObject(app)
            }
            .confirmationDialog("React", isPresented: $reacting) { ForEach(Style.shared.prefs.quick.prefix(6), id: \.self) { e in Button(e) { calls.cheer(e) } } }
            .onAppear { last = c; UIApplication.shared.isIdleTimerDisabled = c.video; UIDevice.current.isProximityMonitoringEnabled = !c.video }
            .onDisappear { UIApplication.shared.isIdleTimerDisabled = false; UIDevice.current.isProximityMonitoringEnabled = false }
            .onChange(of: calls.call) { if let n = $0 { last = n; UIDevice.current.isProximityMonitoringEnabled = !n.camera && !n.peerVideo && !(n.isGroup && n.video) } else { bare = false } }
        }
    }

    private func note(_ c: LiveCall) -> String? {
        guard calls.call != nil, c.answered else { return nil }
        if media.lost { return "Reconnecting to your Mac…" }
        if c.quiet { return "No sound from them yet. If you can't hear them, hang up and call back." }
        return c.peerMuted ? "\(app.name(c.chat)) is muted" : nil
    }

    private func controls(_ c: LiveCall) -> some View {
        HStack(spacing: c.isGroup ? 8 : 22) {
            round("Speaker", calls.speaker ? "speaker.wave.3.fill" : "speaker.wave.2.fill", on: calls.speaker, size: c.isGroup ? 54 : 62) { calls.speaker.toggle() }
            if !c.isGroup || c.video { round("Video", c.camera ? "video.fill" : "video.slash.fill", on: c.camera, size: c.isGroup ? 54 : 62) { calls.setCamera(!c.camera) }.disabled(!c.answered).opacity(c.answered ? 1 : 0.4) }
            if c.isGroup && c.answered {
                round("Hand", "hand.raised.fill", on: c.hand ?? false, size: 54) { calls.raiseHand(!(c.hand ?? false)) }
                round("React", "face.smiling", size: 54) { reacting = true }
            }
            round("Mute", c.muted ? "mic.slash.fill" : "mic.fill", on: c.muted, size: c.isGroup ? 54 : 62) { calls.setMuted(!c.muted) }.disabled(c.id.isEmpty)
            round("End", "phone.down.fill", color: .red, size: c.isGroup ? 54 : 62) { calls.hangUp() }
        }
    }

    private func answering(_ c: LiveCall) -> some View {
        HStack {
            round("Decline", "phone.down.fill", color: .red, size: 74) { calls.hangUp() }
            Spacer()
            round("Answer", c.video ? "video.fill" : "phone.fill", color: Color(hex: 0x2EBD59), size: 74) { calls.answer() }
        }.padding(.horizontal, 52)
    }

    private func round(_ t: String, _ icon: String, on: Bool = false, color: Color? = nil, size: CGFloat = 62, act: @escaping () -> Void) -> some View {
        Button { Haptic.tap(.light); act() } label: {
            VStack(spacing: 7) {
                Image(systemName: icon).font(.system(size: size * 0.36, weight: .medium)).foregroundStyle(on ? Color.black : .white).frame(width: size, height: size).background(color ?? (on ? Color.white : .white.opacity(0.18)), in: Circle())
                Text(t).font(.caption)
            }
        }.buttonStyle(.plain).accessibilityAddTraits(on ? .isSelected : [])
    }
}

/// The phone button in a chat.
struct CallMenu: View {
    let jid: String
    var body: some View {
        let group = jid.hasSuffix("@g.us")
        Menu {
            Button { Calls.shared.start(jid, video: false) } label: { Label(group ? "Call everyone in this group" : "Voice call", systemImage: "phone") }
            Button { Calls.shared.start(jid, video: true) } label: { Label(group ? "Video call everyone" : "Video call", systemImage: "video") }
        } label: { Image(systemName: "phone") }.accessibilityLabel("Call")
    }
}
