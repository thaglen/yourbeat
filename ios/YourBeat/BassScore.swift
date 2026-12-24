import Accelerate
import Foundation

/// The bass part written down: which notes, on which sixteenth of which beat. Found from the bass stem on the iPhone.
struct BassChart: Codable, Equatable {
    static let currentVersion = 1

    struct Note: Codable, Equatable {
        var start: Int      // sixteenths from the first tracked beat
        var end: Int
        var midi: Int       // as it sounds (low E = 28)
    }

    var version = BassChart.currentVersion
    /// Frame of every beat. Tracked from the playing, so it follows a band that speeds up or slows down.
    var beats: [Int64]
    var beatsPerBar: Int
    /// Which beat (0..<beatsPerBar) is the first "beat 1".
    var phase: Int
    var notes: [Note]

    /// Position in beats (fractional) of a frame of the song. Carries on past both ends at the nearest tempo.
    func position(of frame: Int64) -> Double { BeatGrid.position(Double(frame), in: beats.map(Double.init)) }

    /// Frame of a position in beats.
    func frame(at position: Double) -> Int64 {
        guard beats.count > 1 else { return beats.first ?? 0 }
        let i = min(max(Int(position.rounded(.down)), 0), beats.count - 2)
        let a = Double(beats[i]), b = Double(beats[i + 1])
        return Int64(a + (position - Double(i)) * (b - a))
    }

    // MARK: saved next to the stems

    static func url(_ songId: String) -> URL { Paths.dir(songId).appendingPathComponent("bass.json") }

    static func load(_ songId: String) -> BassChart? {
        guard let d = try? Data(contentsOf: url(songId)), let c = try? JSONDecoder().decode(BassChart.self, from: d),
              c.version == currentVersion, c.beats.count > 1 else { return nil }
        return c
    }

    func save(_ songId: String) { if let d = try? JSONEncoder().encode(self) { try? d.write(to: BassChart.url(songId), options: .atomic) } }
}

/// Finds beats, then notes, then puts the notes on the beats.
enum BassTranscriber {
    /// nil when there's no steady beat or no bass to write down.
    static func chart(songId: String, length: Int64, bpm: Double, beatsPerBar: Int, beatOne: Int64?) throws -> BassChart? {
        let bass = try GameScorer.readMono([Paths.stem(songId, Stem.bass.rawValue)], from: 0, count: length)
        let notes = BassPitch.notes(bass)
        guard notes.count > 3 else { return nil }
        // the drums carry the beat; where they rest, follow the guitar and bass
        let drums = try GameScorer.readMono([Paths.stem(songId, Stem.drums.rawValue)], from: 0, count: length)
        var others = try GameScorer.readMono([Paths.stem(songId, Stem.guitar.rawValue)], from: 0, count: length)
        others = vDSP.add(others, bass)
        let beats = BeatGrid.track(drums: drums, others: others, bpm: bpm)
        return quantize(notes, beats: beats, beatsPerBar: beatsPerBar, beatOne: beatOne)
    }

