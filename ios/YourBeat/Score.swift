import Foundation

/// The parts YourBeat can write down.
enum ScorePart: String, CaseIterable, Identifiable {
    case bass, guitar, drums
    var id: String { rawValue }
    var stem: Stem { self == .bass ? .bass : self == .guitar ? .guitar : .drums }
    var name: String { stem.name }
}

/// The beats and bar lines of a song, shared by every written part so they always agree.
struct ScoreGrid: Codable, Equatable {
    static let currentVersion = 1

    var version = ScoreGrid.currentVersion
    /// Ties the saved parts to these beats: parts written on older beats are found again.
    var id = UUID().uuidString
    /// The tempo the beats were tracked from. A different tempo means tracking again.
    var bpm: Double
    /// Frame of every beat. Tracked from the playing, so it follows a band that speeds up or slows down.
    var beats: [Int64]
    var beatsPerBar: Int
    /// Which beat (0..<beatsPerBar) is the first "beat 1".
    var phase: Int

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

    static func url(_ songId: String) -> URL { Paths.dir(songId).appendingPathComponent("grid.json") }

    static func load(_ songId: String, bpm: Double, beatsPerBar: Int) -> ScoreGrid? {
        guard let d = try? Data(contentsOf: url(songId)), let g = try? JSONDecoder().decode(ScoreGrid.self, from: d),
              g.version == currentVersion, g.beats.count > 1, g.beatsPerBar == max(1, beatsPerBar),
              abs(g.bpm - bpm) < bpm * 0.005 else { return nil }
        return g
    }

    func save(_ songId: String) { if let d = try? JSONEncoder().encode(self) { try? d.write(to: ScoreGrid.url(songId), options: .atomic) } }

    /// Forgets every written part of a song (its stems changed).
    static func clear(_ songId: String) {
        try? FileManager.default.removeItem(at: url(songId))
        try? FileManager.default.removeItem(at: DrumChart.url(songId))
        for p in ScorePart.allCases { try? FileManager.default.removeItem(at: ScoreChart.url(songId, p)) }
    }
}

/// One part written down: which notes, on which sixteenth of which beat. Notes that start together are a chord.
struct ScoreChart: Codable, Equatable {
    static let currentVersion = 2

    struct Note: Codable, Equatable {
        var start: Int      // sixteenths from the first tracked beat
        var end: Int
        var midi: Int       // as it sounds (a bass's low E = 28); for drums, the General MIDI drum number
    }

    var version = ScoreChart.currentVersion
    var gridID: String
    var notes: [Note]

    static func url(_ songId: String, _ part: ScorePart) -> URL { Paths.dir(songId).appendingPathComponent(part.rawValue + ".json") }

    static func load(_ songId: String, _ part: ScorePart, grid: ScoreGrid) -> ScoreChart? {
        guard let d = try? Data(contentsOf: url(songId, part)), let c = try? JSONDecoder().decode(ScoreChart.self, from: d),
              c.version == currentVersion, c.gridID == grid.id else { return nil }
        return c
    }

    func save(_ songId: String, _ part: ScorePart) {
        if let d = try? JSONEncoder().encode(self) { try? d.write(to: ScoreChart.url(songId, part), options: .atomic) }
    }
}

/// Listens to the stems and writes a part down: beats first, then notes, then the notes onto the beats.
enum ScoreFinder {
    struct Request {
        var songId: String
        var length: Int64
        var bpm: Double
        var beatsPerBar: Int
        var beatOffset: Int64
        /// You set the tempo yourself, so the first beat is where you put it.
        var beatOneIsYours: Bool
    }

