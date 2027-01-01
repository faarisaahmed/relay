import AVKit
import Photos
import QuickLook
import SwiftUI

/// Full-screen photos and videos, with swiping between them.
struct Viewer: View {
    let items: [Message] // oldest first
    @State var at: String
    @Environment(\.dismiss) var dismiss
    @EnvironmentObject var app: AppModel
    @State private var bars = true
    @State private var drag = CGSize.zero
    @State private var saved = false

    private var m: Message? { items.first { $0.id == at } }

    var body: some View {
        ZStack {
            Color.black.opacity(1 - min(Double(abs(drag.height)) / 500.0, 0.6)).ignoresSafeArea()
            TabView(selection: $at) {
                ForEach(items) { m in
                    Group { if m.kind == "image" { ZoomPhoto(m: m) { bars.toggle() } } else { VideoPage(m: m, showing: at == m.id) } }.tag(m.id)
                }
            }
            .tabViewStyle(.page(indexDisplayMode: .never)).ignoresSafeArea().offset(y: drag.height)
            .simultaneousGesture(DragGesture(minimumDistance: 25).onChanged { if abs($0.translation.height) > abs($0.translation.width) * 1.5 { drag = $0.translation } }
                .onEnded { if abs($0.translation.height) > 120 && drag != .zero { dismiss() } else { withAnimation(.spring()) { drag = .zero } } })
            if bars, let m {
                VStack {
                    HStack {
                        Button { dismiss() } label: { Image(systemName: "xmark").frame(width: 44, height: 44) }.accessibilityLabel("Close")
                        VStack(alignment: .leading) { Text(app.name(m.sender)).font(.subheadline.weight(.semibold)); Text(Clock.full(m.date)).font(.caption).opacity(0.75) }
                        Spacer()
                        Button { save(m) } label: { Image(systemName: saved ? "checkmark" : "arrow.down.to.line").frame(width: 44, height: 44) }.accessibilityLabel("Save to Photos")
                        ShareLink(item: app.files.path(m)) { Image(systemName: "square.and.arrow.up").frame(width: 44, height: 44) }.disabled(!app.files.has(m))
                    }.padding(.horizontal, 8).background(LinearGradient(colors: [.black.opacity(0.6), .clear], startPoint: .top, endPoint: .bottom).ignoresSafeArea())
                    Spacer()
                    if !m.body.isEmpty && m.kind == "image" { Text(app.readable(m.body, m.mentions)).font(.subheadline).padding().frame(maxWidth: .infinity).background(.black.opacity(0.5)) }
                }.foregroundStyle(.white).opacity(drag == .zero ? 1 : 0)
            }
        }
        .statusBarHidden(!bars).onChange(of: at) { _ in saved = false }
    }

    private func save(_ m: Message) {
        Task {
            do {
                let u = try await app.files.file(m, app.api)
                guard await PHPhotoLibrary.requestAuthorization(for: .addOnly) == .authorized else { throw APIError.server("Allow Relay to add photos in Settings.") }
                try await PHPhotoLibrary.shared().performChanges { PHAssetCreationRequest.forAsset().addResource(with: m.kind == "image" ? .photo : .video, fileURL: u, options: nil) }
                saved = true
                UINotificationFeedbackGenerator().notificationOccurred(.success)
            } catch { app.toast = error.localizedDescription }
        }
    }
}

struct ZoomPhoto: View {
    let m: Message
    let tap: () -> Void
    @EnvironmentObject var app: AppModel
    @State private var image: UIImage?
    @State private var error: String?
    var body: some View {
        Group {
            if let i = image ?? app.files.thumb(m.id, m.media?.thumb) { Zoom(image: i, tap: tap).ignoresSafeArea() }
            if let error { Text(error).foregroundStyle(.white).padding() }
        }.task { do { image = try await app.files.image(m, side: 3200, app.api) } catch { self.error = error.localizedDescription } }
    }

    struct Zoom: UIViewRepresentable {
        let image: UIImage
        let tap: () -> Void
        func makeCoordinator() -> Coordinator { Coordinator() }
        func makeUIView(context: Context) -> UIScrollView {
            let s = UIScrollView(), v = context.coordinator.view
            s.delegate = context.coordinator
            s.maximumZoomScale = 5
            s.showsVerticalScrollIndicator = false
            s.showsHorizontalScrollIndicator = false
            s.contentInsetAdjustmentBehavior = .never
            v.contentMode = .scaleAspectFit
            v.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            v.frame = s.bounds
            s.addSubview(v)
            let one = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.one)), two = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.two))
            two.numberOfTapsRequired = 2
            one.require(toFail: two)
            s.addGestureRecognizer(one)
            s.addGestureRecognizer(two)
            return s
        }
        func updateUIView(_ s: UIScrollView, context: Context) { context.coordinator.tap = tap; if context.coordinator.view.image !== image { context.coordinator.view.image = image } }
        final class Coordinator: NSObject, UIScrollViewDelegate {
            let view = UIImageView()
            var tap: () -> Void = {}
            func viewForZooming(in s: UIScrollView) -> UIView? { view }
            @objc func one() { tap() }
            @objc func two(_ g: UITapGestureRecognizer) {
                guard let s = g.view as? UIScrollView else { return }
                if s.zoomScale > 1 { return s.setZoomScale(1, animated: true) }
                let p = g.location(in: view), w = s.bounds.width / 2.5, h = s.bounds.height / 2.5
                s.zoom(to: CGRect(x: p.x - w / 2, y: p.y - h / 2, width: w, height: h), animated: true)
            }
        }
    }
}

