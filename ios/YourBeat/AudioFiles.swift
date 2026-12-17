import AVFoundation

enum AudioFileError: LocalizedError {
    case noAudioTrack, protected, readFailed(String), badPack(String)
    var errorDescription: String? {
        switch self {
        case .noAudioTrack: return "That file has no audio."
        case .protected: return "That song is copy-protected (Apple Music streaming). Only songs you own or bought on the iTunes Store can be imported."
        case .readFailed(let s): return "Couldn't read the audio: \(s)"
        case .badPack(let s): return "That isn't a YourBeat stem pack: \(s)"
        }
    }
}

/// 16-bit stereo 44.1 kHz CAF settings used for every file the app stores.
let cafSettings: [String: Any] = [
    AVFormatIDKey: kAudioFormatLinearPCM,
    AVSampleRateKey: kSampleRate,
    AVNumberOfChannelsKey: 2,
    AVLinearPCMBitDepthKey: 16,
    AVLinearPCMIsFloatKey: false,
    AVLinearPCMIsBigEndianKey: false,
    AVLinearPCMIsNonInterleaved: false,
]

/// How songs and stems are stored. AAC at 192 kbps sounds the same as the raw audio for practice
/// and takes about a seventh of the space; Lossless (Apple Lossless) keeps every bit at about half.
enum StorageQuality: String, CaseIterable, Identifiable {
    case standard, high, lossless
    var id: String { rawValue }
    var label: String {
        switch self {
        case .standard: return "Standard (AAC 192 kbps)"
        case .high: return "High (AAC 256 kbps)"
        case .lossless: return "Lossless (Apple Lossless)"
        }
    }
    /// Approximate megabytes per minute for a split song (original plus 6 stems).
    var mbPerMinute: Double {
        switch self { case .standard: return 10.5; case .high: return 13.5; case .lossless: return 45 }
    }
    static var current: StorageQuality { StorageQuality(rawValue: UserDefaults.standard.string(forKey: "storageQuality") ?? "") ?? .standard }
}

/// Settings for writing `url`: compressed for .m4a (by the Storage quality setting), raw PCM for .caf.
func audioSettings(for url: URL, channels: Int = 2, bitRate: Int? = nil) -> [String: Any] {
    guard url.pathExtension.lowercased() == "m4a" else {
        var s = cafSettings; s[AVNumberOfChannelsKey] = channels; return s
    }
    let q = StorageQuality.current
    if q == .lossless && bitRate == nil {
        return [AVFormatIDKey: kAudioFormatAppleLossless, AVSampleRateKey: kSampleRate, AVNumberOfChannelsKey: channels,
                AVEncoderBitDepthHintKey: 16]
    }
    return [AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: kSampleRate, AVNumberOfChannelsKey: channels,
            AVEncoderBitRateKey: bitRate ?? (q == .high ? 256_000 : 192_000)]
}

/// Re-encodes `src` into `dest` (format by `dest`'s extension), chunk by chunk.
func transcode(_ src: URL, to dest: URL, bitRate: Int? = nil) throws {
    let input = try AVAudioFile(forReading: src)
    let fmt = input.processingFormat
    try? FileManager.default.removeItem(at: dest)
    let out = try AVAudioFile(forWriting: dest, settings: audioSettings(for: dest, channels: Int(fmt.channelCount), bitRate: bitRate),
                              commonFormat: .pcmFormatFloat32, interleaved: false)
    guard let buf = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: 262_144) else { return }
    // read only up to the end: reading at the end of a file throws an empty error on iOS
    while input.framePosition < input.length {
        try input.read(into: buf, frameCount: AVAudioFrameCount(min(Int64(buf.frameCapacity), input.length - input.framePosition)))
        if buf.frameLength == 0 { break }
        try out.write(from: buf)
    }
}

let floatStereo = AVAudioFormat(standardFormatWithSampleRate: kSampleRate, channels: 2)!

struct PeakBuilder {
    let buckets: Int
    let framesPerBucket: Int64
    var peaks: [Float]
    var frame: Int64 = 0
    init(expectedFrames: Int64, buckets: Int = 800) {
        self.buckets = buckets
        framesPerBucket = max(1, expectedFrames / Int64(buckets))
        peaks = Array(repeating: 0, count: buckets)
    }
    mutating func add(_ l: Float, _ r: Float) {
        let b = min(buckets - 1, Int(frame / framesPerBucket))
        let v = min(1, (abs(l) + abs(r)) / 2)
        if v > peaks[b] { peaks[b] = v }
        frame += 1
    }
}

