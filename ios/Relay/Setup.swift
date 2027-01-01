import AVFoundation
import SwiftUI

/// First launch: scan the code shown on the Mac.
struct PairView: View {
    @EnvironmentObject var app: AppModel
    @State private var link = ""
    @State private var busy = false
    @State private var error: String?
    @State private var scanning = false
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                Image(systemName: "laptopcomputer.and.iphone").font(.system(size: 50)).foregroundStyle(Theme.accent).padding(.top, 50)
                Text("Connect to your Mac").font(.largeTitle.weight(.bold))
                Text("Relay shows the WhatsApp chats your Mac is linked to. On the Mac, run **./relay.sh setup**, then scan the second code on that page.").foregroundStyle(Theme.faint)
                Button { scanning = true } label: { Label("Scan pairing code", systemImage: "qrcode.viewfinder").font(.headline).frame(maxWidth: .infinity).padding(.vertical, 6) }.buttonStyle(.borderedProminent).foregroundStyle(Theme.onAccent)
                Text("Or paste the pairing link").font(.footnote).foregroundStyle(Theme.faint)
                HStack { TextField("relay://pair…", text: $link).textInputAutocapitalization(.never).autocorrectionDisabled().textFieldStyle(.roundedBorder); Button("Connect") { pair(link) }.disabled(link.isEmpty || busy) }
                if busy { HStack { ProgressView(); Text("Connecting…") } }
                if let error { Text(error).foregroundStyle(.red) }
            }.padding(24)
        }
        .background(Theme.canvas.ignoresSafeArea()).tint(Theme.accent)
        .sheet(isPresented: $scanning) { NavigationStack { Scanner { s in scanning = false; pair(s) }.ignoresSafeArea().navigationTitle("Scan the code on your Mac").navigationBarTitleDisplayMode(.inline).toolbar { Button("Cancel") { scanning = false } } } }
    }
    private func pair(_ s: String) {
        guard let p = Pairing(link: s) else { error = "That isn't a Relay pairing code. Scan the second code on the setup page."; return }
        busy = true
        error = nil
        Task { do { try await app.pair(p) } catch { self.error = error.localizedDescription + " For setup, connect the phone to the same Wi-Fi and allow local network access." }; busy = false }
    }
}

struct Scanner: UIViewControllerRepresentable {
    let found: (String) -> Void
    func makeUIViewController(context: Context) -> VC { VC(found) }
    func updateUIViewController(_ c: VC, context: Context) {}
    final class VC: UIViewController, AVCaptureMetadataOutputObjectsDelegate {
        private let session = AVCaptureSession(), found: (String) -> Void
        private var layer: AVCaptureVideoPreviewLayer?
        private var done = false
        init(_ f: @escaping (String) -> Void) { found = f; super.init(nibName: nil, bundle: nil) }
        required init?(coder: NSCoder) { fatalError() }
        override func viewDidLoad() {
            super.viewDidLoad()
            view.backgroundColor = .black
            AVCaptureDevice.requestAccess(for: .video) { ok in DispatchQueue.main.async { ok ? self.begin() : self.explain() } }
        }
        private func explain() {
            let l = UILabel(frame: view.bounds.insetBy(dx: 30, dy: 100))
            l.text = "Allow the camera for Relay in Settings, or paste the pairing link instead."
            l.textColor = .white; l.numberOfLines = 0; l.textAlignment = .center
            view.addSubview(l)
        }
        private func begin() {
            guard let d = AVCaptureDevice.default(for: .video), let i = try? AVCaptureDeviceInput(device: d), session.canAddInput(i) else { return explain() }
            session.addInput(i)
            let o = AVCaptureMetadataOutput()
            session.addOutput(o)
            o.setMetadataObjectsDelegate(self, queue: .main)
            o.metadataObjectTypes = [.qr]
            let l = AVCaptureVideoPreviewLayer(session: session)
            l.videoGravity = .resizeAspectFill
            l.frame = view.bounds
            view.layer.addSublayer(l)
            layer = l
            DispatchQueue.global(qos: .userInitiated).async { self.session.startRunning() }
        }
        override func viewDidLayoutSubviews() { super.viewDidLayoutSubviews(); layer?.frame = view.bounds }
        override func viewWillDisappear(_ a: Bool) { super.viewWillDisappear(a); session.stopRunning() }
        func metadataOutput(_ o: AVCaptureMetadataOutput, didOutput m: [AVMetadataObject], from c: AVCaptureConnection) {
            guard !done, let s = (m.first as? AVMetadataMachineReadableCodeObject)?.stringValue else { return }
            done = true
            UINotificationFeedbackGenerator().notificationOccurred(.success)
            found(s)
        }
    }
}

