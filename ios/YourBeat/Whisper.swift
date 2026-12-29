import AVFoundation
import Accelerate
import SwiftUI

/// Lyric writing with OpenAI's Whisper large-v3-turbo, run on the iPhone with ONNX Runtime.
/// The model (about 800 MB, int8) is downloaded once from the project's "whisper-v1" release (tools/export_whisper.py).
/// The vocal stem is cut at the quiet gaps between phrases into pieces of up to 28 s (stretches with no singing are
/// skipped, which stops Whisper inventing words over instrumentals), and each piece is transcribed with timestamps,
/// so each phrase becomes a lyric line with its own start time. Whisper listens to the vocals with some of the full
/// song mixed back in, which it understands better than bare vocals. A piece that comes back stuck in a loop, or with
/// far too few words for the singing in it, is read again in two halves.
/// tools/lyrics_bench measures all this on 20 songs with known lyrics; keep the two in step.
enum Whisper {
    static let files = ["whisper_encoder.onnx", "whisper_decoder.onnx", "whisper_mel.bin", "whisper_vocab.bin", "whisper_config.json"]
    static let base = "https://github.com/thaglen/yourbeat/releases/download/whisper-v1/"
    static let approxMB = 900
    static var dir: URL {
        let d = Paths.support.appendingPathComponent("whisper", isDirectory: true)
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }
    static var ready: Bool {
        files.allSatisfy { ((try? FileManager.default.attributesOfItem(atPath: dir.appendingPathComponent($0).path)[.size] as? Int64) ?? 0) > 0 }
    }
    static var bytesOnDisk: Int64 {
        files.reduce(0) { $0 + ((try? FileManager.default.attributesOfItem(atPath: dir.appendingPathComponent($1).path)[.size] as? Int64) ?? 0) }
    }
    static func delete() { try? FileManager.default.removeItem(at: dir) }

    /// The "Lyrics engine" setting: Whisper (default) or Apple's speech recognition.
    static var enabled: Bool { UserDefaults.standard.string(forKey: "lyricsEngine") != "apple" }

    struct Config: Decodable {
        let vocab: Int, layers: Int, heads: Int, head_dim: Int, cache: Int, mel_bins: Int
        let sot: Int, eot: Int, en: Int, transcribe: Int, no_timestamps: Int, timestamp_begin: Int
        let suppress: [Int], begin_suppress: [Int]
    }

    // MARK: download

    /// Downloads the missing model files. `progress` gets 0...1.
    static func download(progress: @escaping @Sendable (Double) -> Void) async throws {
        let missing = files.filter { ((try? FileManager.default.attributesOfItem(atPath: dir.appendingPathComponent($0).path)[.size] as? Int64) ?? 0) == 0 }
        let weights: [String: Double] = ["whisper_encoder.onnx": 0.78, "whisper_decoder.onnx": 0.2]
        var done = files.filter { !missing.contains($0) }.reduce(0.0) { $0 + (weights[$1] ?? 0.005) }
        for f in missing {
            let w = weights[f] ?? 0.005
            let start = done
            let tmp = try await Downloader().fetch(URL(string: base + f)!) { p in progress(min(1, start + w * p)) }
            let dest = dir.appendingPathComponent(f)
            try? FileManager.default.removeItem(at: dest)
            try FileManager.default.moveItem(at: tmp, to: dest)
            var u = dest
            var rv = URLResourceValues(); rv.isExcludedFromBackup = true
            try? u.setResourceValues(rv)
            done += w
            progress(min(1, done))
        }
    }

    // MARK: transcription

    struct Segment { var start: Double; var end: Double; var words: [(text: String, prob: Float)] }