    /// Notes onto sixteenths. `beatOne` is a frame you marked as beat 1; without it, bar lines go where the bass changes note most.
    static func quantize(_ notes: [BassPitch.Note], beats: [Double], beatsPerBar: Int, beatOne: Int64?) -> BassChart? {
        guard beats.count > 1, !notes.isEmpty else { return nil }
        let bpb = max(1, beatsPerBar)
        let pos = notes.map { BeatGrid.position($0.start * kSampleRate, in: beats) }
        // bass lines sit a little behind the drums, by feel and because low notes take time to build: find that lag and remove it
        var re = 0.0, im = 0.0
        for p in pos { re += cos(4 * .pi * p); im += sin(4 * .pi * p) }
        let steady = (re * re + im * im).squareRoot() / Double(pos.count)
        let lag = steady > 0.2 ? min(0.2, max(-0.2, atan2(im, re) / (4 * .pi))) : 0

        /// Nearest sixteenth, leaning towards beats and eighths, which are far more common.
        func snap(_ p: Double) -> Int {
            let v = (p - lag) * 4, lo = Int(v.rounded(.down))
            func cost(_ q: Int) -> Double { abs(v - Double(q)) + (q & 1 != 0 ? 0.35 : q & 2 != 0 ? 0.08 : 0) }
            return cost(lo) <= cost(lo + 1) ? lo : lo + 1
        }
        var out: [BassChart.Note] = []
        var held: [Double] = []
        for (k, n) in notes.enumerated() {
            let q = snap(pos[k])
            let e = max(q + 1, Int(((BeatGrid.position((n.start + n.length) * kSampleRate, in: beats) - lag) * 4).rounded()))
            if let l = out.last, l.start >= q {
                // two notes on one sixteenth: keep the longer
                if held[held.count - 1] < n.length { out[out.count - 1].midi = n.midi; out[out.count - 1].end = max(l.start + 1, e); held[held.count - 1] = n.length }
                continue
            }
            if let l = out.last, l.end > q || q - l.end <= 1 { out[out.count - 1].end = q }  // no overlaps, no tiny gaps
            out.append(.init(start: q, end: e, midi: n.midi)); held.append(n.length)
        }

        var phase = 0
        if let beatOne {
            phase = mod(Int(BeatGrid.position(Double(beatOne), in: beats).rounded()), bpb)
        } else {
            var votes = [Double](repeating: 0, count: bpb)
            var prev = -1
            for n in out {
                if n.midi % 12 != prev, n.start % 4 == 0 { votes[mod(n.start / 4, bpb)] += 1 + min(1, Double(n.end - n.start) / 8) }
                prev = n.midi % 12
            }
            phase = votes.indices.max { votes[$0] < votes[$1] } ?? 0
        }
        return BassChart(beats: beats.map { Int64($0) }, beatsPerBar: bpb, phase: phase, notes: out)
    }

    static func mod(_ a: Int, _ n: Int) -> Int { ((a % n) + n) % n }
}

// MARK: - notes

/// Follows the pitch of a one-note-at-a-time part: YIN at 5.5 kHz, with a Viterbi pass so it doesn't jump octaves.
enum BassPitch {
    struct Note: Equatable { var start: Double; var length: Double; var midi: Int }  // seconds

    static let down = 8, hop = 64, window = 512, low = 23, high = 67   // B0 to G4
    static var rate: Double { kSampleRate / Double(down) }
    static func hz(_ m: Double) -> Double { 440 * pow(2, (m - 69) / 12) }

    static func decimate(_ x: [Float]) -> [Float] {
        let taps = 97
        let fc = 0.42 / Double(down)
        var h = (0..<taps).map { i -> Double in
            let n = Double(i - (taps - 1) / 2)
            let w = 0.5 - 0.5 * cos(2 * .pi * (Double(i) + 0.5) / Double(taps))
            return (n == 0 ? 2 * fc : sin(2 * .pi * fc * n) / (.pi * n)) * w
        }
        let sum = h.reduce(0, +)
        h = h.map { $0 / sum }
        // half a filter of silence in front keeps the times the same
        let padded = [Float](repeating: 0, count: taps / 2) + x + [Float](repeating: 0, count: taps)
        return vDSP.downsample(padded, decimationFactor: down, filter: h.map(Float.init))
    }

