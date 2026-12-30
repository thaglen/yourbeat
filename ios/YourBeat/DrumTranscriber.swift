import Accelerate
import Foundation

/// Drums, by their General MIDI numbers.
enum Drum: Int, Codable {
    case kick = 36, snare = 38, floorTom = 43, midTom = 47, highTom = 50, closedHat = 42, openHat = 46, crash = 49
}

struct DrumHit: Equatable { var time: Double; var drum: Drum }  // seconds

/// Finds the hits in a drum stem. The sound is split into three layers (kick, snare, cymbals) whose shapes start from what
/// those drums usually sound like and adapt to this kit. A hit is a jump in a layer that lasts as long as that drum rings,
/// which keeps the click of a kick from counting as a snare. Pitch and ringing then tell toms, open hi-hats and crashes apart.
enum DrumTranscriber {
    static let N = 1024, hop = 441, bands = 28, layers = 3
    private static let edges: [Double] = (0...bands).map { 35 * pow(16000 / 35, Double($0) / Double(bands)) }
    private static let mid: [Double] = (0..<bands).map { (edges[$0] * edges[$0 + 1]).squareRoot() }

    /// `faintTicks`: how loud a hi-hat has to be next to the others, from the least to the most strict.
    static func hits(_ x: [Float], faintTicks: (Double, Double) = (0.1, 0.25)) -> [DrumHit] {
        let n = x.count / hop
        guard n > 100, let loud = x.max(), loud > 0.001 else { return [] }
        let V = spectrum(x, frames: n)
        let H = separate(V, frames: n)
        let kicks = peaks(H, n, layer: 0, from: 0, to: 5, split: (0.2, 0.5))
        let snares = peaks(H, n, layer: 1, from: 2, to: 6, split: (0.22, 0.5))
        let ticks = peaks(H, n, layer: 2, from: 0, to: 2, split: faintTicks)

        func power(_ f: Int, _ lo: Double, _ hi: Double) -> Double {
            var s = 0.0
            let o = min(n - 1, max(0, f)) * bands
            for b in 0..<bands where mid[b] >= lo && mid[b] < hi { s += Double(V[o + b] * V[o + b]) }
            return s
        }
        func tom(_ hz: Double) -> Drum { hz < 110 ? .floorTom : hz < 160 ? .midTom : .highTom }
        // a low tom lands in the kick layer, but a kick has nearly the same pitch all through a song
        let kickHz = kicks.map { pitch(x, at: time($0)) }
        let kickUsual = kickHz.isEmpty ? 0 : kickHz.sorted()[kickHz.count / 2]
        var out = zip(kicks, kickHz).map { f, hz in
            let high = hz > max(75, kickUsual * 1.4) && !snares.contains { abs($0 - f) < 3 }
            return DrumHit(time: time(f), drum: high ? tom(hz) : .kick)
        }

        // a tom sets off the snare layer, but with far less noise for its body than this kit's snare
        let noise = snares.map { f -> Double in
            var lo = 1e-12, no = 1e-12
            for i in 2...7 { lo += power(f + i, 60, 320); no += power(f + i, 1500, 7000) }
            return log2(no / lo)
        }
        let usual = noise.isEmpty ? 0 : noise.sorted()[noise.count / 2]
        for (k, f) in snares.enumerated() {
            guard noise[k] < usual - 3.5, !kicks.contains(where: { abs($0 - f) < 3 }) else { out.append(DrumHit(time: time(f), drum: .snare)); continue }
            let hz = pitch(x, at: time(f))
            out.append(DrumHit(time: time(f), drum: hz < 75 ? .kick : tom(hz)))
        }

        // how long the top end rings on tells a closed hi-hat from an open one, and from a crash
        let air = (0..<n).map { power($0, 7000, 17000).squareRoot() }
        func level(_ f: Int) -> Double { air[min(n - 1, max(0, f))] }
        let struck = ticks.map { max(level($0), level($0 + 1)) + 1e-12 }
        let typical = struck.isEmpty ? 0 : struck.sorted()[struck.count / 2]
        for (k, f) in ticks.enumerated() {
            let next = k + 1 < ticks.count ? ticks[k + 1] - f : 99
            func left(_ a: Int, _ z: Int) -> Double { log2(((a...z).map { level(f + $0) }.min()! + 1e-9) / struck[k]) }
            let before = log2((min(level(f - 3), level(f - 4)) + 1e-9) / struck[k])
            let drum: Drum
            if struck[k] > typical * 1.25, before < -1.6, left(8, 40) > -3.4 { drum = .crash }
            else if next >= 10, left(4, min(12, next - 3)) > -1.6 { drum = .openHat }
            else { drum = .closedHat }
            out.append(DrumHit(time: time(f), drum: drum))
        }
        return out.sorted { $0.time < $1.time }
    }

