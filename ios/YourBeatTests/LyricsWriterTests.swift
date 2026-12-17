import XCTest
import AVFoundation
@testable import YourBeat

/// The vocal preparation step that failed on a real iPhone in 0.5.0 (reading past the end of the stem).
final class LyricsWriterTests: XCTestCase {
    func testPrepareVocals() throws {
        let id = "lyrics-test-\(UUID().uuidString)"
        try FileManager.default.createDirectory(at: Paths.dir(id), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: Paths.dir(id)) }
        let frames = Int(7.3 * kSampleRate)   // not a whole number of chunks
        let src = Paths.stem(id, Stem.vocals.rawValue)
        let f = try AVAudioFile(forWriting: src, settings: cafSettings, commonFormat: .pcmFormatFloat32, interleaved: false)
        let b = AVAudioPCMBuffer(pcmFormat: floatStereo, frameCapacity: AVAudioFrameCount(frames))!
        b.frameLength = AVAudioFrameCount(frames)
        for i in 0..<frames {
            let v = Float(sin(2 * .pi * 220 * Double(i) / kSampleRate) * 0.2)
            b.floatChannelData![0][i] = v; b.floatChannelData![1][i] = v
        }
        try f.write(from: b)
        let out = FileManager.default.temporaryDirectory.appendingPathComponent("v-\(id).caf")
        defer { try? FileManager.default.removeItem(at: out) }
        XCTAssertTrue(try LyricsWriter.prepareVocals(from: src, to: out))
        let r = try AVAudioFile(forReading: out)
        print("lyrics prep: \(r.length) frames at \(r.fileFormat.sampleRate) Hz")
        XCTAssertEqual(Double(r.length) / r.fileFormat.sampleRate, 7.3, accuracy: 0.1)
    }
}
