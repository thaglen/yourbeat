import AVFoundation
import Accelerate
import SwiftUI

// MARK: - Game mode
//
// You pick an instrument. YourBeat mutes that part and listens through the mic while you play it.
// Afterwards it compares what the mic heard with the separated stem for that instrument:
//  - timing: note and hit onsets in your playing against onsets in the stem;
//  - notes (pitched instruments): the pitch classes you played (chroma) against the stem's;
//  - drums: which drum you hit (see DrumHero.swift, which also has the falling-notes screen).
// Onsets that only match the backing track (mic bleed from the speaker) are ignored.

struct GameError: LocalizedError {
    let text: String
    static func msg(_ t: String) -> GameError { GameError(text: t) }
    var errorDescription: String? { text }
}

/// How you did in one part of the song (a marker section, or an equal slice when there are no markers).
struct PartScore: Identifiable, Hashable {
    var id: Int
    var name: String
    var from: Int64          // song frames
    var to: Int64
    var timing: Double       // 0...1
    var notes: Double?       // 0...1, nil when too little was heard; for drums, how often it was the right drum
    var hits: Int
    var expected: Int
    var streak: Int          // longest run of hits in a row inside this part
    var isDrums = false
    var overall: Double { isDrums ? timing * (0.6 + 0.4 * (notes ?? 0)) : notes.map { 0.6 * timing + 0.4 * $0 } ?? timing }
}

struct GameResult: Identifiable {
    let id = UUID()
    let stem: Stem
    let score: Int
    let timing: Int
    let notes: Int?          // for drums, how often it was the right drum
    let hits: Int
    let expected: Int
    let extras: Int
    let offsetMs: Int?       // average: positive means late
    let sections: [Double]   // 0...1 per eighth of the take
    let seconds: Double
    // detail
    var longestStreak = 0    // most notes hit in a row
    var perfect = 0          // within 50 ms
    var good = 0             // within 100 ms
    var ok = 0               // within 150 ms
    var early = 0            // hits more than 25 ms early
    var onTime = 0
    var late = 0             // hits more than 25 ms late
    var parts: [PartScore] = []
    /// What the score is kept under: the instrument, or an easier level of it.
    var label: String { get { levelName ?? stem.name } set { levelName = newValue } }
    var levelName: String?
    /// Drums only: how you did on each kind of drum.
    var drums: [DrumScore] = []
    /// Drums only: a delay of the whole take that was taken out of the score, as from a Bluetooth speaker.
    var delayMs: Int?
    // filled in after scoring: new records and a line about the take
    var records: [GameRecord] = []
    var quip = ""
    var missed: Int { max(0, expected - hits) }
    var grade: String {
        switch score {
        case 90...: return "Outstanding"
        case 75..<90: return "Great"
        case 60..<75: return "Good"
        case 40..<60: return "Getting there"
        default: return "Keep practicing"
        }
    }
}

/// Records the mic on its own audio engine. Buffers carry host times, which line up with the player's.
final class MicCapture {
    private let engine = AVAudioEngine()
    private let lock = NSLock()
    private var samples: [Float] = []
    private var firstHost: Double?
    private var levelValue: Float = 0
    private(set) var sampleRate: Double = 48_000

    var level: Float { lock.lock(); defer { lock.unlock() }; return levelValue }

    /// The last few seconds, and the host time they end at.
    func recent(_ seconds: Double) -> (samples: [Float], end: Double)? {
        lock.lock(); defer { lock.unlock() }
        guard let firstHost, !samples.isEmpty else { return nil }
        return (Array(samples.suffix(Int(seconds * sampleRate))), firstHost + Double(samples.count) / sampleRate)
    }

    func start() throws {
        let input = engine.inputNode
        let fmt = input.outputFormat(forBus: 0)
        guard fmt.channelCount > 0, fmt.sampleRate > 0 else { throw GameError.msg("No microphone is available") }
        sampleRate = fmt.sampleRate
        samples.reserveCapacity(Int(sampleRate * 60))
        input.installTap(onBus: 0, bufferSize: 2048, format: fmt) { [weak self] buf, time in
            guard let self, let ch = buf.floatChannelData?[0] else { return }
            let n = Int(buf.frameLength)
            var peak: Float = 0
            vDSP_maxmgv(ch, 1, &peak, vDSP_Length(n))
            self.lock.lock()
            if self.firstHost == nil, time.isHostTimeValid { self.firstHost = AVAudioTime.seconds(forHostTime: time.hostTime) }
            self.samples.append(contentsOf: UnsafeBufferPointer(start: ch, count: n))
            self.levelValue = max(peak, self.levelValue * 0.8)
            self.lock.unlock()
        }
        engine.prepare()
        try engine.start()
    }

    func stop() -> (samples: [Float], firstHost: Double?, rate: Double) {
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        lock.lock(); defer { lock.unlock() }
        let out = (samples, firstHost, sampleRate)
        samples = []
        return out
    }
}

@MainActor
final class GameController: ObservableObject {
    enum State: Equatable { case idle, preparing, listening, scoring }
    @Published var state = State.idle
    @Published var level: Float = 0
    @Published var result: GameResult?
    @Published var problem: String?
    /// Drums only: the notes hit and missed so far.
    @Published private(set) var judge: DrumJudge?

    private var mic: MicCapture?
    private var timer: Timer?
    private var stem = Stem.guitar
    private var savedGains: [Float] = []
    private var songId = ""
    private var markers: [Marker] = []
    private var songTakes: [GameTake] = []
    private var allTakes: [GameTake] = []
    private var bestScore: Int?
    private var startedAt = 0.0
    private weak var player: PlayerEngine?
    private var drums: (chart: DrumChart, level: HeroLevel)?
    private var live: LiveDrums?
    private var liveBusy = false
    private var fromKit = false
    private var padHits: [DrumHit] = []   // in host time