    private static func time(_ f: Int) -> Double { Double(f * hop) / kSampleRate }

    /// Level in 28 bands from 35 Hz to 16 kHz, every 10 ms.
    private static func spectrum(_ x: [Float], frames n: Int) -> [Float] {
        var V = [Float](repeating: 0, count: n * bands)
        guard let dft = vDSP.DFT(count: N, direction: .forward, transformType: .complexReal, ofType: Float.self) else { return V }
        let half = N / 2, wide = kSampleRate / Double(N)
        // low bands are narrower than a bin, so bins are shared between the bands they touch
        var share = [Float](repeating: 0, count: half * bands)
        for b in 0..<bands { for k in 1..<half {
            let o = min((Double(k) + 0.5) * wide, edges[b + 1]) - max((Double(k) - 0.5) * wide, edges[b])
            if o > 0 { share[k * bands + b] = Float(o / wide) }
        } }
        let window = vDSP.window(ofType: Float.self, usingSequence: .hanningDenormalized, count: N, isHalfWindow: false)
        var frame = [Float](repeating: 0, count: N), power = [Float](repeating: 0, count: half)
        var re = [Float](repeating: 0, count: half), im = re, oRe = re, oIm = re
        var padded = [Float](repeating: 0, count: 292)  // so each frame looks a little to both sides of its moment
        padded.append(contentsOf: x)
        padded.append(contentsOf: [Float](repeating: 0, count: N))
        padded.withUnsafeBufferPointer { p in
            for f in 0..<n {
                vDSP.multiply(UnsafeBufferPointer(rebasing: p[(f * hop)..<(f * hop + N)]), window, result: &frame)
                for i in 0..<half { re[i] = frame[2 * i]; im[i] = frame[2 * i + 1] }
                dft.transform(inputReal: re, inputImaginary: im, outputReal: &oRe, outputImaginary: &oIm)
                oRe[0] = 0; oIm[0] = 0
                vDSP.add(multiplication: (oRe, oRe), multiplication: (oIm, oIm), result: &power)
                V.withUnsafeMutableBufferPointer { v in
                    vDSP_mmul(power, 1, share, 1, v.baseAddress! + f * bands, 1, 1, vDSP_Length(bands), vDSP_Length(half))
                }
            }
        }
        return vForce.sqrt(V)
    }

    /// What a kick, a snare and cymbals usually sound like, band by band.
    private static var shapes: [Float] {
        func hump(_ b: Int, _ hz: Double, _ octaves: Double) -> Double { exp(-pow(log2(mid[b] / hz) / octaves, 2)) }
        let all: [[Double]] = [
            (0..<bands).map { hump($0, 65, 0.7) + 0.03 },
            (0..<bands).map { 0.7 * hump($0, 210, 0.6) + 0.8 * hump($0, 3200, 1.5) + 0.02 },
            (0..<bands).map { hump($0, 10500, 0.7) + 0.01 },
        ]
        return all.flatMap { r -> [Float] in let s = r.reduce(0, +); return r.map { Float($0 / s) } }
    }

    /// How strongly each layer sounds in each frame (non-negative matrix factorization, held near the usual shapes).
    private static func separate(_ V: [Float], frames n: Int) -> [Float] {
        let W0 = shapes
        var W = W0
        var H = [Float](repeating: 0.1, count: n * layers)
        let eps = 1e-9 + vDSP.mean(V) * 1e-3
        var model = [Float](repeating: 0, count: n * bands), ratio = model
        var Wt = [Float](repeating: 0, count: bands * layers), Ht = [Float](repeating: 0, count: layers * n)
        var gain = [Float](repeating: 0, count: n * layers), num = [Float](repeating: 0, count: layers * bands)
        let L = vDSP_Length(layers), B = vDSP_Length(bands), F = vDSP_Length(n)
        for round in 0..<40 {
            vDSP_mmul(H, 1, W, 1, &model, 1, F, B, L)
            ratio = vDSP.divide(V, vDSP.add(eps, model))
            vDSP_mtrans(W, 1, &Wt, 1, B, L)
            vDSP_mmul(ratio, 1, Wt, 1, &gain, 1, F, L, B)
            if round >= 5 {
                vDSP_mtrans(H, 1, &Ht, 1, L, F)
                vDSP_mmul(Ht, 1, ratio, 1, &num, 1, L, B, F)
                for k in 0..<layers {
                    var s: Float = 0
                    for b in 0..<bands { let v = W[k * bands + b] * num[k * bands + b]; num[k * bands + b] = v; s += v }
                    guard s > 0 else { continue }
                    for b in 0..<bands { W[k * bands + b] = 0.75 * num[k * bands + b] / s + 0.25 * W0[k * bands + b] }
                }
            }
            H = vDSP.multiply(H, gain)
        }
        return H
    }

