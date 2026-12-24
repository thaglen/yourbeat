import XCTest
import AVFoundation
import SwiftUI
@testable import YourBeat

/// Drums and guitar, on made-up parts where the right answer is known.
final class ScoreTests: XCTestCase {
    /// The same "random" numbers every time.
    private struct Rng { var s: UInt32 = 1; mutating func next() -> Double { s = s &* 1_664_525 &+ 1_013_904_223; return Double(s) / 4_294_967_296 } }

    private func hit(_ x: inout [Float], _ t: Double, _ d: Drum, _ rng: inout Rng) {
        let o = Int(t * kSampleRate), count = Int(kSampleRate * (d == .crash || d == .openHat ? 1.2 : 0.35))
        var ph = 0.0, ph2 = 0.0, body = 0.0, hp = 0.0, p = 0.0
        for i in 0..<count where o + i < x.count {
            let u = Double(i) / kSampleRate, n = rng.next() * 2 - 1
            var v = 0.0
            switch d {
            case .kick:
                ph += 2 * .pi * (55 + 90 * exp(-u * 45)) / kSampleRate
                v = 0.9 * sin(ph) * exp(-u * 14) + 0.12 * n * exp(-u * 300)
            case .snare:
                ph += 2 * .pi * 190 / kSampleRate; ph2 += 2 * .pi * 304 / kSampleRate; body += 0.5 * (n - body)
                v = 0.4 * (sin(ph) + 0.5 * sin(ph2)) * exp(-u * 25) + 0.5 * (0.7 * body + 0.3 * n) * exp(-u * 18)
            case .floorTom, .midTom, .highTom:
                ph += 2 * .pi * ((d == .floorTom ? 90 : d == .midTom ? 130 : 190) + 30 * exp(-u * 30)) / kSampleRate
                v = 0.7 * sin(ph) * exp(-u * 9) + 0.08 * n * exp(-u * 150)
            case .closedHat, .openHat, .crash:
                let e = n - p; p = n; hp = 0.45 * (hp + e)
                v = (d == .crash ? 0.5 : 0.28) * hp * exp(-u * (d == .closedHat ? 45 : d == .openHat ? 6 : 3))
            }
            x[o + i] += Float(v * min(1, Double(i) / 20))
        }
    }

    /// Rock beat with an open hi-hat, a crash every 4 bars and a tom fill before it. Hits on sixteenths from `start`.
    private func groove(bpm: Double, bars: Int, start: Double) -> (audio: [Float], hits: [(q: Int, t: Double, drum: Drum)]) {
        let six = 60 / bpm / 4
        var rng = Rng()
        var x = [Float](repeating: 0, count: Int((start + Double(bars * 16) * six + 1) * kSampleRate))
        var ref: [(q: Int, t: Double, drum: Drum)] = []
        for b in 0..<bars { for q in 0..<16 {
            let t = start + Double(b * 16 + q) * six + (rng.next() - 0.5) * 0.01
            var now: [Drum] = []
            let fill = b % 4 == 3 && q >= 12
            if [0, 8, 10].contains(q) { now.append(.kick) }
            if q == 4 || q == 12 && !fill { now.append(.snare) }
            if fill { now.append([.highTom, .highTom, .midTom, .floorTom][q - 12]) }
            else if q == 0 && b % 4 == 0 && b > 0 { now.append(.crash) }
            else if q == 14 { now.append(.openHat) } else if q % 2 == 0 { now.append(.closedHat) }
            for d in now { hit(&x, t, d, &rng); ref.append((b * 16 + q, t, d)) }
        } }
        return (x, ref)
    }

    func testFindsDrumHits() {
        let (x, ref) = groove(bpm: 110, bars: 16, start: 0.3)
        let got = DrumTranscriber.hits(x)
        let toms: Set<Drum> = [.highTom, .midTom, .floorTom]
        func kind(_ d: Drum) -> String { toms.contains(d) ? "tom" : [.closedHat, .openHat].contains(d) ? "hi-hat" : "\(d)" }
        for (name, least) in [("kick", 0.95), ("snare", 0.95), ("tom", 0.75), ("crash", 0.6), ("hi-hat", 0.5)] {
            let want = ref.filter { kind($0.drum) == name }, found = got.filter { kind($0.drum) == name }
            let right = want.filter { w in found.contains { abs($0.time - w.t) < 0.03 } }.count
            let wrong = found.filter { f in !want.contains { abs($0.t - f.time) < 0.03 } }.count
            print("score test: \(name): \(right) of \(want.count) right, \(wrong) extra")
            XCTAssertGreaterThanOrEqual(Double(right), least * Double(want.count), name)
            XCTAssertLessThanOrEqual(wrong, max(1, want.count / 10), name)
        }
        // hi-hats under a kick or snare can't be heard; writing the part down fills them in
        let written = Quantizer.drums(got, beats: (0..<70).map { (0.3 + Double($0) * 60 / 110) * kSampleRate })
        func hats(_ d: Int) -> Bool { d == Drum.closedHat.rawValue || d == Drum.openHat.rawValue }
        let want = Set(ref.filter { hats($0.drum.rawValue) }.map(\.q)), have = Set(written.filter { hats($0.midi) }.map(\.start))
        print("score test: hi-hats written: \(want.intersection(have).count) of \(want.count), \(have.subtracting(want).count) extra")
        XCTAssertGreaterThanOrEqual(want.intersection(have).count, want.count * 85 / 100)
        XCTAssertLessThanOrEqual(have.subtracting(want).count, 4)
        XCTAssertTrue(DrumTranscriber.hits([Float](repeating: 0, count: 200_000)).isEmpty)
        XCTAssertTrue(DrumTranscriber.hits([]).isEmpty)
    }

