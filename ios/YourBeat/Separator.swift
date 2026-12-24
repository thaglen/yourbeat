import AVFoundation
import Accelerate

/// On-device stem separation with HT-Demucs 6-stem (ONNX) via ONNX Runtime.
/// Splits the song into 7.8 s windows with 25% overlap and triangular overlap-add,
/// writing each finished piece straight to the stem files so memory stays flat.
/// A separation model file: HT-Demucs 6-stem exported with chunked attention (tools/export_models.py).
struct ModelSpec {
    let file: String
    let segment: Int          // window length in samples
    let size: Int64
    let label: String
    var url: URL { URL(string: "https://github.com/thaglen/yourbeat/releases/download/models-v1/\(file)")! }
    var localURL: URL { Paths.support.appendingPathComponent(file) }

    /// 7.8 s windows: the model's native setting, best quality.
    static let full = ModelSpec(file: "htdemucs_6s_seg7p8.onnx", segment: 343_980, size: 258_216_155, label: "best quality")
    /// 3.9 s windows: needs less memory, for iPhones with less headroom.
    static let lite = ModelSpec(file: "htdemucs_6s_seg3p9.onnx", segment: 171_990, size: 251_447_651, label: "low memory")

    /// Peak memory each model needs while splitting (measured in the simulator, plus margin).
    var neededBytes: UInt64 { self.file == ModelSpec.full.file ? ModelSpec.fullNeed : ModelSpec.liteNeed }
    // Simulator peaks were 2.0 GB (full) and 1.1 GB (lite); a real iPhone used about 1.35x the
    // simulator figure for the original model, so leave that much headroom.
    static let fullNeed: UInt64 = 3_000 * 1_048_576
    static let liteNeed: UInt64 = 1_600 * 1_048_576

    /// Picks the best model that fits in the memory iOS lets this app use right now.
    static func choose() -> ModelSpec { SplitMode.current == .full ? .full : .lite }
}

/// The "Split mode" setting. Low memory is the default: the 7.8 s model was stopped by iOS even
/// on an iPhone 17 Pro Max. After iOS stops a split, the app switches back to low memory.
enum SplitMode: String, CaseIterable, Identifiable {
    case lite, full
    var id: String { rawValue }
    var label: String { self == .full ? "Best quality" : "Low memory" }
    static let key = "splitMode"
    static var current: SplitMode {
        let d = UserDefaults.standard
        if let v = d.string(forKey: key), let m = SplitMode(rawValue: v) { return m }
        return .lite
    }
}

final class Separator: NSObject, URLSessionDownloadDelegate {
    let spec: ModelSpec
    var seg: Int { spec.segment }
    var stride: Int { Int((Double(spec.segment) * 0.75).rounded()) }

    init(spec: ModelSpec = .choose()) { self.spec = spec }

    enum Phase { case download(Double), loading, separating(Double, String) }

    var cancelled = false
    private var onProgress: ((Phase) -> Void)?
    private var downloadCont: CheckedContinuation<URL, Error>?
    private var loggedStep = 0

    var modelReady: Bool {
        let size = (try? FileManager.default.attributesOfItem(atPath: spec.localURL.path)[.size] as? Int64) ?? 0
        return size == spec.size
    }

    // MARK: model download

