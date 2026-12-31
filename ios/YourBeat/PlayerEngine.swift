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

    /// One track: player → its own speed and pitch effect → its own volume.
    /// The effect holds about a tenth of a second of sound, so the volume has to come after it. With one effect
    /// for the whole mix, a mute was only heard once the sound already inside the effect had played out.
    private final class Track {
        let node = AVAudioPlayerNode()
        let pitch = AVAudioUnitTimePitch()
        let fader = AVAudioMixerNode()

        init(in engine: AVAudioEngine, to mix: AVAudioNode, format: AVAudioFormat, rate: Double, semitones: Int) {
            for n in [node, pitch, fader] as [AVAudioNode] { engine.attach(n) }
            pitch.overlap = 8
            pitch.rate = Float(rate)
            pitch.pitch = Float(semitones * 100)
            engine.connect(node, to: pitch, format: format)
            engine.connect(pitch, to: fader, format: format)
            engine.connect(fader, to: mix, format: floatStereo)
        }
        func remove(from engine: AVAudioEngine) {
            node.stop()
            for n in [node, pitch, fader] as [AVAudioNode] { engine.detach(n) }
        }
        /// Song frames played since the start, or nil if the engine can't say.
        var position: Int64? {
            // asking with a time that holds nothing raises an exception, which would close the app
            guard let nt = node.lastRenderTime, nt.isSampleTimeValid || nt.isHostTimeValid,
                  let pt = node.playerTime(forNodeTime: nt) else { return nil }
            return pt.sampleTime
        }
        /// The last rendered sample of this track and when it was, in host-clock seconds. A new engine needs a moment
        /// before it has rendered anything.
        func clock(waiting sec: Double) -> (sample: Int64, host: Double)? {
            let end = PlayerEngine.nowSec + sec
            while true {
                if let t = node.lastRenderTime, t.isSampleTimeValid, t.isHostTimeValid {
                    return (t.sampleTime, AVAudioTime.seconds(forHostTime: t.hostTime))
                }
                if PlayerEngine.nowSec >= end { return nil }
                usleep(2000)
            }
        }
    }

    private(set) var engine = AVAudioEngine()
    private var mix = AVAudioMixerNode()
    private let offline: Bool
    /// The next start gets a new engine: after a finished song, an audio change or a failed start, the old one can
    /// refuse to play, or run without sound. Opening the song again always helped, because that made a new engine.
    private var wantsNewEngine = false
    private var engineUsed = false
    /// The speed or key changed since this engine started, so its effects may no longer be in step (see lineUpSoon).
    private var mayBeApart = false
    private var tracks: [Track] = []
    private var files: [AVAudioFile] = []
    private var clickTrack: Track?
    private var clickFile: AVAudioFile?
    private var countInTrack: Track?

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
    nonisolated static var nowSec: Double { AVAudioTime.seconds(forHostTime: mach_absolute_time()) }
    private(set) var rate = 1.0
    private(set) var semitones = 0

    /// `offline` renders on request instead of to the speaker, so tests can look at the sound itself.
    init(offline: Bool = false) {
        self.offline = offline
        buildEngine()
        NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange, object: nil, queue: .main) { [weak self] n in
            let from = (n.object as? AVAudioEngine).map(ObjectIdentifier.init)
            Task { @MainActor in
                guard let self, from == ObjectIdentifier(self.engine) else { return }  // game mode's mic has its own engine
                self.handleConfigChange()
            }
        }
        NotificationCenter.default.addObserver(forName: AVAudioSession.mediaServicesWereResetNotification, object: nil, queue: .main) { [weak self] _ in
            // iOS restarted its audio system: every engine made before that is dead
            Task { @MainActor in
                guard let self else { return }
                self.pause()
                self.buildEngine()
            }
        }
        NotificationCenter.default.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) { [weak self] n in
            let type = (n.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt).flatMap(AVAudioSession.InterruptionType.init)
            if type == .began { Task { @MainActor in self?.pause() } }
        }
        setUpRemoteCommands()
    }

    /// A new engine with the same tracks, as if the song had been closed and opened again.
    private func buildEngine() {
        for t in allTracks { t.node.stop() }
        engine.stop()
        engine = AVAudioEngine()
        wantsNewEngine = false
        engineUsed = false
        mayBeApart = false
        if offline { try? engine.enableManualRenderingMode(.offline, format: floatStereo, maximumFrameCount: 4096) }
        mix = AVAudioMixerNode()
        engine.attach(mix)
        engine.connect(mix, to: engine.mainMixerNode, format: floatStereo)
        countInTrack = makeTrack(floatStereo)
        tracks = files.map { makeTrack($0.processingFormat) }
        clickTrack = clickFile.map { makeTrack($0.processingFormat) }
        applyGains()
    }

    private func makeTrack(_ format: AVAudioFormat) -> Track { Track(in: engine, to: mix, format: format, rate: rate, semitones: semitones) }
    private var allTracks: [Track] { tracks + [clickTrack, countInTrack].compactMap { $0 } }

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
        guard !tracks.isEmpty else { MPNowPlayingInfoCenter.default().nowPlayingInfo = nil; return }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = [
            MPMediaItemPropertyTitle: title,
            MPMediaItemPropertyArtist: "YourBeat",
            MPMediaItemPropertyPlaybackDuration: Double(length) / kSampleRate,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: Double(currentFrame) / kSampleRate,
            MPNowPlayingInfoPropertyPlaybackRate: isPlaying ? rate : 0,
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
        // short audio buffers, so a mute or a fader move is heard sooner
        if !record { try? s.setPreferredIOBufferDuration(0.01) }
        try? s.setActive(true)
    }

    /// Load audio tracks (the original, or the 6 stems) plus an optional click track.
    func load(trackURLs: [URL], clickURL: URL?, length: Int64, startAt: Int64 = 0) {
        stopNodes()
        for t in tracks { t.remove(from: engine) }
        tracks = []; files = []
        self.length = length
        for url in trackURLs {
            guard let f = try? AVAudioFile(forReading: url) else { continue }
            tracks.append(makeTrack(f.processingFormat)); files.append(f)
        }
        if gains.count != tracks.count { gains = Array(repeating: 1, count: tracks.count) }
        setClick(url: clickURL)
        pausedFrame = min(max(0, startAt), length)
        applyGains()
    }

    func setClick(url: URL?) {
        let wasPlaying = isPlaying
        let pos = currentFrame
        if wasPlaying { stopNodes(); wantsNewEngine = true }  // so the new click is in step with the rest
        clickTrack?.remove(from: engine)
        clickTrack = nil; clickFile = nil
        if let url, let f = try? AVAudioFile(forReading: url) {
            clickTrack = makeTrack(f.processingFormat); clickFile = f
            clickTrack?.fader.outputVolume = clickVolume
        }
        if wasPlaying { start(from: pos, countIn: nil) }
    }

    func setGains(_ g: [Float]) {
        gains = tracks.count == 6 ? g : Array(repeating: 1, count: tracks.count)
        applyGains()
    }
    private func applyGains() {
        for (i, t) in tracks.enumerated() { t.fader.outputVolume = i < gains.count ? gains[i] : 1 }
        clickTrack?.fader.outputVolume = clickVolume
    }

    func setClickVolume(_ v: Float) { clickVolume = v; clickTrack?.fader.outputVolume = v }
    func setTempo(_ t: Double) {
        if t == rate { return }  // a slider reports the same step many times
        let pos = currentFrame
        rate = t
        waitForRender()
        for x in allTracks { x.pitch.rate = Float(t) }
        lineUpSoon()
        if isPlaying { mark(PlaySegment(hostSec: PlayerEngine.nowSec, startFrame: pos, leadFrames: 0, rate: t, loop: loop, stopped: false)) }
        updateNowPlaying()
    }
    func setSemitones(_ s: Int) {
        if s == semitones { return }
        semitones = s
        waitForRender()
        for x in allTracks { x.pitch.pitch = Float(s * 100) }
        lineUpSoon()
    }

    var positions: [Int64] { tracks.compactMap(\.position) }

    /// How far apart the tracks are, in song frames; nil when it can't be measured.
    var spread: Int64? {
        var best: Int64?
        for _ in 0..<8 {
            // audio can move on while the tracks are asked one by one, so the closest of a few readings counts
            let p = tracks.compactMap(\.position)
            if p.count == tracks.count, let lo = p.min(), let hi = p.max() { best = min(best ?? .max, hi - lo) }
            if let b = best, b <= 8 { break }
            usleep(500)
        }
        return best
    }

    /// Returns just after iOS has rendered a piece of audio, so that a change to all tracks fits in before the next one.
    private func waitForRender() {
        guard isPlaying, !offline, let before = tracks.first?.clock(waiting: 0)?.sample else { return }
        let end = PlayerEngine.nowSec + 0.015
        while PlayerEngine.nowSec < end, tracks.first?.clock(waiting: 0)?.sample == before { usleep(200) }
        usleep(2500)  // the first track is done now; let the others finish the same piece
    }

    /// The tracks get a new speed one after another. If audio is rendered in between, one track is a few milliseconds
    /// ahead from then on, and the effects stay out of step even if the players start again. So once the speed has
    /// settled, check, and carry on with a new engine if needed.
    private var lineUp: Task<Void, Never>?
    private func lineUpSoon() {
        lineUp?.cancel()
        guard !offline, engineUsed else { return }
        mayBeApart = true
        guard isPlaying else { return }
        lineUp = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 300_000_000)
            guard !Task.isCancelled, let self, self.isPlaying, !self.countingIn, let s = self.spread else { return }
            if s <= 8 { self.mayBeApart = false; return }
            self.start(from: self.currentFrame, countIn: nil)
        }
    }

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
        guard let position = tracks.first?.position else { return lastFrame }
        let played = position - leadFrames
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
        guard isPlaying, leadFrames > 0, let position = tracks.first?.position else { return false }
        return position < leadFrames
    }

    /// Song frames that sit inside the speed effect: read from the song already, but not heard yet. At normal speed that
    /// is 93 ms, so whatever is shown or judged in time with the music has to take it into account.
    nonisolated static func held(rate: Double) -> Double { 2048 * (1 + rate) }

    var loopRange: (a: Int64, b: Int64)? { loop }

    /// How much of the count-in is left, as frames of the song. 0 once the song plays.
    var countInLeft: Int64 {
        guard isPlaying, leadFrames > 0, let position = tracks.first?.position else { return 0 }
        return max(0, leadFrames - position)
    }

    func play(countIn: (beats: Int, bpm: Double, beatsPerBar: Int)?) {
        guard !tracks.isEmpty, !isPlaying else { return }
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
            finished()  // skipped to the very end
        } else if isPlaying { start(from: f, countIn: nil) } else { pausedFrame = f }
        updateNowPlaying()
    }

    // MARK: - scheduling

    private func stopNodes() {
        if isPlaying { mark(PlaySegment(hostSec: PlayerEngine.nowSec, startFrame: 0, leadFrames: 0, rate: 0, loop: nil, stopped: true)) }
        generation += 1
        for t in allTracks { t.node.stop() }
        isPlaying = false
    }

    /// Seconds between telling the tracks to start and the start itself, and how much of it was left at the last start.
    private var headStart = 0.08
    private(set) var startMargin = 0.0

    /// Called just before the tracks start; tests use it to stop the engine at the worst moment.
    var beforePlay: ((AVAudioEngine) -> Void)?

    private func start(from requested: Int64, countIn: (beats: Int, bpm: Double, beatsPerBar: Int)?, attempt: Int = 1) {
        // never start at the end: nothing would be scheduled, so it would sit there "playing" silence
        let from = PlayerEngine.startPoint(requested, end: playableEnd)
        stopNodes()
        if !offline { PlayerEngine.activateSession() }
        if wantsNewEngine || mayBeApart || (engineUsed && !engine.isRunning) { buildEngine() }
        if !engine.isRunning {
            engine.prepare()
            engineUsed = true
            do { try engine.start() } catch {
                pausedFrame = from
                // an engine that won't start stays that way, so try once with a new one
                if attempt < 3 { buildEngine(); start(from: from, countIn: countIn, attempt: 3) }
                return
            }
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
            countInTrack?.node.scheduleBuffer(ClickTrack.countIn(beats: c.beats, beatLen: beatLen, beatsPerBar: c.beatsPerBar), completionHandler: nil)
        }

        var all: [(AVAudioPlayerNode, AVAudioFile)] = Array(zip(tracks.map(\.node), files))
        if let ct = clickTrack, let cf = clickFile { all.append((ct.node, cf)) }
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
                        if self.engine.isRunning { self.finished(); return }
                        // Not the end: iOS stopped the engine, which also reports every track as done. A phone call or
                        // an audio change gets its own handling first; if neither came, carry on from here.
                        try? await Task.sleep(nanoseconds: 300_000_000)
                        if self.generation == gen { self.standsStill() }
                    }
                }
            }
        }
        // Every track is told the same sample to start at. With a clock time, each track works out its own sample, and at
        // any speed but 100% two tracks asked a moment apart came out up to 10 ms apart. All effects of an engine that
        // hasn't changed speed count samples in step, so the first track's clock is good for all of them.
        let clock = offline ? nil : tracks.first?.clock(waiting: 0.3)
        let startSample = (clock?.sample ?? 0) + Int64(headStart * rate * kSampleRate)
        let startSec = clock.map { $0.host + headStart } ?? PlayerEngine.nowSec
        let when = clock.map { _ in AVAudioTime(sampleTime: startSample, atRate: kSampleRate) }
        beforePlay?(engine)
        var nodes = all.map(\.0)
        if leadFrames > 0 { nodes += [countInTrack?.node].compactMap { $0 } }
        guard engine.isRunning, nodes.allSatisfy({ YBPlay($0, when) }) else {
            // iOS stopped the engine since the check above: start it again, or stay paused at this spot
            stopNodes()
            pausedFrame = from
            wantsNewEngine = true
            if attempt < 3 { start(from: from, countIn: countIn, attempt: attempt + 1) }
            return
        }
        startMargin = Double(startSample - (tracks.first?.clock(waiting: 0)?.sample ?? 0)) / kSampleRate / rate
        if clock != nil, startMargin < 0.03, headStart < 0.5 {
            // Telling the tracks to start took so long that the last ones were told too late, and they would lag
            // behind the others. Start again with more time.
            headStart *= 2.5
            wantsNewEngine = true
            start(from: from, countIn: countIn, attempt: attempt)
            return
        }
        mark(PlaySegment(hostSec: startSec, startFrame: from, leadFrames: leadFrames,
                         rate: rate, loop: loop.flatMap { from < $0.b ? $0 : nil }, stopped: false))
        isPlaying = true
        updateNowPlaying()
        watch(gen)
    }

    /// Finished: ready to play again from the top.
    private func finished() {
        pausedFrame = 0
        stopNodes()
        wantsNewEngine = true
    }

    /// Makes sure that "playing" means the song is moving. If it stands still, a new engine takes over from the same
    /// spot, which is what closing and reopening the song did. If that doesn't help either, the player stops.
    private var rescues = 0
    private var watcher: Task<Void, Never>?
    private func watch(_ gen: Int) {
        watcher?.cancel()
        guard !offline else { return }
        watcher = Task { [weak self] in
            var last: Int64 = 0
            while true {
                try? await Task.sleep(nanoseconds: 700_000_000)
                guard !Task.isCancelled, let self, self.isPlaying, self.generation == gen else { return }
                _ = self.currentFrame  // remembers the place, also while the screen is locked
                let now = self.tracks.first?.position ?? 0
                if self.loop == nil, now - self.leadFrames > self.playableEnd - self.startFrame + Int64(kSampleRate) {
                    self.finished()  // past the end, and iOS never said so
                    return
                }
                if now > last { last = now; self.rescues = 0; continue }
                self.standsStill()
                return
            }
        }
    }

    func standsStill() {
        guard isPlaying else { return }
        let pos = currentFrame
        if loop == nil, pos >= playableEnd - Int64(kSampleRate / 10) { finished(); return }
        let countIn = countingIn || (leadFrames > 0 && pos == startFrame) ? countInUsed : nil
        stopNodes()
        pausedFrame = pos
        guard rescues < 2 else { rescues = 0; return }
        rescues += 1
        buildEngine()
        start(from: pos, countIn: countIn)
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
        wantsNewEngine = true
        if wasPlaying { start(from: pos, countIn: countIn) }
    }
}
