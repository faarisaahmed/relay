import AVFoundation
import SwiftUI
import VideoToolbox

/// Carries a call's sound and picture between the iPhone and the Mac.
@MainActor
final class CallMedia: ObservableObject {
    @Published private(set) var lost = false    // looking for the Mac again
    @Published private(set) var showing = false // their picture is up
    @Published private(set) var filming = false
    @Published private(set) var watching: Set<Int> = [] // whose pictures are up in a group call
    private var screens: [Int: One] = [:]
    private var sweep: Task<Void, Never>?
    final class One { let layer = AVSampleBufferDisplayLayer(); lazy var viewer = PictureDecoder(layer); var last = Date.distantPast; init() { layer.videoGravity = .resizeAspectFill } }
    let screen = AVSampleBufferDisplayLayer()
    let preview = AVCaptureVideoPreviewLayer()
    var muted: Bool { get { sound.muted } set { sound.muted = newValue } }

    let pipe = Pipe()
    let sound = Sound()
    private lazy var film = Film(pipe)
    private lazy var viewer = PictureDecoder(screen)
    private var loop: Task<Void, Never>?

    init() {
        screen.videoGravity = .resizeAspect
        preview.videoGravity = .resizeAspectFill
        sound.heard = { [pipe] in pipe.send(0, $0) }
    }

    func connect(_ id: String, _ api: API) {
        loop?.cancel()
        loop = Task {
            while !Task.isCancelled {
                if let s = await api.callSocket(id) {
                    s.resume()
                    pipe.use(s)
                    while !Task.isCancelled, let m = try? await s.receive() {
                        if lost { lost = false }
                        if case .data(let d) = m, d.count > 0 { take(d) }
                    }
                    pipe.use(nil)
                    s.cancel(with: .goingAway, reason: nil)
                }
                if Task.isCancelled { return }
                lost = true
                try? await Task.sleep(nanoseconds: 500_000_000)
                _ = await api.locate(fresh: true)
            }
        }
    }

    private func take(_ d: Data) {
        switch d[d.startIndex] {
        case 0: sound.play(d.dropFirst())
        case 1 where d.count > 6:
            if viewer.show(d.dropFirst(2), turns: Int(d[d.startIndex + 1])) && !showing { showing = true }
        case 3 where d.count > 7:
            let who = Int(d[d.startIndex + 1]), s = one(who)
            guard s.viewer.show(d.dropFirst(3), turns: Int(d[d.startIndex + 2])) else { return }
            s.last = Date()
            if !watching.contains(who) { watching.insert(who); tidy() }
        case 2: film.wantFull()
        default: break
        }
    }

    private func one(_ n: Int) -> One { if let s = screens[n] { return s }; let s = One(); screens[n] = s; return s }
    func layer(_ n: Int) -> CALayer { one(n).layer }

    /// Someone who switched their camera off just stops sending pictures.
    private func tidy() {
        guard sweep == nil else { return }
        sweep = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                guard let self, !Task.isCancelled else { return }
                let gone = self.watching.filter { self.one($0).last.timeIntervalSinceNow < -4 }
                if !gone.isEmpty { self.watching.subtract(gone) }
            }
        }
    }

    func stop() {
        loop?.cancel()
        loop = nil
        pipe.use(nil)
        sweep?.cancel()
        sweep = nil
        screens.values.forEach { $0.viewer.reset() }
        (screens, watching) = ([:], [])
        sound.stop()
        camera(on: false)
        viewer.reset()
        (lost, showing, muted) = (false, false, false)
    }

    func startSound() { sound.start() }
    func stopSound() { sound.stop() }

    func peerVideo(_ on: Bool) { if !on && showing { showing = false; viewer.reset() } }

    func camera(on: Bool) {
        guard on != filming else { return }
        filming = on
        if on { film.start(preview) } else { film.stop() }
    }

    func flip() { film.flip() }
}

/// Sends without waiting, and drops frames rather than fall behind.
final class Pipe {
    private let lock = NSLock()
    private var socket: URLSessionWebSocketTask?
    private var waiting = 0
    private(set) var sent = 0

