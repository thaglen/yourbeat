import Foundation

/// Times known lyrics (pasted in, or already with the song) to the vocals, so nobody has to tap along.
/// Whisper first writes down what it hears. Even when it gets many words wrong, as with screamed vocals, enough of them
/// match the real lyrics to tell which stretch of the song each line belongs to. Then Whisper is given the real words for
/// each stretch, and where it listens while reading them shows when each one is sung (Engine.wordStarts).
/// tools/lyrics_bench/paste.py is the same method in Python and measures it; keep the two in step.
enum LyricsSync {
    /// Lines with the start of every word, in seconds.
    struct Timed { var text: String; var words: [Double] }

    // MARK: text

    /// Pasted lyrics without what isn't sung: "[Chorus]" and "Verse 2:" headings go, and a line ending in "(x3)" is written out 3 times.
    static func tidy(_ text: String) -> [String] {
        var out: [String] = []
        for raw in text.components(separatedBy: .newlines) {
            var line = raw.trimmingCharacters(in: .whitespaces)
            if line.isEmpty || isHeading(line) { continue }
            var times = 1
            if let r = line.range(of: #"(?:\s+|\s*[\(\[]\s*)(?:[x×]\s*([2-9])|([2-9])\s*[x×])\s*[\)\]]?$"#, options: [.regularExpression, .caseInsensitive]),
               r.lowerBound > line.startIndex, let n = line[r].compactMap(\.wholeNumberValue).first {
                times = n
                line = String(line[..<r.lowerBound]).trimmingCharacters(in: .whitespaces)
            }
            if line.isEmpty || isHeading(line) { continue }
            for _ in 0..<times { out.append(line) }
        }
        return out
    }

    private static func isHeading(_ line: String) -> Bool {
        if line.hasPrefix("["), line.hasSuffix("]"), line != LyricsWriter.unclearGap, !line.dropFirst().dropLast().contains("[") { return true }
        let names = "verse|chorus|pre-?\\s?chorus|post-?\\s?chorus|bridge|intro|outro|hook|refrain|interlude|instrumental|solo|guitar solo|breakdown"
        return line.range(of: "^\\(?(?:\(names))\\s*[0-9]*\\s*\\)?\\s*:?$", options: [.regularExpression, .caseInsensitive]) != nil
    }

    /// The words of a line as karaoke shows them (split at spaces).
    static func words(_ line: String) -> [String] { line.split(separator: " ").map(String.init) }

    /// Lowercase letters and digits only; empty for things that aren't words.
    static func key(_ w: String) -> String {
        if w == LyricsWriter.unclearGap { return "" }
        return String(w.replacingOccurrences(of: LyricsWriter.unsureMark, with: "").lowercased().filter { $0.isLetter || $0.isNumber })
    }

    // MARK: matching

    /// 1 for the same word, less for similar ones.
    static func similarity(_ a: [Character], _ b: [Character]) -> Double {
        if a == b { return 1 }
        if a.isEmpty || b.isEmpty { return 0 }
        var row = [Int](repeating: 0, count: b.count + 1)   // longest common subsequence
        for x in a {
            var diag = 0
            for j in 1...b.count {
                let up = row[j]
                row[j] = x == b[j - 1] ? diag + 1 : max(up, row[j - 1])
                diag = up
            }
        }
        return 2 * Double(row[b.count]) / Double(a.count + b.count)
    }

    /// For each real word, the heard word it matches, or nil. `late(i, j)` is a cost for matching words far apart in time.
    static func match(_ real: [String], _ heard: [String], late: (Int, Int) -> Double) -> [Int?] {
        let n = real.count, m = heard.count
        var out = [Int?](repeating: nil, count: n)
        guard n > 0, m > 0 else { return out }
        let R = real.map(Array.init), H = heard.map(Array.init)
        let gap = -0.4
        var prev = (0...m).map { Double($0) * gap }
        var back = [UInt8](repeating: 0, count: (n + 1) * (m + 1))   // 0 = pair, 1 = real word not heard, 2 = extra heard word
        var good = [Bool](repeating: false, count: (n + 1) * (m + 1))
        for j in 1...m { back[j] = 2 }
        for i in 1...n {
            var cur = [Double](repeating: 0, count: m + 1)
            cur[0] = Double(i) * gap
            back[i * (m + 1)] = 1
            for j in 1...m {
                let s = similarity(R[i - 1], H[j - 1])
                let score = s == 1 ? 1 + Double(min(R[i - 1].count, 6)) / 6 : s > 0.6 ? s : -0.9
                let pair = prev[j - 1] + score - late(i - 1, j - 1), skip = prev[j] + gap, extra = cur[j - 1] + gap
                let at = i * (m + 1) + j
                good[at] = s > 0.6
                if pair >= skip && pair >= extra { cur[j] = pair } else if skip >= extra { cur[j] = skip; back[at] = 1 } else { cur[j] = extra; back[at] = 2 }
            }
            prev = cur
        }
        var i = n, j = m
        while i > 0 || j > 0 {
            let at = i * (m + 1) + j
            switch back[at] {
            case 0: if good[at] { out[i - 1] = j - 1 }; i -= 1; j -= 1
            case 1: i -= 1
            default: j -= 1
            }
        }
        return out
    }

    /// Runs of 4 words that occur exactly once in both texts, as an increasing chain of (real, heard) positions: places that can't be confused
    /// with a repeat of the same line elsewhere in the song.
    static func landmarks(_ real: [String], _ heard: [String]) -> [(Int, Int)] {
        func once(_ w: [String]) -> [[String]: Int] {
            guard w.count >= 4 else { return [:] }
            var at: [[String]: Int] = [:], twice = Set<[String]>()
            for i in 0...(w.count - 4) {
                let g = Array(w[i..<i + 4])
                if at.updateValue(i, forKey: g) != nil { twice.insert(g) }
            }
            return at.filter { !twice.contains($0.key) }
        }
        let a = once(real), b = once(heard)
        let pairs = a.compactMap { g, i in b[g].map { (i, $0) } }.sorted { $0.0 < $1.0 }
        guard !pairs.isEmpty else { return [] }
        var best: [(len: Int, from: Int)] = []
        for q in pairs.indices {
            var b = (len: 1, from: -1)
            for r in 0..<q where pairs[r].1 < pairs[q].1 && best[r].len + 1 > b.len { b = (best[r].len + 1, r) }
            best.append(b)
        }
        var q = best.indices.max { best[$0].len < best[$1].len }!, chain: [(Int, Int)] = []
        while q >= 0 { chain.append(pairs[q]); q = best[q].from }
        return chain.reversed()
    }

    /// Straight lines through points with increasing x.
    static func interpolate(_ x: Double, _ xs: [Double], _ ys: [Double]) -> Double {
        guard let k = xs.firstIndex(where: { $0 >= x }) else { return ys.last ?? 0 }
        if k == 0 || xs[k] == x { return ys[k] }
        return ys[k - 1] + (ys[k] - ys[k - 1]) * (x - xs[k - 1]) / (xs[k] - xs[k - 1])
    }

    /// Which piece of the song each real word is sung in. `heard` are Whisper's own words with start times, `pieces` in seconds,
    /// `clock(t)` = seconds of singing before t. Also returns how many words were matched.
    static func assign(_ real: [String], heard: [(key: String, start: Double)], pieces: [(Double, Double)], clock: (Double) -> Double, total: Double) -> (piece: [Int], matched: Int) {
        let hk = heard.map(\.key), at = heard.map { clock($0.start) }
        let marks = landmarks(real, hk)
        let lx = [-1.0] + marks.map { Double($0.0) } + [Double(real.count)], ly = [0.0] + marks.map { at[$0.1] } + [total]
        let expected = real.indices.map { interpolate(Double($0), lx, ly) }
        let m = match(real, hk) { i, j in min(0.05 * abs(expected[i] - at[j]), 1.5) }
        let hit = real.indices.filter { m[$0] != nil }
        // a match all on its own is weak evidence: it needs a neighbour that was heard close to it
        let sure = hit.indices.filter { q in
            let i = hit[q]
            if q > 0, i - hit[q - 1] <= 3, m[i]! - m[hit[q - 1]]! <= 5 { return true }
            return q + 1 < hit.count && hit[q + 1] - i <= 3 && m[hit[q + 1]]! - m[i]! <= 5
        }.map { hit[$0] }
        let xs = [-1.0] + sure.map(Double.init) + [Double(real.count)], ys = [0.0] + sure.map { at[m[$0]!] } + [total]
        let ends = pieces.map { clock($0.1) }
        var out: [Int] = [], last = 0
        for i in real.indices {
            let pos = interpolate(Double(i), xs, ys)
            last = max(last, min(ends.firstIndex { $0 > pos } ?? pieces.count - 1, pieces.count - 1))
            out.append(last)
        }
        return (out, sure.count)
    }

    // MARK: timing

    static let mismatch = LyricsWriter.Failure(text: "These lyrics don't seem to match the singing in this song, so they couldn't be timed. Check that they're for this version, or tap along to sync them.")

    /// Times `lines` to a song. `vocals` and `listen` are as for Whisper.transcribe.
    static func time(_ lines: [String], vocals: [Float], listen: [Float]?, progress: @escaping @Sendable (Int, Int) -> Void) throws -> [Timed] {
        let split = lines.map(words)
        var flat: [(line: Int, word: Int, key: String)] = []
        for (l, ws) in split.enumerated() { for (k, w) in ws.enumerated() { let q = key(w); if !q.isEmpty { flat.append((l, k, q)) } } }
        guard !flat.isEmpty else { throw LyricsWriter.Failure(text: "There are no words to time.") }

        let count = Whisper.chunks(vocals).count
        let engine = try Whisper.Engine()
        let heard = try Whisper.transcribe(vocals, listen: listen, engine: engine) { k, _ in progress(k, 2 * count) }
        let spans = heard.pieces.map { (Double($0.0) / 16_000, Double($0.1) / 16_000) }
        let said = heard.segments.flatMap { s in zip(s.words, s.starts).map { (key: key($0.text), start: $1) } }.filter { !$0.key.isEmpty }
        let none = mismatch
        guard !spans.isEmpty, !said.isEmpty else { throw none }

        // seconds of singing before each 50 ms of the song
        let level = Whisper.singingLevel(vocals)
        var clock = [0.0]
        for r in Whisper.loudness(vocals, 0, vocals.count) { clock.append(clock.last! + (r > level ? 0.05 : 0) + 0.0005) }
        let at = { (t: Double) in clock[min(clock.count - 1, max(0, Int(t * 20)))] }
        let (piece, matched) = assign(flat.map(\.key), heard: said, pieces: spans, clock: at, total: clock.last!)
        guard Double(matched) >= 0.2 * Double(flat.count) else { throw none }

        var audio = listen ?? vocals
        if audio.count < vocals.count { audio += [Float](repeating: 0, count: vocals.count - audio.count) }
        var starts = split.map { [Double?](repeating: nil, count: $0.count) }
        for (p, span) in heard.pieces.enumerated() {
            progress(count + 1 + p * count / heard.pieces.count, 2 * count)
            let mine = flat.indices.filter { piece[$0] == p }
            if mine.isEmpty { continue }
            let text = mine.map { i in split[flat[i].line][flat[i].word].replacingOccurrences(of: LyricsWriter.unsureMark, with: "") }
            let t = try autoreleasepool { try engine.time(text, in: Array(audio[span.0..<span.1])) }
            for (i, s) in zip(mine, t) { starts[flat[i].line][flat[i].word] = spans[p].0 + s }
        }
        return finish(lines, starts)
    }

    /// Fills in words that got no time (symbols, or more words than fit a piece) and keeps everything in order.
    static func finish(_ lines: [String], _ starts: [[Double?]]) -> [Timed] {
        var out: [Timed] = [], last = 0.0
        for (l, line) in lines.enumerated() {
            var w: [Double] = []
            for (k, s) in starts[l].enumerated() {
                if let s { last = max(last, s) } else {
                    let rest = starts[l][k...].compactMap { $0 }
                    let next = rest.first ?? starts[(l + 1)...].first { $0.contains { $0 != nil } }?.compactMap { $0 }.first
                    last = max(last, min(next ?? last, last + 0.3))
                }
                w.append(last)
            }
            if w.isEmpty { w = [last] }
            out.append(Timed(text: line, words: w))
        }
        return out
    }
}