    /// Transcribes a song. `vocals` (16 kHz mono) decides where there is singing; `listen` is the same stretch of time
    /// as Whisper should hear it (see `blend`), or nil to use the bare vocals. `progress` gets (piece, pieces).
    static func transcribe(_ vocals: [Float], listen: [Float]? = nil, progress: @escaping @Sendable (Int, Int) -> Void) throws -> [Segment] {
        let pieces = chunks(vocals)
        if pieces.isEmpty { return [] }
        var heard = listen ?? vocals
        if heard.count < vocals.count { heard += [Float](repeating: 0, count: vocals.count - heard.count) }
        let engine = try Engine()
        let level = singingLevel(vocals)
        var out: [Segment] = []
        for (k, p) in pieces.enumerated() {
            progress(k + 1, pieces.count)
            for r in try read(engine, vocals, heard, p.0, p.1, level: level, depth: 2) {
                let toks = r.stuck ? trimmed(r.tokens, eot: engine.cfg.eot) : r.tokens
                if toks.isEmpty || average(toks) < -1.2 { continue }   // nothing but guesses
                let off = Double(r.from) / 16_000, pieceEnd = Double(r.to - r.from) / 16_000
                for s in engine.segments(toks, pieceSeconds: pieceEnd) {
                    out.append(Segment(start: off + min(s.start, pieceEnd), end: off + min(max(s.end, s.start), pieceEnd), words: s.words))
                }
            }
        }
        return out
    }

    /// The vocals with some of the full song added, kept under full scale. Both are 16 kHz mono with peaks near 0.9.
    static func blend(vocals: [Float], song: [Float], amount: Float = songInVocals) -> [Float] {
        var y = vocals
        for i in 0..<min(vocals.count, song.count) { y[i] += amount * song[i] }
        var peak: Float = 0
        vDSP_maxmgv(y, 1, &peak, vDSP_Length(y.count))
        if peak > 0.9 { var g = 0.9 / peak; vDSP_vsmul(y, 1, &g, &y, 1, vDSP_Length(y.count)) }
        return y
    }
    static let songInVocals: Float = 0.3

    // MARK: checking a reading

    /// A token and the natural log of its probability.
    typealias Token = (id: Int, logp: Float)
    /// What Whisper made of one stretch of the song. `stuck`: it never reached the end, or repeats itself endlessly.
    struct Reading { var from: Int; var to: Int; var tokens: [Token]; var stuck: Bool }

    static func average(_ t: [Token]) -> Float { t.isEmpty ? -9 : t.reduce(0) { $0 + $1.logp } / Float(t.count) }

    /// Reads a stretch. If the result looks wrong, reads it again in two halves cut at a quiet moment, and keeps the better one.
    private static func read(_ engine: Engine, _ vocals: [Float], _ heard: [Float], _ from: Int, _ to: Int, level: Float, depth: Int) throws -> [Reading] {
        let r = try autoreleasepool { try engine.read(Array(heard[from..<to])) }
        let whole = Reading(from: from, to: to, tokens: r.tokens, stuck: r.stuck)
        let sung = singing(vocals, from, to, level: level)
        let words = engine.wordCount(r.tokens), loops = r.stuck || engine.repetitive(r.tokens)
        guard suspicious(words: words, sung: sung, average: average(r.tokens), stuck: loops), depth > 0, to - from > 8 * 16_000 else { return [whole] }
        let cut = quietCut(vocals, from, to)
        let halves = try read(engine, vocals, heard, from, cut, level: level, depth: depth - 1)
            + read(engine, vocals, heard, cut, to, level: level, depth: depth - 1)
        var sum: Float = 0, weight: Float = 0
        for h in halves {
            let v = max(0.1, singing(vocals, h.from, h.to, level: level))
            sum += v * quality(words: engine.wordCount(h.tokens), sung: v, average: average(h.tokens), stuck: h.stuck || engine.repetitive(h.tokens))
            weight += v
        }
        return sum / weight > quality(words: words, sung: sung, average: average(r.tokens), stuck: loops) ? halves : [whole]
    }