    func start(stem: Stem, song: Song, allTakes: [GameTake], player: PlayerEngine, countIn: (beats: Int, bpm: Double, beatsPerBar: Int)?,
               level: HeroLevel = .full) async {
        guard state == .idle else { return }
        problem = nil
        judge = nil; live = nil; drums = nil; padHits = []
        state = .preparing
        defer { if state == .preparing { state = .idle } }
        // a kit plugged in over USB says exactly what was hit, so the mic isn't needed
        if stem == .drums { MidiDrums.shared.start() }
        fromKit = stem == .drums && MidiDrums.shared.isConnected
        if !fromKit {
            let ok = await AVAudioApplication.requestRecordPermission()
            guard ok else { problem = "Allow microphone access in Settings › YourBeat to use game mode."; return }
        }
        if stem == .drums {
            let id = song.id, length = song.length
            do { drums = (try await Task.detached(priority: .userInitiated) { try DrumChart.find(id, length: length) }.value, level) }
            catch { problem = "YourBeat couldn't read the drum part: \(error.localizedDescription)"; return }
        }
        self.stem = stem
        self.player = player
        songId = song.id
        markers = song.markers
        songTakes = song.takes ?? []
        self.allTakes = allTakes
        bestScore = song.bestScores?[stem == .drums ? level.scoreName : stem.name]
        player.pause()
        if fromKit {
            MidiDrums.shared.onHit = { [weak self] h in self?.padHit(h) }
        } else {
            PlayerEngine.gameListening = true
            PlayerEngine.activateSession()
            let m = MicCapture()
            do { try m.start() } catch {
                PlayerEngine.gameListening = false
                PlayerEngine.activateSession()
                problem = "Couldn't start the microphone: \(error.localizedDescription)"
                return
            }
            mic = m
        }
        // mute the part you're playing
        savedGains = song.state.gains
        var g = savedGains
        g[stem.rawValue] = 0
        player.setGains(g)
        startedAt = PlayerEngine.nowSec
        state = .listening
        player.play(countIn: countIn)
        if let drums {
            var j = DrumJudge(moments: drums.chart.moments(drums.level), from: player.currentFrame)
            j.rate = player.rate
            judge = j
            if !fromKit { live = LiveDrums() }
        }
        timer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                if let mic = self.mic {
                    self.level = mic.level
                    self.listenLive(mic)
                } else {
                    self.level *= 0.6
                    if let p = self.player, p.isPlaying, !p.countingIn { self.judge?.advance(to: p.currentFrame) }
                }
                // the round ends when playback stops (end of song, or pause)
                if self.state == .listening, !(self.player?.isPlaying ?? false), PlayerEngine.nowSec - self.startedAt > 1 { self.finish() }
            }
        }
    }

    /// A take in progress, for screenshots.
    func showDemo(_ notes: [DrumMoment], at frame: Int64) {
        let from = max(0, frame - Int64(6 * kSampleRate))
        var j = DrumJudge(moments: notes, from: from)
        for m in notes where m.frame >= from && m.frame <= frame {
            j.advance(to: m.frame)
            for g in m.groups { j.hear(g, at: m.frame + 700) }
        }
        j.advance(to: frame)
        judge = j
    }

    /// A pad of the plugged-in kit was hit.
    private func padHit(_ h: MidiDrums.Hit) {
        guard state == .listening, let drum = MidiDrums.shared.drum(for: h.note) else { return }
        padHits.append(DrumHit(time: h.host, drum: drum))
        level = max(level, Float(h.velocity) / 190)
        guard let player, player.isPlaying, !player.countingIn else { return }
        let at = player.currentFrame
        judge?.advance(to: at)
        let f = at - Int64((PlayerEngine.nowSec - h.host + latency) * kSampleRate * player.rate)
        if let lp = player.loopRange, at >= lp.a, f < lp.a { return }
        judge?.hear(drum.group, at: f)
    }

    /// Finds your newest drum hits and marks the notes they belong to.
    private func listenLive(_ mic: MicCapture) {
        guard let live, let player, player.isPlaying, !player.countingIn, state == .listening else { return }
        judge?.advance(to: player.currentFrame)
        guard !liveBusy, let sound = mic.recent(4) else { return }
        liveBusy = true
        let micRate = mic.sampleRate
        Task.detached(priority: .userInitiated) {
            let found = live.hits(in: sound.samples, rate: micRate, end: sound.end)
            await MainActor.run {
                self.liveBusy = false
                guard self.state == .listening, self.live === live, player.isPlaying else { return }
                let now = PlayerEngine.nowSec, at = player.currentFrame, latency = self.latency
                for h in found {
                    let f = at - Int64((now - h.host + latency) * kSampleRate * player.rate)
                    if let lp = player.loopRange, at >= lp.a, f < lp.a { continue }  // from before the loop started over
                    self.judge?.hear(h.group, at: f)
                }
            }
        }
    }

    /// How long after the song is scheduled your playing along with it reaches the mic, or the app from a plugged-in kit.
    private var latency: Double {
        let rate = player?.rate ?? 1
        return (fromKit ? 0 : AVAudioSession.sharedInstance().inputLatency) + AVAudioSession.sharedInstance().outputLatency
            + PlayerEngine.held(rate: rate) / rate / kSampleRate + Double(UserDefaults.standard.integer(forKey: "soundDelayMs")) / 1000
    }

    func finish() {
        guard state == .listening, mic != nil || fromKit else { return }
        timer?.invalidate(); timer = nil
        let latency = self.latency
        let endSec = PlayerEngine.nowSec
        player?.pause()
        player?.rewindIfNearEnd()
        let rec = mic?.stop() ?? (samples: [], firstHost: nil, rate: 48_000)
        mic = nil
        MidiDrums.shared.onHit = nil
        if !fromKit {
            PlayerEngine.gameListening = false
            PlayerEngine.activateSession()
        }
        player?.setGains(savedGains)
        state = .scoring
        let timeline = player?.timeline.filter { $0.hostSec >= startedAt - 0.5 } ?? []
        let drums = self.drums, first = startedAt
        let pads = fromKit ? padHits.map { DrumHit(time: $0.time - first, drum: $0.drum) } : nil
        let stem = self.stem, id = songId, semis = (player?.semitones ?? 0), markers = self.markers
        Task.detached(priority: .userInitiated) {
            let r: Result<GameResult, Error>
            if let drums, let pads {
                r = pads.isEmpty ? .failure(GameError.msg("No hits came from your kit. Check the cable, then hit a pad under Drum Hero settings."))
                    : DrumScorer.score(songId: id, chart: drums.chart, level: drums.level, hits: pads, first: first, seconds: endSec - first,
                                       endHost: endSec, timeline: timeline, latency: latency, markers: markers)
            } else if let drums {
                r = DrumScorer.score(songId: id, chart: drums.chart, level: drums.level, mic: rec.samples, micRate: rec.rate,
                                     micFirstHost: rec.firstHost, endHost: endSec, timeline: timeline, latency: latency, markers: markers)
            } else {
                r = GameScorer.score(stem: stem, songId: id, mic: rec.samples, micRate: rec.rate, micFirstHost: rec.firstHost,
                                     endHost: endSec, timeline: timeline, latency: latency, semitones: semis, markers: markers)
            }
            await MainActor.run {
                self.state = .idle
                switch r {
                case .success(var res):
                    res.records = GameFeedback.records(for: res, songTakes: self.songTakes, allTakes: self.allTakes, bestScore: self.bestScore)
                    res.quip = GameFeedback.quip(for: res)
                    self.result = res
                case .failure(let e): self.problem = e.localizedDescription
                }
            }
        }
    }
}

