import Accelerate
import Foundation

/// Finds the notes in a guitar stem, several at a time, with Spotify's Basic Pitch model (Apache License 2.0; the licence is
/// in BasicPitch-LICENSE.txt). The model gives, about 86 times a second, how likely each piano key is to be sounding and to
/// be starting. The notes are then read off the way Basic Pitch does it. Runs on the iPhone.
enum GuitarTranscriber {
    static let rate = kSampleRate / 2
    private static let window = 43_844, step = 36_164, frames = 172, trim = 15, keys = 88
    private static var kept: Int { frames - 2 * trim }
    static let lowest = 36, highest = 88  // C2 (drop C) to E6

    struct Failure: LocalizedError { let text: String; var errorDescription: String? { text } }

    static func notes(_ x: [Float]) throws -> [PlayedNote] {
        guard let loud = x.max(), loud > 0.001 else { return [] }
        let (sounding, starting, count) = try listen(halve(x))
        return read(sounding, starting, count)
    }

    /// 44.1 kHz to 22.05 kHz, keeping the times the same.
    static func halve(_ x: [Float]) -> [Float] {
        let taps = 63, fc = 0.23
        var h = (0..<taps).map { i -> Double in
            let n = Double(i - 31), w = 0.5 - 0.5 * cos(2 * .pi * (Double(i) + 0.5) / Double(taps))
            return (n == 0 ? 2 * fc : sin(2 * .pi * fc * n) / (.pi * n)) * w
        }
        let sum = h.reduce(0, +)
        h = h.map { $0 / sum }
        let padded = [Float](repeating: 0, count: taps / 2) + x + [Float](repeating: 0, count: taps)
        return vDSP.downsample(padded, decimationFactor: 2, filter: h.map(Float.init))
    }

    /// Runs the model over overlapping two-second windows.
    private static func listen(_ y: [Float]) throws -> ([Float], [Float], Int) {
        guard let url = Bundle.main.url(forResource: "guitar_notes", withExtension: "onnx") else { throw Failure(text: "The guitar model is missing from the app.") }
        var err = [CChar](repeating: 0, count: 1024)
        let threads = Int32(max(2, min(4, ProcessInfo.processInfo.activeProcessorCount - 1)))
        guard let s = yb_session_create(url.path, threads, 0, 1, &err, 1024) else { throw Failure(text: "Couldn't start the guitar model: \(String(cString: err))") }
        defer { yb_session_release(s) }
        let x = [Float](repeating: 0, count: 3840) + y
        let input = Buffer<Float>(count: window, zero: 0)
        let note = Buffer<Float>(count: frames * keys, zero: 0), onset = Buffer<Float>(count: frames * keys, zero: 0)
        var N: [Float] = [], O: [Float] = []
        for o in stride(from: 0, to: x.count, by: step) {
            let n = min(window, x.count - o)
            for i in 0..<window { input.p[i] = i < n ? x[o + i] : 0 }
            try Whisper.runModelRaw(s, [("serving_default_input_2:0", input.raw, [1, Int64(window), 1], 1)],
                                    [("StatefulPartitionedCall:1", note.raw, [1, Int64(frames), Int64(keys)]),
                                     ("StatefulPartitionedCall:2", onset.raw, [1, Int64(frames), Int64(keys)])])
            // the edges of a window hear only half of what's there: leave them to its neighbours
            N.append(contentsOf: UnsafeBufferPointer(start: note.p + trim * keys, count: kept * keys))
            O.append(contentsOf: UnsafeBufferPointer(start: onset.p + trim * keys, count: kept * keys))
        }
        return (N, O, min(N.count / keys, y.count * kept / step))
    }

    /// Notes begin at peaks of "starting" (or sudden jumps of "sounding") and last until "sounding" fades.
    static func read(_ sounding: [Float], _ starting: [Float], _ T: Int) -> [PlayedNote] {
        guard T > 4 else { return [] }
        let lo = lowest - 21, hi = highest - 21
        let begin: Float = 0.5, hold: Float = 0.3, shortest = 8, patience = 8
        return sounding.withUnsafeBufferPointer { N in
            starting.withUnsafeBufferPointer { O in
                var jump = [Float](repeating: 0, count: T * keys)
                for i in (2 * keys)..<(T * keys) { jump[i] = max(0, min(N[i] - N[i - keys], N[i] - N[i - 2 * keys])) }
                let scale = vDSP.maximum(UnsafeBufferPointer(rebasing: O[0..<(T * keys)])) / max(1e-6, vDSP.maximum(jump))
                for i in 0..<(T * keys) { jump[i] = max(O[i], jump[i] * scale) }
                var left = Array(N[0..<(T * keys)])
                var out: [PlayedNote] = []
                // backwards, so a repeated note ends where the next one begins
                for f in stride(from: T - 2, through: 1, by: -1) {
                    for k in lo...hi {
                        let i = f * keys + k
                        guard jump[i] >= begin, jump[i] > jump[i - keys], jump[i] >= jump[i + keys] else { continue }
                        var e = f + 1, quiet = 0
                        while e < T - 1, quiet < patience { quiet = left[e * keys + k] < hold ? quiet + 1 : 0; e += 1 }
                        e -= quiet
                        guard e - f > shortest else { continue }
                        for j in f..<e { for m in max(0, k - 1)...min(keys - 1, k + 1) { left[j * keys + m] = 0 } }
                        out.append(PlayedNote(start: seconds(f), length: seconds(e) - seconds(f), midi: k + 21))
                    }
                }
                return out.sorted { ($0.start, $0.midi) < ($1.start, $1.midi) }
            }
        }
    }

    private static func seconds(_ f: Int) -> Double { Double(f * step) / Double(kept) / rate }
}

// MARK: - where to play it