    /// Stuck, mostly guesses, or far fewer words than the singing in it should give.
    static func suspicious(words: Int, sung: Float, average: Float, stuck: Bool) -> Bool {
        stuck || average < -1 || (sung > 3 && Float(words) / sung < 0.6)
    }
    static func quality(words: Int, sung: Float, average: Float, stuck: Bool) -> Float {
        average + 0.8 * min(Float(words) / max(sung, 1), 1) - (stuck ? 1.5 : 0)
    }

    /// The loudness (50 ms RMS) above which the vocal stem counts as singing.
    static func singingLevel(_ x: [Float]) -> Float {
        let r = loudness(x, 0, x.count)
        return r.isEmpty ? 0.01 : max(0.01, r.sorted()[Int(Double(r.count) * 0.95)] * 0.12)
    }
    private static func loudness(_ x: [Float], _ from: Int, _ to: Int) -> [Float] {
        let hop = 800
        return x.withUnsafeBufferPointer { p in
            (0..<max(0, (to - from) / hop)).map { var r: Float = 0; vDSP_rmsqv(p.baseAddress! + from + $0 * hop, 1, &r, vDSP_Length(hop)); return r }
        }
    }
    /// Seconds of singing in a stretch.
    private static func singing(_ x: [Float], _ from: Int, _ to: Int, level: Float) -> Float {
        Float(loudness(x, from, to).filter { $0 > level }.count) * 0.05
    }
    /// The quietest moment near the middle of a stretch.
    static func quietCut(_ x: [Float], _ from: Int, _ to: Int) -> Int {
        let n = to - from, lo = from + n * 35 / 100, hi = from + n * 65 / 100
        let r = loudness(x, lo, hi)
        guard r.count > 0 else { return from + n / 2 }
        let smooth = r.indices.map { i in (i - 2...i + 2).reduce(Float(0)) { $0 + r[min(max($1, 0), r.count - 1)] } }
        return lo + smooth.indices.min { smooth[$0] < smooth[$1] }! * 800 + 400
    }

    /// Whisper is stuck when the end of its text is one unit of up to 12 tokens over and over: at least 8 times and 30 tokens.
    /// (Singers do repeat a hook 4 or 5 times, so fewer copies than that are real.)
    static func repeating(_ text: [Int]) -> Bool {
        for k in 1...12 {
            let copies = max(8, (30 + k - 1) / k), n = copies * k
            guard text.count >= n else { continue }
            if (text.count - n + k..<text.count).allSatisfy({ text[$0] == text[$0 - k] }) { return true }
        }
        return false
    }

    /// A stuck reading keeps the first few copies of what it repeats.
    static func trimmed(_ t: [Token], eot: Int) -> [Token] {
        let at = t.indices.filter { t[$0].id < eot }, n = at.count
        for k in 1...12 where n > k {
            var same = 0
            while same < n - k, t[at[n - 1 - same]].id == t[at[n - 1 - same - k]].id { same += 1 }
            let copies = same / k + 1
            if copies >= 7 && copies * k >= 24 { return Array(t[..<at[n - (copies - 4) * k]]) }
        }
        return t
    }