    func use(_ s: URLSessionWebSocketTask?) { lock.withLock { socket = s; waiting = 0 } }

    @discardableResult
    func send(_ head: UInt8..., body: Data = Data()) -> Bool { push(Data(head) + body) }
    @discardableResult
    func send(_ kind: UInt8, _ body: Data) -> Bool { push(Data([kind]) + body) }

    private func push(_ d: Data) -> Bool {
        let s: URLSessionWebSocketTask? = lock.withLock {
            guard let s = socket, waiting < 12 else { return nil }
            waiting += 1
            sent += 1
            return s
        }
        guard let s else { return false }
        s.send(.data(d)) { [weak self] _ in self?.lock.withLock { if let self, self.socket === s { self.waiting -= 1 } } }
        return true
    }
}

/// Microphone and speaker. Everything on the wire is 16-bit, 16 kHz, mono.
final class Sound {
    static let wire = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16000, channels: 1, interleaved: true)!
    private static let inside = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16000, channels: 1, interleaved: false)!
    var heard: (Data) -> Void = { _ in }
    var muted = false
    private(set) var played = 0
    private let queue = DispatchQueue(label: "relay.sound", qos: .userInteractive)
    private var engine: AVAudioEngine?
    private var player: AVAudioPlayerNode?
    private var queued = 0
    private var watch: NSObjectProtocol?

    func start() {
        queue.async { [self] in
            guard engine == nil else { return }
            run()
        }
    }

    private func run() {
        #if !PREVIEW
        let e = AVAudioEngine(), p = AVAudioPlayerNode()
        // Removes the other person's voice from what the microphone picks up.
        try? e.inputNode.setVoiceProcessingEnabled(true)
        e.attach(p)
        e.connect(p, to: e.mainMixerNode, format: Self.inside)
        let from = e.inputNode.outputFormat(forBus: 0)
        guard from.sampleRate > 0, let c = Self.converter(from) else { return }
        e.inputNode.installTap(onBus: 0, bufferSize: AVAudioFrameCount(from.sampleRate / 50), format: from) { [weak self] b, _ in
            guard let self, !self.muted, let d = Self.convert(b, c) else { return }
            self.heard(d)
        }
        e.prepare()
        do { try e.start() } catch { return }
        p.play()
        (engine, player, queued) = (e, p, 0)
        // Headphones coming and going change the format underneath.
        watch = NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange, object: e, queue: nil) { [weak self] _ in
            self?.queue.async { guard let self, self.engine === e else { return }; self.halt(); self.run() }
        }
        #endif
    }

    func stop() {
        queue.async { self.halt() }
    }

    private func halt() {
        if let watch { NotificationCenter.default.removeObserver(watch) }
        engine?.inputNode.removeTap(onBus: 0)
        player?.stop()
        engine?.stop()
        (engine, player, watch, queued) = (nil, nil, nil, 0)
    }

    static func converter(_ from: AVAudioFormat) -> AVAudioConverter? {
        let c = AVAudioConverter(from: from, to: wire)
        if from.channelCount > 1 { c?.channelMap = [0] }
        return c
    }

    static func convert(_ b: AVAudioPCMBuffer, _ c: AVAudioConverter) -> Data? {
        let room = AVAudioFrameCount(Double(b.frameLength) * wire.sampleRate / b.format.sampleRate) + 32
        guard let out = AVAudioPCMBuffer(pcmFormat: wire, frameCapacity: room) else { return nil }
        var given = false, error: NSError?
        c.convert(to: out, error: &error) { _, status in
            status.pointee = given ? .noDataNow : .haveData
            defer { given = true }
            return given ? nil : b
        }
        guard error == nil, out.frameLength > 0, let s = out.int16ChannelData else { return nil }
        return Data(bytes: s[0], count: Int(out.frameLength) * 2)
    }

    func play(_ d: Data) {
        queue.async { [self] in
            played += 1
            guard let p = player, queued < 8 else { return } // half a second behind: skip rather than lag
            guard let b = Self.buffer(d) else { return }
            if queued == 0, let quiet = Self.buffer(Data(count: 2 * 1600)) { schedule(quiet, p) } // a cushion against uneven delivery
            schedule(b, p)
        }
    }

    private func schedule(_ b: AVAudioPCMBuffer, _ p: AVAudioPlayerNode) {
        queued += 1
        p.scheduleBuffer(b) { [weak self] in self?.queue.async { if let self, self.player === p { self.queued -= 1 } } }
    }

    static func buffer(_ d: Data) -> AVAudioPCMBuffer? {
        let n = d.count / 2
        guard n > 0, let b = AVAudioPCMBuffer(pcmFormat: inside, frameCapacity: AVAudioFrameCount(n)), let out = b.floatChannelData else { return nil }
        b.frameLength = AVAudioFrameCount(n)
        d.withUnsafeBytes { raw in for i in 0..<n { out[0][i] = Float(Int16(littleEndian: raw.loadUnaligned(fromByteOffset: i * 2, as: Int16.self))) / 32768 } }
        return b
    }
}