    /// The part and the beats it's written on. An empty chart means there's nothing to write down.
    static func find(_ part: ScorePart, _ r: Request, again: Bool = false) throws -> (grid: ScoreGrid, chart: ScoreChart) {
        func read(_ s: Stem) throws -> [Float] { try GameScorer.readMono([Paths.stem(r.songId, s.rawValue)], from: 0, count: r.length) }
        var grid = again ? nil : ScoreGrid.load(r.songId, bpm: r.bpm, beatsPerBar: r.beatsPerBar)
        if grid == nil {
            // the bass and drums decide where the bars start, so both are written down on the way
            let bass = try read(.bass), drums = try read(.drums)
            var others = try read(.guitar)
            for i in others.indices { others[i] += bass[i] }
            var beats = BeatGrid.track(drums: drums, others: others, bpm: r.bpm)
            others = []
            if beats.count < 8 {  // nothing to follow: a steady beat from the tempo
                let step = 60 / r.bpm * kSampleRate
                beats = Array(stride(from: Double(r.beatOffset).truncatingRemainder(dividingBy: step), to: Double(r.length) + step, by: step))
            }
            let low = Quantizer.melody(BassPitch.notes(bass), beats: beats)
            let hits = Quantizer.drums(DrumTranscriber.hits(drums), beats: beats)
            let bpb = max(1, r.beatsPerBar)
            let phase = r.beatOneIsYours
                ? mod(Int(BeatGrid.position(Double(r.beatOffset), in: beats).rounded()), bpb)
                : Quantizer.firstBeat(bass: low, drums: hits, beatsPerBar: bpb)
            let g = ScoreGrid(bpm: r.bpm, beats: beats.map { Int64($0) }, beatsPerBar: bpb, phase: phase)
            g.save(r.songId)
            ScoreChart(gridID: g.id, notes: low.count > 3 ? low : []).save(r.songId, .bass)
            ScoreChart(gridID: g.id, notes: hits.count > 3 ? hits : []).save(r.songId, .drums)
            grid = g
        }
        let g = grid!
        if let c = ScoreChart.load(r.songId, part, grid: g) { return (g, c) }
        let beats = g.beats.map(Double.init)
        let notes: [ScoreChart.Note]
        switch part {
        case .bass: notes = Quantizer.melody(BassPitch.notes(try read(.bass)), beats: beats)
        case .drums: notes = Quantizer.drums(DrumTranscriber.hits(try read(.drums)), beats: beats)
        case .guitar: notes = Quantizer.chords(try GuitarTranscriber.notes(try read(.guitar)), beats: beats)
        }
        let c = ScoreChart(gridID: g.id, notes: notes.count > 3 ? notes : [])
        c.save(r.songId, part)
        return (g, c)
    }

    static func mod(_ a: Int, _ n: Int) -> Int { ((a % n) + n) % n }
}

/// A note as it was played, before it's put on the beat.
struct PlayedNote: Equatable { var start: Double; var length: Double; var midi: Int }  // seconds

/// Puts played notes on sixteenths of the beat.
enum Quantizer {
    /// Finds the nearest sixteenth, leaning towards beats and eighths, which are far more common.
    struct Snap {
        /// How far (in beats) the player sits behind or ahead of the drums, by feel or because low notes take time to build.
        let lag: Double

        init(_ positions: [Double]) {
            var re = 0.0, im = 0.0
            for p in positions { re += cos(4 * .pi * p); im += sin(4 * .pi * p) }
            let steady = positions.isEmpty ? 0 : (re * re + im * im).squareRoot() / Double(positions.count)
            lag = steady > 0.2 ? min(0.2, max(-0.2, atan2(im, re) / (4 * .pi))) : 0
        }

        func callAsFunction(_ p: Double) -> Int {
            let v = (p - lag) * 4, lo = Int(v.rounded(.down))
            func cost(_ q: Int) -> Double { abs(v - Double(q)) + (q & 1 != 0 ? 0.35 : q & 2 != 0 ? 0.08 : 0) }
            return cost(lo) <= cost(lo + 1) ? lo : lo + 1
        }

        func end(_ p: Double) -> Int { Int(((p - lag) * 4).rounded()) }
    }

    private static func position(_ sec: Double, _ beats: [Double]) -> Double { BeatGrid.position(sec * kSampleRate, in: beats) }

    /// One note at a time.
    static func melody(_ notes: [PlayedNote], beats: [Double]) -> [ScoreChart.Note] {
        guard beats.count > 1, !notes.isEmpty else { return [] }
        let pos = notes.map { position($0.start, beats) }
        let snap = Snap(pos)
        var out: [ScoreChart.Note] = []
        var held: [Double] = []
        for (k, n) in notes.enumerated() {
            let q = snap(pos[k])
            let e = max(q + 1, snap.end(position(n.start + n.length, beats)))
            if let l = out.last, l.start >= q {
                // two notes on one sixteenth: keep the longer
                if held[held.count - 1] < n.length { out[out.count - 1].midi = n.midi; out[out.count - 1].end = max(l.start + 1, e); held[held.count - 1] = n.length }
                continue
            }
            if let l = out.last, l.end > q || q - l.end <= 1 { out[out.count - 1].end = q }  // no overlaps, no tiny gaps
            out.append(.init(start: q, end: e, midi: n.midi)); held.append(n.length)
        }
        return out
    }

