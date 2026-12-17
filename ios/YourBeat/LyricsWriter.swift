import AVFoundation
import Speech

/// Writes lyrics from the separated vocal stem with Apple's on-device speech recognition.
/// Nothing leaves the iPhone: the song, the vocals and the words all stay on the device.
/// Sung words are harder to recognise than speech, so the result is a draft to fix up.
enum LyricsWriter {
    struct Line { var text: String; var start: Double }

    struct Failure: LocalizedError {
        let text: String
        var errorDescription: String? { text }
    }

    private struct Word { var text: String; var start: Double; var end: Double; var confidence: Float = 1 }

    /// Marks in the lyrics text: a word the recogniser wasn't sure of ends with this, and a sung stretch with no words is shown as `unclearGap`.
    static let unsureMark = "(?)"
    static let unclearGap = "[?]"

    /// Turns the vocal stem into lyric lines with start times (seconds).
    static func write(songId: String) async throws -> [Line] {
        let wav = FileManager.default.temporaryDirectory.appendingPathComponent("vocals-\(songId).caf")
        defer { try? FileManager.default.removeItem(at: wav) }
        let ready: Bool
        do { ready = try prepareVocals(from: Paths.stem(songId, Stem.vocals.rawValue), to: wav) }
        catch { throw Failure(text: "Couldn't prepare the vocals (\(describe(error))).") }
        guard ready else { throw Failure(text: "This song has almost no vocals, so there are no lyrics to write.") }
        var words: [Word] = []
        do {
            #if compiler(>=6.2)
            if #available(iOS 26.0, *) { words = try await modern(wav) } else { words = try await classic(wav) }
            #else
            words = try await classic(wav)
            #endif
        } catch let f as Failure {
            throw f
        } catch {
            let ns = error as NSError
            // "No speech detected" from the recogniser
            if ns.code == 1110 || ns.code == 203 { throw Failure(text: "No words could be made out in the vocals. You can paste the lyrics instead.") }
            throw Failure(text: "Speech recognition stopped (\(describe(error))). You can paste the lyrics instead.")
        }
        words = markUnclear(words, wav: wav)
        let lines = group(words)
        if lines.isEmpty { throw Failure(text: "No words could be made out in the vocals. You can paste the lyrics instead.") }
        return lines
    }

    private static func describe(_ e: Error) -> String {
        let ns = e as NSError
        return "\(ns.domain) \(ns.code)"
    }

    // MARK: audio

    /// Reads the next chunk, never past the end: reading at the end of a file can fail without an error.
    private static func readChunk(_ f: AVAudioFile, _ buf: AVAudioPCMBuffer, _ chunk: AVAudioFrameCount) throws -> Int {
        let left = f.length - f.framePosition
        if left <= 0 { buf.frameLength = 0; return 0 }
        try f.read(into: buf, frameCount: AVAudioFrameCount(min(Int64(chunk), left)))
        return Int(buf.frameLength)
    }

