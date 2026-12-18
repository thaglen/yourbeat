import XCTest
import AVFoundation
@testable import YourBeat

/// Game mode scoring on synthetic audio: a guitar stem of tone bursts, and "mic" takes that follow it or don't.
final class GameScorerTests: XCTestCase {
    private let seconds = 12.0

    private func burst(_ i: Int, rate: Double, at starts: [Double], freq: Double) -> Float {
        let t = Double(i) / rate
        for s in starts where t >= s && t < s + 0.25 {
            let u = t - s
            let fade = u > 0.2 ? 0.5 + 0.5 * cos(.pi * (u - 0.2) / 0.05) : 1  // smooth end, like a real note release
            return Float(sin(2 * .pi * freq * u) * 0.5 * exp(-u * 8) * fade)
        }
        return 0
    }

    private func makeSong(guitarAt starts: [Double]) throws -> String {
        let id = "game-test-\(UUID().uuidString)"
        try FileManager.default.createDirectory(at: Paths.dir(id), withIntermediateDirectories: true)
        let frames = Int(seconds * kSampleRate)
        for k in 0..<6 {
            let f = try AVAudioFile(forWriting: Paths.stem(id, k), settings: audioSettings(for: Paths.stem(id, k)), commonFormat: .pcmFormatFloat32, interleaved: false)
            let b = AVAudioPCMBuffer(pcmFormat: floatStereo, frameCapacity: AVAudioFrameCount(frames))!
            b.frameLength = AVAudioFrameCount(frames)
            let L = b.floatChannelData![0], R = b.floatChannelData![1]
            for i in 0..<frames {
                let v = k == Stem.guitar.rawValue ? burst(i, rate: kSampleRate, at: starts, freq: 440) : 0
                L[i] = v; R[i] = v
            }
            try f.write(from: b)
        }
        return id
    }

    private func take(at starts: [Double], freq: Double) -> [Float] {
        let rate = 48_000.0
        return (0..<Int(seconds * rate)).map { burst($0, rate: rate, at: starts, freq: freq) * 0.6 + Float.random(in: -0.003...0.003) }
    }

    private func score(_ id: String, mic: [Float]) throws -> GameResult {
        let seg = PlayerEngine.PlaySegment(hostSec: 1000, startFrame: 0, leadFrames: 0, rate: 1, loop: nil, stopped: false)
        let r = GameScorer.score(stem: .guitar, songId: id, mic: mic, micRate: 48_000, micFirstHost: 1000, endHost: 1000 + seconds,
                                 timeline: [seg], latency: 0, semitones: 0)
        return try r.get()
    }

    func testGoodTakeScoresHigh() throws {
        let notes = Swift.stride(from: 0.5, to: seconds - 0.5, by: 0.5).map { $0 }
        let id = try makeSong(guitarAt: notes)
        defer { try? FileManager.default.removeItem(at: Paths.dir(id)) }
        let r = try score(id, mic: take(at: notes.map { $0 + 0.02 }, freq: 440))
        print("game good take: score \(r.score), timing \(r.timing), notes \(r.notes ?? -1), hits \(r.hits)/\(r.expected), extras \(r.extras), offset \(r.offsetMs ?? 0) ms")
        XCTAssertGreaterThan(r.score, 75)
        XCTAssertGreaterThan(r.hits, r.expected * 8 / 10)
        XCTAssertEqual(Double(r.offsetMs ?? 0), 20, accuracy: 15)
        print("game good take detail: streak \(r.longestStreak), perfect \(r.perfect), good \(r.good), ok \(r.ok), early \(r.early), on \(r.onTime), late \(r.late), parts \(r.parts.map { "\($0.name) \(Int($0.overall * 100))" })")
        XCTAssertGreaterThan(r.longestStreak, r.expected / 2)
        XCTAssertGreaterThanOrEqual(r.parts.count, 1)
        XCTAssertEqual(r.parts.map(\.expected).reduce(0, +), r.expected)
    }

    func testOffBeatWrongNoteTakeScoresLow() throws {
        let notes = Swift.stride(from: 0.5, to: seconds - 0.5, by: 0.5).map { $0 }
        let id = try makeSong(guitarAt: notes)
        defer { try? FileManager.default.removeItem(at: Paths.dir(id)) }
        let r = try score(id, mic: take(at: notes.map { $0 + 0.22 }, freq: 311))
        print("game bad take: score \(r.score), timing \(r.timing), notes \(r.notes ?? -1), hits \(r.hits)/\(r.expected), extras \(r.extras)")
        XCTAssertLessThan(r.score, 40)
    }
}
