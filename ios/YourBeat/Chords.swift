import AVFoundation
import Accelerate
import SwiftUI

/// A chord starting at `frame` (44.1 kHz frames of the song).
struct ChordEvent: Codable, Hashable {
    var frame: Int64
    var name: String          // "C", "Am", "F#", or "N" for no chord
}

/// Finds the chords from the separated stems, on the iPhone.
/// Harmony comes from guitar, piano, bass and other (drums and vocals are left out, since they blur it).
/// Each beat gets a 12-note chroma profile that is matched against major and minor chords, with the
/// bass stem weighting the root, then smoothed so chords don't flicker.
enum ChordDetector {
    static let noteNames = ["C", "C#", "D", "Eb", "E", "F", "F#", "G", "Ab", "A", "Bb", "B"]
    static let N = 8192, hop = 2048

    static func detect(songId: String, length: Int64, bpm: Double?, beatOffset: Int64) throws -> [ChordEvent] {
        let harmony = try GameScorer.readMono([Stem.guitar, .piano, .other, .bass].map { Paths.stem(songId, $0.rawValue) }, from: 0, count: length)
        let bass = try GameScorer.readMono([Paths.stem(songId, Stem.bass.rawValue)], from: 0, count: length)
        let (hc, he) = chroma(harmony)
        let (bc, _) = chroma(bass, maxHz: 300)
        guard !hc.isEmpty else { return [] }

        // segment boundaries: every beat when the tempo is known, else every half second
        let step = bpm.map { 60 / $0 * kSampleRate } ?? kSampleRate / 2
        var bounds: [Int64] = []
        var t = Double(beatOffset).truncatingRemainder(dividingBy: step)
        if t > 0 { bounds.append(0) }
        while t < Double(length) { bounds.append(Int64(t)); t += step }
        bounds.append(length)

        // average chroma per segment
        let loudest = he.max() ?? 0
        var segs: [(h: [Float], b: [Float], loud: Bool)] = []
        for k in 0..<(bounds.count - 1) {
            let a = Int(bounds[k]) / hop, z = max(a + 1, Int(bounds[k + 1]) / hop)
            var h = [Float](repeating: 0, count: 12), b = [Float](repeating: 0, count: 12)
            var e: Float = 0, n = 0
            // the last beat can start after the last full analysis window (the final ~0.15 s of the song):
            // an empty range there, not a crash
            let hi = min(z, hc.count)
            for f in a..<max(a, hi) {
                for i in 0..<12 { h[i] += hc[f][i]; b[i] += bc[f][i] }
                e += he[f]; n += 1
            }
            segs.append((normalize(h), normalize(b), n > 0 && e / Float(n) > loudest * 0.04))
        }

        // emission scores for 24 chords + no chord
        let labels = (0..<12).map { noteNames[$0] } + (0..<12).map { noteNames[$0] + "m" } + ["N"]
        let templates: [[Float]] = (0..<24).map { c in
            let root = c % 12, third = c < 12 ? 4 : 3
            var t = [Float](repeating: 0, count: 12)
            t[root] = 1; t[(root + third) % 12] = 0.8; t[(root + 7) % 12] = 0.9
            return normalize(t)
        }
        let S = labels.count
        var score = [[Float]](repeating: [Float](repeating: 0, count: S), count: segs.count)
        for (k, s) in segs.enumerated() {
            for c in 0..<24 {
                score[k][c] = vDSP.dot(s.h, templates[c]) + 0.25 * s.b[c % 12]
            }
            score[k][24] = s.loud ? 0.35 : 2   // quiet: no chord
        }

        guard !segs.isEmpty else { return [] }
        // Viterbi: staying on a chord is favoured over switching every beat
        let switchCost: Float = 0.18
        var best = score[0]
        var back = [[Int]](repeating: [Int](repeating: 0, count: S), count: segs.count)
        for k in stride(from: 1, to: segs.count, by: 1) {
            let top = best.indices.max { best[$0] < best[$1] }!
            var next = [Float](repeating: 0, count: S)
            for c in 0..<S {
                let stay = best[c], move = best[top] - switchCost
                if stay >= move { next[c] = stay + score[k][c]; back[k][c] = c } else { next[c] = move + score[k][c]; back[k][c] = top }
            }
            best = next
        }
        var path = [Int](repeating: 0, count: segs.count)
        path[segs.count - 1] = best.indices.max { best[$0] < best[$1] }!
        for k in stride(from: segs.count - 1, to: 0, by: -1) { path[k - 1] = back[k][path[k]] }

        var out: [ChordEvent] = []
        for (k, c) in path.enumerated() where out.last?.name != labels[c] {
            out.append(ChordEvent(frame: bounds[k], name: labels[c]))
        }
        return out
    }