    func testDrumsOnTheBeat() {
        let beats = (0..<40).map { Double($0) * 0.5 * kSampleRate }
        var hits: [DrumHit] = []
        for b in 0..<32 {
            let t = Double(b) * 0.5
            hits.append(DrumHit(time: t, drum: b % 4 == 1 ? .kick : b % 2 == 0 ? .snare : .kick))  // bars start on the second beat
            if b % 2 == 1 { hits.append(DrumHit(time: t, drum: .closedHat)) }                          // hidden under the snare
            hits.append(DrumHit(time: t + 0.25, drum: .closedHat))
        }
        let n = Quantizer.drums(hits.sorted { $0.time < $1.time }, beats: beats)
        XCTAssertEqual(ScoreFinder.mod(Quantizer.firstBeat(bass: [], drums: n, beatsPerBar: 4), 2), 1)
        // the hidden hi-hats are filled in, and nothing crosses a beat
        XCTAssertGreaterThanOrEqual(n.filter { $0.midi == Drum.closedHat.rawValue }.count, 60)
        for x in n { XCTAssertEqual(x.start / 4, (x.end - 1) / 4); XCTAssertGreaterThan(x.end, x.start) }
    }

    func testStrumsBecomeChords() {
        let beats = (0..<40).map { Double($0) * 0.5 * kSampleRate }
        var notes: [PlayedNote] = []
        for b in 0..<16 { for (i, m) in [48, 52, 55, 60].enumerated() { notes.append(.init(start: Double(b) + Double(i) * 0.012, length: 1.1, midi: m)) } }
        let q = Quantizer.chords(notes, beats: beats)
        XCTAssertEqual(q.count, 64)
        XCTAssertEqual(Set(q.map(\.start)), Set((0..<16).map { $0 * 8 }))
        XCTAssertTrue(q.dropLast(4).allSatisfy { $0.end - $0.start == 8 })
    }

    func testGuitarFingering() {
        let std = GuitarTuning.standard
        let chords = [[40, 47, 52, 55, 59, 64], [48, 52, 55, 60, 64], [45, 52, 57], [41, 48, 53, 57, 60, 65], [76], [40, 41, 42, 43, 44, 45, 46, 47]]
        let got = GuitarFingering.spots(chords, tuning: std)
        XCTAssertEqual(got.count, chords.count)
        for g in got {
            XCTAssertFalse(g.midi.isEmpty)
            XCTAssertEqual(Set(g.spots.map(\.string)).count, g.spots.count)  // one note to a string
            for (m, s) in zip(g.midi, g.spots) { XCTAssertEqual(std.open[s.string] + s.fret, m) }
            let f = g.spots.map(\.fret).filter { $0 > 0 }
            XCTAssertLessThanOrEqual((f.max() ?? 0) - (f.min() ?? 0), 4)
        }
        XCTAssertEqual(got[0].spots.map(\.fret), [0, 2, 2, 0, 0, 0])     // E minor
        XCTAssertEqual(got[1].spots.map(\.fret), [3, 2, 0, 1, 0])        // C
        XCTAssertEqual(got[3].spots.map(\.fret), [1, 3, 3, 2, 1, 1])     // F
        XCTAssertEqual(GuitarTuning.auto.resolved(for: [40, 45, 64]), .standard)
        XCTAssertEqual(GuitarTuning.auto.resolved(for: [38, 38, 38, 45]), .dropD)
        XCTAssertEqual(GuitarFingering.spots([[20], [110]], tuning: std).count, 2)  // out of reach: moved, not dropped
    }