    static func notes(_ x44: [Float]) -> [Note] {
        let x = decimate(x44)
        let maxLag = Int((rate / hz(Double(low) - 0.6)).rounded(.up)) + 2
        let frames = (x.count - window - maxLag) / hop
        guard frames > 8 else { return [] }
        let count = high - low + 1
        let lags: [(Int, Int)] = (0..<count).map { m in
            let a = rate / hz(Double(low + m) + 0.5), b = rate / hz(Double(low + m) - 0.5)
            let lo = Int(a.rounded(.up)), hi = min(maxLag, Int(b.rounded(.down)))
            return lo <= hi ? (max(1, lo), hi) : (Int(((a + b) / 2).rounded()), Int(((a + b) / 2).rounded()))
        }
        var cost = [Float](repeating: 0, count: frames * count)
        var rms = [Float](repeating: 0, count: frames)
        var c = [Float](repeating: 1, count: maxLag + 1)
        x.withUnsafeBufferPointer { p in
            let base = p.baseAddress!
            for f in 0..<frames {
                let o = f * hop
                vDSP_rmsqv(base + o + (window + maxLag) / 2 - 128, 1, &rms[f], 256)
                var run: Float = 0
                for t in 1...maxLag {
                    let a = base + o + (maxLag - t) / 2  // both halves centred on the same moment
                    var d: Float = 0
                    vDSP_distancesq(a, 1, a + t, 1, &d, vDSP_Length(window))
                    run += d
                    c[t] = run > 0 ? d * Float(t) / run : 1
                }
                for m in 0..<count {
                    var b: Float = 9
                    for t in lags[m].0...lags[m].1 { b = min(b, c[t]) }
                    cost[f * count + m] = min(1, b + (low + m < 28 ? 0.06 : 0))  // below a four-string's low E is rare
                }
            }
        }
        let loud = rms.sorted()[Int(Double(frames) * 0.95)]
        guard loud > 0.0005 else { return [] }
        let gate = loud * pow(10, -32.0 / 20)

        // best path through the pitches, plus "no note"
        let jump: Float = 0.6, silent: Float = 0.38, rest = count
        var best = [Float](repeating: 0, count: count + 1)
        var back = [UInt8](repeating: 0, count: frames * (count + 1))
        for f in 0..<frames {
            let top = best.indices.min { best[$0] < best[$1] }!
            let move = best[top] + jump, quiet = rms[f] < gate
            var next = best
            for s in 0...count {
                let stay = best[s] <= move
                back[f * (count + 1) + s] = UInt8(stay ? s : top)
                next[s] = (stay ? best[s] : move) + (s == rest ? (quiet ? 0 : silent) : (quiet ? 1 : cost[f * count + s]))
            }
            let least = next.min()!
            best = next.map { $0 - least }  // keeps the totals small enough for Float on long songs
        }
        var path = [Int](repeating: rest, count: frames)
        var s = best.indices.min { best[$0] < best[$1] }!
        for f in stride(from: frames - 1, through: 0, by: -1) { path[f] = s; s = Int(back[f * (count + 1) + s]) }

        let rise = attack(x, frames: frames, offset: (window + maxLag) / 2)
        let sec = { (f: Int) in Double(f * hop + (window + maxLag) / 2) / rate }
        let least = Int((0.07 * rate / Double(hop)).rounded())
        var out: [Note] = []
        var a = 0
        for f in 1...frames {
            let same = f < frames && path[f] == path[a]
            // the same pitch played again shows as a fresh attack
            let again = same && path[a] != rest && f - a >= least && rise[f] > 5 && rise[f] >= rise[f - 1] && (f + 1 >= frames || rise[f] > rise[f + 1])
            guard !same || again else { continue }
            if path[a] != rest, f - a >= least { out.append(Note(start: sec(a), length: Double((f - a) * hop) / rate, midi: low + path[a])) }
            a = f
        }
        return out
    }

    /// How much the (brighter part of the) sound jumps up at each frame, in dB.
    private static func attack(_ x: [Float], frames: Int, offset: Int) -> [Float] {
        var e = [Float](repeating: 0, count: frames)
        for f in 0..<frames {
            let o = f * hop + offset - 64
            var s: Float = 0
            for i in max(1, o)..<min(x.count, o + 128) { let v = x[i] - x[i - 1]; s += v * v }
            e[f] = s
        }
        let floor = (e.max() ?? 0) * 1e-5 + 1e-12
        let db = e.map { 10 * log10($0 + floor) }
        return (0..<frames).map { $0 < 3 ? 0 : db[$0] - min(db[$0 - 1], db[$0 - 2], db[$0 - 3]) }
    }
}

// MARK: - beats

/// The time of every beat, following small tempo changes (a fixed BPM slides off the bar lines within a minute on live playing).
enum BeatGrid {
    static let hop = 441  // 10 ms

