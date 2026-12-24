import XCTest
@testable import YourBeat

/// Bass notes, beats, bars and finger positions, on made-up parts where the right answer is known.
final class BassScoreTests: XCTestCase {
    private struct Played { var t: Double; var d: Double; var m: Int }

    /// Plucked-string sound with a weak or strong fundamental.
    private func pluck(_ x: inout [Float], _ n: Played, fundamental: Double) {
        let f = BassPitch.hz(Double(n.m)), o = Int(n.t * kSampleRate), count = min(x.count - o, Int((n.d + 0.03) * kSampleRate))
        for h in 1..<12 where f * Double(h) < 3000 {
            let g = 0.4 * sin(.pi * Double(h) * 0.22) / Double(h) * (h == 1 ? fundamental : 1), decay = 1.2 + Double(h) * 0.9
            for i in 0..<max(0, count) {
                let u = Double(i) / kSampleRate
                x[o + i] += Float(g * sin(2 * .pi * f * Double(h) * u + 0.7 * Double(h)) * exp(-u * decay) * min(1, u / 0.004) * (u > n.d ? max(0, 1 - (u - n.d) / 0.03) : 1))
            }
        }
    }

    private func line(step: Double, seconds: Double) -> [Played] {
        let pitches = [33, 33, 40, 36, 31, 31, 38, 35, 29, 41, 36, 28, 45, 43, 40, 52]
        return stride(from: 0.5, to: seconds - 1, by: step).enumerated().map { Played(t: $1, d: step * 0.85, m: pitches[$0 % pitches.count]) }
    }

    func testFindsNotes() {
        for (name, step, fundamental) in [("quarters", 0.5, 1.0), ("eighths", 0.25, 1.0), ("eighths, weak fundamental", 0.25, 0.3)] {
            let ref = line(step: step, seconds: 12)
            var x = [Float](repeating: 0, count: Int(12 * kSampleRate))
            for n in ref { pluck(&x, n, fundamental: fundamental) }
            let got = BassPitch.notes(x)
            let hits = ref.filter { r in got.contains { $0.midi == r.m && abs($0.start - r.t) < 0.06 } }.count
            print("bass test: \(name): \(hits) of \(ref.count) right, \(got.count) found")
            XCTAssertGreaterThanOrEqual(hits, ref.count * 9 / 10, name)
            XCTAssertLessThanOrEqual(got.count, ref.count * 11 / 10 + 1, name)
        }
        XCTAssertTrue(BassPitch.notes([Float](repeating: 0, count: 200_000)).isEmpty)
        XCTAssertTrue(BassPitch.notes([]).isEmpty)
    }

    func testBeatsFollowADrummerWhoSpeedsUp() {
        // 118 to 122 BPM over 40 seconds; one fixed tempo ends up most of a beat out
        var times: [Double] = [], t = 0.4
        while t < 40 { times.append(t); t += 60 / (118 + 4 * t / 40) }
        var drums = [Float](repeating: 0, count: Int(41 * kSampleRate))
        for b in times {
            let o = Int(b * kSampleRate)
            for i in 0..<4000 { let u = Double(i) / kSampleRate; drums[o + i] += Float(0.6 * sin(2 * .pi * 70 * u) * exp(-u * 25)) + Float.random(in: -0.2...0.2) * Float(exp(-u * 80)) }
        }
        let beats = BeatGrid.track(drums: drums, others: [Float](repeating: 0, count: drums.count), bpm: 119.5).map { $0 / kSampleRate }
        let good = times.filter { b in beats.contains { abs($0 - b) < 0.035 } }.count
        print("bass test: beats \(good) of \(times.count) within 35 ms, \(beats.count) found")
        XCTAssertGreaterThanOrEqual(good, times.count * 95 / 100)
        XCTAssertLessThanOrEqual(abs(beats.count - times.count), 2)
    }