    /// Chroma (12 pitch classes) per hop, plus loudness, from 55 Hz up to `maxHz`.
    static func chroma(_ x: [Float], maxHz: Double = 2000) -> ([[Float]], [Float]) {
        guard x.count > N, let dft = vDSP.DFT(count: N, direction: .forward, transformType: .complexReal, ofType: Float.self) else { return ([], []) }
        let window = vDSP.window(ofType: Float.self, usingSequence: .hanningDenormalized, count: N, isHalfWindow: false)
        let half = N / 2
        var pc = [Int](repeating: -1, count: half)
        for k in 1..<half {
            let fr = Double(k) * kSampleRate / Double(N)
            if fr >= 55 && fr <= maxHz { pc[k] = ((Int((12 * log2(fr / 440)).rounded()) + 9) % 12 + 12) % 12 }
        }
        var frame = [Float](repeating: 0, count: N)
        var re = [Float](repeating: 0, count: half), im = [Float](repeating: 0, count: half)
        var oRe = [Float](repeating: 0, count: half), oIm = [Float](repeating: 0, count: half)
        var C: [[Float]] = [], E: [Float] = []
        let frames = (x.count - N) / hop + 1
        C.reserveCapacity(frames); E.reserveCapacity(frames)
        for f in 0..<frames {
            let o = f * hop
            x.withUnsafeBufferPointer { xp in vDSP.multiply(UnsafeBufferPointer(rebasing: xp[o..<(o + N)]), window, result: &frame) }
            for i in 0..<half { re[i] = frame[2 * i]; im[i] = frame[2 * i + 1] }
            dft.transform(inputReal: re, inputImaginary: im, outputReal: &oRe, outputImaginary: &oIm)
            var ch = [Float](repeating: 0, count: 12)
            var e: Float = 0
            for k in 1..<half where pc[k] >= 0 {
                let m = (oRe[k] * oRe[k] + oIm[k] * oIm[k]).squareRoot()
                ch[pc[k]] += log1p(m)       // log keeps one loud note from swamping the rest
                e += m
            }
            C.append(ch); E.append(e)
        }
        return (C, E)
    }

    static func normalize(_ v: [Float]) -> [Float] {
        let n = vDSP.sumOfSquares(v).squareRoot()
        return n > 0 ? v.map { $0 / n } : v
    }

    /// The chord name moved by `semis` semitones (for the Key control).
    static func transpose(_ name: String, by semis: Int) -> String {
        guard semis % 12 != 0, name != "N" else { return name }
        let minor = name.hasSuffix("m")
        let root = minor ? String(name.dropLast()) : name
        guard let i = noteNames.firstIndex(of: root) else { return name }
        return noteNames[((i + semis) % 12 + 12) % 12] + (minor ? "m" : "")
    }
}

/// Under the waveform: the chord playing now, large, and the next ones coming up.
struct ChordLane: View {
    let chords: [ChordEvent]
    let frame: Int64
    let semis: Int
    let bpm: Double?
    let rate: Double

    var body: some View {
        let i = chords.lastIndex { $0.frame <= frame } ?? 0
        let upcoming = Array(chords[(i + 1)...].prefix(3))
        HStack(spacing: 10) {
            Text(label(chords[i].name))
                .font(.system(size: 30, weight: .heavy, design: .rounded))
                .foregroundStyle(Color(hex: 0xa29bfe))
                .frame(minWidth: 70, alignment: .leading)
                .contentTransition(.numericText())
            ForEach(Array(upcoming.enumerated()), id: \.offset) { k, c in
                VStack(alignment: .leading, spacing: 0) {
                    Text(label(c.name)).font(.headline.bold()).opacity(k == 0 ? 0.9 : 0.5)
                    if k == 0 { Text(countdown(to: c.frame)).font(.caption2.monospacedDigit()).foregroundStyle(.secondary) }
                }
            }
            Spacer()
        }
        .padding(.horizontal, 12).padding(.vertical, 6)
        .background(RoundedRectangle(cornerRadius: 12).fill(Color(hex: 0xa29bfe).opacity(0.10)))
        .accessibilityElement(children: .combine)
    }

    private func label(_ n: String) -> String { n == "N" ? "–" : ChordDetector.transpose(n, by: semis) }

    /// Beats (or seconds) until the next chord, at the current speed.
    private func countdown(to f: Int64) -> String {
        let sec = Double(f - frame) / kSampleRate
        if let bpm { return "in \(max(1, Int((sec * bpm / 60).rounded()))) beats" }
        return String(format: "in %.1f s", sec / max(rate, 0.1))
    }
}

/// The whole chord chart: tap a chord to jump there. Long, so it starts folded away and
/// remembers when you open it. The chords playing now are always under the waveform.
struct ChordsCard: View {
    let song: Song
    let finding: Bool
    var onFind: () -> Void
    var onSeek: (Int64) -> Void
    @AppStorage("chordsOpen") private var open = false

    private var hasChart: Bool { !finding && !(song.chords ?? []).isEmpty }

    var body: some View {
        // only the chart folds: "Find chords" and its progress are short and stay in view
        Card(title: "Chords", open: hasChart ? $open : nil) {
            if finding {
                HStack { ProgressView(); Text("Listening to the guitar, piano and bass for chords…").font(.footnote) }
            } else if let ch = song.chords, !ch.isEmpty {
                let shown = ch.filter { $0.name != "N" }
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 58), spacing: 6)], spacing: 6) {
                    ForEach(Array(shown.enumerated()), id: \.offset) { _, c in
                        Button { onSeek(c.frame) } label: {
                            VStack(spacing: 1) {
                                Text(ChordDetector.transpose(c.name, by: song.state.semis)).font(.subheadline.bold())
                                Text(formatTime(Double(c.frame) / kSampleRate)).font(.caption2.monospacedDigit()).foregroundStyle(.secondary)
                            }
                            .frame(maxWidth: .infinity).padding(.vertical, 6)
                            .background(RoundedRectangle(cornerRadius: 8).fill(Color.well))
                        }
                        .buttonStyle(.plain)
                    }
                }
                HStack {
                    Text("Found from the stems. Chords follow the Key setting. Tap one to jump there.")
                        .font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    Button("Find again", action: onFind).font(.caption).buttonStyle(.bordered)
                }
            } else {
                Text("YourBeat can work out the chords from the guitar, piano and bass parts.")
                    .font(.footnote).foregroundStyle(.secondary)
                Button(action: onFind) { Label("Find chords", systemImage: "pianokeys") }.buttonStyle(.borderedProminent)
            }
        }
    }
}
