import Accelerate
import Foundation

// MARK: - Drum hero: the notes, and judging your playing
//
// The notes come from the drum stem, at the moments the drummer really hit (not rounded to the beat, so they line up with the
// song). Your playing goes through the same listener as the stem, both while you play (a few seconds at a time) and once more
// over the whole take for the score.

/// Drums that sound alike to a phone's mic count as one: a hi-hat, a ride and a crash are all "cymbals" when scoring.
enum DrumGroup: Int, Codable, CaseIterable {
    case kick, snare, tom, cymbal
    var name: String {
        switch self {
        case .kick: return "Kick"
        case .snare: return "Snare"
        case .tom: return "Toms"
        case .cymbal: return "Hi-hat and cymbals"
        }
    }
    /// A tom through a phone's mic often sounds like a snare or a kick, so either will do for it.
    func heard(in found: Set<DrumGroup>) -> Bool { self == .tom ? !found.isDisjoint(with: [.tom, .snare, .kick]) : found.contains(self) }
}

extension Drum {
    var group: DrumGroup {
        switch self {
        case .kick: return .kick
        case .snare: return .snare
        case .floorTom, .midTom, .highTom: return .tom
        case .closedHat, .openHat, .crash: return .cymbal
        }
    }
}

/// Which drums you're asked to play.
enum HeroLevel: String, CaseIterable, Identifiable {
    case easy, full
    var id: String { rawValue }
    var name: String { self == .easy ? "Kick + snare" : "All drums" }
    var groups: Set<DrumGroup> { self == .easy ? [.kick, .snare] : Set(DrumGroup.allCases) }
    /// Scores for the easy level are kept apart.
    var scoreName: String { self == .easy ? "Drums (kick + snare)" : Stem.drums.name }
}

/// Drums struck together.
struct DrumMoment: Codable, Equatable {
    var frame: Int64
    var drums: [Drum]
    var groups: Set<DrumGroup> { Set(drums.map(\.group)) }
    /// Quiet hi-hat ticks are the least certain notes, so they count for less.
    var weight: Double { groups == [.cymbal] && !drums.contains(.crash) ? 0.5 : 1 }
}

struct DrumChart: Codable, Equatable {
    static let currentVersion = 2   // 2: no notes from the faint leftovers in a drum track before the drums come in
    var version = DrumChart.currentVersion
    var moments: [DrumMoment]

    static func url(_ songId: String) -> URL { Paths.dir(songId).appendingPathComponent("drumhero.json") }

    static func load(_ songId: String) -> DrumChart? {
        guard let d = try? Data(contentsOf: url(songId)), let c = try? JSONDecoder().decode(DrumChart.self, from: d),
              c.version == currentVersion else { return nil }
        return c
    }

    func save(_ songId: String) { if let d = try? JSONEncoder().encode(self) { try? d.write(to: DrumChart.url(songId), options: .atomic) } }

    /// The saved notes, or listens to the drum stem and saves them.
    static func find(_ songId: String, length: Int64) throws -> DrumChart {
        if let c = load(songId) { return c }
        let c = DrumChart(moments: group(DrumListener.song(try GameScorer.readMono([Paths.stem(songId, Stem.drums.rawValue)], from: 0, count: length))))
        c.save(songId)
        return c
    }

    /// Hits within 30 ms of each other are one moment.
    static func group(_ hits: [DrumHit]) -> [DrumMoment] {
        var out: [DrumMoment] = []
        for h in hits.sorted(by: { $0.time < $1.time }) {
            let f = Int64(h.time * kSampleRate)
            if let l = out.last, Double(f - l.frame) <= 0.03 * kSampleRate {
                if !l.drums.contains(h.drum) { out[out.count - 1].drums.append(h.drum) }
            } else { out.append(DrumMoment(frame: f, drums: [h.drum])) }
        }
        for k in out.indices where out[k].drums.contains(.crash) || out[k].drums.contains(.openHat) { out[k].drums.removeAll { $0 == .closedHat } }
        return out
    }