// MARK: - scoring

enum GameScorer {
    static let N = 2048, hop = 512

    struct Features {
        var flux: [Float] = []
        var chroma: [[Float]] = []
        var rms: [Float] = []
        /// The loudness added up over all pitches, which a rumble or a hum changes less than `rms`.
        var body: [Float] = []
        var hopSec: Double = 0
    }

    /// A stretch of the song that played without a jump: song frames [from, to) started at mic time `micStart`.
    struct Piece { let from: Int64; let to: Int64; let micStart: Double; let rate: Double }

    /// Which song frames played when, in mic seconds (your playing reaches the mic `latency` after the song is scheduled).
    static func pieces(songId: String, first: Double, micEnd: Double, endHost: Double, timeline: [PlayerEngine.PlaySegment],
                       latency: Double) -> [Piece] {
        var pieces: [Piece] = []
        for (k, seg) in timeline.enumerated() where !seg.stopped {
            let segEnd = min(k + 1 < timeline.count ? timeline[k + 1].hostSec : endHost, micEnd + latency)
            let fps = kSampleRate * seg.rate
            var t = seg.hostSec + Double(seg.leadFrames) / fps
            var from = seg.startFrame
            while t < segEnd {
                var to: Int64
                if let lp = seg.loop { to = lp.b } else { to = songLength(songId) }
                if to <= from { break }
                let dur = Double(to - from) / fps
                if t + dur > segEnd { to = from + Int64((segEnd - t) * fps) }
                if to > from { pieces.append(Piece(from: from, to: to, micStart: t - first + latency, rate: seg.rate)) }
                t += dur
                guard let lp = seg.loop else { break }
                from = lp.a
            }
        }
        return pieces.filter { $0.to - $0.from > Int64(kSampleRate / 2) }
    }

