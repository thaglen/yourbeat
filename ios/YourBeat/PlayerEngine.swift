import AVFoundation
import Combine

/// Plays the original or the 6 stems in sync, with per-stem volume, high-quality
/// time-stretch and pitch shift (AVAudioUnitTimePitch), A-B looping, a click track and count-in.
@MainActor
final class PlayerEngine: ObservableObject {
    @Published private(set) var isPlaying = false
    @Published private(set) var inCountIn = false

    private let engine = AVAudioEngine()
    private let mix = AVAudioMixerNode()
    private let timePitch = AVAudioUnitTimePitch()
    private let countInNode = AVAudioPlayerNode()
    private var players: [AVAudioPlayerNode] = []
    private var files: [AVAudioFile] = []
    private var clickPlayer: AVAudioPlayerNode?
    private var clickFile: AVAudioFile?

    private(set) var length: Int64 = 0
    private var startFrame: Int64 = 0
    private var leadFrames: Int64 = 0
    private var pausedFrame: Int64 = 0
    private var generation = 0
    private var gains: [Float] = []
    private var clickVolume: Float = 0
    private var loop: (a: Int64, b: Int64)? = nil

    init() {
        engine.attach(mix)
        engine.attach(timePitch)
        engine.attach(countInNode)
        engine.connect(mix, to: timePitch, format: floatStereo)
        engine.connect(timePitch, to: engine.mainMixerNode, format: floatStereo)
        engine.connect(countInNode, to: mix, format: floatStereo)
        timePitch.overlap = 8
        NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.handleConfigChange() }
        }
        NotificationCenter.default.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) { [weak self] n in
            let type = (n.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt).flatMap(AVAudioSession.InterruptionType.init)
            if type == .began { Task { @MainActor in self?.pause() } }
        }
    }

    /// How YourBeat treats sound from other apps while it plays.
    enum OtherAudio: String, CaseIterable, Identifiable {
        case silence, duck, mix
        var id: String { rawValue }
        var label: String {
            switch self {
            case .silence: return "Silence other apps"
            case .duck: return "Lower other apps"
            case .mix: return "Play along with other apps"
            }
        }
        static var current: OtherAudio {
            OtherAudio(rawValue: UserDefaults.standard.string(forKey: "otherAudio") ?? "") ?? .silence
        }
    }

    static func activateSession(record: Bool = false) {
        let s = AVAudioSession.sharedInstance()
        if record {
            try? s.setCategory(.playAndRecord, mode: .measurement, options: [.defaultToSpeaker, .allowBluetoothA2DP])
        } else {
            switch OtherAudio.current {
            case .silence: try? s.setCategory(.playback, mode: .default, options: [])          // stops other apps' audio
            case .duck: try? s.setCategory(.playback, mode: .default, options: [.duckOthers])  // turns them down
            case .mix: try? s.setCategory(.playback, mode: .default, options: [.mixWithOthers])
            }
        }
        try? s.setActive(true)
    }

    /// Load audio tracks (the original, or the 6 stems) plus an optional click track.
    func load(trackURLs: [URL], clickURL: URL?, length: Int64, startAt: Int64 = 0) {
        stopNodes()
        for p in players { engine.detach(p) }
        if let c = clickPlayer { engine.detach(c) }
        players = []; files = []; clickPlayer = nil; clickFile = nil
        self.length = length
        for url in trackURLs {
            guard let f = try? AVAudioFile(forReading: url) else { continue }
            let p = AVAudioPlayerNode()
            engine.attach(p)
            engine.connect(p, to: mix, format: f.processingFormat)
            players.append(p); files.append(f)
        }
        if gains.count != players.count { gains = Array(repeating: 1, count: players.count) }
        setClick(url: clickURL)
        pausedFrame = min(max(0, startAt), length)
        applyGains()
    }

    func setClick(url: URL?) {
        let wasPlaying = isPlaying
        let pos = currentFrame
        if wasPlaying { stopNodes() }
        if let c = clickPlayer { engine.detach(c) }
        clickPlayer = nil; clickFile = nil
        if let url, let f = try? AVAudioFile(forReading: url) {
            let p = AVAudioPlayerNode()
            engine.attach(p)
            engine.connect(p, to: mix, format: f.processingFormat)
            clickPlayer = p; clickFile = f
            p.volume = clickVolume
        }
        if wasPlaying { start(from: pos, countIn: nil) }
    }

    func setGains(_ g: [Float]) {
        gains = players.count == 6 ? g : Array(repeating: 1, count: players.count)
        applyGains()
    }
    private func applyGains() {
        for (i, p) in players.enumerated() { p.volume = i < gains.count ? gains[i] : 1 }
    }

    func setClickVolume(_ v: Float) { clickVolume = v; clickPlayer?.volume = v }
    func setTempo(_ t: Double) { timePitch.rate = Float(t) }
    func setSemitones(_ s: Int) { timePitch.pitch = Float(s * 100) }

    func setLoop(_ l: (Int64, Int64)?) {
        let newLoop = l.flatMap { $0.1 > $0.0 ? (a: $0.0, b: $0.1) : nil }
        let same = (loop == nil && newLoop == nil) || (loop != nil && newLoop != nil && loop!.a == newLoop!.a && loop!.b == newLoop!.b)
        if same { return }
        let pos = currentFrame
        loop = newLoop
        if isPlaying {
            var from = pos
            if let lp = loop, from < lp.a || from >= lp.b { from = lp.a }
            start(from: from, countIn: nil)
        }
    }

    var currentFrame: Int64 {
        guard isPlaying, let p = players.first, let nt = p.lastRenderTime, let pt = p.playerTime(forNodeTime: nt) else { return pausedFrame }
        let played = pt.sampleTime - leadFrames
        if played < 0 { return startFrame }
        var f = startFrame + played
        if let lp = loop, startFrame < lp.b {
            let first = lp.b - startFrame
            if played >= first { f = lp.a + (played - first) % (lp.b - lp.a) }
        }
        return min(f, length)
    }

    var countingIn: Bool {
        guard isPlaying, leadFrames > 0, let p = players.first, let nt = p.lastRenderTime, let pt = p.playerTime(forNodeTime: nt) else { return false }
        return pt.sampleTime < leadFrames
    }

    func play(countIn: (beats: Int, bpm: Double, beatsPerBar: Int)?) {
        guard !players.isEmpty, !isPlaying else { return }
        var from = pausedFrame >= length - 1 ? 0 : pausedFrame
        if let lp = loop, from < lp.a || from >= lp.b { from = lp.a }
        start(from: from, countIn: countIn)
    }

    func pause() {
        guard isPlaying else { return }
        pausedFrame = currentFrame
        stopNodes()
    }

    func seek(to frame: Int64) {
        let f = min(max(0, frame), length)
        if isPlaying { start(from: f, countIn: nil) } else { pausedFrame = f }
    }

    // MARK: - scheduling

    private func stopNodes() {
        generation += 1
        for p in players { p.stop() }
        clickPlayer?.stop()
        countInNode.stop()
        isPlaying = false
    }

    private func start(from: Int64, countIn: (beats: Int, bpm: Double, beatsPerBar: Int)?) {
        stopNodes()
        PlayerEngine.activateSession()
        if !engine.isRunning {
            engine.prepare()
            do { try engine.start() } catch { return }
        }
        generation += 1
        let gen = generation
        startFrame = from
        leadFrames = 0

        if let c = countIn, c.beats > 0, c.bpm > 0 {
            let beatLen = Int(60 / c.bpm * kSampleRate)
            leadFrames = Int64(beatLen * c.beats)
            countInNode.scheduleBuffer(ClickTrack.countIn(beats: c.beats, beatLen: beatLen, beatsPerBar: c.beatsPerBar), completionHandler: nil)
        }

        var all: [(AVAudioPlayerNode, AVAudioFile)] = Array(zip(players, files))
        if let cp = clickPlayer, let cf = clickFile { all.append((cp, cf)) }
        for (i, (p, f)) in all.enumerated() {
            if leadFrames > 0, let s = AVAudioPCMBuffer(pcmFormat: f.processingFormat, frameCapacity: AVAudioFrameCount(leadFrames)) {
                s.frameLength = AVAudioFrameCount(leadFrames)
                for ch in 0..<Int(f.processingFormat.channelCount) { memset(s.floatChannelData![ch], 0, Int(leadFrames) * 4) }
                p.scheduleBuffer(s, completionHandler: nil)
            }
            let isRef = i == 0
            if let lp = loop, from < lp.b {
                if from < lp.b, from != lp.a {
                    p.scheduleSegment(f, startingFrame: from, frameCount: AVAudioFrameCount(lp.b - from), at: nil)
                }
                if let buf = readBuffer(f, from: lp.a, count: lp.b - lp.a) {
                    p.scheduleBuffer(buf, at: nil, options: .loops, completionHandler: nil)
                }
            } else {
                let count = max(0, min(length, f.length) - from)
                if count == 0 { continue }
                p.scheduleSegment(f, startingFrame: from, frameCount: AVAudioFrameCount(count), at: nil,
                                  completionCallbackType: .dataPlayedBack) { @Sendable [weak self] _ in
                    // runs on an audio thread, so hop to the main actor
                    guard isRef else { return }
                    Task { @MainActor in
                        guard let self, self.generation == gen else { return }
                        self.pausedFrame = self.length
                        self.stopNodes()
                    }
                }
            }
        }
        let when = AVAudioTime(hostTime: mach_absolute_time() + AVAudioTime.hostTime(forSeconds: 0.08))
        for (p, _) in all { p.play(at: when) }
        if leadFrames > 0 { countInNode.play(at: when) }
        isPlaying = true
    }

    private func readBuffer(_ f: AVAudioFile, from: Int64, count: Int64) -> AVAudioPCMBuffer? {
        let n = AVAudioFrameCount(max(1, min(count, f.length - from)))
        // a separate reader, so we don't move the file the player node is streaming from
        guard let r = try? AVAudioFile(forReading: f.url),
              let buf = AVAudioPCMBuffer(pcmFormat: r.processingFormat, frameCapacity: n) else { return nil }
        r.framePosition = from
        do { try r.read(into: buf, frameCount: n) } catch { return nil }
        return buf
    }

    private func handleConfigChange() {
        // route change (headphones etc.): restart from where we were
        let wasPlaying = isPlaying
        let pos = currentFrame
        stopNodes()
        pausedFrame = pos
        if wasPlaying { start(from: pos, countIn: nil) }
    }
}