/// The camera, compressed as H.264 the way WhatsApp expects it.
final class Film: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate {
    private let pipe: Pipe
    private let queue = DispatchQueue(label: "relay.camera")
    private var session: AVCaptureSession?
    private var back = false
    private var coder: VTCompressionSession?
    private var full = true
    private(set) var made = 0

    init(_ p: Pipe) { pipe = p }

    func start(_ preview: AVCaptureVideoPreviewLayer) {
        #if !PREVIEW
        let s = AVCaptureSession()
        preview.session = s
        queue.async { [self] in
            session = s
            full = true
            s.beginConfiguration()
            s.sessionPreset = .vga640x480
            let out = AVCaptureVideoDataOutput()
            out.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarFullRange]
            out.setSampleBufferDelegate(self, queue: queue)
            if s.canAddOutput(out) { s.addOutput(out) }
            aim()
            s.commitConfiguration()
            s.startRunning()
        }
        #endif
    }

    private func aim() {
        guard let s = session else { return }
        s.inputs.forEach(s.removeInput)
        guard let d = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: back ? .back : .front), let i = try? AVCaptureDeviceInput(device: d), s.canAddInput(i) else { return }
        s.addInput(i)
        if (try? d.lockForConfiguration()) != nil {
            d.activeVideoMinFrameDuration = CMTime(value: 1, timescale: 24)
            d.unlockForConfiguration()
        }
        s.outputs.first?.connection(with: .video)?.videoOrientation = .portrait
    }

    func flip() {
        queue.async { [self] in
            back.toggle()
            session?.beginConfiguration()
            aim()
            session?.commitConfiguration()
            full = true
        }
    }

    func stop() {
        queue.async { [self] in
            session?.stopRunning()
            session = nil
            if let c = coder { VTCompressionSessionInvalidate(c) }
            coder = nil
        }
    }

    func wantFull() { queue.async { self.full = true } }

    func captureOutput(_ o: AVCaptureOutput, didOutput b: CMSampleBuffer, from c: AVCaptureConnection) {
        guard let p = CMSampleBufferGetImageBuffer(b) else { return }
        encode(p, at: CMSampleBufferGetPresentationTimeStamp(b))
    }

    /// Runs on `queue`.
    func encode(_ p: CVPixelBuffer, at t: CMTime) {
        if coder == nil { coder = Self.coder(CVPixelBufferGetWidth(p), CVPixelBufferGetHeight(p)) }
        guard let coder else { return }
        let options = full ? [kVTEncodeFrameOptionKey_ForceKeyFrame: true] as CFDictionary : nil
        full = false
        VTCompressionSessionEncodeFrame(coder, imageBuffer: p, presentationTimeStamp: t, duration: .invalid, frameProperties: options, infoFlagsOut: nil) { [weak self] status, _, b in
            guard let self, status == noErr, let b, let d = H264.stream(b) else { return }
            self.made += 1
            if !self.pipe.send(1, 0, body: d) { self.wantFull() }
        }
    }

    func feed(_ p: CVPixelBuffer, at t: CMTime) { queue.async { self.encode(p, at: t) } }

    private static func coder(_ w: Int, _ h: Int) -> VTCompressionSession? {
        var s: VTCompressionSession?
        VTCompressionSessionCreate(allocator: nil, width: Int32(w), height: Int32(h), codecType: kCMVideoCodecType_H264, encoderSpecification: nil, imageBufferAttributes: nil, compressedDataAllocator: nil, outputCallback: nil, refcon: nil, compressionSessionOut: &s)
        guard let s else { return nil }
        for (k, v) in [kVTCompressionPropertyKey_RealTime: true, kVTCompressionPropertyKey_AllowFrameReordering: false, kVTCompressionPropertyKey_ProfileLevel: kVTProfileLevel_H264_Baseline_AutoLevel,
                       kVTCompressionPropertyKey_AverageBitRate: 700_000, kVTCompressionPropertyKey_ExpectedFrameRate: 24, kVTCompressionPropertyKey_MaxKeyFrameInterval: 96] as [CFString: Any] { VTSessionSetProperty(s, key: k, value: v as CFTypeRef) }
        return s
    }
}