enum AudioImporter {
    /// Decode any audio file AVFoundation can read (MP3, M4A/AAC, ALAC, WAV, AIFF, CAF, FLAC)
    /// and store it as the song's original.caf. Returns frame count and overview peaks.
    static func importAudio(from url: URL, to dest: URL) async throws -> (Int64, [Float]) {
        let asset = AVURLAsset(url: url)
        if (try? await asset.load(.hasProtectedContent)) == true { throw AudioFileError.protected }
        guard let track = try await asset.loadTracks(withMediaType: .audio).first else { throw AudioFileError.noAudioTrack }
        let duration = try await asset.load(.duration).seconds
        let reader = try AVAssetReader(asset: asset)
        let out = AVAssetReaderTrackOutput(track: track, outputSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: kSampleRate,
            AVNumberOfChannelsKey: 2,
            AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false,
        ])
        out.alwaysCopiesSampleData = false
        reader.add(out)
        guard reader.startReading() else { throw AudioFileError.readFailed(reader.error?.localizedDescription ?? "unknown") }

        try? FileManager.default.removeItem(at: dest)
        let file = try AVAudioFile(forWriting: dest, settings: audioSettings(for: dest), commonFormat: .pcmFormatFloat32, interleaved: false)
        var peaks = PeakBuilder(expectedFrames: Int64(max(1, duration) * kSampleRate))
        var total: Int64 = 0
        while let sb = out.copyNextSampleBuffer() {
            guard let block = CMSampleBufferGetDataBuffer(sb) else { continue }
            let frames = CMSampleBufferGetNumSamples(sb)
            if frames == 0 { continue }
            var lengthAtOffset = 0, totalLength = 0
            var ptr: UnsafeMutablePointer<Int8>?
            CMBlockBufferGetDataPointer(block, atOffset: 0, lengthAtOffsetOut: &lengthAtOffset, totalLengthOut: &totalLength, dataPointerOut: &ptr)
            var data: Data
            if let ptr, lengthAtOffset == totalLength {
                data = Data(bytesNoCopy: ptr, count: totalLength, deallocator: .none)
            } else {
                data = Data(count: totalLength)
                _ = data.withUnsafeMutableBytes { CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: totalLength, destination: $0.baseAddress!) }
            }
            let n = min(frames, totalLength / 8)
            guard let buf = AVAudioPCMBuffer(pcmFormat: floatStereo, frameCapacity: AVAudioFrameCount(n)) else { continue }
            buf.frameLength = AVAudioFrameCount(n)
            let L = buf.floatChannelData![0], R = buf.floatChannelData![1]
            data.withUnsafeBytes { raw in
                let f = raw.bindMemory(to: Float.self)
                for i in 0..<n {
                    L[i] = f[2 * i]; R[i] = f[2 * i + 1]
                    peaks.add(L[i], R[i])
                }
            }
            try file.write(from: buf)
            total += Int64(n)
        }
        if reader.status == .failed { throw AudioFileError.readFailed(reader.error?.localizedDescription ?? "unknown") }
        if total == 0 { throw AudioFileError.noAudioTrack }
        return (total, peaks.peaks)
    }
}