    static func score(stem: Stem, songId: String, mic: [Float], micRate: Double, micFirstHost: Double?, endHost: Double,
                      timeline: [PlayerEngine.PlaySegment], latency: Double, semitones: Int,
                      markers: [Marker] = []) -> Result<GameResult, Error> {
        guard let first = micFirstHost, mic.count > Int(micRate * 2) else {
            return .failure(GameError.msg("The take was too short to score. Play for at least a few seconds."))
        }
        let pieces = Self.pieces(songId: songId, first: first, micEnd: first + Double(mic.count) / micRate, endHost: endHost,
                            timeline: timeline, latency: latency)
        guard !pieces.isEmpty, let lo = pieces.map(\.from).min(), let hi = pieces.map(\.to).max() else {
            return .failure(GameError.msg("Nothing played during the take."))
        }
        do {
            // 2. features of the target stem, the backing (other stems) and the mic
            let target = try readMono([Paths.stem(songId, stem.rawValue)], from: lo, count: hi - lo)
            let others = (0..<6).filter { $0 != stem.rawValue }.map { Paths.stem(songId, $0) }
            let backingAudio = try readMono(others, from: lo, count: hi - lo)
            let fT = features(target, rate: kSampleRate)
            let fB = features(backingAudio, rate: kSampleRate)
            let fM = features(mic, rate: micRate)

            let refOn = onsets(fT, minRel: 0.08)
            let backOn = onsets(fB, minRel: 0.08)
            guard audible(fM) else {
                return .failure(GameError.msg("YourBeat couldn't hear you play. Move the phone closer to your instrument and try again."))
            }
            let micOn = onsets(fM, minRel: 0.12).filter { getsLouder(fM, at: $0) }

            // map song onsets into mic time through each piece (keeping the song frame of each)
            func toMic(_ songOnsets: [Double]) -> [(mic: Double, frame: Int64)] {
                var out: [(mic: Double, frame: Int64)] = []
                for p in pieces {
                    let a = Double(p.from - lo) / kSampleRate, b = Double(p.to - lo) / kSampleRate
                    for t in songOnsets where t >= a && t < b { out.append((p.micStart + (t - a) / p.rate, lo + Int64(t * kSampleRate))) }
                }
                return out.sorted { $0.mic < $1.mic }
            }
            let expectedPairs = toMic(refOn)
            let expected = expectedPairs.map { $0.mic }
            let expectedFrames = expectedPairs.map { $0.frame }
            let backing = toMic(backOn).map { $0.mic }
            guard !expected.isEmpty else {
                return .failure(GameError.msg("The \(stem.name.lowercased()) part is silent in this stretch of the song. Pick another instrument or another part of the song."))
            }

            // 3. timing: match each expected onset with the nearest unused mic onset
            var used = [Bool](repeating: false, count: micOn.count)
            var quality = [Double](repeating: 0, count: expected.count)
            var offsets: [Double] = []
            var j0 = 0
            for (i, e) in expected.enumerated() {
                while j0 < micOn.count && micOn[j0] < e - 0.2 { j0 += 1 }
                var best = -1, bestD = 1.0
                var j = j0
                while j < micOn.count && micOn[j] <= e + 0.2 {
                    let d = abs(micOn[j] - e)
                    if !used[j] && d < bestD { bestD = d; best = j }
                    j += 1
                }
                guard best >= 0, bestD <= 0.15 else { continue }
                used[best] = true
                quality[i] = bestD <= 0.05 ? 1 : bestD <= 0.1 ? 0.7 : 0.4
                offsets.append(micOn[best] - e)
            }
            let hits = quality.filter { $0 > 0 }.count
            // extra notes: mic onsets that match neither your part nor the backing (bleed)
            var extras = 0
            for (j, m) in micOn.enumerated() where !used[j] {
                if !backing.contains(where: { abs($0 - m) < 0.08 }) { extras += 1 }
            }
            let timingRaw = quality.reduce(0, +) / Double(expected.count)
            let penalty = min(0.2, Double(extras) / Double(max(expected.count, 1)) * 0.2)
            let timing = max(0, timingRaw - penalty)

            // 4. notes: compare pitch classes where the stem is playing (not for drums)
            var notes: Double? = nil
            var simsAt: [(frame: Int64, sim: Double)] = []
            if stem != .drums {
                var sims: [Double] = []
                let rmsMax = fT.rms.max() ?? 0
                for f in stride(from: 0, to: fM.chroma.count, by: 4) {
                    let tm = Double(f) * fM.hopSec
                    guard let p = pieces.first(where: { tm >= $0.micStart && tm < $0.micStart + Double($0.to - $0.from) / kSampleRate / $0.rate }) else { continue }
                    let songSec = Double(p.from - lo) / kSampleRate + (tm - p.micStart) * p.rate
                    let k = Int(songSec / fT.hopSec)
                    guard k >= 0, k < fT.chroma.count, fT.rms[k] > rmsMax * 0.1 else { continue }
                    let ref = rotate(fT.chroma[k], by: semitones)
                    let sim = Double(cosine(ref, fM.chroma[f]))
                    sims.append(sim)
                    simsAt.append((lo + Int64(songSec * kSampleRate), sim))
                }
                if sims.count >= 10 {
                    let mean = sims.reduce(0, +) / Double(sims.count)
                    notes = min(1, max(0, (mean - 0.35) / 0.5))
                }
            }

            // 5. sections: timing per eighth of the take
            let span = (expected.last! - expected.first!) + 0.001
            var secSum = [Double](repeating: 0, count: 8), secN = [Double](repeating: 0, count: 8)
            for (i, e) in expected.enumerated() {
                let s = min(7, Int((e - expected.first!) / span * 8))
                secSum[s] += quality[i]; secN[s] += 1
            }
            let sections = (0..<8).map { secN[$0] > 0 ? secSum[$0] / secN[$0] : -1 }

            // 6. detail: streaks, hit quality, early or late, and a score for each part of the song
            var longest = 0, run = 0
            for q in quality { if q > 0 { run += 1; longest = max(longest, run) } else { run = 0 } }
            let perfect = quality.filter { $0 == 1 }.count
            let good = quality.filter { $0 == 0.7 }.count
            let ok = quality.filter { $0 == 0.4 }.count
            let early = offsets.filter { $0 < -0.025 }.count
            let late = offsets.filter { $0 > 0.025 }.count
            let bounds = partBounds(lo: expectedFrames.min() ?? lo, hi: (expectedFrames.max() ?? hi) + 1, markers: markers)
            var parts: [PartScore] = bounds.enumerated().map { k, b in
                PartScore(id: k, name: b.name, from: b.from, to: b.to, timing: 0, notes: nil, hits: 0, expected: 0, streak: 0)
            }
            func partIndex(_ f: Int64) -> Int? { parts.lastIndex { f >= $0.from }.flatMap { f < parts[$0].to ? $0 : nil } }
            var partQ = [Double](repeating: 0, count: parts.count)
            var partRun = [Int](repeating: 0, count: parts.count)
            for (i, f) in expectedFrames.enumerated() {
                guard let k = partIndex(f) else { continue }
                parts[k].expected += 1
                partQ[k] += quality[i]
                if quality[i] > 0 { parts[k].hits += 1; partRun[k] += 1; parts[k].streak = max(parts[k].streak, partRun[k]) } else { partRun[k] = 0 }
            }
            var partSim = [Double](repeating: 0, count: parts.count), partSimN = [Int](repeating: 0, count: parts.count)
            for x in simsAt { if let k = partIndex(x.frame) { partSim[k] += x.sim; partSimN[k] += 1 } }
            for k in parts.indices {
                parts[k].timing = parts[k].expected > 0 ? partQ[k] / Double(parts[k].expected) : 0
                if notes != nil, partSimN[k] >= 4 { parts[k].notes = min(1, max(0, (partSim[k] / Double(partSimN[k]) - 0.35) / 0.5)) }
            }
            parts = parts.filter { $0.expected > 0 }

            let total = notes.map { 0.6 * timing + 0.4 * $0 } ?? timing
            let avgOff = offsets.isEmpty ? nil : Int((offsets.reduce(0, +) / Double(offsets.count) * 1000).rounded())
            var res = GameResult(stem: stem, score: Int((total * 100).rounded()), timing: Int((timing * 100).rounded()),
                                 notes: notes.map { Int(($0 * 100).rounded()) }, hits: hits, expected: expected.count,
                                 extras: extras, offsetMs: avgOff, sections: sections, seconds: Double(mic.count) / micRate)
            res.longestStreak = longest
            res.perfect = perfect; res.good = good; res.ok = ok
            res.early = early; res.late = late; res.onTime = offsets.count - early - late
            res.parts = parts
            return .success(res)
        } catch {
            return .failure(error)
        }
    }

