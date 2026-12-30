import XCTest
import AVFoundation
@testable import YourBeat

/// Whisper lyric writing: download the model, then transcribe a LibriSpeech clip and compare with its transcript.
final class WhisperTests: XCTestCase {
    func testChunksSkipSilenceAndStayShort() {
        // 3 s of tone, 4 s silence, 40 s of tone
        var x = [Float](repeating: 0, count: 47 * 16_000)
        for i in 0..<(3 * 16_000) { x[i] = sin(Float(i) * 0.1) * 0.5 }
        for i in (7 * 16_000)..<(47 * 16_000) { x[i] = sin(Float(i) * 0.1) * 0.5 }
        let c = Whisper.chunks(x)
        print("whisper chunks: \(c.map { "\(Double($0.0) / 16_000)-\(Double($0.1) / 16_000)" })")
        XCTAssertGreaterThanOrEqual(c.count, 3)
        XCTAssertTrue(c.allSatisfy { $0.1 - $0.0 <= 30 * 16_000 })
        XCTAssertFalse(c.contains { $0.0 > 4 * 16_000 && $0.1 < 6 * 16_000 }, "the silence is skipped")
    }

    func testRepeatedHookIsNotALoop() {
        let hook = [11, 12, 13, 14]
        XCTAssertFalse(Whisper.repeating([1, 2, 3] + hook + hook + hook + hook + hook), "a hook sung 5 times is real")
        XCTAssertTrue(Whisper.repeating([1, 2, 3] + Array(repeating: hook, count: 8).flatMap { $0 }))
        XCTAssertTrue(Whisper.repeating(Array(repeating: 7, count: 30)))
        XCTAssertFalse(Whisper.repeating(Array(repeating: 7, count: 12)))
        // a stuck reading keeps the words before the loop and 4 copies of it
        let stuck: [Whisper.Token] = ([1, 2, 3] + Array(repeating: hook, count: 9).flatMap { $0 }).map { ($0, -0.1) }
        XCTAssertEqual(Whisper.trimmed(stuck, eot: 1000).map { $0.id }, [1, 2, 3] + Array(repeating: hook, count: 4).flatMap { $0 })
        let fine: [Whisper.Token] = [1, 2, 3, 4, 5].map { ($0, -0.1) }
        XCTAssertEqual(Whisper.trimmed(fine, eot: 1000).count, 5)
    }

    func testSuspiciousReadings() {
        XCTAssertFalse(Whisper.suspicious(words: 50, sung: 20, average: -0.3, stuck: false))
        XCTAssertTrue(Whisper.suspicious(words: 6, sung: 20, average: -0.3, stuck: false), "6 words in 20 s of singing")
        XCTAssertTrue(Whisper.suspicious(words: 50, sung: 20, average: -0.3, stuck: true))
        XCTAssertFalse(Whisper.suspicious(words: 1, sung: 2, average: -0.3, stuck: false))
    }

    func testBlendAndQuietCut() {
        let y = Whisper.blend(vocals: [0.9, -0.5, 0.1, 0.2], song: [0.9, 0.9])
        XCTAssertEqual(y.map { abs($0) }.max()!, 0.9, accuracy: 0.001)
        XCTAssertEqual(y.count, 4)
        var x = (0..<(20 * 16_000)).map { sin(Float($0) * 0.1) * 0.5 }
        for i in (11 * 16_000)..<(11 * 16_000 + 8_000) { x[i] = 0 }
        let cut = Double(Whisper.quietCut(x, 0, x.count)) / 16_000
        XCTAssertGreaterThan(cut, 11); XCTAssertLessThan(cut, 11.5)
    }