    /// Writes the vocals as 16 kHz mono, turned up so quiet singing is clear. Returns false if there are hardly any vocals.
    static func prepareVocals(from src: URL, to dest: URL) throws -> Bool {
        let inFile = try AVAudioFile(forReading: src)
        let inFmt = inFile.processingFormat
        let chunk: AVAudioFrameCount = 131_072
        guard let buf = AVAudioPCMBuffer(pcmFormat: inFmt, frameCapacity: chunk) else { return false }
        // pass 1: loudness
        var peak: Float = 0, sum: Double = 0, n = 0
        while true {
            let len = try readChunk(inFile, buf, chunk)
            if len == 0 { break }
            for c in 0..<Int(inFmt.channelCount) {
                let d = buf.floatChannelData![c]
                for i in 0..<len { let v = abs(d[i]); peak = max(peak, v); sum += Double(v * v) }
            }
            n += len * Int(inFmt.channelCount)
        }
        let rms = sqrt(sum / Double(max(n, 1)))
        if rms < 0.004 || peak < 0.02 { return false }
        let gain = min(8, 0.9 / peak)

        // pass 2: mono, 16 kHz
        inFile.framePosition = 0
        let outFmt = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false)!
        let out = try AVAudioFile(forWriting: dest, settings: [
            AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 16_000, AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false,
        ], commonFormat: .pcmFormatFloat32, interleaved: false)
        let monoIn = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: inFmt.sampleRate, channels: 1, interleaved: false)!
        guard let mono = AVAudioPCMBuffer(pcmFormat: monoIn, frameCapacity: chunk),
              let conv = AVAudioConverter(from: monoIn, to: outFmt),
              let res = AVAudioPCMBuffer(pcmFormat: outFmt, frameCapacity: chunk / 2) else { return false }
        var done = false
        while !done {
            let len = try readChunk(inFile, buf, chunk)
            if len == 0 { done = true }
            let L = buf.floatChannelData![0], R = buf.floatChannelData![inFmt.channelCount > 1 ? 1 : 0]
            let M = mono.floatChannelData![0]
            for i in 0..<len { M[i] = (L[i] + R[i]) * 0.5 * gain }
            mono.frameLength = AVAudioFrameCount(len)
            var fed = false
            var err: NSError?
            res.frameLength = 0
            conv.convert(to: res, error: &err) { _, status in
                if done { status.pointee = .endOfStream; return nil }
                if fed { status.pointee = .noDataNow; return nil }
                fed = true; status.pointee = .haveData; return mono
            }
            if let err { throw err }
            if res.frameLength > 0 { try out.write(from: res) }
        }
        return true
    }

    // MARK: recognition

    #if compiler(>=6.2)
    @available(iOS 26.0, *)
    private static func modern(_ url: URL) async throws -> [Word] {
        let supported = await SpeechTranscriber.supportedLocales
        let want = [Locale.current, Locale(identifier: "en-US")]
        guard let locale = want.lazy.compactMap({ w in supported.first { $0.identifier(.bcp47) == w.identifier(.bcp47) } }).first
                ?? supported.first(where: { $0.language.languageCode == Locale.current.language.languageCode }) else {
            return try await classic(url)
        }
        let transcriber = SpeechTranscriber(locale: locale, transcriptionOptions: [], reportingOptions: [], attributeOptions: [.audioTimeRange])
        if let req = try await AssetInventory.assetInstallationRequest(supporting: [transcriber]) {
            try await req.downloadAndInstall()   // Apple's speech model for this language, one time
        }
        let analyzer = SpeechAnalyzer(modules: [transcriber])
        let collect = Task { () throws -> [Word] in
            var words: [Word] = []
            for try await r in transcriber.results {
                for run in r.text.runs {
                    guard let range = run.audioTimeRange else { continue }
                    let t = String(r.text[run.range].characters).trimmingCharacters(in: .whitespacesAndNewlines)
                    if t.isEmpty { continue }
                    words.append(Word(text: t, start: range.start.seconds, end: range.end.seconds))
                }
            }
            return words
        }
        let file = try AVAudioFile(forReading: url)
        if let last = try await analyzer.analyzeSequence(from: file) {
            try await analyzer.finalizeAndFinish(through: last)
        } else {
            await analyzer.cancelAndFinishNow()
        }
        return try await collect.value
    }
    #endif

    /// iOS 17 to 25: the older on-device recogniser.
    private static func classic(_ url: URL) async throws -> [Word] {
        let status = await withCheckedContinuation { (c: CheckedContinuation<SFSpeechRecognizerAuthorizationStatus, Never>) in
            SFSpeechRecognizer.requestAuthorization { @Sendable s in c.resume(returning: s) }
        }
        guard status == .authorized else {
            throw Failure(text: "Allow Speech Recognition for YourBeat in Settings › Privacy & Security to write lyrics.")
        }
        guard let rec = SFSpeechRecognizer(locale: Locale.current) ?? SFSpeechRecognizer(locale: Locale(identifier: "en-US")),
              rec.isAvailable, rec.supportsOnDeviceRecognition else {
            throw Failure(text: "On-device speech recognition isn't available for your language on this iPhone.")
        }
        let req = SFSpeechURLRecognitionRequest(url: url)
        req.requiresOnDeviceRecognition = true   // never send audio to a server
        req.shouldReportPartialResults = false
        req.addsPunctuation = true
        return try await withCheckedThrowingContinuation { c in
            var finished = false
            _ = rec.recognitionTask(with: req) { result, error in
                if finished { return }
                if let result, result.isFinal {
                    finished = true
                    c.resume(returning: result.bestTranscription.segments.map {
                        Word(text: $0.substring, start: $0.timestamp, end: $0.timestamp + $0.duration, confidence: $0.confidence)
                    })
                } else if let error {
                    finished = true
                    c.resume(throwing: error)
                }
            }
        }
    }

    // MARK: unclear words

    /// Flags words the recogniser wasn't sure of, and adds a [?] where the vocals are clearly singing but no words came out.
    private static func markUnclear(_ input: [Word], wav: URL) -> [Word] {
        var words = input.sorted { $0.start < $1.start }
        for i in words.indices where words[i].confidence > 0 && words[i].confidence < 0.35 {
            words[i].text += unsureMark
        }
        // loudness every 50 ms of the prepared (normalised) vocals
        guard let f = try? AVAudioFile(forReading: wav),
              let buf = AVAudioPCMBuffer(pcmFormat: f.processingFormat, frameCapacity: AVAudioFrameCount(f.length)) else { return words }
        do { try f.read(into: buf, frameCount: AVAudioFrameCount(f.length)) } catch { return words }
        let hop = Int(f.processingFormat.sampleRate * 0.05)
        let x = buf.floatChannelData![0], n = Int(buf.frameLength)
        var voiced: [Bool] = []
        var i = 0
        while i + hop <= n {
            var e: Float = 0
            for j in i..<(i + hop) { e += x[j] * x[j] }
            voiced.append((e / Float(hop)).squareRoot() > 0.05)
            i += hop
        }
        func singing(_ a: Double, _ b: Double) -> Double {
            let lo = max(0, Int(a / 0.05)), hi = min(voiced.count, Int(b / 0.05))
            return lo < hi ? Double(voiced[lo..<hi].filter { $0 }.count) * 0.05 : 0
        }
        var out: [Word] = []
        var prevEnd = 0.0
        for w in words + [Word(text: "", start: Double(voiced.count) * 0.05, end: 0)] {
            if w.start - prevEnd > 1.0, singing(prevEnd + 0.2, w.start - 0.2) > 0.7 {
                out.append(Word(text: unclearGap, start: prevEnd + 0.2, end: w.start - 0.2))
            }
            if !w.text.isEmpty { out.append(w); prevEnd = w.end }
        }
        return out
    }

    // MARK: lines

    /// Starts a new line after a pause, after sentence punctuation, or once a line gets long.
    private static func group(_ words: [Word]) -> [Line] {
        var lines: [Line] = []
        var cur: [Word] = []
        func flush() {
            guard let first = cur.first else { return }
            var t = cur.map(\.text).joined(separator: " ")
            t = t.prefix(1).uppercased() + t.dropFirst()
            lines.append(Line(text: t, start: first.start))
            cur = []
        }
        for w in words.sorted(by: { $0.start < $1.start }) {
            if let last = cur.last {
                let pause = w.start - last.end
                let endsSentence = last.text.last.map { ".!?".contains($0) } ?? false
                if pause > 0.6 || (endsSentence && cur.count >= 3) || cur.count >= 10 { flush() }
            }
            cur.append(w)
        }
        flush()
        return lines
    }
}