    /// Pieces of up to 28 s that start just before singing and end in a quiet gap. Silent stretches are left out.
    static func chunks(_ x: [Float]) -> [(Int, Int)] {
        let hop = 800  // 50 ms
        let frames = x.count / hop
        guard frames > 0 else { return [] }
        var rms = [Float](repeating: 0, count: frames)
        x.withUnsafeBufferPointer { p in
            for f in 0..<frames { var r: Float = 0; vDSP_rmsqv(p.baseAddress! + f * hop, 1, &r, vDSP_Length(hop)); rms[f] = r }
        }
        let loud = rms.sorted()[Int(Double(frames) * 0.95)]
        let thr = max(0.01, loud * 0.12)
        let voiced = rms.map { $0 > thr }
        // voiced regions, with short gaps bridged
        var regions: [(Int, Int)] = []
        var f = 0
        while f < frames {
            guard voiced[f] else { f += 1; continue }
            var e = f
            while e < frames && voiced[e] { e += 1 }
            if let last = regions.last, f - last.1 < 6 { regions[regions.count - 1].1 = e } else { regions.append((f, e)) }
            f = e
        }
        regions = regions.filter { $0.1 - $0.0 >= 4 }  // at least 0.2 s of sound
        let maxLen = 28 * 20
        var out: [(Int, Int)] = []
        var cur: (Int, Int)? = nil
        func close() {
            guard let c = cur else { return }
            out.append((max(0, c.0 - 3) * hop, min(frames, c.1 + 3) * hop))
            cur = nil
        }
        for r in regions {
            var r = r
            if var c = cur, r.1 - c.0 <= maxLen - 12 { c.1 = r.1; cur = c; continue }
            close()
            // a region longer than a piece: cut it at its quietest moments
            while r.1 - r.0 > maxLen - 12 {
                let lo = r.0 + (maxLen - 12) * 2 / 3, hi = r.0 + maxLen - 12
                let cut = (lo..<hi).min { rms[$0] < rms[$1] } ?? hi
                out.append((max(0, r.0 - 3) * hop, cut * hop))
                r.0 = cut
            }
            cur = r
        }
        close()
        return out
    }

    /// The two ONNX Runtime sessions plus the mel filters and vocabulary.
    final class Engine {
        let cfg: Config
        let enc: OpaquePointer, dec: OpaquePointer
        let mel: [Float]          // [mel_bins x 201]
        let vocab: [[UInt8]]
        private let cosT: [Float], sinT: [Float]   // [400 x 201] DFT matrices
        private let selfK: Buffer<Float>, selfV: Buffer<Float>   // decoder cache

        init() throws {
            let c = try JSONDecoder().decode(Config.self, from: Data(contentsOf: Whisper.dir.appendingPathComponent("whisper_config.json")))
            let melData = try Data(contentsOf: Whisper.dir.appendingPathComponent("whisper_mel.bin"))
            let m: [Float] = melData.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
            guard m.count == c.mel_bins * 201 else {
                throw LyricsWriter.Failure(text: "The lyrics model files don't match. Delete the lyrics model in Settings and download it again.")
            }
            let v = try Data(contentsOf: Whisper.dir.appendingPathComponent("whisper_vocab.bin"))
            var list: [[UInt8]] = []
            list.reserveCapacity(c.vocab)
            v.withUnsafeBytes { (b: UnsafeRawBufferPointer) in
                var i = 0
                while i + 2 <= b.count {
                    let n = Int(b[i]) | Int(b[i + 1]) << 8
                    list.append(Array(b[(i + 2)..<min(b.count, i + 2 + n)]))
                    i += 2 + n
                }
            }
            var ct = [Float](repeating: 0, count: 400 * 201), st = ct
            for n in 0..<400 { for k in 0..<201 {
                let a = 2 * Double.pi * Double(k * n) / 400
                ct[n * 201 + k] = Float(cos(a)); st[n * 201 + k] = Float(-sin(a))
            } }
            let threads = Int32(max(2, min(6, ProcessInfo.processInfo.activeProcessorCount - 1)))
            var err = [CChar](repeating: 0, count: 1024)
            guard let e = yb_session_create(Whisper.dir.appendingPathComponent("whisper_encoder.onnx").path, threads, 0, 1, &err, 1024) else {
                throw LyricsWriter.Failure(text: "Couldn't start the lyrics model: \(String(cString: err))")
            }
            guard let d = yb_session_create(Whisper.dir.appendingPathComponent("whisper_decoder.onnx").path, threads, 0, 1, &err, 1024) else {
                yb_session_release(e)
                throw LyricsWriter.Failure(text: "Couldn't start the lyrics model: \(String(cString: err))")
            }
            cfg = c; mel = m; vocab = list; cosT = ct; sinT = st
            selfK = Buffer(count: c.layers * c.heads * c.cache * c.head_dim, zero: 0)
            selfV = Buffer(count: c.layers * c.heads * c.cache * c.head_dim, zero: 0)
            enc = e; dec = d
        }