    func testTranscribesSpeech() async throws {
        let t0 = Date()
        try await Whisper.download { _ in }
        print("whisper download/check: \(Int(Date().timeIntervalSince(t0))) s, \(Whisper.bytesOnDisk / 1_000_000) MB")
        let base = URL(string: Whisper.base)!
        let (wav, _) = try await URLSession.shared.download(from: base.appendingPathComponent("whisper_test.wav"))
        let (txt, _) = try await URLSession.shared.download(from: base.appendingPathComponent("whisper_test.txt"))
        let truth = try String(contentsOf: txt, encoding: .utf8)
        let f = try AVAudioFile(forReading: wav)
        let buf = AVAudioPCMBuffer(pcmFormat: f.processingFormat, frameCapacity: AVAudioFrameCount(f.length))!
        try f.read(into: buf, frameCount: AVAudioFrameCount(f.length))
        let audio = Array(UnsafeBufferPointer(start: buf.floatChannelData![0], count: Int(buf.frameLength)))
        let t1 = Date()
        let segs = try Whisper.transcribe(audio) { _, _ in }
        let text = segs.flatMap { $0.words.map(\.text) }.joined(separator: " ")
        print("whisper took \(String(format: "%.1f", Date().timeIntervalSince(t1))) s for \(audio.count / 16_000) s of audio, peak \(yb_memory_footprint() / 1_048_576) MB")
        print("whisper heard: \(text)")
        print("whisper truth: \(truth)")
        print("whisper segments: \(segs.map { String(format: "%.2f-%.2f", $0.start, $0.end) })")
        let w = wer(truth, text)
        print("whisper WER \(w)")
        XCTAssertLessThan(w, 0.2)
        XCTAssertFalse(segs.isEmpty)

        // every word has its own time, in order and inside the clip
        let starts = segs.flatMap(\.starts)
        print("whisper word times: \(zip(segs.flatMap { $0.words.map(\.text) }, starts).map { "\($0) \($1)" })")
        XCTAssertEqual(starts.count, segs.reduce(0) { $0 + $1.words.count })
        XCTAssertTrue(zip(starts, starts.dropFirst()).allSatisfy { $0 <= $1 })
        XCTAssertLessThan(starts.last ?? 99, Double(audio.count) / 16_000)
        XCTAssertGreaterThan(Set(starts.map { Int($0 * 5) }).count, starts.count / 2, "the times are spread out")

        // the same words given as text get the same times
        let engine = try Whisper.Engine()
        XCTAssertTrue(engine.canTime)
        let known = text.split(separator: " ").map(String.init)
        let piece = Whisper.chunks(audio)[0]
        if Whisper.chunks(audio).count == 1 {
            let t = try engine.time(known, in: Array(audio[piece.0..<piece.1])).map { $0 + Double(piece.0) / 16_000 }
            let off = zip(t, starts).map { abs($0 - $1) }.sorted()
            print("whisper timing of given words: median \(off[off.count / 2]) s apart, worst \(off.last!)")
            XCTAssertLessThan(off[off.count / 2], 0.15)
        }
    }

    func testAttentionFieldsAreSixtyBytes() {
        XCTAssertEqual(Whisper.attentionFields.count, 60)
        XCTAssertEqual(Array(Whisper.attentionFields.prefix(6)), [58, 58, 98, 27, 10, 19])
    }

    func testBestPathMovesForward() {
        // 3 rows over 6 frames, each loud in its own two frames
        let m: [Float] = [1, 1, 0, 0, 0, 0,  0, 0, 1, 1, 0, 0,  0, 0, 0, 0, 1, 1]
        XCTAssertEqual(Whisper.Engine.path(m, rows: 3, frames: 6), [0, 2, 4])
        XCTAssertEqual(Whisper.Engine.path([1, 1], rows: 2, frames: 1).count, 2)
    }

    private func wer(_ ref: String, _ hyp: String) -> Double {
        func norm(_ s: String) -> [String] { s.lowercased().filter { $0.isLetter || $0.isNumber || $0 == " " || $0 == "'" }.split(separator: " ").map(String.init) }
        let r = norm(ref), h = norm(hyp)
        var d = Array(0...h.count)
        for i in 1...max(1, r.count) where !r.isEmpty {
            var p = d[0]; d[0] = i
            for j in stride(from: 1, through: h.count, by: 1) {
                let t = d[j]
                d[j] = min(d[j] + 1, d[j - 1] + 1, p + (r[i - 1] == h[j - 1] ? 0 : 1))
                p = t
            }
        }
        return Double(d[h.count]) / Double(max(1, r.count))
    }
}