    static func position(_ frame: Double, in b: [Double]) -> Double {
        guard b.count > 1 else { return 0 }
        var lo = 0, hi = b.count - 1
        if frame <= b[0] { return (frame - b[0]) / (b[1] - b[0]) }
        if frame >= b[hi] { return Double(hi) + (frame - b[hi]) / (b[hi] - b[hi - 1]) }
        while hi - lo > 1 { let m = (lo + hi) / 2; if b[m] <= frame { lo = m } else { hi = m } }
        return Double(lo) + (frame - b[lo]) / (b[hi] - b[lo])
    }

    static func track(drums: [Float], others: [Float], bpm: Double) -> [Double] {
        var s = strength(drums)
        let g = strength(others)
        let level = loudness(drums)
        let typical = level.sorted()[level.count / 2], loudest = level.max() ?? 0
        for f in s.indices where level[f] < max(typical * 0.05, loudest * 1e-4) { s[f] = 0.6 * g[min(g.count - 1, f + 3)] }
        return track(s, bpm: bpm)
    }

    /// Dynamic programming (after Ellis, 2007): beats on strong onsets, spaced as evenly as the playing allows.
    static func track(_ o: [Double], bpm: Double) -> [Double] {
        guard bpm > 0, !o.isEmpty else { return [] }
        let fr = kSampleRate / Double(hop)
        let guess = 60 / bpm * fr
        guard o.count > Int(guess * 20) else { return stride(from: 0, to: Double(o.count * hop), by: 60 / bpm * kSampleRate).map { $0 } }
        // the exact period, within 3%, from how well the song lines up with itself 4, 8 and 16 beats later
        var period = guess, top = -1.0
        for k in -30...30 {
            let p = guess * (1 + Double(k) * 0.001)
            var sum = 0.0
            for m in [4.0, 8, 16] {
                let lag = p * m, l = Int(lag), w = lag - Double(l)
                var a = 0.0
                for i in 0..<max(0, o.count - l - 1) { a += o[i] * ((1 - w) * o[i + l] + w * o[i + l + 1]) }
                sum += a / (Double(o.count) - lag)
            }
            if sum > top { top = sum; period = p }
        }
        let lo = Int((period * 0.8).rounded()), hi = Int((period * 1.2).rounded())
        let penalty = (lo...hi).map { 400 * pow(log(Double($0) / period), 2) }
        var c = [Double](repeating: 0, count: o.count)
        var from = [Int](repeating: -1, count: o.count)
        for f in o.indices {
            var b = 0.0, at = -1
            for l in lo...hi where f - l >= 0 {
                let v = c[f - l] - penalty[l - lo]
                if at < 0 || v > b { b = v; at = f - l }
            }
            c[f] = o[f] + (at >= 0 && b > 0 ? b : 0)
            from[f] = at >= 0 && b > 0 ? at : -1
        }
        var f = (max(0, o.count - hi)..<o.count).max { c[$0] < c[$1] }!
        var out: [Double] = []
        while f >= 0 { out.append(Double(f * hop)); f = from[f] }
        return out.reversed()
    }

    /// Jumps in loudness every 10 ms, for the low end and the bright end together.
    static func strength(_ x: [Float]) -> [Double] {
        let n = x.count / hop
        guard n > 4 else { return [Double](repeating: 0, count: max(1, n)) }
        var lowE = [Double](repeating: 0, count: n), highE = lowE
        var lp: Float = 0, prev: Float = 0
        x.withUnsafeBufferPointer { p in
            for f in 0..<n {
                var a: Float = 0, b: Float = 0
                for i in (f * hop)..<((f + 1) * hop) {
                    let v = p[i]
                    lp += 0.02 * (v - lp)
                    let d = v - prev
                    prev = v
                    a += lp * lp; b += d * d
                }
                lowE[f] = Double(a); highE[f] = Double(b)
            }
        }
        var out = [Double](repeating: 0, count: n)
        for e in [lowE, highE] {
            let floor = (e.max() ?? 0) * 1e-4 + 1e-12
            let l = e.map { log10($0 + floor) }
            for f in 2..<n { out[f] += max(0, l[f] - (l[f - 1] + l[f - 2]) / 2) }
        }
        let mean = out.reduce(0, +) / Double(n)
        let sd = (out.reduce(0) { $0 + ($1 - mean) * ($1 - mean) } / Double(n)).squareRoot()
        return sd > 0 ? out.map { $0 / sd } : out
    }