    /// Parts of the song to score separately: your markers if the take covers two or more of them,
    /// otherwise equal slices of about 15 seconds (2 to 8 of them).
    static func partBounds(lo: Int64, hi: Int64, markers: [Marker]) -> [(name: String, from: Int64, to: Int64)] {
        let ms = markers.sorted { $0.frame < $1.frame }
        let inside = ms.filter { $0.frame > lo && $0.frame < hi }
        if !inside.isEmpty || ms.contains(where: { $0.frame <= lo }) {
            var out: [(name: String, from: Int64, to: Int64)] = []
            let before = ms.last { $0.frame <= lo }
            if inside.first.map({ $0.frame - lo > Int64(kSampleRate) }) ?? true {
                out.append((before?.label ?? "Intro", lo, inside.first?.frame ?? hi))
            }
            for (k, m) in inside.enumerated() { out.append((m.label, m.frame, k + 1 < inside.count ? inside[k + 1].frame : hi)) }
            if out.count >= 2 {
                // the same section name twice (Chorus, Chorus) gets a number
                var seen: [String: Int] = [:]
                let total = Dictionary(grouping: out, by: { $0.name }).mapValues(\.count)
                return out.map { p in
                    guard (total[p.name] ?? 0) > 1 else { return p }
                    seen[p.name, default: 0] += 1
                    return ("\(p.name) \(seen[p.name]!)", p.from, p.to)
                }
            }
        }
        let secs = Double(hi - lo) / kSampleRate
        let n = min(8, max(2, Int((secs / 15).rounded())))
        let step = (hi - lo) / Int64(n)
        return (0..<n).map { k in
            let a = lo + Int64(k) * step, b = k == n - 1 ? hi : lo + Int64(k + 1) * step
            return ("\(formatTime(Double(a) / kSampleRate))–\(formatTime(Double(b) / kSampleRate))", a, b)
        }
    }

    static func songLength(_ id: String) -> Int64 {
        (try? AVAudioFile(forReading: Paths.stem(id, 0)).length) ?? 0
    }

    /// Mono mix of the given files over [from, from + count).
    static func readMono(_ urls: [URL], from: Int64, count: Int64) throws -> [Float] {
        var out = [Float](repeating: 0, count: Int(count))
        for url in urls {
            let f = try AVAudioFile(forReading: url)
            f.framePosition = from
            let chunk: AVAudioFrameCount = 262_144
            guard let buf = AVAudioPCMBuffer(pcmFormat: f.processingFormat, frameCapacity: chunk) else { continue }
            var pos = 0
            while pos < Int(count) && f.framePosition < f.length {
                let left = AVAudioFrameCount(min(Int64(Int(count) - pos), f.length - f.framePosition))
                try f.read(into: buf, frameCount: min(chunk, left))
                let n = Int(buf.frameLength)
                if n == 0 { break }
                let L = buf.floatChannelData![0]
                let R = buf.floatChannelData![f.processingFormat.channelCount > 1 ? 1 : 0]
                for i in 0..<n { out[pos + i] += (L[i] + R[i]) * 0.5 }
                pos += n
            }
        }
        return out
    }

    /// Spectral flux, 12-bin chroma and loudness per frame (2048-sample window, 512 hop).
    static func features(_ x: [Float], rate: Double) -> Features {
        var F = Features()
        F.hopSec = Double(hop) / rate
        guard x.count > N, let dft = vDSP.DFT(count: N, direction: .forward, transformType: .complexReal, ofType: Float.self) else { return F }
        let window = vDSP.window(ofType: Float.self, usingSequence: .hanningDenormalized, count: N, isHalfWindow: false)
        let half = N / 2
        // pitch class of each bin, 40 Hz to 4 kHz
        var pc = [Int](repeating: -1, count: half)
        for k in 1..<half {
            let fr = Double(k) * rate / Double(N)
            if fr >= 40 && fr <= 4000 { pc[k] = ((Int((12 * log2(fr / 440)).rounded()) + 9) % 12 + 12) % 12 }
        }
        var re = [Float](repeating: 0, count: half), im = [Float](repeating: 0, count: half)
        var oRe = [Float](repeating: 0, count: half), oIm = [Float](repeating: 0, count: half)
        var frame = [Float](repeating: 0, count: N)
        var prev = [Float](repeating: 0, count: half)
        let frames = (x.count - N) / hop + 1
        F.flux.reserveCapacity(frames); F.chroma.reserveCapacity(frames); F.rms.reserveCapacity(frames); F.body.reserveCapacity(frames)
        for f in 0..<frames {
            let o = f * hop
            x.withUnsafeBufferPointer { xp in
                vDSP.multiply(UnsafeBufferPointer(rebasing: xp[o..<(o + N)]), window, result: &frame)
            }
            var sq: Float = 0
            vDSP_svesq(frame, 1, &sq, vDSP_Length(N))
            for i in 0..<half { re[i] = frame[2 * i]; im[i] = frame[2 * i + 1] }
            dft.transform(inputReal: re, inputImaginary: im, outputReal: &oRe, outputImaginary: &oIm)
            var flux: Float = 0, body: Float = 0
            var ch = [Float](repeating: 0, count: 12)
            for k in 1..<half {
                let m = (oRe[k] * oRe[k] + oIm[k] * oIm[k]).squareRoot()
                let lm = log1p(m)
                flux += max(0, lm - prev[k])
                prev[k] = lm
                body += m
                if pc[k] >= 0 { ch[pc[k]] += m * m }
            }
            F.flux.append(flux)
            F.body.append(body)
            F.chroma.append(ch)
            F.rms.append((sq / Float(N)).squareRoot())
        }
        return F
    }

    /// Whether a recording has playing in it, not only the steady noise of a quiet room.
    static func audible(_ f: Features) -> Bool {
        guard !f.body.isEmpty else { return false }
        let body = f.body.sorted(), rms = f.rms.sorted()
        let high = body.count * 95 / 100
        return rms[high] > 0.001 && body[high] > 1.4 * body[body.count / 10]
    }