    /// Frames where a layer jumps up and stays up from `from` to `to` frames later. Hits and leftovers from other drums form
    /// two groups by strength; the line between them is found for each song, within `split`.
    private static func peaks(_ H: [Float], _ n: Int, layer: Int, from: Int, to: Int, split: (Double, Double)) -> [Int] {
        let h = (0..<n).map { Double(H[$0 * layers + layer]) }
        var d = [Double](repeating: 0, count: n)
        for f in 4..<n { d[f] = max(0, max(h[f], f + 1 < n ? h[f + 1] : 0) - min(h[f - 1], h[f - 2], h[f - 3])) }
        func quantile(_ v: [Double], _ q: Double) -> Double { v.isEmpty ? 0 : v.sorted()[min(v.count - 1, Int(Double(v.count) * q))] }
        var at: [Int] = []
        for f in 3..<(n - 3) where d[f] > 0 && d[f] >= d[f - 1] && d[f] > d[f + 1] && d[f] >= d[f - 2] && d[f] >= d[f + 2] && d[f] >= d[f - 3] && d[f] > d[f + 3] { at.append(f) }
        let gate = quantile(at.map { d[$0] }, 0.9) * 0.04
        at = at.filter { d[$0] > gate }
        func mean(_ f: Int, _ a: Int, _ z: Int) -> Double { (a...z).reduce(0) { $0 + h[min(n - 1, max(0, f + $1))] } / Double(z - a + 1) }
        var v = at.map { max(0, mean($0, from, to) - min(mean($0, -4, -2), mean($0, -3, -3))) }
        let top = v.max() ?? 0
        let typical = quantile(v.filter { $0 > top * 0.1 }, 0.7)
        guard typical > 0 else { return [] }
        v = v.map { $0 / typical }
        let line = divide(v, within: split)
        return zip(at, v).filter { $0.1 >= line }.map(\.0)
    }

    /// The point that best parts the values into two groups on a log scale (Otsu's method).
    static func divide(_ v: [Double], within: (Double, Double)) -> Double {
        let a = v.filter { $0 > 0 }.map { log($0) }.sorted()
        guard a.count >= 8 else { return within.0 }
        let total = a.reduce(0, +)
        var sum = 0.0, best = (score: -1.0, at: 0.0)
        for i in 1..<a.count {
            sum += a[i - 1]
            let gap = sum / Double(i) - (total - sum) / Double(a.count - i)
            let s = Double(i * (a.count - i)) * gap * gap
            if s > best.score { best = (s, (a[i - 1] + a[i]) / 2) }
        }
        return min(within.1, max(within.0, exp(best.at)))
    }

    /// The strongest pitch between 40 and 430 Hz just after a hit.
    private static func pitch(_ x: [Float], at t: Double) -> Double {
        let o = Int((t + 0.015) * kSampleRate), count = min(4096, x.count - o)
        guard count > 512 else { return 0 }
        let w = vDSP.window(ofType: Float.self, usingSequence: .hanningDenormalized, count: count, isHalfWindow: false)
        let y = vDSP.multiply(x[o..<(o + count)], w)
        var best = (power: 0.0, hz: 0.0)
        for k in 0..<72 {  // Goertzel, a third of a semitone or so apart is plenty here
            let hz = 40 * pow(2, Double(k) / 21), c = 2 * cos(2 * .pi * hz / kSampleRate)
            var a = 0.0, b = 0.0
            for v in y { let s = Double(v) + c * a - b; b = a; a = s }
            let p = a * a + b * b - c * a * b
            if p > best.power { best = (p, hz) }
        }
        return best.hz
    }
}
