import Accelerate
import Foundation

/// Lyric writing with Cohere Transcribe 2.0 (2 billion weights, Apache 2.0), the optional larger model for lyrics Whisper struggles with.
/// The model (about 1.4 GB, 4-bit) is downloaded once from the project's "cohere-v1" release (tools/export_cohere.py).
/// It hears the song in the same pieces as Whisper. Its listening half is far bigger than Whisper's, so it is cut into four files and
/// every piece of the song goes through one file before the next is loaded: the iPhone holds about a quarter of it at a time.
/// The first quarter also tells which letters are sung every 80 ms, which times each word, and times pasted lyrics without writing any.
/// tools/lyrics_bench measures it on songs with known lyrics.
enum Cohere {
    /// File sizes in bytes, to tell a finished download from a broken one, and for the progress bar.
    static let sizes: [(name: String, bytes: Int64)] = [
        ("cohere_cross.bin", 11304960),
        ("cohere_cross.onnx", 13454),
        ("cohere_ctc.bin", 12036564),
        ("cohere_ctc.onnx", 503),
        ("cohere_dec.bin", 109219840),
        ("cohere_dec.onnx", 73143),
        ("cohere_enc1.bin", 238691328),
        ("cohere_enc1.onnx", 95099),
        ("cohere_enc2.bin", 335406080),
        ("cohere_enc2.onnx", 134699),
        ("cohere_enc3.bin", 335406080),
        ("cohere_enc3.onnx", 134699),
        ("cohere_enc4.bin", 335414272),
        ("cohere_enc4.onnx", 134935),
        ("cohere_mel.f32", 133184),
        ("cohere_words.json", 681377),
    ]
    static let base = "https://github.com/thaglen/yourbeat/releases/download/cohere-v1/"
    static var approxMB: Int { Int(sizes.reduce(0) { $0 + $1.bytes } / 50_000_000) * 50 }   // rounded down
    static var dir: URL {
        let d = Paths.support.appendingPathComponent("cohere", isDirectory: true)
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }
    private static func onDisk(_ f: String) -> Int64 {
        ((try? FileManager.default.attributesOfItem(atPath: dir.appendingPathComponent(f).path)[.size]) as? Int64) ?? 0
    }
    static var ready: Bool { sizes.allSatisfy { onDisk($0.name) == $0.bytes } }
    static var bytesOnDisk: Int64 { sizes.reduce(0) { $0 + onDisk($1.name) } }
    static func delete() { try? FileManager.default.removeItem(at: dir) }
    static var enabled: Bool { UserDefaults.standard.string(forKey: "lyricsEngine") == "cohere" }

    /// Downloads the missing model files. `progress` gets 0...1.
    static func download(progress: @escaping @Sendable (Double) -> Void) async throws {
        let total = Double(sizes.reduce(0) { $0 + $1.bytes })
        var done = 0.0
        for f in sizes {
            let start = done, part = Double(f.bytes)
            done += part
            if onDisk(f.name) == f.bytes { progress(done / total); continue }
            let tmp = try await Downloader().fetch(URL(string: base + f.name)!) { p in progress(min(1, (start + p * part) / total)) }
            let dest = dir.appendingPathComponent(f.name)
            try? FileManager.default.removeItem(at: dest)
            try FileManager.default.moveItem(at: tmp, to: dest)
            guard onDisk(f.name) == f.bytes else { throw LyricsWriter.Failure(text: "The lyrics model download didn't finish. Try again.") }
            var u = dest
            var rv = URLResourceValues(); rv.isExcludedFromBackup = true
            try? u.setResourceValues(rv)
        }
    }

    // MARK: transcription

    /// What the model made of one stretch of the song.
    struct Reading { var from: Int; var to: Int; var tokens: [Whisper.Token]; var stuck: Bool; var letters: Block }
    /// Numbers for every 80 ms of a stretch: [frames x 1280].
    struct Block { let x: Buffer<Float>; let frames: Int }

