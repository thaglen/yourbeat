import AVFoundation
import Accelerate
import SwiftUI

// MARK: - Game mode
//
// You pick an instrument. YourBeat mutes that part and listens through the mic while you play it.
// Afterwards it compares what the mic heard with the separated stem for that instrument:
//  - timing: note and hit onsets in your playing against onsets in the stem;
//  - notes (pitched instruments): the pitch classes you played (chroma) against the stem's.
// Onsets that only match the backing track (mic bleed from the speaker) are ignored.

struct GameError: LocalizedError {
    let text: String
    static func msg(_ t: String) -> GameError { GameError(text: t) }
    var errorDescription: String? { text }
}

struct GameResult: Identifiable {
    let id = UUID()
    let stem: Stem
    let score: Int
    let timing: Int
    let notes: Int?          // nil for drums
    let hits: Int
    let expected: Int
    let extras: Int
    let offsetMs: Int?       // average: positive means late
    let sections: [Double]   // 0...1 per part of the take
    let seconds: Double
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

    func start() throws {
        let input = engine.inputNode
        let fmt = input.outputFormat(forBus: 0)
        guard fmt.channelCount > 0, fmt.sampleRate > 0 else { throw GameError.msg("No microphone is available") }
        sampleRate = fmt.sampleRate
        samples.reserveCapacity(Int(sampleRate * 60))
        input.installTap(onBus: 0, bufferSize: 4096, format: fmt) { [weak self] buf, time in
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
    enum State: Equatable { case idle, listening, scoring }
    @Published var state = State.idle
    @Published var level: Float = 0
    @Published var result: GameResult?
    @Published var problem: String?

    private var mic: MicCapture?
    private var timer: Timer?
    private var stem = Stem.guitar
    private var savedGains: [Float] = []
    private var songId = ""
    private var startedAt = 0.0
    private weak var player: PlayerEngine?

    func start(stem: Stem, song: Song, player: PlayerEngine, countIn: (beats: Int, bpm: Double, beatsPerBar: Int)?) async {
        guard state == .idle else { return }
        problem = nil
        let ok = await AVAudioApplication.requestRecordPermission()
        guard ok else { problem = "Allow microphone access in Settings › YourBeat to use game mode."; return }
        self.stem = stem
        self.player = player
        songId = song.id
        player.pause()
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
        // mute the part you're playing
        savedGains = song.state.gains
        var g = savedGains
        g[stem.rawValue] = 0
        player.setGains(g)
        startedAt = PlayerEngine.nowSec
        state = .listening
        player.play(countIn: countIn)
        timer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, let mic = self.mic else { return }
                self.level = mic.level
                // the round ends when playback stops (end of song, or pause)
                if self.state == .listening, !(self.player?.isPlaying ?? false), PlayerEngine.nowSec - self.startedAt > 1 { self.finish() }
            }
        }
    }