    /// Several notes at a time. Notes struck together (a strum takes a moment) share a start and an end; a chord is
    /// written until the next one starts, though on the guitar it may well ring on.
    static func chords(_ notes: [PlayedNote], beats: [Double]) -> [ScoreChart.Note] {
        guard beats.count > 1, !notes.isEmpty else { return [] }
        let sorted = notes.sorted { ($0.start, $0.midi) < ($1.start, $1.midi) }
        var groups: [[PlayedNote]] = []
        for n in sorted {
            if let first = groups.last?.first, n.start - first.start < 0.05 { groups[groups.count - 1].append(n) } else { groups.append([n]) }
        }
        let pos = groups.map { g in position(g.map(\.start).reduce(0, +) / Double(g.count), beats) }
        let snap = Snap(pos)
        var out: [(start: Int, end: Int, midi: Set<Int>)] = []
        for (k, g) in groups.enumerated() {
            var q = snap(pos[k])
            if let l = out.last { q = max(q, l.start) }
            let e = max(q + 1, g.map { snap.end(position($0.start + $0.length, beats)) }.max()!)
            if let l = out.last, l.start == q {
                out[out.count - 1].midi.formUnion(g.map(\.midi)); out[out.count - 1].end = max(l.end, e)
                continue
            }
            if let l = out.last, l.end > q || q - l.end <= 1 { out[out.count - 1].end = q }
            out.append((q, e, Set(g.map(\.midi))))
        }
        return out.flatMap { c in c.midi.sorted().map { ScoreChart.Note(start: c.start, end: c.end, midi: $0) } }
    }

    /// Drum hits last until the next hit, or to the end of the beat: a drum has no length of its own to write.
    static func drums(_ hits: [DrumHit], beats: [Double]) -> [ScoreChart.Note] {
        guard beats.count > 1, !hits.isEmpty else { return [] }
        let pos = hits.map { position($0.time, beats) }
        let snap = Snap(pos)
        var at: [Int: Set<Drum>] = [:]
        for (k, h) in hits.enumerated() { at[snap(pos[k]), default: []].insert(h.drum) }
        let cymbals: Set<Drum> = [.closedHat, .openHat, .crash]
        func ticks(_ q: Int) -> Bool { !(at[q] ?? []).isDisjoint(with: [.closedHat, .openHat]) }
        // a louder drum hides a hi-hat that keeps going on both sides of it, even a few in a row
        func hides(_ q: Int) -> Bool { at[q].map { $0.isDisjoint(with: cymbals) && !$0.isDisjoint(with: [.kick, .snare]) } ?? false }
        var covered: [Int] = []
        for step in [1, 2] {
            for q in at.keys where ticks(q) && hides(q + step) {
                var next = q + step
                while hides(next), next - q <= 4 * step { next += step }
                guard ticks(next), next - q <= 4 * step, (-8...8).filter({ ticks(q + $0 * step) }).count >= 5 else { continue }
                covered += Array(stride(from: q + step, to: next, by: step))
            }
        }
        for q in covered { at[q]!.insert(.closedHat) }
        let starts = at.keys.sorted()
        var out: [ScoreChart.Note] = []
        for (k, q) in starts.enumerated() {
            var d = at[q]!
            if d.contains(.crash) { d.subtract([.closedHat, .openHat]) } else if d.contains(.openHat) { d.remove(.closedHat) }
            let beatEnd = (Int((Double(q) / 4).rounded(.down)) + 1) * 4
            let end = min(beatEnd, k + 1 < starts.count ? starts[k + 1] : beatEnd)
            for x in d.sorted(by: { $0.rawValue < $1.rawValue }) { out.append(.init(start: q, end: end, midi: x.rawValue)) }
        }
        return out
    }

    /// Which beat the bars start on: where the bass moves to a new note, with the snare on 2 and 4 and the kick on 1.
    static func firstBeat(bass: [ScoreChart.Note], drums: [ScoreChart.Note], beatsPerBar bpb: Int) -> Int {
        guard bpb > 1 else { return 0 }
        func share(_ v: [Double]) -> [Double] { let s = v.reduce(0, +); return s > 0 ? v.map { $0 / s } : v }
        var low = [Double](repeating: 0, count: bpb), hits = low
        var prev = -1
        for n in bass {
            if n.midi % 12 != prev, n.start % 4 == 0 { low[ScoreFinder.mod(n.start / 4, bpb)] += 1 + min(1, Double(n.end - n.start) / 8) }
            prev = n.midi % 12
        }
        for n in drums where n.start % 4 == 0 {
            let b = n.start / 4
            switch Drum(rawValue: n.midi) {
            case .snare where bpb == 4: hits[ScoreFinder.mod(b - 1, 4)] += 1; hits[ScoreFinder.mod(b - 3, 4)] += 1
            case .kick: hits[ScoreFinder.mod(b, bpb)] += 0.5
            case .crash: hits[ScoreFinder.mod(b, bpb)] += 3
            default: break
            }
        }
        let a = share(low), b = share(hits)
        return (0..<bpb).max { a[$0] + b[$0] < a[$1] + b[$1] } ?? 0
    }
}
