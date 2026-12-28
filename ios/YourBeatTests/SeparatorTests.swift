import XCTest
import AVFoundation
@testable import YourBeat

/// Runs real 6-stem splits on a short synthetic song in the simulator and reports peak memory.
final class SeparatorTests: XCTestCase {
    private func makeSong(seconds: Double) throws -> (String, Int) {
        let id = "test-\(UUID().uuidString)"
        try FileManager.default.createDirectory(at: Paths.dir(id), withIntermediateDirectories: true)
        let frames = Int(seconds * kSampleRate)
        let file = try AVAudioFile(forWriting: Paths.original(id), settings: audioSettings(for: Paths.original(id)), commonFormat: .pcmFormatFloat32, interleaved: false)
        let buf = AVAudioPCMBuffer(pcmFormat: floatStereo, frameCapacity: AVAudioFrameCount(frames))!
        buf.frameLength = AVAudioFrameCount(frames)
        let L = buf.floatChannelData![0], R = buf.floatChannelData![1]
        for i in 0..<frames {
            let t = Double(i) / kSampleRate
            let k = i % 22050
            let kick = k < 3000 ? sin(2 * .pi * 60 * Double(k) / kSampleRate) * 0.5 * exp(-Double(k) / 2500) : 0
            let bass = sin(2 * .pi * 55 * t) * 0.18
            let v = Float(kick + bass)
            L[i] = v; R[i] = v
        }
        try file.write(from: buf)
        return (id, frames)
    }

    private func run(_ spec: ModelSpec, seconds: Double, level: Int32? = nil) async throws -> Separator.Result {
        let (id, frames) = try makeSong(seconds: seconds)
        defer { try? FileManager.default.removeItem(at: Paths.dir(id)) }
        let sep = Separator(spec: spec)
        try await sep.ensureModel(progress: { _ in })
        XCTAssertTrue(sep.modelReady)
        let result = try await Task.detached { try sep.separate(songId: id, length: Int64(frames), memoryLevel: level, progress: { _ in }) }.value
        print("[\(spec.label), level \(level ?? spec.memoryLevel)] split of \(Int(seconds)) s took \(Int(result.seconds)) s, bpm \(result.bpm ?? 0), peak memory \(result.peakMB) MB")
        var energy: [Double] = []
        for k in 0..<6 {
            let f = try AVAudioFile(forReading: Paths.stem(id, k))
            XCTAssertLessThanOrEqual(abs(f.length - Int64(frames)), 2048, "stem \(k) length \(f.length) vs \(frames)")
            let b = AVAudioPCMBuffer(pcmFormat: f.processingFormat, frameCapacity: AVAudioFrameCount(f.length))!
            try f.read(into: b)
            var e = 0.0
            let d = b.floatChannelData![0]
            for i in Swift.stride(from: 0, to: Int(b.frameLength), by: 7) { e += Double(d[i] * d[i]) }
            energy.append(e)
        }
        print("[\(spec.label)] stem energy (drums, bass, other, vocals, guitar, piano):", energy.map { Int($0) })
        let total = energy.reduce(0, +)
        XCTAssertGreaterThan(total, 1, "stems are silent")
        XCTAssertGreaterThan(energy[Stem.drums.rawValue] + energy[Stem.bass.rawValue], total * 0.6)
        return result
    }

    /// Best quality must stay well under what iOS allows an app (about 3.5 GB on an iPhone 17 Pro Max, less on others).
    func testFullModel() async throws {
        let r = try await run(.full, seconds: 20)
        XCTAssertLessThan(r.peakMB, 2000)
    }
    func testLiteModel() async throws { _ = try await run(.lite, seconds: 20) }
    func testLiteModelWithoutGraphOptimization() async throws { _ = try await run(.lite, seconds: 20, level: 2) }

    func testTempoFromMix() throws {
        let (id, _) = try makeSong(seconds: 20)   // kick every 0.5 s = 120 BPM
        defer { try? FileManager.default.removeItem(at: Paths.dir(id)) }
        let t = TempoDetector.estimate(Paths.original(id))
        print("tempo from mix: \(t?.bpm ?? 0) BPM")
        XCTAssertEqual(t?.bpm ?? 0, 120, accuracy: 2)
    }

    /// Compressed files must stay sample-aligned, or stems, click and lyrics drift apart.
    func testCompressedTimingAndSize() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("aac-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let frames = Int(30 * kSampleRate), mark = 300_000
        let caf = dir.appendingPathComponent("x.caf"), m4a = dir.appendingPathComponent("x.m4a")
        do {
            let f = try AVAudioFile(forWriting: caf, settings: cafSettings, commonFormat: .pcmFormatFloat32, interleaved: false)
            let b = AVAudioPCMBuffer(pcmFormat: floatStereo, frameCapacity: AVAudioFrameCount(frames))!
            b.frameLength = AVAudioFrameCount(frames)
            for i in 0..<frames {
                let music = Float(sin(2 * .pi * 330 * Double(i) / kSampleRate) * 0.1)
                let click: Float = (i >= mark && i < mark + 64) ? 0.9 : 0
                b.floatChannelData![0][i] = music + click; b.floatChannelData![1][i] = music + click
            }
            try f.write(from: b)
        }
        try transcode(caf, to: m4a)
        let r = try AVAudioFile(forReading: m4a)
        let b = AVAudioPCMBuffer(pcmFormat: r.processingFormat, frameCapacity: AVAudioFrameCount(r.length))!
        try r.read(into: b)
        var peakAt = 0; var peak: Float = 0
        for i in 0..<Int(b.frameLength) where abs(b.floatChannelData![0][i]) > peak { peak = abs(b.floatChannelData![0][i]); peakAt = i }
        let raw = StorageInfo.size(caf), small = StorageInfo.size(m4a)
        print("compressed: length \(r.length) vs \(frames), click at \(peakAt) vs \(mark), size \(raw / 1024) KB -> \(small / 1024) KB")
        XCTAssertLessThanOrEqual(abs(peakAt - mark), 64)
        XCTAssertLessThanOrEqual(abs(r.length - Int64(frames)), 2048)
        XCTAssertLessThan(small * 4, raw)
    }

    func testAvailableMemoryReported() {
        print("available memory reported: \(yb_available_memory() / 1_048_576) MB, chosen model: \(ModelSpec.choose().label)")
    }

    func testClickTrack() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("click-test.caf")
        try ClickTrack.write(to: url, length: Int64(10 * kSampleRate), bpm: 120, offset: 0, beatsPerBar: 4)
        let f = try AVAudioFile(forReading: url)
        XCTAssertEqual(f.length, Int64(10 * kSampleRate))
    }
}
