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
        do {  // a compressed file is only finished once the writer closes
            let f = try AVAudioFile(forWriting: src, settings: audioSettings(for: src), commonFormat: .pcmFormatFloat32, interleaved: false)
            let b = AVAudioPCMBuffer(pcmFormat: floatStereo, frameCapacity: AVAudioFrameCount(frames))!
            b.frameLength = AVAudioFrameCount(frames)
            for i in 0..<frames {
                let v = Float(sin(2 * .pi * 220 * Double(i) / kSampleRate) * 0.2)
                b.floatChannelData![0][i] = v; b.floatChannelData![1][i] = v
            }
            try f.write(from: b)
        }
        let out = FileManager.default.temporaryDirectory.appendingPathComponent("v-\(id).caf")
        defer { try? FileManager.default.removeItem(at: out) }
        XCTAssertTrue(try LyricsWriter.prepareVocals(from: src, to: out))
        let r = try AVAudioFile(forReading: out)
        print("lyrics prep: \(r.length) frames at \(r.fileFormat.sampleRate) Hz")
        XCTAssertEqual(Double(r.length) / r.fileFormat.sampleRate, 7.3, accuracy: 0.1)
    }

    /// Records what AVAudioFile does when asked to read at the end of a file (the suspected 0.5.0 bug).
    func testReadAtEndOfFile() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("eof-\(UUID().uuidString).caf")
        defer { try? FileManager.default.removeItem(at: url) }
        do {
            let f = try AVAudioFile(forWriting: url, settings: cafSettings, commonFormat: .pcmFormatFloat32, interleaved: false)
            let b = AVAudioPCMBuffer(pcmFormat: floatStereo, frameCapacity: 1000)!
            b.frameLength = 1000
            try f.write(from: b)
        }
        let r = try AVAudioFile(forReading: url)
        let buf = AVAudioPCMBuffer(pcmFormat: r.processingFormat, frameCapacity: 4096)!
        try r.read(into: buf, frameCount: 4096)
        do {
            try r.read(into: buf, frameCount: 4096)
            print("lyrics prep: read at end of file returned \(buf.frameLength) frames, no error")
        } catch {
            print("lyrics prep: read at end of file threw \(error)")
        }
    }
}

final class LyricsHarmonizeTests: XCTestCase {
    func testChorusCopiesAgree() {
        let lines = [
            "Hold on to the night",
            "Every star is burning bright",
            "Walking through the city lights",
            "Hold on to the nite(?)",
            "Every start(?) is burning bright",
            "Something new in a different verse",
            "Hold on to the night",
            "Every stair(?) is burning bright",
        ]
        let out = LyricsWriter.harmonize(lines)
        print("lyrics harmonize: " + out.joined(separator: " / "))
        XCTAssertEqual(out[3], "Hold on to the night")
        XCTAssertEqual(out[4], "Every star is burning bright")
        XCTAssertEqual(out[7], "Every star is burning bright")
        XCTAssertEqual(out[2], lines[2])
        // a sure word stays, even when a nearly identical line has another one there
        let verses = ["I will wait for you tonight", "I will pray for you tonight", "I will wait for you tonight"]
        XCTAssertEqual(LyricsWriter.harmonize(verses), verses)
        XCTAssertEqual(out[5], lines[5])
    }
}
