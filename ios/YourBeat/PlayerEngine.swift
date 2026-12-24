import AVFoundation
import Combine
import MediaPlayer
import UIKit

/// Plays the original or the 6 stems in sync, with per-stem volume, high-quality
/// time-stretch and pitch shift (AVAudioUnitTimePitch), A-B looping, a click track and count-in.
@MainActor
final class PlayerEngine: ObservableObject {
    @Published private(set) var isPlaying = false { didSet { if isPlaying != oldValue { playingChanged() } } }
    /// Song name shown on the Lock Screen and in Control Center.
    var title = "YourBeat"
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
    /// Where the song is while paused. Published because screens stop redrawing when nothing plays: without it, going
    /// back to the start (or anywhere else) while paused left the old place on screen until you pressed play.
    @Published private var pausedFrame: Int64 = 0
    /// Last position seen while playing. iOS stops the engine when the audio route or category changes
    /// (starting the mic for game mode does it), and the nodes can't be asked where they were after that.
    private var lastFrame: Int64 = 0
    private var countInUsed: (beats: Int, bpm: Double, beatsPerBar: Int)?
    private var generation = 0
    private var gains: [Float] = []
    private var clickVolume: Float = 0
    private var loop: (a: Int64, b: Int64)? = nil

    /// What played when, in host-clock seconds, so game mode can line the mic up with the song.
    struct PlaySegment {
        let hostSec: Double
        let startFrame: Int64
        let leadFrames: Int64
        let rate: Double
        let loop: (a: Int64, b: Int64)?
        let stopped: Bool
    }
    private(set) var timeline: [PlaySegment] = []
    private func mark(_ seg: PlaySegment) {
        timeline.append(seg)
        if timeline.count > 400 { timeline.removeFirst(timeline.count - 400) }
    }
    static var nowSec: Double { AVAudioTime.seconds(forHostTime: mach_absolute_time()) }
    var rate: Double { Double(timePitch.rate) }
    var semitones: Int { Int((timePitch.pitch / 100).rounded()) }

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
        setUpRemoteCommands()
    }

    // MARK: - Lock Screen, Control Center and screen lock

    /// "Keep screen on while playing" setting (on by default).
    static var keepScreenOn: Bool { UserDefaults.standard.object(forKey: "keepScreenOn") as? Bool ?? true }
    /// Set while a split runs, so the screen stays on for that too.
    static var splitKeepsScreenOn = false { didSet { MainActor.assumeIsolated { PlayerEngine.updateIdleTimer(playing: shared?.isPlaying ?? false) } } }
    /// Set while lyrics are written (and the lyrics model downloads): iOS pauses both when the screen locks.
    static var lyricsKeepsScreenOn = false { didSet { MainActor.assumeIsolated { PlayerEngine.updateIdleTimer(playing: shared?.isPlaying ?? false) } } }
    private static weak var shared: PlayerEngine?
    static var isAnyPlaying: Bool { shared?.isPlaying ?? false }

    static func updateIdleTimer(playing: Bool) {
        UIApplication.shared.isIdleTimerDisabled = splitKeepsScreenOn || lyricsKeepsScreenOn || (playing && keepScreenOn)
    }

    private func playingChanged() {
        PlayerEngine.updateIdleTimer(playing: isPlaying)
        updateNowPlaying()
    }

    func updateNowPlaying() {
        guard !players.isEmpty else { MPNowPlayingInfoCenter.default().nowPlayingInfo = nil; return }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = [
            MPMediaItemPropertyTitle: title,
            MPMediaItemPropertyArtist: "YourBeat",
            MPMediaItemPropertyPlaybackDuration: Double(length) / kSampleRate,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: Double(currentFrame) / kSampleRate,
            MPNowPlayingInfoPropertyPlaybackRate: isPlaying ? Double(timePitch.rate) : 0,
        ]
    }

    private func setUpRemoteCommands() {
        PlayerEngine.shared = self
        let c = MPRemoteCommandCenter.shared()
        // one song screen at a time: drop handlers left by an earlier one
        for cmd in [c.playCommand, c.pauseCommand, c.togglePlayPauseCommand, c.skipBackwardCommand, c.skipForwardCommand, c.changePlaybackPositionCommand] {
            cmd.removeTarget(nil)
        }
        c.playCommand.addTarget { [weak self] _ in
            MainActor.assumeIsolated { self?.play(countIn: nil) }; return .success
        }
        c.pauseCommand.addTarget { [weak self] _ in
            MainActor.assumeIsolated { self?.pause() }; return .success
        }
        c.togglePlayPauseCommand.addTarget { [weak self] _ in
            MainActor.assumeIsolated { guard let self else { return }; if self.isPlaying { self.pause() } else { self.play(countIn: nil) } }
            return .success
        }
        c.skipBackwardCommand.preferredIntervals = [5]
        c.skipForwardCommand.preferredIntervals = [5]
        c.skipBackwardCommand.addTarget { [weak self] _ in
            MainActor.assumeIsolated { guard let self else { return }; self.seek(to: self.currentFrame - Int64(5 * kSampleRate)) }
            return .success
        }
        c.skipForwardCommand.addTarget { [weak self] _ in
            MainActor.assumeIsolated { guard let self else { return }; self.seek(to: self.currentFrame + Int64(5 * kSampleRate)) }
            return .success
        }
        c.changePlaybackPositionCommand.addTarget { [weak self] e in
            guard let e = e as? MPChangePlaybackPositionCommandEvent else { return .commandFailed }
            MainActor.assumeIsolated { self?.seek(to: Int64(e.positionTime * kSampleRate)) }
            return .success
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

    /// Set while game mode listens through the mic, so playback keeps the mic open.
    static var gameListening = false

    static func activateSession(record: Bool = false) {
        let s = AVAudioSession.sharedInstance()
        if gameListening {
            if s.category != .playAndRecord || s.mode != .default {
                try? s.setCategory(.playAndRecord, mode: .default, options: [.defaultToSpeaker, .allowBluetoothA2DP])
            }
        } else if record {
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
    func setTempo(_ t: Double) {
        let pos = currentFrame
        timePitch.rate = Float(t)
        if isPlaying { mark(PlaySegment(hostSec: PlayerEngine.nowSec, startFrame: pos, leadFrames: 0, rate: t, loop: loop, stopped: false)) }
        updateNowPlaying()
    }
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
        guard isPlaying else { return pausedFrame }
        guard let p = players.first, let nt = p.lastRenderTime, let pt = p.playerTime(forNodeTime: nt) else { return lastFrame }
        let played = pt.sampleTime - leadFrames
        if played < 0 { return startFrame }
        var f = startFrame + played
        if let lp = loop, startFrame < lp.b {
            let first = lp.b - startFrame
            if played >= first { f = lp.a + (played - first) % (lp.b - lp.a) }
        }
        lastFrame = min(f, length)
        return lastFrame
    }

    /// Where the sound runs out: a compressed stem can be slightly shorter than the song.
    private var playableEnd: Int64 { min(length, files.first?.length ?? length) }

    /// A finished song starts again from the top.
    nonisolated static func startPoint(_ frame: Int64, end: Int64) -> Int64 { frame >= end - 1 ? 0 : max(0, frame) }

    /// Back to the start if the song has all but finished, so the next play begins at the top.
    func rewindIfNearEnd(seconds: Double = 3) {
        guard !isPlaying, loop == nil, pausedFrame >= playableEnd - Int64(seconds * kSampleRate) else { return }
        pausedFrame = 0
        updateNowPlaying()
    }

    var countingIn: Bool {
        guard isPlaying, leadFrames > 0, let p = players.first, let nt = p.lastRenderTime, let pt = p.playerTime(forNodeTime: nt) else { return false }
        return pt.sampleTime < leadFrames
    }

    func play(countIn: (beats: Int, bpm: Double, beatsPerBar: Int)?) {
        guard !players.isEmpty, !isPlaying else { return }
        var from = PlayerEngine.startPoint(pausedFrame, end: playableEnd)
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
        if isPlaying, f >= playableEnd - 1 {
            // skipped to the very end: that's a finished song
            pausedFrame = 0
            stopNodes()
        } else if isPlaying { start(from: f, countIn: nil) } else { pausedFrame = f }
        updateNowPlaying()
    }

    // MARK: - scheduling

    private func stopNodes() {
        if isPlaying { mark(PlaySegment(hostSec: PlayerEngine.nowSec, startFrame: 0, leadFrames: 0, rate: 0, loop: nil, stopped: true)) }
        generation += 1
        for p in players { p.stop() }
        clickPlayer?.stop()
        countInNode.stop()
        isPlaying = false
    }

    /// Called just before the tracks start; tests use it to stop the engine at the worst moment.
    var beforePlay: ((AVAudioEngine) -> Void)?

    private func start(from requested: Int64, countIn: (beats: Int, bpm: Double, beatsPerBar: Int)?, attempt: Int = 1) {
        // never start at the end: nothing would be scheduled, so it would sit there "playing" silence
        let from = PlayerEngine.startPoint(requested, end: playableEnd)
        stopNodes()
        PlayerEngine.activateSession()
        if !engine.isRunning {
            engine.prepare()
            do { try engine.start() } catch { pausedFrame = from; return }
        }
        generation += 1
        let gen = generation
        startFrame = from
        lastFrame = from
        countInUsed = countIn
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
                        self.pausedFrame = 0  // finished: ready to play again from the top
                        self.stopNodes()
                    }
                }
            }
        }
        let when = AVAudioTime(hostTime: mach_absolute_time() + AVAudioTime.hostTime(forSeconds: 0.08))
        beforePlay?(engine)
        var nodes = all.map(\.0)
        if leadFrames > 0 { nodes.append(countInNode) }
        guard engine.isRunning, nodes.allSatisfy({ YBPlay($0, when) }) else {
            // iOS stopped the engine since the check above: start it again, or stay paused at this spot
            stopNodes()
            pausedFrame = from
            if attempt < 3 { start(from: from, countIn: countIn, attempt: attempt + 1) }
            return
        }
        mark(PlaySegment(hostSec: AVAudioTime.seconds(forHostTime: when.hostTime), startFrame: from, leadFrames: leadFrames,
                         rate: rate, loop: loop.flatMap { from < $0.b ? $0 : nil }, stopped: false))
        isPlaying = true
        updateNowPlaying()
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

    func handleConfigChange() {
        // route change (headphones, or the mic opening for game mode): restart from where we were,
        // with the count-in again if the song itself hadn't started yet
        let wasPlaying = isPlaying
        let pos = currentFrame
        let countIn = leadFrames > 0 && pos == startFrame ? countInUsed : nil
        stopNodes()
        pausedFrame = pos
        if wasPlaying { start(from: pos, countIn: countIn) }
    }
}
