import AVFoundation
import XCTest
@testable import YourBeat

/// The larger lyrics model: the word timing on made-up numbers, and the real model on a public speech clip.
final class CohereTests: XCTestCase {
    func testFindsLettersInOrder() {
        // letters 7, 7, 9 over 8 frames; the two equal ones need silence between them
        let text = [7, 7, 9], loud = [[1], [3], [5, 6]]
        let p = Cohere.Letters.path(text, frames: 8) { t, i in i == 3 ? -1 : loud[i].contains(t) ? 0 : -9 }
        XCTAssertEqual(p.map(\.first), [1, 3, 5])
        XCTAssertEqual(p.map(\.last), [1, 3, 6])
        // more letters than frames: still an answer for each, in order
        XCTAssertEqual(Cohere.Letters.path([1, 2, 3, 4], frames: 2) { _, _ in 0 }.count, 4)
    }

    func testFramesRoundUp() {
        XCTAssertEqual(Cohere.frames(2800), 350)
        XCTAssertEqual(Cohere.frames(1), 1)
        XCTAssertEqual(Cohere.frames(17), 3)
    }

    func testPicksTheModel() {
        let was = UserDefaults.standard.string(forKey: "lyricsEngine")
        defer { UserDefaults.standard.set(was, forKey: "lyricsEngine") }
        UserDefaults.standard.removeObject(forKey: "lyricsEngine")
        XCTAssertEqual(LyricsModel.writer, .whisper, "the standard model stays the default")
        UserDefaults.standard.set("cohere", forKey: "lyricsEngine")
        XCTAssertEqual(LyricsModel.writer, .cohere); XCTAssertEqual(LyricsModel.timer, .cohere)
        UserDefaults.standard.set("apple", forKey: "lyricsEngine")
        XCTAssertNil(LyricsModel.writer)
        XCTAssertEqual(LyricsModel.cohere.size, "1.4 GB")
    }

    func testWritesAndTimesSpeech() async throws {
        let t0 = Date()
        try await Cohere.download { _ in }
        XCTAssertTrue(Cohere.ready)
        print("cohere download/check: \(Int(Date().timeIntervalSince(t0))) s, \(Cohere.bytesOnDisk / 1_000_000) MB")
        let base = URL(string: Whisper.base)!
        let (wav, _) = try await URLSession.shared.download(from: base.appendingPathComponent("whisper_test.wav"))
        let (txt, _) = try await URLSession.shared.download(from: base.appendingPathComponent("whisper_test.txt"))
        let truth = try String(contentsOf: txt, encoding: .utf8)
        let f = try AVAudioFile(forReading: wav)
        let buf = AVAudioPCMBuffer(pcmFormat: f.processingFormat, frameCapacity: AVAudioFrameCount(f.length))!
        try f.read(into: buf, frameCount: AVAudioFrameCount(f.length))
        let audio = Array(UnsafeBufferPointer(start: buf.floatChannelData![0], count: Int(buf.frameLength)))

        let before = yb_memory_footprint(), t1 = Date()
        let peak = Peak()
        let segs = try Cohere.transcribe(audio, listen: nil) { _, _ in peak.look() }
        let text = segs.flatMap { $0.words.map(\.text) }.joined(separator: " ")
        print("cohere took \(String(format: "%.1f", Date().timeIntervalSince(t1))) s for \(audio.count / 16_000) s of audio, memory \(before / 1_048_576) to \(peak.top / 1_048_576) MB")
        print("cohere heard: \(text)")
        print("cohere truth: \(truth)")
        let said = Set(plain(text)), real = plain(truth)
        let found = Double(real.filter(said.contains).count) / Double(real.count)
        print("cohere found \(found) of the words")
        XCTAssertGreaterThan(found, 0.85)
        let starts = segs.flatMap(\.starts)
        XCTAssertEqual(starts.count, segs.reduce(0) { $0 + $1.words.count })
        XCTAssertTrue(zip(starts, starts.dropFirst()).allSatisfy { $0 <= $1 })
        XCTAssertGreaterThan(Set(starts.map { Int($0 * 5) }).count, starts.count / 2, "the times are spread out")

        // the same words given as lyrics get the same times
        let t2 = Date()
        let timed = try Cohere.time([text], vocals: audio, listen: nil) { _, _ in }
        let off = zip(timed[0].words, starts).map { abs($0 - $1) }.sorted()
        print("cohere timing of given words took \(String(format: "%.1f", Date().timeIntervalSince(t2))) s: median \(off[off.count / 2]) s apart, worst \(off.last!)")
        XCTAssertEqual(timed[0].words.count, starts.count)
        XCTAssertLessThan(off[off.count / 2], 0.1)
        // and words that aren't in it are refused
        XCTAssertThrowsError(try Cohere.time(["Seven purple tractors hummed along beneath", "a chocolate moon with borrowed trumpets"], vocals: audio, listen: nil) { _, _ in })
    }

    private final class Peak: @unchecked Sendable {
        var top: UInt64 = 0
        func look() { top = max(top, yb_memory_footprint()) }
    }
    private func plain(_ s: String) -> [String] { s.lowercased().split { !$0.isLetter && !$0.isNumber && $0 != "'" }.map(String.init) }
}