    /// As Whisper.transcribe: `vocals` (16 kHz mono) decides where there is singing, `listen` is what the model hears.
    static func transcribe(_ vocals: [Float], listen: [Float]?, progress: @escaping @Sendable (Int, Int) -> Void) throws -> [Whisper.Segment] {
        let pieces = Whisper.chunks(vocals)
        if pieces.isEmpty { return [] }
        let heard = padded(listen ?? vocals, to: vocals.count), level = Whisper.singingLevel(vocals)
        let words = try Words(), mel = try Mel()
        // five rounds over the song: four for listening, one for writing
        let step = { (k: Int) in progress(min(pieces.count, 1 + k / 5), pieces.count) }
        var readings = try read(pieces, heard, words, mel, step: step)

        // a piece that comes back stuck in a loop, or with far too few words for the singing in it, is read again in two halves
        func score(_ r: Reading) -> (words: Int, sung: Float, average: Float, stuck: Bool) {
            (words.split(r.tokens).count, Whisper.singing(vocals, r.from, r.to, level: level), Whisper.average(r.tokens), r.stuck || words.repetitive(r.tokens))
        }
        let odd = readings.indices.filter { i in
            let s = score(readings[i])
            return readings[i].to - readings[i].from > 8 * 16_000 && Whisper.suspicious(words: s.words, sung: s.sung, average: s.average, stuck: s.stuck)
        }
        if !odd.isEmpty {
            let halves = try read(odd.flatMap { i -> [(Int, Int)] in
                let cut = Whisper.quietCut(vocals, readings[i].from, readings[i].to)
                return [(readings[i].from, cut), (cut, readings[i].to)]
            }, heard, words, mel, step: { _ in progress(pieces.count, pieces.count) })
            for (k, i) in odd.enumerated().reversed() {
                let pair = [halves[2 * k], halves[2 * k + 1]]
                var sum: Float = 0, weight: Float = 0
                for h in pair {
                    let s = score(h), v = max(0.1, s.sung)
                    sum += v * Whisper.quality(words: s.words, sung: v, average: s.average, stuck: s.stuck)
                    weight += v
                }
                let s = score(readings[i])
                if sum / weight > Whisper.quality(words: s.words, sung: s.sung, average: s.average, stuck: s.stuck) { readings.replaceSubrange(i...i, with: pair) }
            }
        }

        let head = try Letters()
        var out: [Whisper.Segment] = []
        for r in readings {
            let said = words.split(r.stuck ? Whisper.trimmed(r.tokens, eot: Words.end + vocabulary) : r.tokens)
            if said.isEmpty || Whisper.average(r.tokens) < -1.2 { continue }   // nothing but guesses
            let spans = try autoreleasepool { try head.spans(said.map { words.letters($0.text) }, in: [r.letters]) }
            let from = Double(r.from) / 16_000, length = Double(r.to - r.from) / 16_000
            let starts = spans.map { from + min(length, Double($0.first) * frame) }
            out.append(Whisper.Segment(start: starts[0], end: from + min(length, Double(spans.last!.last + 1) * frame), words: said, starts: starts))
        }
        return out
    }
    static let frame = 0.08
    static let width = 1280
    static let vocabulary = 16_384

    static func padded(_ x: [Float], to n: Int) -> [Float] { x.count < n ? x + [Float](repeating: 0, count: n - x.count) : x }

    private static func read(_ pieces: [(Int, Int)], _ heard: [Float], _ words: Words, _ mel: Mel, step: @escaping (Int) -> Void) throws -> [Reading] {
        let e = try listen(pieces.map { p in { mel.features(Array(heard[p.0..<p.1])) } }, quarters: 4, step: step)
        let writer = try Writer()
        return try pieces.indices.map { i in
            step(4 * pieces.count + i)
            let r = try autoreleasepool { try writer.write(e.last[i]) }
            return Reading(from: pieces[i].0, to: pieces[i].1, tokens: r.tokens, stuck: r.stuck, letters: e.first[i])
        }
    }

