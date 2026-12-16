import XCTest
import AVFoundation
@testable import YourBeat

/// Runs a real 6-stem split on a short synthetic song in the simulator.
final class SeparatorTests: XCTestCase {
    func testSplitSyntheticSong() async throws {
        let id = "test-\(UUID().uuidString)"
        try FileManager.default.createDirectory(at: Paths.dir(id), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: Paths.dir(id)) }

        // 20 s: kick + hi-hat every half beat at 120 BPM, plus a bass note
        let frames = Int(20 * kSampleRate)
        let file = try AVAudioFile(forWriting: Paths.original(id), settings: cafSettings, commonFormat: .pcmFormatFloat32, interleaved: false)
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

        let sep = Separator()
        let report: @Sendable (Separator.Phase) -> Void = { p in
            if case .separating(_, let t) = p { print("progress:", t) }
        }
        try await sep.ensureModel(progress: report)
        XCTAssertTrue(Separator.modelReady)
        let result = try await Task.detached { try sep.separate(songId: id, length: Int64(frames), progress: report) }.value
        print("split took \(result.seconds) s, bpm \(String(describing: result.bpm))")

        var energy: [Double] = []
        for k in 0..<6 {
            let f = try AVAudioFile(forReading: Paths.stem(id, k))
            XCTAssertEqual(f.length, Int64(frames), "stem \(k) length")
            let b = AVAudioPCMBuffer(pcmFormat: f.processingFormat, frameCapacity: AVAudioFrameCount(f.length))!
            try f.read(into: b)
            var e = 0.0
            let d = b.floatChannelData![0]
            for i in Swift.stride(from: 0, to: Int(b.frameLength), by: 7) { e += Double(d[i] * d[i]) }
            energy.append(e)
        }
        print("stem energy (drums, bass, other, vocals, guitar, piano):", energy.map { Int($0) })
        let total = energy.reduce(0, +)
        XCTAssertGreaterThan(total, 1, "stems are silent")
        XCTAssertGreaterThan(energy[Stem.drums.rawValue] + energy[Stem.bass.rawValue], total * 0.6, "drums and bass should carry most of the energy")
    }

    func testClickTrackAndPack() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("click-test.caf")
        try ClickTrack.write(to: url, length: Int64(10 * kSampleRate), bpm: 120, offset: 0, beatsPerBar: 4)
        let f = try AVAudioFile(forReading: url)
        XCTAssertEqual(f.length, Int64(10 * kSampleRate))
    }
}
