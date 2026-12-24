import XCTest
@testable import YourBeat

/// Tempo detection on synthetic drum grooves (kick, snare on 2 and 4, eighth or sixteenth hi-hats, a little human timing).
final class TempoTests: XCTestCase {
    private func groove(bpm: Double, seconds: Double = 60, sixteenths: Bool) -> [Float] {
        var rng = SystemRandomNumberGenerator()
        let n = Int(seconds * kSampleRate)
        var y = [Float](repeating: 0, count: n + 20_000)
        let beat = 60 / bpm
        func hit(_ t: Double, _ kind: Int, _ amp: Float) {
            let s = Int((t + Double.random(in: -0.008...0.008, using: &rng)) * kSampleRate)
            guard s >= 0 else { return }
            for i in 0..<16_000 where s + i < y.count {
                let u = Double(i) / kSampleRate
                let v: Double
                switch kind {
                case 0: v = sin(2 * .pi * (50 + 80 * exp(-u * 30)) * u) * exp(-u * 12)               // kick
                case 1: v = (Double.random(in: -1...1, using: &rng) * 0.5 + sin(2 * .pi * 190 * u) * 0.4) * exp(-u * 18)  // snare
                default: v = Double.random(in: -1...1, using: &rng) * exp(-u * 60) * 0.3             // hi-hat
                }
                y[s + i] += Float(v) * amp
            }
        }
        var t = 0.05, b = 0
        while t < seconds {
            if b % 2 == 0 { hit(t, 0, 0.3) } else { hit(t, 1, 0.25) }
            let subs = sixteenths ? 4 : 2
            for k in 0..<subs { hit(t + Double(k) * beat / Double(subs), 2, 0.12) }
            t += beat; b += 1
        }
        return Array(y.prefix(n))
    }

    /// Kick and hi-hats accented every three sixteenths, the way a lot of rock and pop does it, over a backbeat.
    func testSyncopatedGrooveKeepsItsBeat() {
        let bpm = 83.0, six = 60 / bpm / 4
        var env = [Float](repeating: 0, count: 9000)
        for q in 0..<Int(89 / six) {
            let i = Int((Double(q) * six * 100).rounded())
            env[i] += 1
            if q % 3 == 0 { env[i] += 2 }
        }
        let right = BeatTracker.alignment(env, lag: 6000 / bpm), wrong = BeatTracker.alignment(env, lag: 6000 / bpm * 0.75)
        print("tempo test: sixteenths line up \(right) at the beat, \(wrong) at three quarters of it")
        XCTAssertGreaterThan(right, wrong * 2)
    }

    func testTempoIsPreciseAndNotDoubled() {
        var worst = 0.0
        for (bpm, six) in [(84.5, true), (97.3, false), (108.3, true), (120.0, false), (133.3, true)] {
            var x = groove(bpm: bpm, sixteenths: six)
            var tr = BeatTracker()
            x.withUnsafeMutableBufferPointer { p in
                var o = 0
                while o < p.count { let n = min(262_144, p.count - o); tr.feed(p.baseAddress! + o, p.baseAddress! + o, n); o += n }
            }
            let got = tr.estimate()?.bpm ?? 0
            print("tempo test: \(bpm) BPM -> \(got)")
            worst = max(worst, abs(got - bpm))
        }
        XCTAssertLessThan(worst, 0.3)
    }
}