enum ClickTrack {
    /// Writes a full-length click track that follows the song's beat grid.
    static func write(to url: URL, length: Int64, bpm: Double, offset: Int64, beatsPerBar: Int) throws {
        try? FileManager.default.removeItem(at: url)
        let file = try AVAudioFile(forWriting: url, settings: audioSettings(for: url), commonFormat: .pcmFormatFloat32, interleaved: false)
        let beatLen = 60.0 / bpm * kSampleRate
        let chunk = 44100
        let buf = AVAudioPCMBuffer(pcmFormat: floatStereo, frameCapacity: AVAudioFrameCount(chunk))!
        let accent = click(accent: true), normal = click(accent: false)
        var pos: Int64 = 0
        while pos < length {
            let n = Int(min(Int64(chunk), length - pos))
            buf.frameLength = AVAudioFrameCount(n)
            let L = buf.floatChannelData![0], R = buf.floatChannelData![1]
            for i in 0..<n { L[i] = 0; R[i] = 0 }
            // beats that start in or overlap this chunk
            let firstBeat = Int64(floor((Double(pos - Int64(accent.count)) - Double(offset)) / beatLen))
            var b = max(firstBeat, Int64(ceil(Double(-offset) / beatLen)))
            while true {
                let start = Int64((Double(offset) + Double(b) * beatLen).rounded())
                if start >= pos + Int64(n) { break }
                let wave = ((b % Int64(beatsPerBar)) + Int64(beatsPerBar)) % Int64(beatsPerBar) == 0 ? accent : normal
                for j in 0..<wave.count {
                    let k = start + Int64(j) - pos
                    if k >= 0 && k < Int64(n) { L[Int(k)] += wave[j]; R[Int(k)] += wave[j] }
                }
                b += 1
            }
            try file.write(from: buf)
            pos += Int64(n)
        }
    }

    static func click(accent: Bool) -> [Float] {
        let n = Int(0.03 * kSampleRate)
        let f = accent ? 1600.0 : 1000.0
        let amp: Float = accent ? 0.9 : 0.65
        return (0..<n).map { i in
            let env = Float(n - i) / Float(n)
            return Float(sin(2 * Double.pi * f * Double(i) / kSampleRate)) * env * env * amp
        }
    }

    /// In-memory count-in: `beats` clicks at the given beat length.
    static func countIn(beats: Int, beatLen: Int, beatsPerBar: Int) -> AVAudioPCMBuffer {
        let total = beats * beatLen
        let buf = AVAudioPCMBuffer(pcmFormat: floatStereo, frameCapacity: AVAudioFrameCount(total))!
        buf.frameLength = AVAudioFrameCount(total)
        let L = buf.floatChannelData![0], R = buf.floatChannelData![1]
        for i in 0..<total { L[i] = 0; R[i] = 0 }
        for b in 0..<beats {
            let w = click(accent: b % beatsPerBar == 0)
            for j in 0..<min(w.count, beatLen) { L[b * beatLen + j] = w[j]; R[b * beatLen + j] = w[j] }
        }
        return buf
    }
}

/// `.yourbeat` stem packs, shared with the web version of YourBeat.
/// Layout: "YBEAT1\0\0", u32 LE header length, JSON header, optional 1 pad byte to even offset,
/// then 6 stems (drums, bass, other, vocals, guitar, piano), each `length` frames of interleaved int16 stereo.
struct PackHeader: Codable {
    var v: Int
    var name: String
    var sr: Double?
    var length: Int64
    var bpm: Double?
    var beatOffset: Int64?
    var beatsPerBar: Int?
    var peaks: [Float]?
}