    /// A played note makes the sound louder, which the ripples in background noise don't.
    static func getsLouder(_ f: Features, at time: Double) -> Bool {
        let i = min(f.body.count - 1, Int(time / f.hopSec))
        guard i > 0 else { return false }
        let before = f.body[max(0, i - 8)..<i].min() ?? .infinity
        let after = f.body[i...min(f.body.count - 1, i + 6)].max() ?? 0
        return after > 1.15 * before
    }

    /// Onset times in seconds: peaks of the flux above a local average.
    static func onsets(_ F: Features, minRel: Float) -> [Double] {
        let x = F.flux
        guard x.count > 10, let mx = x.max(), mx > 0 else { return [] }
        let mean = x.reduce(0, +) / Float(x.count)
        let sd = (x.map { ($0 - mean) * ($0 - mean) }.reduce(0, +) / Float(x.count)).squareRoot()
        let w = max(3, Int(0.15 / F.hopSec))
        let minGap = Int(0.06 / F.hopSec)
        // running sum for the local average
        var cs = [Float](repeating: 0, count: x.count + 1)
        for i in 0..<x.count { cs[i + 1] = cs[i] + x[i] }
        var out: [Double] = []
        var last = -minGap - 1
        for i in 1..<(x.count - 1) {
            guard x[i] >= x[i - 1], x[i] > x[i + 1] else { continue }
            let a = max(0, i - w), b = min(x.count, i + w + 1)
            let local = (cs[b] - cs[a]) / Float(b - a)
            guard x[i] > local + 0.5 * sd, x[i] > minRel * mx, i - last > minGap else { continue }
            out.append((Double(i) + Double(N) / Double(hop) / 2) * F.hopSec)  // centre of the window
            last = i
        }
        return out
    }

    static func rotate(_ c: [Float], by s: Int) -> [Float] {
        let k = ((s % 12) + 12) % 12
        return (0..<12).map { c[(($0 - k) % 12 + 12) % 12] }
    }

    static func cosine(_ a: [Float], _ b: [Float]) -> Float {
        let d = vDSP.dot(a, b)
        let n = (vDSP.sumOfSquares(a) * vDSP.sumOfSquares(b)).squareRoot()
        return n > 0 ? d / n : 0
    }
}

// MARK: - views

struct GameCard: View {
    let song: Song
    @ObservedObject var player: PlayerEngine
    @EnvironmentObject var library: Library
    @StateObject private var game = GameController()
    @AppStorage("gameStem") private var stemRaw = Stem.guitar.rawValue
    @AppStorage("soundDelayMs") private var offsetMs = 0
    @State private var hero = false
    var onResult: (GameResult) -> Void
    /// Loop a part of the song to practise it: (from, to) in song frames.
    var onPractice: (Int64, Int64) -> Void = { _, _ in }

    private var stem: Stem { Stem(rawValue: stemRaw) ?? .guitar }

    var body: some View {
        Card(title: "Game mode") {
            Text("Play your part along with the song. YourBeat mutes it, listens through the mic and scores your timing and \(stem == .drums ? "which drums you hit" : "notes").")
                .font(.footnote).foregroundStyle(.secondary)
            Picker("Instrument", selection: $stemRaw) {
                ForEach([Stem.guitar, .drums, .bass, .vocals, .piano]) { Text($0.name).tag($0.rawValue) }
            }
            .pickerStyle(.segmented)
            .disabled(game.state != .idle)
            if let best = song.bestScores?[stem.name] {
                let streak = Scores.streak(song.takes ?? [], stem: stem.name)
                let combo = (song.takes ?? []).filter { $0.stem == stem.name }.compactMap(\.streak).max() ?? 0
                Text("Your best on \(stem.name.lowercased()): \(best)" + (combo > 0 ? " · \(combo) in a row" : "") + (streak > 1 ? " · \(streak)-day streak 🔥" : ""))
                    .font(.subheadline.bold())
            }
            switch game.state {
            case .idle:
                if stem == .drums {
                    Button { hero = true } label: {
                        Label("Open Drum Hero", systemImage: "arrow.down.to.line").frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent).controlSize(.large)
                    Text("Notes for each drum fall towards a line and show you what to hit, and when.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Button {
                    let c = song.state.countIn > 0 ? (beats: song.state.countIn, bpm: song.bpm ?? 100, beatsPerBar: song.beatsPerBar) : nil
                    let all = library.songs.flatMap { $0.takes ?? [] }
                    Task { await game.start(stem: stem, song: song, allTakes: all, player: player, countIn: c) }
                } label: {
                    Label(stem == .drums ? "Start a take without the notes" : "Start a take", systemImage: "gamecontroller.fill").frame(maxWidth: .infinity)
                }
                .modifier(TakeButtonStyle(prominent: stem != .drums))
                Text("Starts from the current position, with the A-B loop if it's on. Pause or reach the end to get your score. For the fairest score, use wired headphones so the mic mostly hears you.")
                    .font(.caption).foregroundStyle(.secondary)
            case .preparing:
                HStack { ProgressView(); Text("Getting ready…") }
            case .listening:
                HStack {
                    Image(systemName: "mic.fill").foregroundStyle(.red)
                    GeometryReader { g in
                        ZStack(alignment: .leading) {
                            RoundedRectangle(cornerRadius: 4).fill(Color.gray.opacity(0.25))
                            RoundedRectangle(cornerRadius: 4).fill(Color.green).frame(width: g.size.width * CGFloat(min(1, game.level * 1.5)))
                        }
                    }.frame(height: 10)
                }
                Button { game.finish() } label: {
                    Label("Stop and score", systemImage: "stop.fill").frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent).tint(.red).controlSize(.large)
            case .scoring:
                HStack { ProgressView(); Text("Scoring your take…") }
            }
            if let p = game.problem { Text(p).font(.footnote).foregroundStyle(.red) }
        }
        // while Drum Hero is open, it shows the result itself
        .sheet(item: Binding(get: { hero ? nil : game.result }, set: { if !hero { game.result = $0 } })) { r in
            GameResultView(result: r, offsetMs: $offsetMs) { a, b in
                onPractice(a, b)
            }
            .onDisappear { onResult(r) }
        }
        .fullScreenCover(isPresented: $hero) {
            DrumHeroView(song: song, player: player, game: game, allTakes: library.songs.flatMap { $0.takes ?? [] }, offsetMs: $offsetMs,
                         onResult: onResult, onPractice: onPractice)
        }
        .onDisappear { if game.state == .listening, !hero { game.finish() } }
        .onAppear { if DemoSeed.hero { hero = true } }
        .onAppear { if let r = DemoSeed.result, game.result == nil { DispatchQueue.main.asyncAfter(deadline: .now() + 1) { game.result = r } } }
    }
}

private struct TakeButtonStyle: ViewModifier {
    let prominent: Bool
    func body(content: Content) -> some View {
        if prominent { content.buttonStyle(.borderedProminent).controlSize(.large) } else { content.buttonStyle(.bordered) }
    }
}

struct GameResultView: View {
    let result: GameResult
    @Binding var offsetMs: Int
    var onPractice: (Int64, Int64) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var confetti = false
    @State private var corrected = false