    func ensureModel(progress: @escaping (Phase) -> Void) async throws {
        if modelReady { SplitLog.add("Model already downloaded"); return }
        SplitLog.add("Downloading the model from \(spec.url.host ?? "")")
        onProgress = progress
        let session = URLSession(configuration: .default, delegate: self, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        let tmp: URL = try await withCheckedThrowingContinuation { cont in
            downloadCont = cont
            session.downloadTask(with: spec.url).resume()
        }
        // remove the older Hugging Face model from earlier builds
        try? FileManager.default.removeItem(at: Paths.model)
        try? FileManager.default.removeItem(at: spec.localURL)
        try FileManager.default.moveItem(at: tmp, to: spec.localURL)
        guard modelReady else { throw AudioFileError.readFailed("the model download was incomplete. Try again.") }
        SplitLog.add("Model downloaded and checked")
        var u = spec.localURL
        var rv = URLResourceValues(); rv.isExcludedFromBackup = true
        try? u.setResourceValues(rv)
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData _: Int64, totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        if cancelled { downloadTask.cancel(); return }
        let total = totalBytesExpectedToWrite > 0 ? totalBytesExpectedToWrite : spec.size
        let step = Int(totalBytesWritten * 5 / max(total, 1))
        if step > loggedStep { loggedStep = step; SplitLog.add("Download \(step * 20)%") }
        onProgress?(.download(Double(totalBytesWritten) / Double(total)))
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        // move before returning: the system deletes `location` afterwards
        let keep = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        do {
            if let http = downloadTask.response as? HTTPURLResponse, http.statusCode != 200 {
                throw NSError(domain: "YourBeat", code: http.statusCode, userInfo: [NSLocalizedDescriptionKey: "Model download failed (HTTP \(http.statusCode))"])
            }
            try FileManager.default.moveItem(at: location, to: keep)
            downloadCont?.resume(returning: keep)
        } catch { downloadCont?.resume(throwing: error) }
        downloadCont = nil
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let error { downloadCont?.resume(throwing: cancelled ? CancellationError() : error); downloadCont = nil }
    }

    // MARK: separation

    struct Result { var seconds: Double; var bpm: Double?; var beatOffset: Int64; var peakMB: Int }

    func separate(songId: String, length: Int64, memoryLevel: Int32 = 1, progress: @escaping (Phase) -> Void) throws -> Result {
        let t0 = Date()
        progress(.loading)
        var errBuf = [CChar](repeating: 0, count: 1024)
        let threads = Int32(max(2, min(4, ProcessInfo.processInfo.activeProcessorCount - 2)))
        let sampler = PeakSampler()
        defer { sampler.stop() }
        SplitLog.add("Starting the model, \(threads) threads, memory level \(memoryLevel)")
        guard let session = yb_session_create(spec.localURL.path, threads, 0, memoryLevel, &errBuf, Int32(errBuf.count)) else {
            let msg = String(cString: errBuf)
            SplitLog.add("Model failed to start: \(msg)")
            throw AudioFileError.readFailed("couldn't start the model: " + msg)
        }
        defer { yb_session_release(session) }
        SplitLog.add("Model started")

        // read the whole song (float, 2 ch) — about 85 MB for 4 minutes
        let src = try AVAudioFile(forReading: Paths.original(songId))
        let N = Int(min(length, src.length))
        guard let full = AVAudioPCMBuffer(pcmFormat: src.processingFormat, frameCapacity: AVAudioFrameCount(N)) else {
            throw AudioFileError.readFailed("not enough memory")
        }
        try src.read(into: full, frameCount: AVAudioFrameCount(N))
        SplitLog.add("Song read into memory, \(N) frames")
        let L = full.floatChannelData![0]
        let R = full.floatChannelData![src.processingFormat.channelCount > 1 ? 1 : 0]

        var sum = 0.0, sum2 = 0.0
        for i in 0..<N { let v = Double(L[i] + R[i]) / 2; sum += v; sum2 += v * v }
        let mean = Float(sum / Double(max(N, 1)))
        let std = Float(max(sqrt(max(sum2 / Double(max(N, 1)) - Double(mean * mean), 1e-10)), 1e-5))

        let SEG = seg, STRIDE = stride
        let half = SEG / 2
        var W = [Float](repeating: 0, count: SEG)
        for i in 0..<SEG { W[i] = Float(i < half ? i + 1 : SEG - i) / Float(half) }

        // temporary stem files, moved into place only when everything succeeded
        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("split-\(songId)")
        try? FileManager.default.removeItem(at: tmpDir)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        var writers: [AVAudioFile] = []
        for k in 0..<6 {
            let u = tmpDir.appendingPathComponent("stem\(k).m4a")
            writers.append(try AVAudioFile(forWriting: u, settings: audioSettings(for: u),
                                           commonFormat: .pcmFormatFloat32, interleaved: false))
        }
        var acc = [Float](repeating: 0, count: 12 * SEG)
        var wsum = [Float](repeating: 0, count: SEG)
        var input = [Float](repeating: 0, count: 2 * SEG)
        var output = [Float](repeating: 0, count: 12 * SEG)
        let nSeg = max(1, Int(ceil(Double(max(N - SEG, 0)) / Double(STRIDE))) + 1)
        SplitLog.add("Splitting in \(nSeg) parts")
        let outBuf = AVAudioPCMBuffer(pcmFormat: floatStereo, frameCapacity: AVAudioFrameCount(SEG))!
        var beat = BeatTracker()

        var off = 0
        for s in 0..<nSeg {
            if cancelled { SplitLog.add("Cancelled"); throw CancellationError() }
            let ts = Date()
            if s < 2 { SplitLog.add("Part \(s + 1): running the model") }
            try autoreleasepool {
                let n = min(SEG, N - off)
                for i in 0..<(2 * SEG) { input[i] = 0 }
                for i in 0..<n {
                    input[i] = (L[off + i] - mean) / std
                    input[SEG + i] = (R[off + i] - mean) / std
                }
                let rc = input.withUnsafeMutableBufferPointer { inp in
                    output.withUnsafeMutableBufferPointer { out in
                        yb_session_run(session, inp.baseAddress, Int64(SEG), out.baseAddress, &errBuf, Int32(errBuf.count))
                    }
                }
                if rc != 0 { throw AudioFileError.readFailed("separation failed: " + String(cString: errBuf)) }
                output.withUnsafeBufferPointer { y in
                    acc.withUnsafeMutableBufferPointer { a in
                        for c in 0..<12 {
                            let base = c * SEG
                            for i in 0..<n { a[base + i] += W[i] * y[base + i] }
                        }
                    }
                }
                for i in 0..<n { wsum[i] += W[i] }

                let last = s == nSeg - 1
                let fin = last ? n : min(STRIDE, n)
                outBuf.frameLength = AVAudioFrameCount(fin)
                let OL = outBuf.floatChannelData![0], OR = outBuf.floatChannelData![1]
                for st in 0..<6 {
                    let bl = (st * 2) * SEG, br = (st * 2 + 1) * SEG
                    for i in 0..<fin {
                        let w = wsum[i]
                        OL[i] = max(-1, min(1, acc[bl + i] / w * std + mean / 6))
                        OR[i] = max(-1, min(1, acc[br + i] / w * std + mean / 6))
                    }
                    try writers[st].write(from: outBuf)
                    if st == Stem.drums.rawValue { beat.feed(OL, OR, fin) }
                }
                if !last {
                    acc.withUnsafeMutableBufferPointer { a in
                        for c in 0..<12 {
                            let base = c * SEG
                            for i in 0..<(SEG - STRIDE) { a[base + i] = a[base + STRIDE + i] }
                            for i in (SEG - STRIDE)..<SEG { a[base + i] = 0 }
                        }
                    }
                    for i in 0..<(SEG - STRIDE) { wsum[i] = wsum[STRIDE + i] }
                    for i in (SEG - STRIDE)..<SEG { wsum[i] = 0 }
                }
            }
            off += STRIDE
            SplitLog.add(String(format: "Part %d of %d done in %.1f s, peak so far %llu MB", s + 1, nSeg, Date().timeIntervalSince(ts), sampler.peak / 1_048_576))
            let el = Date().timeIntervalSince(t0)
            let left = el / Double(s + 1) * Double(nSeg - s - 1)
            progress(.separating(Double(s + 1) / Double(nSeg), "Part \(s + 1) of \(nSeg), about \(Separator.eta(left)) left"))
        }
        writers.removeAll() // closes the files
        for k in 0..<6 {
            let dest = Paths.dir(songId).appendingPathComponent("stem\(k).m4a")
            try? FileManager.default.removeItem(at: dest)
            try? FileManager.default.removeItem(at: Paths.dir(songId).appendingPathComponent("stem\(k).caf"))
            try FileManager.default.moveItem(at: tmpDir.appendingPathComponent("stem\(k).m4a"), to: dest)
        }
        try? FileManager.default.removeItem(at: tmpDir)
        let b = beat.estimate()
        SplitLog.add(String(format: "Finished in %.0f s, peak %llu MB", Date().timeIntervalSince(t0), sampler.peak / 1_048_576))
        return Result(seconds: Date().timeIntervalSince(t0), bpm: b?.bpm, beatOffset: b?.offset ?? 0, peakMB: Int(sampler.peak / 1_048_576))
    }

    static func eta(_ s: Double) -> String {
        if !s.isFinite { return "…" }
        if s < 60 { return "\(Int(ceil(s))) s" }
        return "\(Int(s) / 60) min \(Int(s) % 60) s"
    }
}

/// Tempo of a whole audio file (the full mix right after import, or the drum stem).
enum TempoDetector {
    static func estimate(_ url: URL) -> (bpm: Double, offset: Int64)? {
        guard let f = try? AVAudioFile(forReading: url),
              let buf = AVAudioPCMBuffer(pcmFormat: f.processingFormat, frameCapacity: 262_144) else { return nil }
        var beat = BeatTracker()
        while (try? f.read(into: buf)) != nil, buf.frameLength > 0 {
            let L = buf.floatChannelData![0]
            let R = buf.floatChannelData![f.processingFormat.channelCount > 1 ? 1 : 0]
            beat.feed(L, R, Int(buf.frameLength))
        }
        return beat.estimate()
    }
}

/// Tempo and first-beat estimate (the drum stem after splitting, or the whole song at import).
/// Onsets come from spectral flux in three bands (kick, snare and body, cymbals) every 10 ms. The beat period is the
/// strongest autocorrelation peak between 60 and 200 BPM, weighted towards common tempos, and is then fine-tuned so a
/// steady beat grid lines up with the onsets over the whole song (to about 0.05 BPM, so the click doesn't drift).
struct BeatTracker {
    static let hop = 441, N = 1024
    private var low: [Float] = [], mid: [Float] = [], high: [Float] = []
    private var pending: [Float] = []
    private var prevLog = [Float](repeating: 0, count: N / 2)
    private var window = vDSP.window(ofType: Float.self, usingSequence: .hanningDenormalized, count: N, isHalfWindow: false)
    private var dft = vDSP.DFT(count: N, direction: .forward, transformType: .complexReal, ofType: Float.self)
    private var frame = [Float](repeating: 0, count: N)
    private var re = [Float](repeating: 0, count: N / 2), im = [Float](repeating: 0, count: N / 2)
    private var oRe = [Float](repeating: 0, count: N / 2), oIm = [Float](repeating: 0, count: N / 2)
    // band edges in FFT bins (43 Hz each): 30-120 Hz, 150-4000 Hz, 5-16 kHz
    private static let bandBins: [(Int, Int)] = [(1, 3), (4, 93), (116, 372)]