    /// Sends every piece through the listening half of the model, one quarter of the model at a time.
    /// Returns what the first quarter gave (for timing) and what the last one gave (for writing).
    private static func listen(_ pieces: [() -> [Float]], quarters: Int, step: (Int) -> Void) throws -> (first: [Block], last: [Block]) {
        var x: [Block] = [], first: [Block] = []
        for q in 0..<quarters {
            let s = try Session("cohere_enc\(q + 1)")
            for i in pieces.indices {
                step(q * pieces.count + i)
                try autoreleasepool {
                    if q == 0 {
                        let m = Buffer(pieces[i](), zero: 0), n = m.count / Mel.bins, t = frames(n)
                        let y = Block(x: Buffer(count: t * width, zero: 0), frames: t)
                        try s.run([("mel", m.raw, [1, Int64(n), Int64(Mel.bins)], 1)], [("y", y.x.raw, [1, Int64(t), Int64(width)])])
                        x.append(y)
                    } else {
                        let t = x[i].frames, y = Block(x: Buffer(count: t * width, zero: 0), frames: t)
                        try s.run([("x", x[i].x.raw, [1, Int64(t), Int64(width)], 1)], [("y", y.x.raw, [1, Int64(t), Int64(width)])])
                        x[i] = y
                    }
                }
            }
            if q == 0 { first = x }
        }
        return (first, x)
    }
    /// The first step halves the time resolution three times, rounding up.
    static func frames(_ n: Int) -> Int { (0..<3).reduce(n) { m, _ in (m + 1) / 2 } }

    // MARK: known lyrics

    /// Times lyrics to a song. No words are recognised for this: the best way to say all the lyrics in order through the whole song is looked for directly.
    static func time(_ lines: [String], vocals: [Float], listen heard: [Float]?, progress: @escaping @Sendable (Int, Int) -> Void) throws -> [LyricsSync.Timed] {
        let split = lines.map(LyricsSync.words), words = try Words(), mel = try Mel()
        let all = split.flatMap { $0 }.map { words.letters($0 == LyricsWriter.unclearGap ? "" : $0.replacingOccurrences(of: LyricsWriter.unsureMark, with: "")) }
        let sung = all.indices.filter { !all[$0].isEmpty }
        guard !sung.isEmpty else { throw LyricsWriter.Failure(text: "There are no words to time.") }
        let pieces = Whisper.chunks(vocals), audio = padded(heard ?? vocals, to: vocals.count)
        guard !pieces.isEmpty else { throw LyricsSync.mismatch }
        let blocks = try listen(pieces.map { p in { mel.features(Array(audio[p.0..<p.1])) } }, quarters: 1) { progress($0 + 1, pieces.count) }.first
        let head = try Letters(), text = sung.map { all[$0] }
        let (spans, score) = try head.align(text, in: blocks)
        // the right words fit much better in their own order than in reverse; for the wrong song the order makes no difference
        let backwards = try head.align(text.reversed(), in: blocks).score
        guard score - backwards > 8 else { throw LyricsSync.mismatch }
        var at: [Double] = []   // when each frame of the joined pieces is, in the song
        for (p, b) in zip(pieces, blocks) { at += (0..<b.frames).map { Double(p.0) / 16_000 + Double($0) * frame } }
        var flat = [Double?](repeating: nil, count: all.count)
        for (i, s) in zip(sung, spans) { flat[i] = at[s.first] }
        var starts: [[Double?]] = [], k = 0
        for w in split { starts.append(Array(flat[k..<k + w.count])); k += w.count }
        return LyricsSync.finish(lines, starts)
    }

    // MARK: the parts

    /// One file of the model.
    final class Session {
        private let s: OpaquePointer
        init(_ name: String) throws {
            let threads = Int32(max(2, min(6, ProcessInfo.processInfo.activeProcessorCount - 1)))
            var err = [CChar](repeating: 0, count: 1024)
            guard let s = yb_session_create(Cohere.dir.appendingPathComponent(name + ".onnx").path, threads, 0, 3, &err, 1024) else {
                throw LyricsWriter.Failure(text: "Couldn't start the lyrics model: \(String(cString: err))")
            }
            self.s = s
        }
        deinit { yb_session_release(s) }
        func run(_ ins: [(String, UnsafeMutableRawPointer, [Int64], Int32)], _ outs: [(String, UnsafeMutableRawPointer, [Int64])]) throws {
            try Whisper.runModelRaw(s, ins, outs)
        }
    }