        deinit { yb_session_release(enc); yb_session_release(dec) }

        /// Log-mel features [mel_bins x 3000] for up to 30 s of 16 kHz audio, as Whisper's feature extractor makes them.
        func features(_ audio: [Float]) -> [Float] {
            let n = 480_000
            var x = [Float](repeating: 0, count: n + 400)
            for i in 0..<min(audio.count, n) { x[200 + i] = audio[i] }
            for i in 0..<200 { x[200 - 1 - i] = x[200 + 1 + i]; x[200 + n + i] = x[200 + n - 2 - i] }  // reflect padding
            let T = 3000
            var frames = [Float](repeating: 0, count: T * 400)
            let win = (0..<400).map { Float(0.5 - 0.5 * cos(2 * Double.pi * Double($0) / 400)) }
            for t in 0..<T { for i in 0..<400 { frames[t * 400 + i] = x[t * 160 + i] * win[i] } }
            var re = [Float](repeating: 0, count: T * 201), im = re
            vDSP_mmul(frames, 1, cosT, 1, &re, 1, vDSP_Length(T), 201, 400)
            vDSP_mmul(frames, 1, sinT, 1, &im, 1, vDSP_Length(T), 201, 400)
            var power = [Float](repeating: 0, count: T * 201)
            vDSP_vmul(re, 1, re, 1, &power, 1, vDSP_Length(T * 201))
            vDSP_vma(im, 1, im, 1, power, 1, &power, 1, vDSP_Length(T * 201))
            // melT [201 x M]
            let M = cfg.mel_bins
            var melT = [Float](repeating: 0, count: 201 * M)
            for m in 0..<M { for k in 0..<201 { melT[k * M + m] = mel[m * 201 + k] } }
            var mt = [Float](repeating: 0, count: T * M)   // [T x M]
            vDSP_mmul(power, 1, melT, 1, &mt, 1, vDSP_Length(T), vDSP_Length(M), 201)
            var out = [Float](repeating: 0, count: M * T)
            var mx: Float = -.infinity
            for t in 0..<T { for m in 0..<M {
                let v = log10(max(mt[t * M + m], 1e-10))
                out[m * T + t] = v
                mx = max(mx, v)
            } }
            for i in 0..<out.count { out[i] = (max(out[i], mx - 8) + 4) / 4 }
            return out
        }