    init() { pending.reserveCapacity(262_144 + Self.N) }

    mutating func feed(_ L: UnsafeMutablePointer<Float>, _ R: UnsafeMutablePointer<Float>, _ n: Int) {
        for i in 0..<n { pending.append((L[i] + R[i]) * 0.5) }
        var start = 0
        while pending.count - start >= Self.N {
            analyse(at: start)
            start += Self.hop
        }
        pending.removeFirst(start)
    }

    private mutating func analyse(at o: Int) {
        guard let dft else { return }
        pending.withUnsafeBufferPointer { p in
            vDSP.multiply(UnsafeBufferPointer(rebasing: p[o..<(o + Self.N)]), window, result: &frame)
        }
        let half = Self.N / 2
        for i in 0..<half { re[i] = frame[2 * i]; im[i] = frame[2 * i + 1] }
        dft.transform(inputReal: re, inputImaginary: im, outputReal: &oRe, outputImaginary: &oIm)
        var flux: [Float] = [0, 0, 0]
        for (b, (lo, hi)) in Self.bandBins.enumerated() {
            for k in lo..<min(hi, half) {
                let lm = log1p((oRe[k] * oRe[k] + oIm[k] * oIm[k]).squareRoot() * 50)
                flux[b] += max(0, lm - prevLog[k])
                prevLog[k] = lm
            }
        }
        low.append(flux[0]); mid.append(flux[1]); high.append(flux[2])
    }