    func moments(_ level: HeroLevel) -> [DrumMoment] {
        let g = level.groups
        return moments.compactMap { m in
            let d = m.drums.filter { g.contains($0.group) }
            return d.isEmpty ? nil : DrumMoment(frame: m.frame, drums: d)
        }
    }
}

enum DrumListener {
    /// Drum hits with the faintest hi-hat ticks left out (on real recordings most of those are echoes), and without the
    /// "hits" that a silent stretch seems to have once it's turned up.
    static func hits(_ x: [Float]) -> [DrumHit] { gate(DrumTranscriber.hits(x, faintTicks: (0.3, 0.4)), x) }

    /// Hits in a whole drum stem. Where nobody drums, a stem still holds faint leftovers of the other instruments, which the
    /// transcriber turns into notes. On 16 songs split with the app's own model, this check took such notes from 40 to 8 and
    /// lost about 1% of the real hits, all of them faint.
    static func song(_ x: [Float]) -> [DrumHit] { loudEnough(hits(x), x) }

    static func loudEnough(_ found: [DrumHit], _ x: [Float]) -> [DrumHit] {
        func peak(_ h: DrumHit) -> Float {
            let a = max(0, Int((h.time - 0.02) * kSampleRate)), z = min(x.count, Int((h.time + 0.06) * kSampleRate))
            return a < z ? x[a..<z].reduce(0) { max($0, abs($1)) } : 0
        }
        let level = found.map(peak)
        guard !level.isEmpty else { return [] }
        let loud = level.sorted()[min(level.count - 1, level.count * 98 / 100)]
        return zip(found, level).filter { $0.1 > max(0.01, 0.05 * loud) }.map(\.0)
    }

    /// Hits in your playing. The transcriber measures each drum against the others it hears, so a take on the snare alone would
    /// seem to have quiet kicks and hi-hats in it. Here each hit must also have the sound of its drum: lows for a kick,
    /// more than the top of the hiss for a snare or tom, and hiss for a cymbal.
    static func played(_ x: [Float]) -> [DrumHit] {
        let found = hits(x), n = x.count / DrumTranscriber.hop, bands = DrumTranscriber.bands, mid = DrumTranscriber.mid
        guard !found.isEmpty else { return [] }
        let V = DrumTranscriber.spectrum(x, frames: n)
        return found.filter { h in
            let f = Int((h.time * 100).rounded())
            guard f + 6 <= n else { return true }
            // what the hit added, band by band
            let before = max(0, f - 4)..<max(1, f - 1)
            var low = 1e-9, body = 1e-9, noise = 1e-9, air = 1e-9
            for b in 0..<bands {
                func power(_ r: Range<Int>) -> Double { r.reduce(0) { $0 + Double(V[$1 * bands + b] * V[$1 * bands + b]) } / Double(r.count) }
                let more = max(1e-9, power(f..<(f + 6)) - power(before))
                switch mid[b] {
                case 40..<125: low += more
                case 150..<350: body += more
                case 1500..<7000: noise += more
                case 7000..<17000: air += more
                default: break
                }
            }
            switch h.drum.group {
            case .kick: return log2(low / body) > -2.5 && log2(low / noise) > -0.5
            case .snare, .tom: return body + noise > 2 * air
            case .cymbal: return log2(noise / air) < 3.4
            }
        }
    }

    static func gate(_ hits: [DrumHit], _ x: [Float]) -> [DrumHit] {
        let step = Int(kSampleRate / 50), n = x.count / step
        guard n > 5 else { return [] }
        let level: [Float] = x.withUnsafeBufferPointer { p in
            (0..<n).map { k in var v: Float = 0; vDSP_maxmgv(p.baseAddress! + k * step, 1, &v, vDSP_Length(step)); return v }
        }
        return hits.filter { h in
            let i = min(n - 1, Int(h.time * 50)), z = min(n, i + 4)
            let top = level[max(0, i - 1)..<z].max()!, around = level[max(0, i - 250)..<z]
            return top > max(0.003, 0.03 * around.max()!) && top > 1.6 * around.min()!
        }
    }

