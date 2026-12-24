import XCTest
import AVFoundation
@testable import YourBeat

/// Playing a song again after it has finished.
@MainActor
final class PlayerEngineTests: XCTestCase {
    private var url: URL!
    private let length = Int64(kSampleRate * 2)

    override func setUp() async throws {
        url = FileManager.default.temporaryDirectory.appendingPathComponent("player-\(UUID().uuidString).caf")
        let f = try AVAudioFile(forWriting: url, settings: audioSettings(for: url), commonFormat: .pcmFormatFloat32, interleaved: false)
        let b = AVAudioPCMBuffer(pcmFormat: floatStereo, frameCapacity: AVAudioFrameCount(length))!
        b.frameLength = AVAudioFrameCount(length)
        for ch in 0..<2 { for i in 0..<Int(length) { b.floatChannelData![ch][i] = 0.01 * sin(Float(i) * 0.05) } }
        try f.write(from: b)
    }

    override func tearDown() async throws { try? FileManager.default.removeItem(at: url) }

    private func playing(from frame: Int64) throws -> PlayerEngine {
        let p = PlayerEngine()
        p.load(trackURLs: [url], clickURL: nil, length: length, startAt: frame)
        p.play(countIn: nil)
        if !p.isPlaying { throw XCTSkip("player test skipped: no audio output on this simulator") }
        return p
    }

    func testStartPoint() {
        XCTAssertEqual(PlayerEngine.startPoint(1000, end: 1000), 0)
        XCTAssertEqual(PlayerEngine.startPoint(999, end: 1000), 0)
        XCTAssertEqual(PlayerEngine.startPoint(500, end: 1000), 500)
        XCTAssertEqual(PlayerEngine.startPoint(-5, end: 1000), 0)
    }

    /// Game mode a second time: the song is at its end, play starts, then opening the mic makes iOS
    /// reconfigure the engine. The player used to go back to the end and sit there.
    func testAudioChangeAfterAFinishedSongStartsFromTheTop() throws {
        let p = try playing(from: length)
        p.handleConfigChange()
        XCTAssertTrue(p.isPlaying)
        XCTAssertLessThan(p.currentFrame, length / 2)
        p.pause()
    }

    /// Playing a track on a stopped engine raises an Objective-C exception, which used to close the app.
    func testPlayingOnAStoppedEngineDoesNotCrash() {
        let engine = AVAudioEngine(), node = AVAudioPlayerNode()
        engine.attach(node)
        engine.connect(node, to: engine.mainMixerNode, format: floatStereo)
        XCTAssertFalse(YBPlay(node, nil))
    }

    /// iOS stops the engine between starting it and starting the tracks: the player starts it again.
    func testEngineStoppedJustBeforePlayingStartsAgain() throws {
        let p = try playing(from: 0)
        p.pause()
        p.seek(to: length / 4)
        var stops = 0
        p.beforePlay = { if stops == 0 { stops += 1; $0.stop() } }
        p.play(countIn: nil)
        XCTAssertEqual(stops, 1)
        XCTAssertTrue(p.isPlaying)
        XCTAssertGreaterThanOrEqual(p.currentFrame, length / 4)
        p.pause()
        // and if it never stays up, the song waits where it was
        p.seek(to: length / 4)
        p.beforePlay = { $0.stop() }
        p.play(countIn: nil)
        XCTAssertFalse(p.isPlaying)
        XCTAssertEqual(p.currentFrame, length / 4)
    }

    func testAudioChangeKeepsThePlaceInTheSong() throws {
        let p = try playing(from: length / 2)
        p.handleConfigChange()
        XCTAssertGreaterThanOrEqual(p.currentFrame, length / 2)
        p.pause()
    }

    func testSkippingToTheEndWhilePlayingFinishesTheSong() throws {
        let p = try playing(from: 0)
        p.seek(to: length)
        XCTAssertFalse(p.isPlaying)
        XCTAssertEqual(p.currentFrame, 0)
    }

    func testStoppingJustBeforeTheEndRewinds() {
        let p = PlayerEngine()
        p.load(trackURLs: [url], clickURL: nil, length: length, startAt: length - 100)
        p.rewindIfNearEnd(seconds: 1)
        XCTAssertEqual(p.currentFrame, 0)
        p.seek(to: 1000)
        p.rewindIfNearEnd(seconds: 1)
        XCTAssertEqual(p.currentFrame, 1000)
    }

    func testFinishedSongGoesBackToTheStart() async throws {
        let p = try playing(from: length / 2)
        for _ in 0..<100 where p.isPlaying { try await Task.sleep(nanoseconds: 100_000_000) }
        if p.isPlaying { p.pause(); throw XCTSkip("player test skipped: this simulator doesn't play audio in real time") }
        XCTAssertEqual(p.currentFrame, 0)
        p.play(countIn: nil)
        XCTAssertTrue(p.isPlaying)
        p.pause()
    }
}