    /// The writing half: turns what was heard into text, most likely token first.
    final class Writer {
        private let cross: Session, dec: Session
        private let keys: Buffer<Float>, values: Buffer<Float>   // [tokens x layers x heads x 128]
        private static let layers = 8, heads = 8, keyHeads = 4, size = 128, room = 512
        /// start, English, exactly as said
        private static let prompt = [13764, 7, 4, 5, 221, 62]

        init() throws {
            cross = try Session("cohere_cross"); dec = try Session("cohere_dec")
            let n = Self.room * Self.layers * Self.keyHeads * Self.size
            keys = Buffer(count: n, zero: 0); values = Buffer(count: n, zero: 0)
        }

        func write(_ heard: Block) throws -> (tokens: [Whisper.Token], stuck: Bool) {
            let L = Self.layers, H = Self.heads, D = Self.size, T = heard.frames, V = Cohere.vocabulary
            let i64 = { (x: Int) in Int64(x) }
            let look = [i64(L), i64(H), i64(T), i64(D)]
            let ck = Buffer(count: L * H * T * D, zero: Float(0)), cv = Buffer(count: L * H * T * D, zero: Float(0)), logits = Buffer(count: V, zero: Float(0))
            try cross.run([("x", heard.x.raw, [1, i64(T), i64(Cohere.width)], 1)], [("ck", ck.raw, look), ("cv", cv.raw, look)])
            let row = L * Self.keyHeads * D
            var input = Self.prompt, seen = 0, out: [Whisper.Token] = [], stuck = true
            while seen + input.count <= Self.room {
                let n = input.count, ids = Buffer(input.map(i64), zero: 0), pos = Buffer((seen..<seen + n).map(i64), zero: 0)
                let shape = { (k: Int) in [i64(k), i64(L), i64(Self.keyHeads), i64(D)] }
                // the new keys and values land right behind the ones it already has
                try dec.run([("tokens", ids.raw, [1, i64(n)], 7), ("pos", pos.raw, [i64(n)], 7), ("pk", keys.raw, shape(seen), 1), ("pv", values.raw, shape(seen), 1),
                             ("ck", ck.raw, look, 1), ("cv", cv.raw, look, 1)],
                            [("logits", logits.raw, [1, 1, i64(V)]), ("nk", UnsafeMutableRawPointer(keys.p + seen * row), shape(n)), ("nv", UnsafeMutableRawPointer(values.p + seen * row), shape(n))])
                seen += n
                var best = 0, sum = 0.0
                for i in 1..<V where logits[i] > logits[best] { best = i }
                for i in 0..<V { sum += Double(exp(logits[i] - logits[best])) }
                if best == Words.end { stuck = false; break }
                out.append((best, Float(-log(sum))))
                if Whisper.repeating(out.map { $0.id }) { break }
                input = [best]
            }
            return (out, stuck)
        }
    }

    /// Token texts, and the letter groups that words are timed with.
    final class Words {
        static let end = 3
        private struct File: Decodable { let pieces: [String], special: [Int], letters: [String: Int], merges: [[String]] }
        private let pieces: [[UInt8]], groups: [String: Int], rank: [String: Int]

        init() throws {
            let f = try JSONDecoder().decode(File.self, from: Data(contentsOf: Cohere.dir.appendingPathComponent("cohere_words.json")))
            let special = Set(f.special)
            pieces = f.pieces.enumerated().map { i, p in
                if special.contains(i) { return [] }
                if p.count == 6, p.hasPrefix("<0x"), let b = UInt8(p.dropFirst(3).prefix(2), radix: 16) { return [b] }
                return Array(p.replacingOccurrences(of: "\u{2581}", with: " ").utf8)
            }
            groups = f.letters
            rank = Dictionary(f.merges.enumerated().map { ($1.joined(separator: "\n"), $0) }, uniquingKeysWith: { a, _ in a })
        }

