import AVFoundation
import SwiftUI

/// Plays one voice message at a time, wherever you are in the app.
@MainActor
final class Player: NSObject, ObservableObject, AVAudioPlayerDelegate {
    static let shared = Player()
    @Published private(set) var id: String?
    @Published private(set) var playing = false
    @Published private(set) var loading: String?
    @Published private(set) var progress = 0.0
    @Published private(set) var seconds = 0
    @Published var rate: Float = UserDefaults.standard.object(forKey: "rate") as? Float ?? 1 {
        didSet { UserDefaults.standard.set(rate, forKey: "rate"); player?.rate = rate }
    }
    private var player: AVAudioPlayer?
    private var timer: Timer?

    func toggle(_ m: Message, _ app: AppModel) {
        if id == m.id, let p = player {
            if p.isPlaying { p.pause(); playing = false } else { p.play(); p.rate = rate; playing = true }
            return
        }
        stop()
        loading = m.id
        Task {
            defer { loading = nil }
            do {
                let u = try await app.files.file(m, app.api)
                guard loading == m.id else { return }
                try AVAudioSession.sharedInstance().setCategory(.playback, mode: .spokenAudio)
                try AVAudioSession.sharedInstance().setActive(true)
                let p = try AVAudioPlayer(contentsOf: u)
                p.enableRate = true
                p.delegate = self
                p.play()
                p.rate = rate
                (player, id, playing) = (p, m.id, true)
                timer = Timer.scheduledTimer(withTimeInterval: 0.05, repeats: true) { [weak self] _ in MainActor.assumeIsolatedCompat { self?.tick() } }
                if !m.mine && m.kind == "voice" && !Style.shared.prefs.hideRead { app.run { try await $0.act("played", ["chat": .s(m.chat), "id": .s(m.id)]) } }
            } catch { app.toast = error.localizedDescription }
        }
    }

    func seek(_ m: Message, _ f: Double) {
        guard id == m.id, let p = player else { return }
        p.currentTime = p.duration * min(max(f, 0), 0.99)
        tick()
    }

    private func tick() {
        guard let p = player, p.duration > 0 else { return }
        progress = p.currentTime / p.duration
        seconds = Int(p.currentTime)
    }

    func stop() {
        timer?.invalidate()
        player?.stop()
        (player, id, playing, progress, seconds) = (nil, nil, false, 0, 0)
    }

    nonisolated func audioPlayerDidFinishPlaying(_ p: AVAudioPlayer, successfully ok: Bool) {
        Task { @MainActor in
            stop()
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        }
    }
}

struct VoiceView: View {
    let m: Message
    @EnvironmentObject var app: AppModel
    @ObservedObject private var player = Player.shared
    @ObservedObject private var words = Transcripts.shared

    @Environment(\.ink) var ink
    private var tint: Color { ink?.accent ?? Theme.accent }
    var body: some View {
        let on = player.id == m.id, f = on ? player.progress : 0
        VStack(alignment: .leading, spacing: 5) {
        HStack(spacing: 10) {
            Button { player.toggle(m, app) } label: {
                Group {
                    if player.loading == m.id || app.uploads[m.id] != nil { ProgressView().tint((ink?.onAccent ?? Theme.onAccent)) } else { Image(systemName: on && player.playing ? "pause.fill" : "play.fill").foregroundStyle((ink?.onAccent ?? Theme.onAccent)) }
                }.frame(width: 40, height: 40).background(tint, in: Circle())
            }.buttonStyle(.plain).accessibilityLabel(on && player.playing ? "Pause" : "Play voice message")
            VStack(alignment: .leading, spacing: 3) {
                Wave(bars: m.media?.wave.map(Array.init) ?? [], progress: f).frame(height: 26)
                    .contentShape(Rectangle())
                    .gesture(DragGesture(minimumDistance: 0).onChanged { g in player.seek(m, g.location.x / 168) })
                HStack {
                    Text(Clock.length(on ? player.seconds : m.media?.duration ?? 0)).font(.caption2.monospacedDigit()).foregroundStyle((ink?.faint ?? Theme.faint))
                    if m.kind == "voice", words.text[m.id] == nil, m.seq > 0 { Button { words.make(m, app) } label: { if words.busy == m.id { ProgressView().controlSize(.mini) } else { Image(systemName: "text.quote").font(.caption) } }.buttonStyle(.borderless).foregroundStyle(tint).accessibilityLabel("Show as text") }
                    Spacer()
                    Meta(m: m)
                }
            }.frame(width: 168)
            if on {
                Button { player.rate = player.rate == 1 ? 1.5 : player.rate == 1.5 ? 2 : 1 } label: {
                    Text(player.rate == 1.5 ? "1.5×" : "\(Int(player.rate))×").font(.caption.weight(.bold)).frame(width: 36, height: 26).background(Color.primary.opacity(0.09), in: Capsule())
                }.buttonStyle(.plain).accessibilityLabel("Playback speed")
            }
        }.padding(.vertical, 2)
        if let t = words.text[m.id] { Text(t).font(.subheadline).textSelection(.enabled).frame(maxWidth: 250, alignment: .leading) }
        }
    }
}