        /// Reads one piece (up to 30 s) with timestamps.
        func read(_ audio: [Float]) throws -> (tokens: [Token], stuck: Bool) {
            let L = cfg.layers, H = cfg.heads, HD = cfg.head_dim, C = cfg.cache, V = cfg.vocab
            let i64 = { (x: Int) in Int64(x) }
            let feats = Buffer(features(audio), zero: Float(0))
            let crossShape = [i64(L), i64(H), 1500, i64(HD)]
            let crossK = Buffer(count: L * H * 1500 * HD, zero: Float(0)), crossV = Buffer(count: L * H * 1500 * HD, zero: Float(0))
            try Whisper.runModelRaw(enc, [("input_features", feats.raw, [1, i64(cfg.mel_bins), 3000], 1)],
                                    [("cross_k", crossK.raw, crossShape), ("cross_v", crossV.raw, crossShape)])
            let cacheShape = [i64(L), i64(H), i64(C), i64(HD)]
            for i in 0..<selfK.count { selfK[i] = 0; selfV[i] = 0 }
            let logits = Buffer(count: V, zero: Float(0))
            var input = [cfg.sot, cfg.en, cfg.transcribe]
            var offset = 0
            var out: [Token] = []
            var stuck = true   // until it says it has finished
            let pieceSteps = min(Int((Double(audio.count) / 16_000 / 0.02).rounded(.up)), 1500)
            let suppress = Set(cfg.suppress + [cfg.no_timestamps, cfg.sot, cfg.en, cfg.transcribe])
            for step in 0..<C {   // fast rap needs well over 200 tokens for a piece
                let n = input.count
                guard offset + n < C else { break }
                let toks = Buffer(input.map { Int64($0) }, zero: Int64(0))
                let off = Buffer([Int64(offset)], zero: Int64(0))
                let newShape = [i64(L), i64(H), i64(n), i64(HD)]
                let newK = Buffer(count: L * H * n * HD, zero: Float(0)), newV = Buffer(count: L * H * n * HD, zero: Float(0))
                try Whisper.runModelRaw(dec, [("tokens", toks.raw, [1, i64(n)], 7), ("self_k", selfK.raw, cacheShape, 1),
                                              ("self_v", selfV.raw, cacheShape, 1), ("offset", off.raw, [1], 7),
                                              ("cross_k", crossK.raw, crossShape, 1), ("cross_v", crossV.raw, crossShape, 1)],
                                        [("logits", logits.raw, [1, i64(V)]), ("new_k", newK.raw, newShape), ("new_v", newV.raw, newShape)])
                // copy the new keys and values into the cache
                for l in 0..<L { for h in 0..<H {
                    let src = ((l * H + h) * n) * HD, dst = ((l * H + h) * C + offset) * HD
                    (selfK.p + dst).update(from: newK.p + src, count: n * HD)
                    (selfV.p + dst).update(from: newV.p + src, count: n * HD)
                } }
                offset += n
                var lg = Array(UnsafeBufferPointer(start: logits.p, count: V))
                let tok = pick(&lg, step: step, history: out.map { $0.id }, lastStep: pieceSteps, suppress: suppress)
                out.append(tok)
                if tok.id == cfg.eot { stuck = false; break }
                input = [tok.id]
                if Whisper.repeating(out.map { $0.id }.filter { $0 < cfg.eot }) { break }
            }
            return (out, stuck)
        }

        /// Whisper's rules for picking the next token, with timestamps.
        private func pick(_ lg: inout [Float], step: Int, history: [Int], lastStep: Int, suppress: Set<Int>) -> Token {
            let tb = cfg.timestamp_begin, V = lg.count
            for s in suppress where s < V { lg[s] = -.infinity }
            if step == 0 {
                for s in cfg.begin_suppress where s < V { lg[s] = -.infinity }
                // the first token is a timestamp of at most 1 s
                for i in 0..<tb { lg[i] = -.infinity }
                for i in min(V, tb + 51)..<V { lg[i] = -.infinity }
            } else {
                let last = history.last.map { $0 >= tb } ?? false
                let penult = history.count < 2 || history[history.count - 2] >= tb
                if last {
                    if penult { for i in tb..<V { lg[i] = -.infinity } }      // after a pair of timestamps: text
                    else { for i in 0..<cfg.eot { lg[i] = -.infinity } }      // after text and one timestamp: another timestamp or the end
                }
                // timestamps never go backwards, nor past the end of the audio
                if let lastTs = history.last(where: { $0 >= tb }) {
                    let from = last && !penult ? lastTs : lastTs + 1
                    for i in tb..<min(V, from) { lg[i] = -.infinity }
                }
                for i in min(V, tb + lastStep + 1)..<V { lg[i] = -.infinity }
            }
            // log-softmax
            var mx = -Float.infinity
            vDSP_maxv(lg, 1, &mx, vDSP_Length(V))
            var sum: Double = 0
            for i in 0..<V where lg[i] > -.infinity { sum += exp(Double(lg[i] - mx)) }
            let lse = mx + Float(log(sum))
            // if timestamps together are more likely than any single text token, take a timestamp
            var tsSum: Double = 0, textMax = -Float.infinity, textArg = 0, tsMax = -Float.infinity, tsArg = tb
            for i in 0..<V where lg[i] > -.infinity {
                if i >= tb { tsSum += exp(Double(lg[i] - lse)); if lg[i] > tsMax { tsMax = lg[i]; tsArg = i } }
                else if lg[i] > textMax { textMax = lg[i]; textArg = i }
            }
            if tsSum > 0, Float(log(tsSum)) > textMax - lse { return (tsArg, tsMax - lse) }
            return (textArg, textMax - lse)
        }