        /// Joins tokens into words (a token starting with a space starts a word). A word's certainty is its least sure token.
        func split(_ toks: [Whisper.Token]) -> [(text: String, prob: Float)] {
            var out: [(bytes: [UInt8], prob: Float)] = []
            for (t, logp) in toks where t < pieces.count && !pieces[t].isEmpty {
                let b = pieces[t], p = exp(logp)
                if b.first == 32 || out.isEmpty { out.append((Array(b.drop { $0 == 32 }), p)) }
                else { out[out.count - 1].bytes += b; out[out.count - 1].prob = min(out[out.count - 1].prob, p) }
            }
            return out.compactMap { w in
                let s = String(decoding: w.bytes, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                return s.contains { $0.isLetter || $0.isNumber } ? (s, w.prob) : nil
            }
        }

        /// Text that compresses this well says the same thing over and over.
        func repetitive(_ toks: [Whisper.Token]) -> Bool { Whisper.repetitive(toks.filter { $0.id < pieces.count }.flatMap { pieces[$0.id] }) }

        /// The letter groups of a word, joined in the order the model learned (byte-pair merges). Empty for things that aren't sung.
        func letters(_ word: String) -> [Int] {
            let plain = word.precomposedStringWithCompatibilityMapping.lowercased().filter { $0.isLetter || $0.isNumber }
            if plain.isEmpty { return [] }
            var p = ("\u{2581}" + plain).unicodeScalars.map { String($0) }
            while p.count > 1 {
                var best = Int.max, at = 0
                for i in 0..<p.count - 1 { if let r = rank[p[i] + "\n" + p[i + 1]], r < best { best = r; at = i } }
                if best == Int.max { break }
                p[at] += p[at + 1]
                p.remove(at: at + 1)
            }
            var out: [Int] = []
            for g in p {
                if let id = groups[g] { out.append(id) } else { out += g.utf8.compactMap { groups[String(format: "<0x%02X>", $0)] } }
            }
            return out.filter { $0 != Letters.silence }
        }
    }

    /// Tells which letters are sung in each frame, and finds the best way through known words.
    final class Letters {
        static let count = 14_965, silence = 14_964
        private let s: Session
        init() throws { s = try Session("cohere_ctc") }

        /// The first and last frame of each word, over all blocks joined. Words without letters get the place of the word before.
        func spans(_ words: [[Int]], in blocks: [Block]) throws -> [(first: Int, last: Int)] {
            let sung = words.filter { !$0.isEmpty }
            let found = sung.isEmpty ? [] : try align(sung, in: blocks).spans
            var out: [(first: Int, last: Int)] = [], k = 0
            for w in words {
                if w.isEmpty { out.append(out.last ?? (0, 0)) } else { out.append(found[k]); k += 1 }
            }
            return out
        }

        /// The best path through the letters of all words in order. `score`: how close those letters come to the most likely ones, 0 at best.
        func align(_ words: [[Int]], in blocks: [Block]) throws -> (spans: [(first: Int, last: Int)], score: Double) {
            let text = words.flatMap { $0 }, n = text.count, frames = blocks.reduce(0) { $0 + $1.frames }
            var labels = [Int](repeating: Self.silence, count: 2 * n + 1)
            for i in 0..<n { labels[2 * i + 1] = text[i] }
            // only the letters of these words, for every frame
            var fit = [Float](repeating: 0, count: frames * (n + 1)), top = [Float](repeating: 0, count: frames), f = 0
            for b in blocks {
                let all = Buffer(count: b.frames * Self.count, zero: Float(0))
                try s.run([("x", b.x.raw, [1, Int64(b.frames), Int64(Cohere.width)], 1)], [("ctc", all.raw, [1, Int64(b.frames), Int64(Self.count)])])
                for t in 0..<b.frames {
                    let row = all.p + t * Self.count
                    vDSP_maxv(row, 1, &top[f], vDSP_Length(Self.count))
                    for i in 0..<n { fit[f * (n + 1) + i] = row[text[i]] - top[f] }
                    fit[f * (n + 1) + n] = row[Self.silence] - top[f]
                    f += 1
                }
            }
            let spans = Self.path(text, frames: frames) { t, i in fit[t * (n + 1) + i] }
            var score = 0.0
            for i in 0..<n { score += Double((spans[i].first...spans[i].last).map { fit[$0 * (n + 1) + i] }.max()!) }
            var out: [(first: Int, last: Int)] = [], k = 0
            for w in words { out.append((spans[k].first, spans[k + w.count - 1].last)); k += w.count }
            return (out, score / Double(n))
        }