enum StemPack {
    static func importPack(from url: URL, into id: String) throws -> (PackHeader, [Float]) {
        let fh = try FileHandle(forReadingFrom: url)
        defer { try? fh.close() }
        guard let head = try fh.read(upToCount: 12), head.count == 12,
              String(data: head.prefix(6), encoding: .ascii) == "YBEAT1" else { throw AudioFileError.badPack("wrong file type") }
        let jl = Int(head[8]) | Int(head[9]) << 8 | Int(head[10]) << 16 | Int(head[11]) << 24
        guard let json = try fh.read(upToCount: jl) else { throw AudioFileError.badPack("missing header") }
        let h = try JSONDecoder().decode(PackHeader.self, from: json)
        var offset = UInt64(12 + jl)
        if offset % 2 == 1 { offset += 1 }
        let fm = FileManager.default
        try fm.createDirectory(at: Paths.dir(id), withIntermediateDirectories: true)
        let chunk = 65536
        // the original is rebuilt as the sum of the stems, chunk by chunk
        let mix = try AVAudioFile(forWriting: Paths.original(id), settings: audioSettings(for: Paths.original(id)), commonFormat: .pcmFormatFloat32, interleaved: false)
        var writers: [AVAudioFile] = []
        for k in 0..<6 { writers.append(try AVAudioFile(forWriting: Paths.stem(id, k), settings: audioSettings(for: Paths.stem(id, k)), commonFormat: .pcmFormatFloat32, interleaved: false)) }
        var peaks = PeakBuilder(expectedFrames: h.length)
        let stemBytes = UInt64(h.length) * 4
        var pos: Int64 = 0
        let buf = AVAudioPCMBuffer(pcmFormat: floatStereo, frameCapacity: AVAudioFrameCount(chunk))!
        let mixBuf = AVAudioPCMBuffer(pcmFormat: floatStereo, frameCapacity: AVAudioFrameCount(chunk))!
        while pos < h.length {
            let n = Int(min(Int64(chunk), h.length - pos))
            mixBuf.frameLength = AVAudioFrameCount(n)
            let ML = mixBuf.floatChannelData![0], MR = mixBuf.floatChannelData![1]
            for i in 0..<n { ML[i] = 0; MR[i] = 0 }
            for k in 0..<6 {
                try fh.seek(toOffset: offset + UInt64(k) * stemBytes + UInt64(pos) * 4)
                guard let d = try fh.read(upToCount: n * 4), d.count == n * 4 else { throw AudioFileError.badPack("file is cut short") }
                buf.frameLength = AVAudioFrameCount(n)
                let L = buf.floatChannelData![0], R = buf.floatChannelData![1]
                d.withUnsafeBytes { raw in
                    let s = raw.bindMemory(to: Int16.self)
                    for i in 0..<n {
                        L[i] = Float(Int16(littleEndian: s[2 * i])) / 32768
                        R[i] = Float(Int16(littleEndian: s[2 * i + 1])) / 32768
                        ML[i] += L[i]; MR[i] += R[i]
                    }
                }
                try writers[k].write(from: buf)
            }
            for i in 0..<n { ML[i] = max(-1, min(1, ML[i])); MR[i] = max(-1, min(1, MR[i])); peaks.add(ML[i], MR[i]) }
            try mix.write(from: mixBuf)
            pos += Int64(n)
        }
        return (h, h.peaks ?? peaks.peaks)
    }

    static func exportPack(song: Song) throws -> URL {
        let safe = song.name.replacingOccurrences(of: "[\\\\/:*?\"<>|]", with: "_", options: .regularExpression)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(safe).yourbeat")
        try? FileManager.default.removeItem(at: url)
        FileManager.default.createFile(atPath: url.path, contents: nil)
        let fh = try FileHandle(forWritingTo: url)
        defer { try? fh.close() }
        let header = PackHeader(v: 1, name: song.name, sr: kSampleRate, length: song.length, bpm: song.bpm,
                                beatOffset: song.beatOffset, beatsPerBar: song.beatsPerBar, peaks: song.peaks)
        let json = try JSONEncoder().encode(header)
        var head = Data("YBEAT1\0\0".utf8)
        let jl = UInt32(json.count)
        head.append(contentsOf: [UInt8(jl & 0xff), UInt8(jl >> 8 & 0xff), UInt8(jl >> 16 & 0xff), UInt8(jl >> 24 & 0xff)])
        head.append(json)
        if head.count % 2 == 1 { head.append(0) }
        try fh.write(contentsOf: head)
        let chunk = 65536
        for k in 0..<6 {
            let f = try AVAudioFile(forReading: Paths.stem(song.id, k))
            let buf = AVAudioPCMBuffer(pcmFormat: f.processingFormat, frameCapacity: AVAudioFrameCount(chunk))!
            var written: Int64 = 0
            while written < song.length {
                if f.framePosition >= f.length {
                    // compressed stems can end a few frames early: pad with silence so every stem has the same length
                    try fh.write(contentsOf: Data(count: Int(song.length - written) * 4))
                    break
                }
                try f.read(into: buf, frameCount: AVAudioFrameCount(min(Int64(chunk), song.length - written, f.length - f.framePosition)))
                let n = Int(buf.frameLength)
                if n == 0 { break }
                let L = buf.floatChannelData![0], R = buf.floatChannelData![f.processingFormat.channelCount > 1 ? 1 : 0]
                var d = Data(count: n * 4)
                d.withUnsafeMutableBytes { raw in
                    let s = raw.bindMemory(to: Int16.self)
                    for i in 0..<n {
                        s[2 * i] = Int16(max(-32768, min(32767, L[i] * 32767))).littleEndian
                        s[2 * i + 1] = Int16(max(-32768, min(32767, R[i] * 32767))).littleEndian
                    }
                }
                try fh.write(contentsOf: d)
                written += Int64(n)
            }
        }
        return url
    }
}