enum H264 {
    /// Apple keeps lengths before each piece and the setup separately; calls
    /// use start codes with the setup in front of every full picture.
    static func stream(_ b: CMSampleBuffer) -> Data? {
        guard let block = CMSampleBufferGetDataBuffer(b), let f = CMSampleBufferGetFormatDescription(b) else { return nil }
        let start = Data([0, 0, 0, 1])
        var out = Data()
        let info = (CMSampleBufferGetSampleAttachmentsArray(b, createIfNecessary: false) as? [[CFString: Any]])?.first
        if !(info?[kCMSampleAttachmentKey_NotSync] as? Bool ?? false) {
            for i in 0..<2 {
                var p: UnsafePointer<UInt8>?, n = 0
                guard CMVideoFormatDescriptionGetH264ParameterSetAtIndex(f, parameterSetIndex: i, parameterSetPointerOut: &p, parameterSetSizeOut: &n, parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil) == noErr, let p else { return nil }
                out += start + Data(bytes: p, count: n)
            }
        }
        var raw = Data(count: CMBlockBufferGetDataLength(block))
        let size = raw.count
        guard raw.withUnsafeMutableBytes({ CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: size, destination: $0.baseAddress!) }) == noErr else { return nil }
        var i = 0
        while i + 4 <= size {
            let n = raw[i..<i + 4].reduce(0) { $0 << 8 | Int($1) }
            guard n > 0, i + 4 + n <= size else { return nil }
            out += start + raw[(i + 4)..<(i + 4 + n)]
            i += 4 + n
        }
        return out
    }

    /// The pieces between start codes.
    static func pieces(_ d: Data) -> [Data] {
        let b = [UInt8](d)
        var marks: [(Int, Int)] = [], i = 0 // where each start code begins, and where its piece does
        while i + 2 < b.count {
            if b[i + 2] > 1 { i += 3 } else if b[i] == 0 && b[i + 1] == 0 && b[i + 2] == 1 { marks.append((i > 0 && b[i - 1] == 0 ? i - 1 : i, i + 3)); i += 3 } else { i += 1 }
        }
        return marks.indices.compactMap { k in
            let end = k + 1 < marks.count ? marks[k + 1].0 : b.count
            return end > marks[k].1 ? Data(b[marks[k].1..<end]) : nil
        }
    }
}

/// Shows H.264 pictures as they arrive.
final class PictureDecoder {
    private weak var layer: AVSampleBufferDisplayLayer?
    private var format: CMVideoFormatDescription?
    private var setup: [Data] = []
    private var turns = 0
    private(set) var shown = 0

    init(_ l: AVSampleBufferDisplayLayer?) { layer = l }

    func reset() {
        (format, setup) = (nil, [])
        layer?.flushAndRemoveImage()
    }