        /// Splits the tokens into timed segments of words.
        func segments(_ toks: [Token], pieceSeconds: Double) -> [Segment] {
            let tb = cfg.timestamp_begin
            var out: [Segment] = []
            var start: Double? = nil
            var cur: [Token] = []
            func flush(end: Double) {
                let words = self.words(cur)
                if !words.isEmpty { out.append(Segment(start: start ?? 0, end: end, words: words)) }
                cur = []
            }
            for (t, p) in toks {
                if t >= tb {
                    let s = Double(t - tb) * 0.02
                    if cur.isEmpty { start = s } else { flush(end: s); start = nil }
                } else if t < cfg.eot {
                    if start == nil { start = out.last?.end ?? 0 }
                    cur.append((t, p))
                }
            }
            flush(end: pieceSeconds)
            return out
        }

        /// Text that compresses this well says the same thing over and over (Whisper's own check, zlib ratio).
        func repetitive(_ toks: [Token]) -> Bool {
            let bytes = toks.filter { $0.id < cfg.eot && $0.id < vocab.count }.flatMap { vocab[$0.id] }
            guard bytes.count > 40, let z = try? (Data(bytes) as NSData).compressed(using: .zlib) else { return false }
            return Double(bytes.count) / Double(z.length + 6) > 2.6
        }

        func wordCount(_ toks: [Token]) -> Int { words(toks.filter { $0.id < cfg.eot }).count }

        /// Joins tokens into words (a token starting with a space starts a word). A word's certainty is its least sure token.
        private func words(_ toks: [Token]) -> [(text: String, prob: Float)] {
            var out: [(bytes: [UInt8], prob: Float)] = []
            for (t, logp) in toks where t < vocab.count {
                let p = exp(logp)
                let b = vocab[t]
                if b.isEmpty { continue }
                if b.first == 32 || out.isEmpty { out.append((Array(b.drop { $0 == 32 }), p)) }
                else { out[out.count - 1].bytes += b; out[out.count - 1].prob = min(out[out.count - 1].prob, p) }
            }
            return out.compactMap { w in
                let s = String(decoding: w.bytes, as: UTF8.self).trimmingCharacters(in: .whitespaces)
                return s.isEmpty ? nil : (s, w.prob)
            }
        }
    }

    // MARK: running a model

    /// Wraps yb_run. Arrays are passed inout so their memory stays put for the call.
    static func runModelRaw(_ s: OpaquePointer, _ ins: [(String, UnsafeMutableRawPointer, [Int64], Int32)],
                            _ outs: [(String, UnsafeMutableRawPointer, [Int64])]) throws {
        let inNames = ins.map { strdup($0.0) }, outNames = outs.map { strdup($0.0) }
        defer { inNames.forEach { free($0) }; outNames.forEach { free($0) } }
        var inShapes = [Int64](repeating: 0, count: 6 * ins.count), outShapes = [Int64](repeating: 0, count: 6 * outs.count)
        for (i, t) in ins.enumerated() { for (d, v) in t.2.enumerated() { inShapes[6 * i + d] = v } }
        for (i, t) in outs.enumerated() { for (d, v) in t.2.enumerated() { outShapes[6 * i + d] = v } }
        let inRanks = ins.map { Int32($0.2.count) }, outRanks = outs.map { Int32($0.2.count) }
        let inTypes = ins.map(\.3)
        let inData: [UnsafeMutableRawPointer?] = ins.map { $0.1 }, outData: [UnsafeMutableRawPointer?] = outs.map { $0.1 }
        let inN: [UnsafePointer<CChar>?] = inNames.map { UnsafePointer($0) }, outN: [UnsafePointer<CChar>?] = outNames.map { UnsafePointer($0) }
        var err = [CChar](repeating: 0, count: 1024)
        let rc = yb_run(s, Int32(ins.count), inN, inData, inShapes, inRanks, inTypes,
                        Int32(outs.count), outN, outData, outShapes, outRanks, &err, 1024)
        if rc != 0 { throw LyricsWriter.Failure(text: "The model stopped: \(String(cString: err))") }
    }
}