enum GuitarTuning: String, CaseIterable, Identifiable {
    case auto, standard, halfDown, dropD, dropC
    var id: String { rawValue }
    var label: String {
        switch self {
        case .auto: return "Choose for me"
        case .standard: return "Standard (E A D G B E)"
        case .halfDown: return "Half a step down"
        case .dropD: return "Drop D"
        case .dropC: return "Drop C"
        }
    }
    /// Open strings, lowest first.
    var open: [Int] {
        switch self {
        case .auto, .standard: return [40, 45, 50, 55, 59, 64]
        case .halfDown: return [39, 44, 49, 54, 58, 63]
        case .dropD: return [38, 45, 50, 55, 59, 64]
        case .dropC: return [36, 43, 48, 53, 57, 62]
        }
    }
    var names: [String] {
        switch self {
        case .auto, .standard: return ["E", "A", "D", "G", "B", "E"]
        case .halfDown: return ["E♭", "A♭", "D♭", "G♭", "B♭", "E♭"]
        case .dropD: return ["D", "A", "D", "G", "B", "E"]
        case .dropC: return ["C", "G", "C", "F", "A", "D"]
        }
    }

    /// The most usual tuning that reaches the low notes. A stray one or two are more likely mistakes.
    func resolved(for notes: [Int]) -> GuitarTuning {
        guard self == .auto else { return self }
        let few = max(1, notes.count / 100)
        for t in [GuitarTuning.standard, .halfDown, .dropD] where notes.filter({ $0 < t.open[0] }).count <= few { return t }
        return .dropC
    }
}

enum GuitarFingering {
    static let frets = 19

    /// Ways to hold these notes: one to a string, fretted notes within four frets. Lowest note first.
    static func shapes(_ midi: [Int], open: [Int]) -> [[FretSpot]] {
        var out: [[FretSpot]] = []
        func place(_ k: Int, _ from: Int, _ held: [FretSpot], _ lo: Int, _ hi: Int) {
            guard k < midi.count else { out.append(held); return }
            guard open.count - from >= midi.count - k else { return }
            for s in from..<open.count {
                let f = midi[k] - open[s]
                guard f >= 0, f <= frets else { continue }
                let l = f == 0 ? lo : min(lo, f), h = f == 0 ? hi : max(hi, f)
                if h - l <= 4 { place(k + 1, s + 1, held + [FretSpot(string: s, fret: f)], l, h) }
            }
        }
        place(0, 0, [], 99, 0)
        return out
    }

    /// How awkward a shape is by itself.
    static func effort(_ shape: [FretSpot]) -> Double {
        let f = shape.map(\.fret).filter { $0 > 0 }
        guard let lo = f.min(), let hi = f.max() else { return 0 }
        var c = 0.08 * Double(f.reduce(0, +)) / Double(f.count) + (hi - lo > 3 ? 0.8 : 0)
        let barred = f.filter { $0 == lo }.count > 1 ? f.filter { $0 > lo }.count + 1 : f.count
        if barred > 4 { c += 3 }
        for (a, b) in zip(shape, shape.dropFirst()) { c += 0.2 * Double(b.string - a.string - 1) }
        // open strings are easy near the nut and unlikely far from it
        if lo > 5 { c += 0.4 * Double(shape.count - f.count) }
        return c
    }

    /// The notes that can be played of each chord (lowest first) and where, keeping the hand as still as it can.
    static func spots(_ chords: [[Int]], tuning: GuitarTuning) -> [(midi: [Int], spots: [FretSpot])] {
        let open = tuning.open
        struct State { var cost: Double; var hand: Int; var from: Int }
        var notes: [[Int]] = [], choices: [[[FretSpot]]] = [], table: [[State]] = []
        for (k, chord) in chords.enumerated() {
            var m = Array(Set(chord.map { n -> Int in
                var v = n
                while v < open[0] { v += 12 }
                while v > open[5] + frets { v -= 12 }
                return v
            })).sorted()
            while m.count > 6 { m.remove(at: spare(m)) }
            var s = shapes(m, open: open)
            while s.isEmpty, m.count > 1 { m.remove(at: spare(m)); s = shapes(m, open: open) }
            s = Array(s.sorted { effort($0) < effort($1) }.prefix(16))
            var row: [State] = []
            for shape in s {
                let low = shape.map(\.fret).filter { $0 > 0 }.min(), own = effort(shape)
                guard k > 0 else { row.append(State(cost: own, hand: low ?? 1, from: -1)); continue }
                var b = State(cost: .infinity, hand: 1, from: 0)
                for (j, p) in table[k - 1].enumerated() {
                    let move = low.map { Double(abs($0 - p.hand)) } ?? 0
                    // past a point a jump is a jump: then the easier shape wins
                    let v = p.cost + own + (move <= 3 ? move * 0.2 : min(3, 0.6 + (move - 3) * 0.6))
                    if v < b.cost { b = State(cost: v, hand: low ?? p.hand, from: j) }
                }
                row.append(b)
            }
            notes.append(m); choices.append(s); table.append(row)
        }
        guard let last = table.last else { return [] }
        var j = last.indices.min { last[$0].cost < last[$1].cost }!
        var out: [(midi: [Int], spots: [FretSpot])] = []
        for k in stride(from: chords.count - 1, through: 0, by: -1) { out.append((notes[k], choices[k][j])); j = max(0, table[k][j].from) }
        return out.reversed()
    }

    /// The note a chord misses least: one that doubles another an octave away, else one from the middle.
    private static func spare(_ m: [Int]) -> Int {
        for i in stride(from: m.count - 1, through: 1, by: -1) where m[0..<i].contains(where: { ($0 - m[i]) % 12 == 0 }) { return i }
        return m.count / 2
    }
}