    /// Loudness averaged over the 4 seconds around each 10 ms step.
    private static func loudness(_ x: [Float]) -> [Double] {
        let n = max(1, x.count / hop)
        var sums = [0.0]
        for f in 0..<n {
            var v: Float = 0
            let a = f * hop, z = min(x.count, a + hop)
            if a < z { vDSP_svesq(Array(x[a..<z]), 1, &v, vDSP_Length(z - a)) }
            sums.append(sums[f] + Double(v))
        }
        return (0..<n).map { f in
            let a = max(0, f - 200), b = min(n, f + 200)
            return (sums[b] - sums[a]) / Double(b - a)
        }
    }
}

// MARK: - where to play it

enum BassTuning: String, CaseIterable, Identifiable {
    case auto, standard, dropD, fiveString
    var id: String { rawValue }
    var label: String {
        switch self {
        case .auto: return "Choose for me"
        case .standard: return "4-string (E A D G)"
        case .dropD: return "4-string, drop D"
        case .fiveString: return "5-string (B E A D G)"
        }
    }
    /// Open strings, lowest first.
    var open: [Int] {
        switch self {
        case .auto, .standard: return [28, 33, 38, 43]
        case .dropD: return [26, 33, 38, 43]
        case .fiveString: return [23, 28, 33, 38, 43]
        }
    }
    var names: [String] {
        switch self {
        case .auto, .standard: return ["E", "A", "D", "G"]
        case .dropD: return ["D", "A", "D", "G"]
        case .fiveString: return ["B", "E", "A", "D", "G"]
        }
    }

    /// The simplest bass that reaches the low notes. A stray one or two are more likely mistakes than a different bass.
    func resolved(for notes: [Int]) -> BassTuning {
        guard self == .auto else { return self }
        let few = max(1, notes.count / 50)
        if notes.filter({ $0 < 28 }).count <= few { return .standard }
        return notes.filter { $0 < 26 }.count <= few ? .dropD : .fiveString
    }
}

struct FretSpot: Equatable { var string: Int; var fret: Int }

enum BassFingering {
    /// String and fret for each note, keeping the hand as still as it can. Notes the bass can't reach move an octave.
    static func spots(_ midi: [Int], tuning: BassTuning) -> [FretSpot] {
        let open = tuning.open, frets = 20
        struct State { var cost: Double; var hand: Int; var from: Int }
        var table: [[State]] = []
        var choices: [[FretSpot]] = []
        for (k, note) in midi.enumerated() {
            var m = note
            while m < open[0] { m += 12 }
            while m > open[open.count - 1] + frets { m -= 12 }
            let c = open.indices.compactMap { s in (0...frets).contains(m - open[s]) ? FretSpot(string: s, fret: m - open[s]) : nil }
            var row: [State] = []
            for spot in c {
                let own = 0.12 * Double(spot.fret)
                guard k > 0 else { row.append(State(cost: own, hand: max(1, spot.fret), from: -1)); continue }
                var b = State(cost: .infinity, hand: 1, from: 0)
                for (j, p) in table[k - 1].enumerated() {
                    let move = spot.fret == 0 ? 0 : Double(abs(spot.fret - p.hand))
                    let v = p.cost + own + (move <= 3 ? move * 0.2 : 0.6 + (move - 3) * 0.8) + 0.25 * Double(abs(spot.string - choices[k - 1][j].string))
                    if v < b.cost { b = State(cost: v, hand: spot.fret == 0 ? p.hand : spot.fret, from: j) }
                }
                row.append(b)
            }
            choices.append(c); table.append(row)
        }
        guard let last = table.last else { return [] }
        var j = last.indices.min { last[$0].cost < last[$1].cost }!
        var out: [FretSpot] = []
        for k in stride(from: midi.count - 1, through: 0, by: -1) { out.append(choices[k][j]); j = max(0, table[k][j].from) }
        return out.reversed()
    }
}

// MARK: - how to write it