struct Wave: View {
    @Environment(\.ink) var ink
    let bars: [UInt8]
    let progress: Double
    var body: some View {
        Canvas { g, s in
            let b = bars.isEmpty ? [UInt8](repeating: 25, count: 42) : stride(from: 0, to: bars.count, by: max(1, bars.count / 42)).map { bars[$0] }
            let step = s.width / CGFloat(b.count)
            for (i, v) in b.enumerated() {
                let h = max(3, s.height * CGFloat(v) / 100)
                let r = CGRect(x: CGFloat(i) * step, y: (s.height - h) / 2, width: max(1.5, step * 0.56), height: h)
                g.fill(Path(roundedRect: r, cornerRadius: 1.5), with: .color(Double(i) / Double(b.count) < progress ? ink?.accent ?? Theme.accent : (ink?.faint ?? Theme.faint).opacity(0.55)))
            }
        }
    }
}

@MainActor
final class Recorder: ObservableObject {
    @Published private(set) var active = false
    @Published private(set) var seconds = 0
    @Published private(set) var levels: [UInt8] = []
    private var rec: AVAudioRecorder?
    private var timer: Timer?

    func start(to url: URL) async -> String? {
        let ok = await withCheckedContinuation { k in AVAudioSession.sharedInstance().requestRecordPermission { k.resume(returning: $0) } }
        guard ok else { return "Allow the microphone for Relay in Settings to record voice messages." }
        Player.shared.stop()
        do {
            try AVAudioSession.sharedInstance().setCategory(.playAndRecord, mode: .default, options: [.defaultToSpeaker, .allowBluetooth])
            try AVAudioSession.sharedInstance().setActive(true)
            let r = try AVAudioRecorder(url: url, settings: [AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 48000, AVNumberOfChannelsKey: 1, AVEncoderBitRateKey: 64000])
            r.isMeteringEnabled = true
            guard r.record() else { return "Couldn't start recording." }
            (rec, active, seconds, levels) = (r, true, 0, [])
            Haptic.tap(.medium)
            timer = Timer.scheduledTimer(withTimeInterval: 0.08, repeats: true) { [weak self] _ in
                MainActor.assumeIsolatedCompat {
                    guard let self, let r = self.rec else { return }
                    r.updateMeters()
                    self.levels.append(UInt8(max(4, min(100, (r.averagePower(forChannel: 0) + 50) * 2))))
                    if self.levels.count > 40 { self.levels.removeFirst() }
                    self.seconds = Int(r.currentTime)
                }
            }
            return nil
        } catch { return error.localizedDescription }
    }

    /// Returns the recording's length, or nil if it was too short to keep.
    func finish() -> Int? {
        let t = rec?.currentTime ?? 0
        timer?.invalidate()
        rec?.stop()
        (rec, active) = (nil, false)
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        return t > 0.6 ? max(1, Int(t.rounded())) : nil
    }
}

extension MainActor {
    /// For timers on the main run loop, which the compiler can't see are on
    /// the main actor.
    static func assumeIsolatedCompat(_ f: @MainActor () -> Void) {
        dispatchPrecondition(condition: .onQueue(.main))
        withoutActuallyEscaping(f) { unsafeBitCast($0, to: (() -> Void).self)() }
    }
}