    func testNotesLandOnTheRightBeat() throws {
        // chord roots on beat 3 of the tracked beats, played 40 ms late: bar lines should move there and the lateness go
        let beats = (0..<64).map { Double($0) * 0.5 * kSampleRate }
        var notes: [BassPitch.Note] = []
        for bar in 0..<14 {
            let t = 1 + Double(bar) * 2 + 0.04, root = [33, 29, 36, 31][bar % 4]
            notes += [.init(start: t, length: 0.9, midi: root), .init(start: t + 1, length: 0.2, midi: root), .init(start: t + 1.25, length: 0.7, midi: root)]
        }
        let c = try XCTUnwrap(BassTranscriber.quantize(notes, beats: beats, beatsPerBar: 4, beatOne: nil))
        XCTAssertEqual(c.phase, 2)
        XCTAssertEqual(c.notes.prefix(3).map(\.start), [8, 16, 18])
        XCTAssertEqual(c.notes.map(\.midi), notes.map(\.midi))
        let marked = try XCTUnwrap(BassTranscriber.quantize(notes, beats: beats, beatsPerBar: 4, beatOne: Int64(1.5 * kSampleRate)))
        XCTAssertEqual(marked.phase, 3)
        // positions and frames are each other's inverse
        XCTAssertEqual(c.position(of: c.frame(at: 10.25)), 10.25, accuracy: 0.001)
        XCTAssertEqual(c.position(of: c.frame(at: -1.5)), -1.5, accuracy: 0.001)
    }

    func testEveryBarAddsUp() {
        var rng = SystemRandomNumberGenerator()
        for bpb in [3, 4, 5] {
            for phase in 0..<bpb {
                var notes: [BassChart.Note] = [], q = Int.random(in: 0...9, using: &rng)
                for _ in 0..<80 { let e = q + Int.random(in: 1...23, using: &rng); notes.append(.init(start: q, end: e, midi: 33)); q = e + [0, 0, 2, 5].randomElement(using: &rng)! }
                let r = BassNotation.bars(BassChart(beats: [0, 22050], beatsPerBar: bpb, phase: phase, notes: notes))
                for bar in r.bars {
                    XCTAssertEqual(bar.map(\.length).reduce(0, +), bpb * 4)
                    var at = 0
                    for i in bar { XCTAssertEqual(i.at, at); at += i.length; XCTAssertTrue([1, 2, 3, 4, 6, 8, 12, 16].contains(i.length)) }
                }
                let heads = r.bars.flatMap { $0 }.filter { $0.note != nil && !$0.tiedFromPrevious }.count
                XCTAssertEqual(heads, notes.count)
            }
        }
    }

    func testFingering() {
        let std = BassFingering.spots([28, 33, 38, 43], tuning: .standard)
        XCTAssertEqual(std, [0, 1, 2, 3].map { FretSpot(string: $0, fret: 0) })
        let run = [36, 38, 40, 41, 43, 45, 47, 48]  // C major scale
        let spots = BassFingering.spots(run, tuning: .standard)
        for (m, s) in zip(run, spots) { XCTAssertEqual(BassTuning.standard.open[s.string] + s.fret, m) }
        XCTAssertLessThanOrEqual(spots.map(\.fret).max()!, 7)
        XCTAssertEqual(BassFingering.spots([20, 90], tuning: .standard).count, 2)  // out of reach: moved, not dropped
        XCTAssertEqual(BassTuning.auto.resolved(for: [33, 36, 28]), .standard)
        XCTAssertEqual(BassTuning.auto.resolved(for: [26, 26, 26, 33]), .dropD)
        XCTAssertEqual(BassTuning.auto.resolved(for: [23, 24, 23, 33]), .fiveString)
    }

    func testKeysAndSpelling() {
        let scale = [0, 2, 4, 5, 7, 9, 11, 0, 7]
        XCTAssertEqual(BassNotation.keySignature(scale.map { (midi: 36 + $0, length: 4) }), 0)
        XCTAssertEqual(BassNotation.keySignature(scale.map { (midi: 31 + $0, length: 4) }), 1)   // G
        XCTAssertEqual(BassNotation.keySignature(scale.map { (midi: 39 + $0, length: 4) }), -3)  // E flat
        XCTAssertTrue(BassNotation.spell(28, key: 0) == (2, 0, 1))
        XCTAssertTrue(BassNotation.spell(30, key: 2) == (3, 1, 1))   // F sharp
        XCTAssertTrue(BassNotation.spell(34, key: -2) == (6, -1, 1)) // B flat
        XCTAssertEqual(BassNotation.signatureLetters(2), [3, 0])
        XCTAssertEqual(BassNotation.signatureLetters(-2), [6, 2])
    }
}