    /// A plucked string (Karplus-Strong).
    private func pluck(_ x: inout [Float], _ t: Double, _ d: Double, _ midi: Int, _ rng: inout Rng) {
        let period = kSampleRate / BassPitch.hz(Double(midi)) - 0.5, whole = Int(period), part = Float(period - Double(whole))
        var line = [Float](repeating: 0, count: whole + 1), soft: Float = 0, last: Float = 0, p = 0
        for i in line.indices { soft += 0.5 * (Float(rng.next() * 2 - 1) - soft); line[i] = soft }
        let o = Int(t * kSampleRate)
        for i in 0..<Int((d + 0.05) * kSampleRate) where o + i < x.count {
            // the oldest sample is whole + 1 behind, the next one whole behind
            let y = line[p] * part + line[(p + 1) % line.count] * (1 - part)
            line[p] = 0.9965 * 0.5 * (y + last)
            last = y
            p = (p + 1) % line.count
            let u = Double(i) / kSampleRate
            x[o + i] += 0.6 * y * Float(u > d ? max(0, 1 - (u - d) / 0.05) : 1)
        }
    }

    /// Drums, bass and guitar as files, from listening to the finished page: the whole way through, with the guitar model.
    @MainActor func testWritesDownASong() throws {
        let id = "score-test-\(UUID().uuidString)", bpm = 100.0, six = 60 / bpm / 4, bars = 12, start = 0.6
        try FileManager.default.createDirectory(at: Paths.dir(id), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: Paths.dir(id)) }
        let drums = groove(bpm: bpm, bars: bars, start: start).audio
        var bass = [Float](repeating: 0, count: drums.count), guitar = bass
        var rng = Rng(s: 7)
        let picks = [[45, 57, 60, 64], [48, 55, 60, 64], [43, 55, 59, 62], [50, 57, 62, 66]]
        var ref: [(q: Int, midi: Int)] = []
        for b in 0..<bars { for e in 0..<8 {
            let q = b * 16 + e * 2, t = start + Double(q) * six
            pluck(&bass, t, six * 1.8, [33, 36, 31, 38][b % 4], &rng)
            let m = picks[b % 4][[0, 1, 2, 3, 1, 3, 2, 1][e]]
            pluck(&guitar, t, six * 1.8, m, &rng)
            ref.append((q, m))
        } }
        for (s, x) in [(Stem.drums, drums), (.bass, bass), (.guitar, guitar)] {
            let url = Paths.dir(id).appendingPathComponent("stem\(s.rawValue).caf")
            let f = try AVAudioFile(forWriting: url, settings: audioSettings(for: url), commonFormat: .pcmFormatFloat32, interleaved: false)
            let b = AVAudioPCMBuffer(pcmFormat: floatStereo, frameCapacity: AVAudioFrameCount(x.count))!
            b.frameLength = AVAudioFrameCount(x.count)
            for ch in 0..<2 { for i in x.indices { b.floatChannelData![ch][i] = x[i] } }
            try f.write(from: b)
        }
        let r = ScoreFinder.Request(songId: id, length: Int64(drums.count), bpm: bpm, beatsPerBar: 4, beatOffset: 0, beatOneIsYours: false)
        let clock = Date()
        let (grid, chart) = try ScoreFinder.find(.guitar, r)
        print("score test: a \(Int(Double(drums.count) / kSampleRate)) s song took \(String(format: "%.1f", Date().timeIntervalSince(clock))) s")
        // bars start where the song's do
        let first = grid.position(of: Int64(start * kSampleRate))
        XCTAssertEqual(ScoreFinder.mod(Int(first.rounded()) - grid.phase, 4), 0)
        let zero = Int(first.rounded()) * 4
        let right = ref.filter { w in chart.notes.contains { $0.midi == w.midi && $0.start == zero + w.q } }.count
        print("score test: guitar \(right) of \(ref.count) notes on the right sixteenth, \(chart.notes.count) written")
        XCTAssertGreaterThanOrEqual(right, ref.count * 85 / 100)
        XCTAssertLessThanOrEqual(chart.notes.count, ref.count * 13 / 10)
        // the other parts share the beats, and are saved
        for part in ScorePart.allCases {
            XCTAssertNotNil(ScoreChart.load(id, part, grid: grid), part.name)
            let f = try ScoreFinder.find(part, r)
            XCTAssertEqual(f.grid, grid)
            let page = ScorePage(part: part, grid: grid, chart: f.chart, semitones: 0, bass: .auto, guitar: .auto)
            for bar in page.bars { XCTAssertEqual(bar.map(\.length).reduce(0, +), 16) }
            for e in page.events { for m in e.marks { XCTAssertTrue(page.lineNames.indices.contains(m.line)) } }
        }
        XCTAssertNil(ScoreGrid.load(id, bpm: 120, beatsPerBar: 4))
        ScoreGrid.clear(id)
        XCTAssertNil(ScoreGrid.load(id, bpm: bpm, beatsPerBar: 4))
    }
}