    /// The listener works at 44.1 kHz; the mic may not.
    static func resample(_ x: [Float], from rate: Double) -> [Float] {
        guard abs(rate - kSampleRate) > 1, x.count > 1 else { return x }
        let step = rate / kSampleRate
        return (0..<Int(Double(x.count - 1) / step)).map { i in
            let p = Double(i) * step, k = Int(p), f = Float(p - Double(k))
            return x[k] + (x[k + 1] - x[k]) * f
        }
    }
}

// MARK: - while you play

/// Marks notes as hit or missed while you play. Times are song frames; `rate` turns the time allowed into song time.
struct DrumJudge {
    enum Verdict: Equatable {
        case hit(ms: Int), missed
        var isHit: Bool { self != .missed }
        var label: String {
            switch self {
            case .missed: return "MISS"
            case .hit(let ms): return abs(ms) <= 50 ? "PERFECT" : abs(ms) <= 100 ? "GOOD" : ms < 0 ? "EARLY" : "LATE"
            }
        }
    }

    let moments: [DrumMoment]
    var rate = 1.0
    private(set) var verdicts: [Int: Verdict] = [:]
    /// The drums of each note you've played so far.
    private(set) var played: [Int: Set<DrumGroup>] = [:]
    private(set) var combo = 0
    private(set) var best = 0
    private(set) var hits = 0
    private(set) var misses = 0
    /// The last verdict and where the song was, for the words over the rhythm bar.
    private(set) var latest: (index: Int, verdict: Verdict)?
    /// Where the song was when each drum was last heard, for the flash on the rhythm bar.
    private(set) var flashes: [Drum: Int64] = [:]
    private var carried = 0           // the run you were on when a loop started over
    private var next: Int             // first note that can still be missed
    private var position: Int64

    init(moments: [DrumMoment], from: Int64) {
        self.moments = moments
        position = from
        next = DrumJudge.index(moments, from)
    }

    /// First note at or after a frame.
    static func index(_ m: [DrumMoment], _ frame: Int64) -> Int {
        var lo = 0, hi = m.count
        while lo < hi { let mid = (lo + hi) / 2; if m[mid].frame >= frame { hi = mid } else { lo = mid + 1 } }
        return lo
    }

    mutating func hear(_ g: DrumGroup, at frame: Int64) {
        let reach = Int64(0.15 * kSampleRate * rate)
        var found: (index: Int, away: Int64)?
        var i = DrumJudge.index(moments, frame - reach)
        while i < moments.count, moments[i].frame <= frame + reach {
            let away = abs(moments[i].frame - frame)
            if verdicts[i] != .missed, moments[i].groups.contains(where: { $0.heard(in: [g]) && !(played[i] ?? []).contains($0) }),
               away < found?.away ?? .max { found = (i, away) }
            i += 1
        }
        guard let i = found?.index else { return }
        for want in moments[i].groups where want.heard(in: [g]) {
            played[i, default: []].insert(want)
            for d in moments[i].drums where d.group == want { flashes[d] = position }
        }
        guard verdicts[i] == nil else { return }
        let v = Verdict.hit(ms: Int((Double(frame - moments[i].frame) / kSampleRate / rate * 1000).rounded()))
        verdicts[i] = v
        hits += 1
        latest = (i, v)
        count()
    }

    /// The song has reached `frame`. Notes far enough behind it, that you'd have been heard playing, are missed.
    mutating func advance(to frame: Int64) {
        if frame < position - Int64(kSampleRate / 2) {   // a loop started over: its notes can be played again
            carried = combo
            verdicts = [:]; played = [:]; flashes = [:]; latest = nil
            next = DrumJudge.index(moments, frame)
        }
        position = frame
        let done = frame - Int64(0.5 * kSampleRate * rate)
        while next < moments.count, moments[next].frame < done {
            if verdicts[next] == nil { verdicts[next] = .missed; misses += 1; latest = (next, .missed); count() }
            next += 1
        }
    }