        /// The first and last frame of each letter on the best path: letters in order, silence allowed between them and needed between two equal ones.
        /// `fit(t, i)` is how well letter i fits frame t (i = the letter count: silence).
        static func path(_ text: [Int], frames T: Int, fit: (Int, Int) -> Float) -> [(first: Int, last: Int)] {
            let n = text.count, S = 2 * n + 1
            var needed = n
            for i in stride(from: 1, to: n, by: 1) where text[i] == text[i - 1] { needed += 1 }
            if T < needed { return (0..<n).map { let f = min(max(T, 1) - 1, $0 * T / n); return (f, f) } }   // faster than it can follow: spread evenly
            var best = [Double](repeating: -.infinity, count: S), back = [UInt8](repeating: 0, count: T * S)
            best[0] = Double(fit(0, n)); best[1] = Double(fit(0, 0))
            for t in stride(from: 1, to: T, by: 1) {
                let quiet = Double(fit(t, n))
                for s in stride(from: min(S - 1, 2 * t + 1), through: 0, by: -1) {
                    var b = best[s], k: UInt8 = 0
                    if s > 0, best[s - 1] > b { b = best[s - 1]; k = 1 }
                    if s > 2, s % 2 == 1, text[s / 2] != text[s / 2 - 1], best[s - 2] > b { b = best[s - 2]; k = 2 }
                    best[s] = b + (s % 2 == 1 ? Double(fit(t, s / 2)) : quiet)
                    back[t * S + s] = k
                }
            }
            var out = [(first: Int, last: Int)](repeating: (0, 0), count: n), s = best[S - 1] >= best[S - 2] ? S - 1 : S - 2, inside = -1
            for t in stride(from: T - 1, through: 0, by: -1) {
                if s % 2 == 1 {
                    if inside != s { out[s / 2].last = t; inside = s }
                    out[s / 2].first = t
                }
                s -= Int(back[t * S + s])
            }
            return out
        }
    }

    /// Turns audio into the picture the model listens to: 128 bands every 10 ms.
    final class Mel {
        static let bins = 128
        private static let size = 512, half = 257, window = 400, hop = 160
        private let win: [Float], bands: [Float]             // bands: [257 x 128]
        private let cosT: [Float], sinT: [Float]             // [512 x 257]

        init() throws {
            let d = try Data(contentsOf: Cohere.dir.appendingPathComponent("cohere_mel.f32"))
            let m: [Float] = d.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
            let H = Self.half, B = Self.bins, N = Self.size
            guard m.count == Self.window + B * H else { throw LyricsWriter.Failure(text: "The lyrics model files don't match. Delete the lyrics model in Settings and download it again.") }
            var w = [Float](repeating: 0, count: N), b = [Float](repeating: 0, count: H * B)
            for i in 0..<Self.window { w[(N - Self.window) / 2 + i] = m[i] }
            for i in 0..<B { for k in 0..<H { b[k * B + i] = m[Self.window + i * H + k] } }
            var c = [Float](repeating: 0, count: N * H), s = c
            for n in 0..<N { for k in 0..<H {
                let a = 2 * Double.pi * Double(k * n % N) / Double(N)
                c[n * H + k] = Float(cos(a)); s[n * H + k] = Float(-sin(a))
            } }
            win = w; bands = b; cosT = c; sinT = s
        }