/// One symbol on the page: a note or rest with a length that has a name (sixteenths: 1, 2, 3, 4, 6, 8, 12 or 16).
struct ScoreItem: Equatable {
    var at: Int              // sixteenths from the bar line
    var length: Int
    var note: Int?           // index into the chart's notes, nil for a rest
    var tiedFromPrevious = false
    var tiedToNext = false
}

enum BassNotation {
    /// Bars of symbols. Long notes are split and tied at bar lines and where a reader needs to see the beat.
    static func bars(_ chart: BassChart) -> (first: Int, bars: [[ScoreItem]]) {
        let per = chart.beatsPerBar * 4, origin = chart.phase * 4
        guard let lastNote = chart.notes.last else { return (0, []) }
        func bar(_ q: Int) -> Int { Int((Double(q - origin) / Double(per)).rounded(.down)) }
        let first = min(0, bar(chart.notes[0].start)), last = max(first, bar(lastNote.end - 1))
        var out = [[ScoreItem]](repeating: [], count: last - first + 1)
        var cursor = first * per + origin
        func add(from: Int, to: Int, note: Int?) {
            var q = from
            while q < to {
                let b = bar(q), at = q - origin - b * per
                let len = piece(at: at, left: min(to - q, per - at), rest: note == nil)
                out[b - first].append(ScoreItem(at: at, length: len, note: note, tiedFromPrevious: note != nil && q > from, tiedToNext: note != nil && q + len < to))
                q += len
            }
        }
        for (k, n) in chart.notes.enumerated() {
            add(from: cursor, to: n.start, note: nil)
            add(from: max(cursor, n.start), to: n.end, note: k)
            cursor = max(cursor, n.end)
        }
        add(from: cursor, to: (last + 1) * per + origin, note: nil)
        return (first, out)
    }

    static func piece(at: Int, left: Int, rest: Bool) -> Int {
        let inBeat = at % 4
        if inBeat != 0 {
            if inBeat == 2, left >= 4, !rest { return 4 }  // the everyday off-beat quarter
            return min(left, 4 - inBeat)
        }
        let sizes = rest ? [16, 8, 4, 2, 1] : [16, 12, 8, 6, 4, 3, 2, 1]
        // a half rest only on the 1 or 3, a whole rest only for a whole bar
        return sizes.first { $0 <= left && (!rest || $0 < 8 || at % $0 == 0) } ?? 1
    }

    /// Sharps (+) or flats (-) in the key that fits the notes best.
    static func keySignature(_ notes: [(midi: Int, length: Int)]) -> Int {
        var w = [Double](repeating: 0, count: 12)
        for n in notes { w[BassTranscriber.mod(n.midi, 12)] += Double(min(n.length, 8)) }
        let scale: Set<Int> = [0, 2, 4, 5, 7, 9, 11]
        func fit(_ s: Int) -> Double {
            let tonic = BassTranscriber.mod(s * 7, 12)
            var v = 0.0
            for pc in 0..<12 where scale.contains(BassTranscriber.mod(pc - tonic, 12)) { v += w[pc] }
            // the home chord, major or its relative minor, separates keys that share the notes used
            v += 0.1 * (w[tonic] + w[(tonic + 9) % 12])
            return v - 0.001 * Double(abs(s))
        }
        return (-5...6).max { fit($0) < fit($1) } ?? 0
    }

    /// Letter (C = 0 … B = 6), accidental and octave for a pitch, spelled the way the key would.
    static func spell(_ midi: Int, key: Int) -> (letter: Int, accidental: Int, octave: Int) {
        let pc = BassTranscriber.mod(midi, 12), octave = (midi - pc) / 12 - 1
        let naturals = [0, 2, 4, 5, 7, 9, 11]
        if let l = naturals.firstIndex(of: pc) { return (l, 0, octave) }
        if key >= 0 { return (naturals.firstIndex(of: pc - 1)!, 1, octave) }
        return (naturals.firstIndex(of: pc + 1)!, -1, octave)
    }

    /// Letters the key signature alters, in writing order.
    static func signatureLetters(_ key: Int) -> [Int] {
        let sharps = [3, 0, 4, 1, 5, 2, 6]
        return key >= 0 ? Array(sharps.prefix(key)) : Array(sharps.reversed().prefix(-key))
    }
}