    /// Notes hit in a row, up to the newest one judged.
    private mutating func count() {
        var n = 0, broken = false
        for i in verdicts.keys.sorted(by: >) { if verdicts[i]!.isHit { n += 1 } else { broken = true; break } }
        if broken { carried = 0 }
        combo = n + carried
        best = max(best, combo)
    }
}

/// Listens to the last few seconds of the mic again and again, and reports each hit once, about a fifth of a second after it.
final class LiveDrums {
    private var reported: [(host: Double, group: DrumGroup)] = []
    private var upTo = 0.0

    /// `end` is the host time of the last sample.
    func hits(in samples: [Float], rate: Double, end: Double) -> [(host: Double, group: DrumGroup)] {
        let x = DrumListener.resample(samples, from: rate)
        let start = end - Double(samples.count) / rate
        let ready = end - 0.08      // a hit needs a moment of sound after it to be told apart
        var out: [(host: Double, group: DrumGroup)] = []
        for h in DrumListener.played(x) {
            let t = start + h.time, g = h.drum.group
            guard t <= ready, t > upTo - 0.04, !reported.contains(where: { $0.group == g && abs($0.host - t) < 0.05 }) else { continue }
            out.append((t, g))
            reported.append((t, g))
        }
        upTo = ready
        reported.removeAll { $0.host < end - 2 }
        return out
    }
}

// MARK: - the score

/// How you did on one kind of drum.
struct DrumScore: Hashable { var group: DrumGroup; var hits: Int; var expected: Int }

enum DrumScorer {
    /// A Bluetooth speaker can play the song a good deal later than the iPhone knows, and then even perfect playing seems
    /// to be late throughout. This finds a shift of the whole take that makes far more hits fit, or 0.
    static func steadyDelay(notes: [(time: Double, groups: Set<DrumGroup>)], heard: [(time: Double, groups: Set<DrumGroup>)]) -> Double {
        guard notes.count >= 12, heard.count >= 12 else { return 0 }
        func fitting(_ shift: Double) -> Int {
            var j0 = 0, n = 0
            for e in notes {
                let t = e.time + shift
                while j0 < heard.count, heard[j0].time < t - 0.04 { j0 += 1 }
                var j = j0
                while j < heard.count, heard[j].time <= t + 0.04 {
                    if e.groups.contains(where: { $0.heard(in: heard[j].groups) }) { n += 1; break }
                    j += 1
                }
            }
            return n
        }
        let now = [-0.04, 0, 0.04].map(fitting).max()!
        let shifts = stride(from: -0.16, through: 0.4, by: 0.02).filter { abs($0) > 0.07 }.map { (shift: $0, fits: fitting($0)) }
        guard let most = shifts.map(\.fits).max(), most * 2 >= notes.count, Double(most) >= 1.4 * Double(now) else { return 0 }
        // the middle of the shifts that fit about as well, nearest to none
        let good = shifts.filter { Double($0.fits) >= 0.95 * Double(most) }
        let near = good.min { abs($0.shift) < abs($1.shift) }!.shift
        let run = good.map(\.shift).filter { abs($0 - near) < 0.07 }
        return run.reduce(0, +) / Double(run.count)
    }

    /// A take heard through the mic.
    static func score(songId: String, chart: DrumChart, level: HeroLevel, mic: [Float], micRate: Double, micFirstHost: Double?,
                      endHost: Double, timeline: [PlayerEngine.PlaySegment], latency: Double, markers: [Marker] = []) -> Result<GameResult, Error> {
        guard let first = micFirstHost, mic.count > Int(micRate * 2) else { return .failure(tooShort) }
        guard GameScorer.audible(GameScorer.features(mic, rate: micRate)) else {
            return .failure(GameError.msg("YourBeat couldn't hear you play. Move the phone closer to your drums and try again."))
        }
        let hits = DrumListener.played(DrumListener.resample(mic, from: micRate))
        return score(songId: songId, chart: chart, level: level, hits: hits, first: first, seconds: Double(mic.count) / micRate,
                     endHost: endHost, timeline: timeline, latency: latency, markers: markers)
    }