        /// [frames x 128], each band with mean 0 and spread 1 over the piece.
        func features(_ x: [Float]) -> [Float] {
            let N = Self.size, H = Self.half, B = Self.bins, T = max(1, x.count / Self.hop)
            var framed = [Float](repeating: 0, count: T * N)
            for t in 0..<T { for i in 0..<N {
                let k = t * Self.hop + i - N / 2
                if win[i] != 0, k >= 0, k < x.count { framed[t * N + i] = (k > 0 ? x[k] - 0.97 * x[k - 1] : x[k]) * win[i] }
            } }
            var re = [Float](repeating: 0, count: T * H), im = re, power = re
            vDSP_mmul(framed, 1, cosT, 1, &re, 1, vDSP_Length(T), vDSP_Length(H), vDSP_Length(N))
            vDSP_mmul(framed, 1, sinT, 1, &im, 1, vDSP_Length(T), vDSP_Length(H), vDSP_Length(N))
            for i in 0..<T * H { power[i] = re[i] * re[i] + im[i] * im[i] }
            var out = [Float](repeating: 0, count: T * B)
            vDSP_mmul(power, 1, bands, 1, &out, 1, vDSP_Length(T), vDSP_Length(B), vDSP_Length(H))
            for i in 0..<T * B { out[i] = log(out[i] + 0x1p-24) }
            for b in 0..<B {
                var sum = 0.0, sq = 0.0
                for t in 0..<T { sum += Double(out[t * B + b]) }
                let mean = sum / Double(T)
                for t in 0..<T { let d = Double(out[t * B + b]) - mean; sq += d * d }
                let g = 1 / ((sq / Double(max(1, T - 1))).squareRoot() + 1e-5)
                for t in 0..<T { out[t * B + b] = Float((Double(out[t * B + b]) - mean) * g) }
            }
            return out
        }
    }
}

/// The downloadable models that write and time lyrics.
enum LyricsModel: CaseIterable, Sendable {
    case whisper, cohere

    /// The one chosen in Settings to write lyrics; nil for Apple's speech recognition.
    static var writer: LyricsModel? { Cohere.enabled ? .cohere : Whisper.enabled ? .whisper : nil }
    /// The one that times known lyrics: Cohere is better and quicker at it, so it's used whenever it's there or chosen.
    static var timer: LyricsModel { Cohere.enabled || Cohere.ready ? .cohere : .whisper }

    var name: String { self == .cohere ? "Cohere" : "Whisper" }
    var approxMB: Int { self == .cohere ? Cohere.approxMB : Whisper.approxMB }
    var size: String { approxMB < 1000 ? "\(approxMB) MB" : String(format: "%.1f GB", Double(approxMB) / 1000) }
    var ready: Bool { self == .cohere ? Cohere.ready : Whisper.ready }
    var bytesOnDisk: Int64 { self == .cohere ? Cohere.bytesOnDisk : Whisper.bytesOnDisk }
    func delete() { if self == .cohere { Cohere.delete() } else { Whisper.delete() } }

    func download(progress: @escaping @Sendable (Double) -> Void) async throws {
        if self == .cohere { try await Cohere.download(progress: progress) } else { try await Whisper.download(progress: progress) }
    }
    func transcribe(_ vocals: [Float], listen: [Float]?, progress: @escaping @Sendable (Int, Int) -> Void) throws -> [Whisper.Segment] {
        try self == .cohere ? Cohere.transcribe(vocals, listen: listen, progress: progress) : Whisper.transcribe(vocals, listen: listen, progress: progress)
    }
    func time(_ lines: [String], vocals: [Float], listen: [Float]?, progress: @escaping @Sendable (Int, Int) -> Void) throws -> [LyricsSync.Timed] {
        try self == .cohere ? Cohere.time(lines, vocals: vocals, listen: listen, progress: progress) : LyricsSync.time(lines, vocals: vocals, listen: listen, progress: progress)
    }
}