struct VideoPage: View {
    let m: Message
    let showing: Bool
    @EnvironmentObject var app: AppModel
    @State private var player: AVPlayer?
    @State private var clip: URL?
    @State private var error: String?
    var body: some View {
        ZStack {
            if let clip { Loop(url: clip, fill: false).ignoresSafeArea() } else if let player { VideoPlayer(player: player) } else {
                if let t = app.files.thumb(m.id, m.media?.thumb) { Image(uiImage: t).resizable().scaledToFit().blur(radius: 8) }
                if let error { Text(error).foregroundStyle(.white).padding() } else { ProgressView().tint(.white).controlSize(.large) }
            }
        }
        .task {
            do {
                let u = try await app.files.file(m, app.api)
                if m.media?.gif ?? false { clip = u; return }
                try? AVAudioSession.sharedInstance().setCategory(.playback)
                let p = AVPlayer(url: u)
                player = p
                if showing { p.play() }
            } catch { self.error = error.localizedDescription }
        }
        .onChange(of: showing) { if $0 { player?.play() } else { player?.pause() } }
        .onDisappear { player?.pause() }
    }
}

/// Documents, using the system's own preview.
struct QuickLook: UIViewControllerRepresentable {
    let url: URL
    let title: String
    func makeCoordinator() -> C { C(self) }
    func makeUIViewController(context: Context) -> UINavigationController {
        let q = QLPreviewController()
        q.dataSource = context.coordinator
        q.navigationItem.leftBarButtonItem = UIBarButtonItem(systemItem: .done, primaryAction: UIAction { _ in q.dismiss(animated: true) })
        return UINavigationController(rootViewController: q)
    }
    func updateUIViewController(_ c: UINavigationController, context: Context) {}
    final class C: NSObject, QLPreviewControllerDataSource {
        let item: Item
        init(_ q: QuickLook) { item = Item(q.url, q.title) }
        func numberOfPreviewItems(in c: QLPreviewController) -> Int { 1 }
        func previewController(_ c: QLPreviewController, previewItemAt i: Int) -> QLPreviewItem { item }
    }
    final class Item: NSObject, QLPreviewItem {
        let previewItemURL: URL?, previewItemTitle: String?
        init(_ u: URL, _ t: String) { previewItemURL = u; previewItemTitle = t }
    }
}

/// A profile photo, or the person's initials while there isn't one.
struct Avatar: View {
    let jid: String
    var size: CGFloat = 50
    var label: String?
    @EnvironmentObject var app: AppModel
    @State private var image: UIImage?

    var body: some View {
        let version = app.chats[jid]?.avatar
        ZStack {
            if let n = Style.shared.prefs.touches[jid]?.photo, let i = Style.shared.photo(n) { Image(uiImage: i).resizable().scaledToFill() } else if let i = image ?? app.files.cachedAvatar(jid, version: version) { Image(uiImage: i).resizable().scaledToFill().transition(.opacity) } else {
                Theme.color(for: jid).opacity(0.2)
                if jid.hasSuffix("@g.us") && letters.isEmpty { Image(systemName: "person.2.fill").font(.system(size: size * 0.36)).foregroundStyle(Theme.color(for: jid)) } else {
                    Text(letters).font(.system(size: size * 0.38, weight: .semibold)).foregroundStyle(Theme.color(for: jid))
                }
            }
        }
        .frame(width: size, height: size).modifier(Tone(kind: Style.shared.look.tone)).clipShape(Plate(kind: Style.shared.look.avatars))
        .task(id: jid + (version ?? "")) {
            image = app.files.cachedAvatar(jid, version: version)
            guard image == nil, jid.contains("@") else { return }
            let i = await app.files.avatar(jid, version: version, full: false, app.api)
            if !Task.isCancelled { withAnimation(.easeOut(duration: 0.2)) { image = i } }
        }
        .accessibilityHidden(true)
    }

    private var letters: String {
        let n = label ?? (jid == app.me ? app.state?.name ?? "You" : app.name(jid))
        let w = n.split(separator: " ").compactMap { $0.first(where: \.isLetter) }
        return w.isEmpty ? (jid.hasSuffix("@g.us") ? "" : "#") : String(w.prefix(1) + (w.count > 1 ? w.suffix(1) : [])).uppercased()
    }
}