    @discardableResult
    func show(_ d: Data, turns n: Int) -> Bool {
        guard let b = sample(d) else { return false }
        shown += 1
        if n != turns {
            turns = n
            layer?.setAffineTransform(CGAffineTransform(rotationAngle: CGFloat(n) * .pi / 2))
            layer?.superlayer?.setNeedsLayout()
        }
        if layer?.status == .failed { layer?.flush() }
        layer?.enqueue(b)
        return true
    }

    func sample(_ d: Data) -> CMSampleBuffer? {
        var body = Data(), fresh: [Data] = []
        for p in H264.pieces(d) {
            switch p[0] & 31 {
            case 7: fresh = [p]
            case 8: if fresh.count == 1 { fresh.append(p) }
            case 9: break
            default: body += withUnsafeBytes(of: UInt32(p.count).bigEndian) { Data($0) } + p
            }
        }
        if fresh.count == 2, fresh != setup {
            setup = fresh
            format = fresh[0].withUnsafeBytes { a in
                fresh[1].withUnsafeBytes { b in
                    var f: CMVideoFormatDescription?
                    let ps = [a.bindMemory(to: UInt8.self).baseAddress!, b.bindMemory(to: UInt8.self).baseAddress!], ns = [a.count, b.count]
                    CMVideoFormatDescriptionCreateFromH264ParameterSets(allocator: nil, parameterSetCount: 2, parameterSetPointers: ps, parameterSetSizes: ns, nalUnitHeaderLength: 4, formatDescriptionOut: &f)
                    return f
                }
            }
        }
        guard let format, !body.isEmpty else { return nil }
        var block: CMBlockBuffer?, out: CMSampleBuffer?, size = body.count
        guard CMBlockBufferCreateWithMemoryBlock(allocator: nil, memoryBlock: nil, blockLength: size, blockAllocator: nil, customBlockSource: nil, offsetToData: 0, dataLength: size, flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &block) == noErr, let block,
              body.withUnsafeBytes({ CMBlockBufferReplaceDataBytes(with: $0.baseAddress!, blockBuffer: block, offsetIntoDestination: 0, dataLength: size) }) == noErr,
              CMSampleBufferCreateReady(allocator: nil, dataBuffer: block, formatDescription: format, sampleCount: 1, sampleTimingEntryCount: 0, sampleTimingArray: nil, sampleSizeEntryCount: 1, sampleSizeArray: &size, sampleBufferOut: &out) == noErr, let out else { return nil }
        if let a = CMSampleBufferGetSampleAttachmentsArray(out, createIfNecessary: true) as? [NSMutableDictionary] { a.first?[kCMSampleAttachmentKey_DisplayImmediately] = true }
        return out
    }
}

/// Puts a video layer on screen and keeps it the right size, turned or not.
struct PictureView: UIViewRepresentable {
    let layer: CALayer
    var whole = false // a shared screen is shown without cropping
    final class Holder: UIView {
        var content: CALayer? { didSet { oldValue?.removeFromSuperlayer(); if let c = content { layer.addSublayer(c) } } }
        override func layoutSubviews() {
            super.layoutSubviews()
            guard let c = content else { return }
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            let sideways = abs(c.affineTransform().b) > 0.5
            c.bounds = CGRect(origin: .zero, size: sideways ? CGSize(width: bounds.height, height: bounds.width) : bounds.size)
            c.position = CGPoint(x: bounds.midX, y: bounds.midY)
            CATransaction.commit()
        }
    }
    func makeUIView(context: Context) -> Holder { let v = Holder(); v.content = layer; v.clipsToBounds = true; fit(); return v }
    func updateUIView(_ v: Holder, context: Context) { if v.content !== layer { v.content = layer }; fit() }
    private func fit() { if let l = layer as? AVSampleBufferDisplayLayer { let g: AVLayerVideoGravity = whole ? .resizeAspect : .resizeAspectFill; if l.videoGravity != g { l.videoGravity = g } } }
}