    func finish() {
        guard state == .listening, let mic else { return }
        timer?.invalidate(); timer = nil
        let endSec = PlayerEngine.nowSec
        player?.pause()
        let rec = mic.stop()
        self.mic = nil
        PlayerEngine.gameListening = false
        PlayerEngine.activateSession()
        player?.setGains(savedGains)
        state = .scoring
        let timeline = player?.timeline.filter { $0.hostSec >= startedAt - 0.5 } ?? []
        let latency = AVAudioSession.sharedInstance().inputLatency + AVAudioSession.sharedInstance().outputLatency
            + Double(UserDefaults.standard.integer(forKey: "gameOffsetMs")) / 1000
        let stem = self.stem, id = songId, semis = (player?.semitones ?? 0)
        Task.detached(priority: .userInitiated) {
            let r = GameScorer.score(stem: stem, songId: id, mic: rec.samples, micRate: rec.rate, micFirstHost: rec.firstHost,
                                     endHost: endSec, timeline: timeline, latency: latency, semitones: semis)
            await MainActor.run {
                self.state = .idle
                switch r {
                case .success(let res): self.result = res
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
        var hopSec: Double = 0
    }

    /// A stretch of the song that played without a jump: song frames [from, to) started at mic time `micStart`.
    struct Piece { let from: Int64; let to: Int64; let micStart: Double; let rate: Double }

    static func score(stem: Stem, songId: String, mic: [Float], micRate: Double, micFirstHost: Double?, endHost: Double,
                      timeline: [PlayerEngine.PlaySegment], latency: Double, semitones: Int) -> Result<GameResult, Error> {
        guard let first = micFirstHost, mic.count > Int(micRate * 2) else {
            return .failure(GameError.msg("The take was too short to score. Play for at least a few seconds."))
        }
        let micEnd = first + Double(mic.count) / micRate
        // 1. which song frames played when, in mic seconds (your playing reaches the mic `latency` after the song is scheduled)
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
        pieces = pieces.filter { $0.to - $0.from > Int64(kSampleRate / 2) }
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
            let micOn = onsets(fM, minRel: 0.12)

            // map song onsets into mic time through each piece
            func toMic(_ songOnsets: [Double]) -> [Double] {
                var out: [Double] = []
                for p in pieces {
                    let a = Double(p.from - lo) / kSampleRate, b = Double(p.to - lo) / kSampleRate
                    for t in songOnsets where t >= a && t < b { out.append(p.micStart + (t - a) / p.rate) }
                }
                return out.sorted()
            }
            let expected = toMic(refOn)
            let backing = toMic(backOn)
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
                    sims.append(Double(cosine(ref, fM.chroma[f])))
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

            let total = notes.map { 0.6 * timing + 0.4 * $0 } ?? timing
            let avgOff = offsets.isEmpty ? nil : Int((offsets.reduce(0, +) / Double(offsets.count) * 1000).rounded())
            return .success(GameResult(stem: stem, score: Int((total * 100).rounded()), timing: Int((timing * 100).rounded()),
                                       notes: notes.map { Int(($0 * 100).rounded()) }, hits: hits, expected: expected.count,
                                       extras: extras, offsetMs: avgOff, sections: sections, seconds: Double(mic.count) / micRate))
        } catch {
            return .failure(error)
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
        F.flux.reserveCapacity(frames); F.chroma.reserveCapacity(frames); F.rms.reserveCapacity(frames)
        for f in 0..<frames {
            let o = f * hop
            x.withUnsafeBufferPointer { xp in
                vDSP.multiply(UnsafeBufferPointer(rebasing: xp[o..<(o + N)]), window, result: &frame)
            }
            var sq: Float = 0
            vDSP_svesq(frame, 1, &sq, vDSP_Length(N))
            for i in 0..<half { re[i] = frame[2 * i]; im[i] = frame[2 * i + 1] }
            dft.transform(inputReal: re, inputImaginary: im, outputReal: &oRe, outputImaginary: &oIm)
            var flux: Float = 0
            var ch = [Float](repeating: 0, count: 12)
            for k in 1..<half {
                let m = (oRe[k] * oRe[k] + oIm[k] * oIm[k]).squareRoot()
                let lm = log1p(m)
                flux += max(0, lm - prev[k])
                prev[k] = lm
                if pc[k] >= 0 { ch[pc[k]] += m * m }
            }
            F.flux.append(flux)
            F.chroma.append(ch)
            F.rms.append((sq / Float(N)).squareRoot())
        }
        return F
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
    @StateObject private var game = GameController()
    @AppStorage("gameStem") private var stemRaw = Stem.guitar.rawValue
    @AppStorage("gameOffsetMs") private var offsetMs = 0
    var onResult: (GameResult) -> Void

    private var stem: Stem { Stem(rawValue: stemRaw) ?? .guitar }

    var body: some View {
        Card(title: "Game mode") {
            Text("Play your part along with the song. YourBeat mutes it, listens through the mic and scores your timing\(stem == .drums ? "" : " and notes").")
                .font(.footnote).foregroundStyle(.secondary)
            Picker("Instrument", selection: $stemRaw) {
                ForEach([Stem.guitar, .drums, .bass, .vocals, .piano]) { Text($0.name).tag($0.rawValue) }
            }
            .pickerStyle(.segmented)
            .disabled(game.state != .idle)
            if let best = song.bestScores?[stem.name] {
                let streak = Scores.streak(song.takes ?? [], stem: stem.name)
                Text("Your best on \(stem.name.lowercased()): \(best)" + (streak > 1 ? " · \(streak)-day streak 🔥" : ""))
                    .font(.subheadline.bold())
            }
            switch game.state {
            case .idle:
                Button {
                    let c = song.state.countIn > 0 ? (beats: song.state.countIn, bpm: song.bpm ?? 100, beatsPerBar: song.beatsPerBar) : nil
                    Task { await game.start(stem: stem, song: song, player: player, countIn: c) }
                } label: {
                    Label("Start a take", systemImage: "gamecontroller.fill").frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent).controlSize(.large)
                Text("Starts from the current position, with the A-B loop if it's on. Pause or reach the end to get your score. For the fairest score, use wired headphones so the mic mostly hears you.")
                    .font(.caption).foregroundStyle(.secondary)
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
        .sheet(item: $game.result) { r in
            GameResultView(result: r, best: song.bestScores?[r.stem.name], offsetMs: $offsetMs)
                .onDisappear { onResult(r) }
        }
        .onDisappear { if game.state == .listening { game.finish() } }
    }
}

struct GameResultView: View {
    let result: GameResult
    let best: Int?
    @Binding var offsetMs: Int
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 18) {
                    Text("\(result.score)").font(.system(size: 72, weight: .heavy, design: .rounded)).foregroundStyle(Color.accentOrange)
                    Text(result.grade).font(.title2.bold())
                    if let best, result.score > best { Label("New best on \(result.stem.name.lowercased())!", systemImage: "trophy.fill").foregroundStyle(.yellow) }
                    HStack(spacing: 12) {
                        stat("Timing", "\(result.timing)")
                        if let n = result.notes { stat("Notes", "\(n)") }
                        stat("Hits", "\(result.hits)/\(result.expected)")
                    }
                    if let off = result.offsetMs {
                        Text(abs(off) < 15 ? "Your timing is right in the pocket." :
                                off > 0 ? "On average you're \(off) ms behind the beat." : "On average you're \(-off) ms ahead of the beat.")
                            .font(.subheadline)
                    }
                    if result.extras > 0 {
                        Text("\(result.extras) extra notes that weren't in the part.").font(.footnote).foregroundStyle(.secondary)
                    }
                    VStack(alignment: .leading, spacing: 6) {
                        Text("HOW EACH PART OF THE TAKE WENT").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                        HStack(alignment: .bottom, spacing: 6) {
                            ForEach(Array(result.sections.enumerated()), id: \.offset) { _, v in
                                VStack {
                                    Spacer(minLength: 0)
                                    RoundedRectangle(cornerRadius: 4)
                                        .fill(v < 0 ? Color.gray.opacity(0.2) : v > 0.75 ? Color.green : v > 0.5 ? Color.yellow : Color.red)
                                        .frame(height: max(4, 80 * CGFloat(max(v, 0.05))))
                                }
                            }
                        }.frame(height: 84)
                        HStack { Text("Start"); Spacer(); Text("End") }.font(.caption2).foregroundStyle(.secondary)
                    }
                    .padding(14).background(RoundedRectangle(cornerRadius: 14).fill(Color.panel))
                    VStack(alignment: .leading, spacing: 6) {
                        Stepper("Timing correction: \(offsetMs) ms", value: $offsetMs, in: -300...300, step: 10)
                        Text("If you always land late or early by the same amount, for example with Bluetooth headphones, adjust this so it reads close to 0 ms next time.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    .padding(14).background(RoundedRectangle(cornerRadius: 14).fill(Color.panel))
                }
                .padding()
            }
            .navigationTitle("\(result.stem.name) score")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
    }

    private func stat(_ label: String, _ value: String) -> some View {
        VStack {
            Text(value).font(.title3.bold().monospacedDigit())
            Text(label).font(.caption).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity).padding(.vertical, 10)
        .background(RoundedRectangle(cornerRadius: 12).fill(Color.panel))
    }
}