    private var celebrating: Bool { result.records.contains { $0.celebrates } }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 16) {
                    VStack(spacing: 4) {
                        Text("\(result.score)").font(.system(size: 76, weight: .heavy, design: .rounded)).foregroundStyle(Color.accentOrange)
                            .scaleEffect(confetti ? 1 : 0.6).animation(.spring(response: 0.45, dampingFraction: 0.55), value: confetti)
                        Text(result.grade).font(.title2.bold())
                        if !result.quip.isEmpty {
                            Text(result.quip).font(.callout.italic()).multilineTextAlignment(.center).foregroundStyle(.secondary)
                                .padding(.top, 4)
                        }
                    }
                    if !result.records.isEmpty { records }
                    HStack(spacing: 10) {
                        stat("Timing", "\(result.timing)")
                        if let n = result.notes { stat(notesName, "\(n)") }
                        stat("Hits", "\(result.hits)/\(result.expected)")
                        stat("In a row", "\(result.longestStreak)", icon: "flame.fill")
                    }
                    accuracy
                    if !result.drums.isEmpty { drumsPanel }
                    feel
                    if !result.parts.isEmpty { partsPanel }
                    VStack(alignment: .leading, spacing: 6) {
                        Stepper("Timing correction: \(offsetMs) ms", value: $offsetMs, in: -300...500, step: 10)
                        if let d = result.delayMs {
                            Text("The whole take was \(abs(d)) ms \(d > 0 ? "late" : "early"). That's usually a Bluetooth delay and not your playing, so your score leaves it out.")
                                .font(.subheadline)
                        }
                        if let off = result.offsetMs.map({ $0 + (result.delayMs ?? 0) }), abs(off) >= 15, result.hits >= 10 {
                            Button("Correct it by \(off) ms") { offsetMs = min(500, max(-300, offsetMs + (off / 10) * 10)); corrected = true }
                                .buttonStyle(.bordered).disabled(corrected)
                        }
                        Text("If you always land late or early by the same amount, for example with Bluetooth headphones, adjust this so it reads close to 0 ms next time.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    .panel()
                }
                .padding()
            }
            .overlay { if confetti && celebrating { ConfettiView() } }
            .navigationTitle("\(result.label) score")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
            .onAppear { confetti = true }
        }
    }

    private var records: some View {
        VStack(spacing: 8) {
            ForEach(result.records) { r in
                HStack(spacing: 12) {
                    Image(systemName: r.icon).font(.title2).foregroundStyle(r.celebrates ? Color.yellow : Color.secondary).frame(width: 34)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(r.title).font(.headline)
                        Text(r.detail).font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 0)
                }
                .padding(12)
                .background(RoundedRectangle(cornerRadius: 14).fill(r.celebrates ? Color.yellow.opacity(0.14) : Color.panel))
                .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(r.celebrates ? Color.yellow.opacity(0.5) : Color.panelEdge, lineWidth: 1))
            }
        }
    }

    /// Perfect, good, OK and missed notes as one stacked bar.
    private var accuracy: some View {
        let rows: [(String, Int, Color)] = [("Perfect", result.perfect, .green), ("Good", result.good, Color(hex: 0x1dd1a1).opacity(0.7)),
                                            ("OK", result.ok, .yellow), ("Missed", result.missed, .red.opacity(0.8))]
        let total = max(1, rows.map { $0.1 }.reduce(0, +))
        return VStack(alignment: .leading, spacing: 8) {
            Text("HOW ACCURATE EACH NOTE WAS").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            GeometryReader { g in
                HStack(spacing: 2) {
                    ForEach(Array(rows.filter { $0.1 > 0 }.enumerated()), id: \.offset) { _, r in
                        Rectangle().fill(r.2).frame(width: max(3, (g.size.width - 6) * CGFloat(r.1) / CGFloat(total)))
                    }
                }
                .clipShape(RoundedRectangle(cornerRadius: 6))
            }
            .frame(height: 16)
            HStack {
                ForEach(Array(rows.enumerated()), id: \.offset) { _, r in
                    VStack(spacing: 1) {
                        Text("\(r.1)").font(.headline.monospacedDigit()).foregroundStyle(r.2)
                        Text(r.0).font(.caption2).foregroundStyle(.secondary)
                        Text("\(r.1 * 100 / total)%").font(.caption2.monospacedDigit()).foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity)
                }
            }
            Text("Perfect is within 50 ms of the recording, Good within 100 ms, OK within 150 ms.")
                .font(.caption2).foregroundStyle(.secondary)
            if result.extras > 0 {
                Text("Plus \(result.extras) extra note\(result.extras == 1 ? "" : "s") that weren't in the part.").font(.caption).foregroundStyle(.secondary)
            }
        }
        .panel()
    }

    private var notesName: String { result.stem == .drums ? "Right drum" : "Notes" }

    /// How many of the notes for each drum you hit.
    private var drumsPanel: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("DRUM BY DRUM").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            ForEach(result.drums, id: \.self) { d in
                HStack(spacing: 8) {
                    Text(d.group.name).font(.subheadline).frame(width: 150, alignment: .leading)
                    GeometryReader { g in
                        ZStack(alignment: .leading) {
                            Capsule().fill(Color.well)
                            Capsule().fill(meterColor(Double(d.hits) / Double(max(1, d.expected))))
                                .frame(width: max(4, g.size.width * CGFloat(d.hits) / CGFloat(max(1, d.expected))))
                        }
                    }
                    .frame(height: 9)
                    Text("\(d.hits)/\(d.expected)").font(.caption.monospacedDigit()).foregroundStyle(.secondary).frame(width: 64, alignment: .trailing)
                }
            }
            if result.drums.contains(where: { $0.group == .tom }) {
                Text("Toms are the hardest to tell apart, both in the song and through the mic, so any drum with a skin counts for them.")
                    .font(.caption2).foregroundStyle(.secondary)
            }
        }
        .panel()
    }

    /// Early, on time and late, with the average offset.
    private var feel: some View {
        let total = max(1, result.early + result.onTime + result.late)
        return VStack(alignment: .leading, spacing: 8) {
            Text("YOUR TIMING FEEL").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            HStack(spacing: 6) {
                feelBox("Early", result.early, total, Color(hex: 0x54a0ff))
                feelBox("On the beat", result.onTime, total, .green)
                feelBox("Late", result.late, total, Color(hex: 0xff9f43))
            }
            if let off = result.offsetMs {
                Text(abs(off) < 15 ? "Your timing is right in the pocket." :
                        off > 0 ? "On average you're \(off) ms behind the beat." : "On average you're \(-off) ms ahead of the beat.")
                    .font(.subheadline)
            }
        }
        .panel()
    }

    private func feelBox(_ label: String, _ n: Int, _ total: Int, _ c: Color) -> some View {
        VStack(spacing: 4) {
            Text("\(n * 100 / total)%").font(.title3.bold().monospacedDigit()).foregroundStyle(c)
            Text(label).font(.caption2).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity).padding(.vertical, 8)
        .background(RoundedRectangle(cornerRadius: 10).fill(c.opacity(0.12)))
    }

    /// A meter for each part of the song, weakest part called out, with a button to loop it.
    private var partsPanel: some View {
        let weakest = result.parts.count > 1 ? result.parts.min { $0.overall < $1.overall } : nil
        return VStack(alignment: .leading, spacing: 10) {
            Text("HOW EACH PART OF THE SONG WENT").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            ForEach(result.parts) { p in
                VStack(alignment: .leading, spacing: 5) {
                    HStack(alignment: .firstTextBaseline) {
                        Text(p.name).font(.subheadline.bold()).lineLimit(1)
                        if p.id == weakest?.id, p.overall < 0.85 {
                            Text("WORK ON THIS").font(.caption2.bold()).foregroundStyle(.black)
                                .padding(.horizontal, 6).padding(.vertical, 2).background(Capsule().fill(Color.accentOrange))
                        }
                        Spacer()
                        Text("\(Int((p.overall * 100).rounded()))%").font(.headline.monospacedDigit()).foregroundStyle(meterColor(p.overall))
                    }
                    meter(p.timing, label: "Timing")
                    if let n = p.notes { meter(n, label: result.stem == .drums ? "Drum" : "Notes") }
                    HStack {
                        Text("\(p.hits)/\(p.expected) hits · \(p.streak) in a row · \(formatTime(Double(p.from) / kSampleRate))–\(formatTime(Double(p.to) / kSampleRate))")
                            .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                        Spacer()
                        Button {
                            onPractice(p.from, p.to)
                            dismiss()
                        } label: { Label("Loop it", systemImage: "repeat") }
                        .font(.caption.bold()).buttonStyle(.bordered).controlSize(.small)
                    }
                }
                if p.id != result.parts.last?.id { Divider() }
            }
            Text(result.parts.count > 1 && result.parts.first.map({ !$0.name.contains("–") }) == true
                 ? "Parts come from your markers."
                 : "Add markers (Verse, Chorus…) under Loop and markers to score each section by name.")
                .font(.caption2).foregroundStyle(.secondary)
        }
        .panel()
    }

    private func meter(_ v: Double, label: String) -> some View {
        HStack(spacing: 8) {
            Text(label).font(.caption2).foregroundStyle(.secondary).frame(width: 42, alignment: .leading)
            GeometryReader { g in
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.well)
                    Capsule().fill(meterColor(v)).frame(width: max(4, g.size.width * CGFloat(v)))
                    // tick marks at 25, 50 and 75 %
                    ForEach([0.25, 0.5, 0.75], id: \.self) { t in
                        Rectangle().fill(Color.black.opacity(0.25)).frame(width: 1).offset(x: g.size.width * t)
                    }
                }
            }
            .frame(height: 9)
            Text("\(Int((v * 100).rounded()))").font(.caption2.monospacedDigit()).foregroundStyle(.secondary).frame(width: 26, alignment: .trailing)
        }
    }

    private func meterColor(_ v: Double) -> Color { v >= 0.8 ? .green : v >= 0.6 ? Color(hex: 0x1dd1a1) : v >= 0.4 ? .yellow : .red }

    private func stat(_ label: String, _ value: String, icon: String? = nil) -> some View {
        VStack(spacing: 2) {
            HStack(spacing: 3) {
                if let icon { Image(systemName: icon).font(.caption).foregroundStyle(Color.accentOrange) }
                Text(value).font(.title3.bold().monospacedDigit()).lineLimit(1).minimumScaleFactor(0.6)
            }
            Text(label).font(.caption).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity).padding(.vertical, 10)
        .background(RoundedRectangle(cornerRadius: 12).fill(Color.panel))
    }
}

extension View {
    /// The rounded panel used on result screens.
    func panel() -> some View {
        padding(14).frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 14).fill(Color.panel))
    }
}