/// A fixed block of memory for a model input or output (stays put while ONNX Runtime uses it).
final class Buffer<T> {
    let p: UnsafeMutablePointer<T>
    let count: Int
    init(count: Int, zero: T) { self.count = count; p = .allocate(capacity: count); p.initialize(repeating: zero, count: count) }
    convenience init(_ a: [T], zero: T) { self.init(count: a.count, zero: zero); for i in 0..<a.count { p[i] = a[i] } }
    deinit { p.deallocate() }
    var raw: UnsafeMutableRawPointer { UnsafeMutableRawPointer(p) }
    subscript(i: Int) -> T { get { p[i] } set { p[i] = newValue } }
}

/// Downloads one file with progress.
final class Downloader: NSObject, URLSessionDownloadDelegate {
    private var cont: CheckedContinuation<URL, Error>?
    private var onProgress: ((Double) -> Void)?

    func fetch(_ url: URL, progress: @escaping (Double) -> Void) async throws -> URL {
        onProgress = progress
        let cfg = URLSessionConfiguration.default
        cfg.timeoutIntervalForRequest = 120
        let session = URLSession(configuration: cfg, delegate: self, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        return try await withCheckedThrowingContinuation { c in
            cont = c
            session.downloadTask(with: url).resume()
        }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData _: Int64, totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        if totalBytesExpectedToWrite > 0 { onProgress?(Double(totalBytesWritten) / Double(totalBytesExpectedToWrite)) }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        let keep = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        do {
            if let http = downloadTask.response as? HTTPURLResponse, http.statusCode != 200 {
                throw LyricsWriter.Failure(text: "The lyrics model download failed (HTTP \(http.statusCode)).")
            }
            try FileManager.default.moveItem(at: location, to: keep)
            cont?.resume(returning: keep)
        } catch { cont?.resume(throwing: error) }
        cont = nil
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let error { cont?.resume(throwing: error); cont = nil }
    }
}

/// Settings › Lyrics: which recogniser writes lyrics, and the downloaded model.
struct LyricsEngineSection: View {
    @AppStorage("lyricsEngine") private var engine = "whisper"
    @State private var size = Whisper.bytesOnDisk
    @State private var confirmDelete = false

    var body: some View {
        Section {
            Picker("Write lyrics with", selection: $engine) {
                Text("Whisper (more accurate)").tag("whisper")
                Text("Apple speech (no download)").tag("apple")
            }
            if size > 0 {
                Button("Delete the lyrics model (\(StorageInfo.format(size)))", role: .destructive) { confirmDelete = true }
            }
        } header: { Text("Lyrics") } footer: {
            Text("Whisper is OpenAI's speech model, run on this iPhone. It's a one-time download of about \(Whisper.approxMB) MB and takes a minute or two per song. Apple's built-in recognition needs no download but gets more sung words wrong. Neither sends your music anywhere.")
        }
        .onAppear { size = Whisper.bytesOnDisk }
        .confirmationDialog("Delete the lyrics model?", isPresented: $confirmDelete, titleVisibility: .visible) {
            Button("Delete", role: .destructive) { Whisper.delete(); size = Whisper.bytesOnDisk }
            Button("Cancel", role: .cancel) {}
        } message: { Text("Lyrics you already have stay. Writing new lyrics with Whisper downloads it again.") }
    }
}