    /// The combined onset strength per 10 ms frame, each band scaled to the same spread.
    var envelope: [Float] {
        func sd(_ x: [Float]) -> Float {
            let m = x.reduce(0, +) / Float(max(1, x.count))
            return max(1e-6, (x.reduce(0) { $0 + ($1 - m) * ($1 - m) } / Float(max(1, x.count))).squareRoot())
        }
        let a = sd(low), b = sd(mid), c = sd(high)
        return (0..<low.count).map { low[$0] / a + mid[$0] / b + 0.5 * high[$0] / c }
    }

    func estimate() -> (bpm: Double, offset: Int64)? {
        let env = envelope
        let F = env.count
        if F < 400 { return nil }
        let m = env.reduce(0, +) / Float(F)
        let e = env.map { $0 - m }
        // autocorrelation for lags 29...102 frames (206 to 59 BPM)
        var ac = [Double](repeating: 0, count: 104)
        e.withUnsafeBufferPointer { p in
            for lag in 29...102 {
                var c: Float = 0
                vDSP_dotpr(p.baseAddress!, 1, p.baseAddress! + lag, 1, &c, vDSP_Length(F - lag))
                ac[lag] = Double(c) / Double(F - lag)
            }
        }
        func acAt(_ l: Double) -> Double { let i = Int(l), f = l - Double(i); return ac[i] * (1 - f) + ac[i + 1] * f }
        // strongest period between 60 and 200 BPM, gently preferring tempos near 105 BPM
        var lag = 60.0, bestScore = -Double.infinity, relative: Double?
        for l10 in 300...1000 {
            let l = Double(l10) / 10
            let pref = exp(-0.5 * pow(log2(6000 / l / 105) / 0.6, 2))
            let s = acAt(l) * pref
            if s > bestScore { bestScore = s; lag = l }
        }
        // A syncopated groove can repeat most strongly every three eighths (or three quarters) and pass for a slower or faster
        // beat. The real beat splits into sixteenths that the other hits land on, so a relative wins if it does that far better.
        let current = BeatTracker.alignment(env, lag: lag)
        var bestAlignment = current * 2
        for r in [3.0 / 4, 4.0 / 3, 2.0 / 3, 3.0 / 2] {
            var l = 0.0, s = -Double.infinity
            for d in -8...8 {
                let q = lag * r * (1 + Double(d) * 0.0025)
                guard q >= 30, q <= 100 else { continue }
                let v = acAt(q) * exp(-0.5 * pow(log2(6000 / q / 105) / 0.6, 2))
                if v > s { s = v; l = q }
            }
            guard l > 0, s >= bestScore * 0.6 else { continue }
            let a = BeatTracker.alignment(env, lag: l)
            if a > bestAlignment { bestAlignment = a; relative = l }
        }
        lag = relative ?? lag
        // fine-tune: the beat grid (period and phase) that lines up best with the onsets across the whole song
        let (refined, phase) = BeatTracker.fit(env, around: lag)
        let bpm = (6000 / refined * 100).rounded() / 100
        return (bpm, Int64(phase * Double(BeatTracker.hop)) + Int64(BeatTracker.N / 2))
    }