    private static let tooShort = GameError.msg("The take was too short to score. Play for at least a few seconds.")

    /// `hits` are in seconds from the host time `first`.
    static func score(songId: String, chart: DrumChart, level: HeroLevel, hits played: [DrumHit], first: Double, seconds: Double,
                      endHost: Double, timeline: [PlayerEngine.PlaySegment], latency: Double, markers: [Marker] = []) -> Result<GameResult, Error> {
        guard seconds > 2 else { return .failure(tooShort) }
        let pieces = GameScorer.pieces(songId: songId, first: first, micEnd: first + seconds, endHost: endHost, timeline: timeline, latency: latency)
        guard !pieces.isEmpty else { return .failure(GameError.msg("Nothing played during the take.")) }
        // the notes in mic time
        let notes = chart.moments(level)
        var expected: [(mic: Double, note: DrumMoment)] = []
        for p in pieces {
            var i = DrumJudge.index(notes, p.from)
            while i < notes.count, notes[i].frame < p.to {
                expected.append((p.micStart + Double(notes[i].frame - p.from) / kSampleRate / p.rate, notes[i]))
                i += 1
            }
        }
        expected.sort { $0.mic < $1.mic }
        guard !expected.isEmpty else {
            return .failure(GameError.msg("There are no drums in this stretch of the song. Pick another part of the song."))
        }
        // your playing, with hits together as one
        var heard = DrumChart.group(played)
            .map { (time: Double($0.frame) / kSampleRate, groups: $0.groups.intersection(level.groups.union([.tom]))) }
            .filter { !$0.groups.isEmpty }
        let delay = steadyDelay(notes: expected.map { ($0.mic, $0.note.groups) }, heard: heard)
        for k in heard.indices { heard[k].time -= delay }

        var used = [Bool](repeating: false, count: heard.count)
        var quality = [Double](repeating: 0, count: expected.count)
        var offsets: [Double] = []
        var drums = Dictionary(uniqueKeysWithValues: DrumGroup.allCases.map { ($0, DrumScore(group: $0, hits: 0, expected: 0)) })
        var right = [Double](repeating: 0, count: expected.count)
        var j0 = 0
        for (i, e) in expected.enumerated() {
            let want = e.note.groups
            for g in want { drums[g]!.expected += 1 }
            while j0 < heard.count, heard[j0].time < e.mic - 0.2 { j0 += 1 }
            var best: (j: Int, cost: Double)?
            var j = j0
            while j < heard.count, heard[j].time <= e.mic + 0.15 {
                let away = abs(heard[j].time - e.mic)
                let cost = away + (want.contains { $0.heard(in: heard[j].groups) } ? 0 : 0.05)
                if !used[j], away <= 0.15, cost < best?.cost ?? .infinity { best = (j, cost) }
                j += 1
            }
            guard let j = best?.j else { continue }
            used[j] = true
            // the hands and feet don't land at quite the same time, so look a little to both sides
            var found = heard[j].groups
            for k in [j - 1, j + 1] where heard.indices.contains(k) && abs(heard[k].time - heard[j].time) <= 0.06 { found.formUnion(heard[k].groups) }
            let got = want.filter { $0.heard(in: found) }
            for g in got { drums[g]!.hits += 1 }
            guard !got.isEmpty else { continue }   // the wrong drum altogether is a miss, as it is while you play
            let off = heard[j].time - e.mic
            quality[i] = abs(off) <= 0.05 ? 1 : abs(off) <= 0.1 ? 0.7 : 0.4
            offsets.append(off)
            // cymbals are easily heard in the hiss of a snare, so they say less about whether you hit the right drums
            func worth(_ g: Set<DrumGroup>) -> Double { g.reduce(0) { $0 + ($1 == .cymbal ? 0.5 : 1) } }
            right[i] = worth(Set(got)) / worth(want)
        }

        // extra hits: not near any note of the whole part (in the easy level the other drums are free)
        let all = chart.moments
        var extras = 0
        for (j, h) in heard.enumerated() where !used[j] {
            guard let p = pieces.last(where: { h.time >= $0.micStart }), h.time < p.micStart + Double(p.to - p.from) / kSampleRate / p.rate else { continue }
            let f = p.from + Int64((h.time - p.micStart) * p.rate * kSampleRate), reach = Int64(0.08 * p.rate * kSampleRate)
            let k = DrumJudge.index(all, f - reach)
            if k >= all.count || all[k].frame > f + reach { extras += 1 }
        }

        func share(_ idx: [Int]) -> (timing: Double, drums: Double?) {
            let w = idx.map { expected[$0].note.weight }, total = w.reduce(0, +)
            let hit = idx.filter { quality[$0] > 0 }
            // through a phone's mic even a perfect take has about 1 drum in 20 taken for another
            return (total > 0 ? zip(idx, w).reduce(0) { $0 + quality[$1.0] * $1.1 } / total : 0,
                    hit.isEmpty ? nil : min(1, hit.reduce(0) { $0 + right[$1] } / Double(hit.count) / 0.95))
        }
        let whole = share(Array(expected.indices))
        let timing = max(0, whole.timing - min(0.2, Double(extras) / Double(expected.count) * 0.2))
        // the right drum only counts for the notes you did hit, so it can't lift a take with few hits
        let rightDrum = whole.drums ?? 0
        let hits = quality.filter { $0 > 0 }.count
        let total = timing * (0.6 + 0.4 * rightDrum)

        let span = expected.last!.mic - expected.first!.mic + 0.001
        let sections = (0..<8).map { s -> Double in
            let idx = expected.indices.filter { min(7, Int((expected[$0].mic - expected[0].mic) / span * 8)) == s }
            return idx.isEmpty ? -1 : share(idx).timing
        }
        var res = GameResult(stem: .drums, score: Int((total * 100).rounded()), timing: Int((timing * 100).rounded()),
                             notes: Int((rightDrum * 100).rounded()), hits: hits, expected: expected.count, extras: extras,
                             offsetMs: offsets.isEmpty ? nil : Int((offsets.reduce(0, +) / Double(offsets.count) * 1000).rounded()),
                             sections: sections, seconds: seconds)
        res.label = level.scoreName
        if delay != 0 { res.delayMs = Int((delay * 1000).rounded()) }
        res.drums = DrumGroup.allCases.map { drums[$0]! }.filter { $0.expected > 0 }
        func longest(_ idx: [Int]) -> Int {
            var best = 0, run = 0
            for i in idx { if quality[i] > 0 { run += 1; best = max(best, run) } else { run = 0 } }
            return best
        }
        res.longestStreak = longest(Array(expected.indices))
        res.perfect = quality.filter { $0 == 1 }.count
        res.good = quality.filter { $0 == 0.7 }.count
        res.ok = quality.filter { $0 == 0.4 }.count
        res.early = offsets.filter { $0 < -0.025 }.count
        res.late = offsets.filter { $0 > 0.025 }.count
        res.onTime = offsets.count - res.early - res.late
        let frames = expected.map(\.note.frame)
        res.parts = GameScorer.partBounds(lo: frames.min()!, hi: frames.max()! + 1, markers: markers).enumerated().compactMap { k, b in
            let idx = expected.indices.filter { frames[$0] >= b.from && frames[$0] < b.to }
            guard !idx.isEmpty else { return nil }
            let s = share(idx)
            var part = PartScore(id: k, name: b.name, from: b.from, to: b.to, timing: s.timing, notes: s.drums,
                                 hits: idx.filter { quality[$0] > 0 }.count, expected: idx.count, streak: longest(idx))
            part.isDrums = true
            return part
        }
        return .success(res)
    }
}