/// Links WhatsApp to the Mac with a typed code, straight from this phone.
struct LinkView: View {
    @EnvironmentObject var app: AppModel
    @State private var phone = ""
    @State private var code: String?
    @State private var busy = false
    @State private var error: String?
    var body: some View {
        Form {
            Section { Text("Your Mac isn't linked to WhatsApp yet. Scan the first code on the Mac's setup page from WhatsApp, or link with your number here.").foregroundStyle(Theme.faint); if let d = app.state?.detail, !d.isEmpty { Text(d) } }
            Section("Link with your number") {
                TextField("Number with country code", text: $phone).keyboardType(.phonePad)
                Button { get() } label: { HStack { Text("Get a code"); if busy { Spacer(); ProgressView() } } }.disabled(phone.filter(\.isNumber).count < 7 || busy)
                if let error { Text(error).foregroundStyle(.red) }
            }
            if let c = code {
                Section("Your code") {
                    Text(c).font(.system(.largeTitle, design: .monospaced).weight(.bold)).textSelection(.enabled).frame(maxWidth: .infinity)
                    Button("Copy") { UIPasteboard.general.string = c.replacingOccurrences(of: "-", with: "") }
                    Text("In WhatsApp, go to Settings › Linked Devices › Link a Device › Link with phone number instead, and enter this code.").font(.footnote).foregroundStyle(Theme.faint)
                }
            }
        }.navigationTitle("Link WhatsApp")
    }
    private func get() {
        busy = true
        error = nil
        Task { do { let r: [String: String] = try await app.api?.post("link", ["phone": phone]) ?? [:]; code = r["code"] } catch { self.error = error.localizedDescription }; busy = false }
    }
}

struct SettingsView: View {
    @EnvironmentObject var app: AppModel
    @State private var size: Int64 = 0
    @State private var ask: String?
    var body: some View {
        Form { Group {
            Section { NavigationLink { ProfileView() } label: { HStack(spacing: 14) { Avatar(jid: app.me, size: 58); VStack(alignment: .leading) { Text(app.state?.name ?? "WhatsApp").font(.title3.weight(.semibold)); Text(app.me.isEmpty ? "Not linked" : AppModel.phone(String(app.me.prefix { $0 != "@" }))).foregroundStyle(Theme.faint) } } }.disabled(app.me.isEmpty) }
            Section("Customize") {
                NavigationLink { FeelsView() } label: { LabeledContent { Text(Style.shared.look.name) } label: { Label("Styles", systemImage: "sparkles").tile() } }
                NavigationLink { LookView() } label: { Label("Look and themes", systemImage: "paintbrush").tile() }
                NavigationLink { FontView() } label: { LabeledContent { Text(Fonts.title(Style.shared.look.font)) } label: { Label("Font", systemImage: "textformat").tile() } }
                NavigationLink { MenuSettings() } label: { Label("Bottom menu", systemImage: "dock.rectangle").tile() }
                NavigationLink { WidgetSettings() } label: { Label("Widgets", systemImage: "square.grid.2x2").tile() }
                NavigationLink { NicknamesView() } label: { Label("Nicknames", systemImage: "person.text.rectangle").tile() }
                NavigationLink { ListSettings() } label: { Label("Chat list", systemImage: "list.bullet").tile() }
                NavigationLink { ChattingSettings() } label: { Label("Chatting and gestures", systemImage: "hand.tap").tile() }
                NavigationLink { PrivacySettings() } label: { Label("Privacy", systemImage: "lock").tile() }
            }
            Section("Connection") {
                NavigationLink { MacView() } label: { LabeledContent("Your Mac", value: app.connection == .online ? "Connected" : app.connection == .connecting ? "Connecting…" : "Can't reach it") }
                NavigationLink("Scheduled messages") { LaterView() }
                LabeledContent("WhatsApp", value: ["connected": "Connected", "connecting": "Connecting…", "unlinked": "Not linked", "banned": "Restricted", "outdated": "Update needed"][app.state?.wa ?? ""] ?? "Unknown")
                if let d = app.state?.detail, !d.isEmpty { Text(d).font(.footnote).foregroundStyle(Theme.faint) }
                if !app.isLinked { NavigationLink("Link WhatsApp") { LinkView() } }
                Text("Open WhatsApp on your phone now and then. WhatsApp signs linked devices out when the main phone hasn't been used for a while, 30 days according to its help pages.").font(.footnote).foregroundStyle(Theme.faint)
            }
            Section("Notifications") {
                if app.state?.push ?? false { Button("Open notification settings") { if let u = URL(string: UIApplication.openNotificationSettingsURLString) { UIApplication.shared.open(u) } } } else { Text("Alerts only show while Relay is open. To get them all the time, add a push key on the Mac (see the README).").font(.footnote).foregroundStyle(Theme.faint) }
            }
            Section("Storage") {
                LabeledContent("Saved photos and files", value: fileSize(size))
                Button("Clear saved files") { app.files.clear(); size = 0 }
            }
            Section {
                Button("Disconnect from this Mac", role: .destructive) { ask = "pair" }
                if app.isLinked && app.state?.demo != true { Button("Unlink WhatsApp", role: .destructive) { ask = "link" } }
            } footer: { Text("Relay \(Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "") · Bridge \(app.state?.version ?? "–")").font(.footnote) }
        }.listRowBackground(Theme.theirs) }.themed()
        .header(Style.shared.prefs.label(2)).task { let f = app.files; size = await Task.detached { f.size() }.value }
        .confirmationDialog("", isPresented: Binding(get: { ask != nil }, set: { if !$0 { ask = nil } }), presenting: ask) { a in
            if a == "pair" { Button("Disconnect", role: .destructive) { app.unpair() } } else { Button("Unlink WhatsApp", role: .destructive) { app.run { try await $0.act("unlink", [:]) } } }
        } message: { a in Text(a == "pair" ? "This removes your chats from this phone. They stay on the Mac." : "This signs the Mac out of WhatsApp and erases its copy of your chats.") }
    }
}