    /// The share of the onsets (0 to 1) that repeat every sixteenth of a beat this long, over 8-second stretches.
    static func alignment(_ env: [Float], lag: Double) -> Double {
        var sum = 0.0, count = 0
        for a in stride(from: 0, through: env.count - 800, by: 400) {
            var energy = 0.0, top = 0.0
            for i in a..<(a + 800) { energy += Double(env[i]) }
            guard energy > 0 else { continue }
            for d in -6...6 {
                let w = 8 * Double.pi / (lag * (1 + Double(d) * 0.0025))
                let c = cos(w), s = sin(w)
                var x = 1.0, y = 0.0, re = 0.0, im = 0.0
                for i in a..<(a + 800) {
                    let e = Double(env[i])
                    re += e * x; im += e * y
                    (x, y) = (x * c - y * s, x * s + y * c)
                }
                top = max(top, (re * re + im * im).squareRoot())
            }
            sum += top / energy; count += 1
        }
        return count > 0 ? sum / Double(count) : 0
    }

    /// Best period (frames) within ±1.5 % of `lag`, and its phase, by the mean onset strength on the grid.
    static func fit(_ env: [Float], around lag: Double) -> (lag: Double, phase: Double) {
        let F = env.count
        var best = (score: -Double.infinity, lag: lag, phase: 0.0)
        env.withUnsafeBufferPointer { e in
            for k in 0...60 {
                let l = lag * (0.985 + 0.0005 * Double(k))
                var ph = 0.0
                while ph < l {
                    var s = 0.0, n = 0
                    var pos = ph
                    while pos < Double(F - 2) {
                        let i = Int(pos), f = Float(pos - Double(i))
                        s += Double(e[i] * (1 - f) + e[i + 1] * f)
                        n += 1
                        pos += l
                    }
                    if n > 0, s / Double(n) > best.score { best = (s / Double(n), l, ph) }
                    ph += 0.5
                }
            }
        }
        return (best.lag, best.phase)
    }
}

/// Samples the app's memory footprint every 20 ms on a background thread and keeps the maximum.
final class PeakSampler {
    private let lock = NSLock()
    private var _peak: UInt64 = 0
    private var running = true
    var peak: UInt64 { lock.lock(); defer { lock.unlock() }; return _peak }

    init() {
        let t = Thread { [weak self] in
            var logged: UInt64 = 0
            while let self, self.isRunning {
                let f = yb_memory_footprint()
                self.lock.lock(); self._peak = max(self._peak, f); self.lock.unlock()
                // log every new 100 MB high, so a sudden spike shows up even if iOS stops the app right after
                if f > logged + 100 * 1_048_576 { logged = f; SplitLog.add("New memory high") }
                usleep(20_000)
            }
        }
        t.start()
    }
    private var isRunning: Bool { lock.lock(); defer { lock.unlock() }; return running }
    func stop() { lock.lock(); running = false; lock.unlock() }
}
