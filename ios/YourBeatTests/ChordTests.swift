import XCTest
import AVFoundation
@testable import YourBeat

/// Chord detection on a synthetic C – G – Am – F progression (2 s each, twice).
final class ChordTests: XCTestCase {
    func testProgression() throws {
        let prog: [(String, [Double], Double)] = [
            ("C", [261.63, 329.63, 392.00], 65.41), ("G", [196.00, 246.94, 293.66], 98.00),
            ("Am", [220.00, 261.63, 329.63], 110.00), ("F", [174.61, 220.00, 261.63], 87.31),
        ]
        let seg = 2.0, total = seg * Double(prog.count * 2)
        let frames = Int(total * kSampleRate)
        let id = "chord-test-\(UUID().uuidString)"
        try FileManager.default.createDirectory(at: Paths.dir(id), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: Paths.dir(id)) }
        for k in 0..<6 {
            let f = try AVAudioFile(forWriting: Paths.stem(id, k), settings: audioSettings(for: Paths.stem(id, k)), commonFormat: .pcmFormatFloat32, interleaved: false)
            let b = AVAudioPCMBuffer(pcmFormat: floatStereo, frameCapacity: AVAudioFrameCount(frames))!
            b.frameLength = AVAudioFrameCount(frames)
            let L = b.floatChannelData![0], R = b.floatChannelData![1]
            for i in 0..<frames {
                let t = Double(i) / kSampleRate
                let c = prog[Int(t / seg) % prog.count]
                let u = t.truncatingRemainder(dividingBy: seg)
                let env = exp(-u * 1.5)
                var v = 0.0
                if k == Stem.guitar.rawValue {
                    for f0 in c.1 { for h in 1...3 { v += sin(2 * .pi * f0 * Double(h) * t) / Double(h * h) } }
                    v *= 0.12 * env
                } else if k == Stem.bass.rawValue {
                    v = sin(2 * .pi * c.2 * t) * 0.3 * env
                }
                L[i] = Float(v); R[i] = Float(v)
            }
            try f.write(from: b)
        }
        let ev = try ChordDetector.detect(songId: id, length: Int64(frames), bpm: 120, beatOffset: 0)
        print("chords found: " + ev.map { "\($0.name)@\(String(format: "%.1f", Double($0.frame) / kSampleRate))" }.joined(separator: " "))
        // check the chord in the middle of each 2 s block
        var right = 0
        for n in 0..<(prog.count * 2) {
            let mid = Int64((Double(n) * seg + seg / 2) * kSampleRate)
            let name = ev.last { $0.frame <= mid }?.name
            if name == prog[n % prog.count].0 { right += 1 }
        }
        XCTAssertGreaterThanOrEqual(right, 7, "chords right: \(right) of 8")
        // a beat that starts in the last 0.05 s of the song (after the last full analysis window) used to crash
        let late = try ChordDetector.detect(songId: id, length: Int64(frames), bpm: 120, beatOffset: Int64(0.45 * kSampleRate))
        XCTAssertFalse(late.isEmpty)
        XCTAssertEqual(ChordDetector.transpose("Am", by: 2), "Bm")
        XCTAssertEqual(ChordDetector.transpose("Bb", by: -3), "G")
    }
}
