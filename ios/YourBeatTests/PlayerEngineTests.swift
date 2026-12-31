import XCTest
import AVFoundation
import SwiftUI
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

    /// A track with no engine to play through raises an Objective-C exception, which would close the app.
    func testATrackThatCannotPlayDoesNotCrash() {
        XCTAssertFalse(YBPlay(AVAudioPlayerNode(), nil))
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

    /// Back to the start while paused: the screen has to show it, although nothing is playing to keep it redrawing.
    func testSeekingWhilePausedRedrawsTheScreen() async throws {
        final class Seen { var frames: [Int64] = [] }
        struct Screen: View {
            @ObservedObject var player: PlayerEngine
            let seen: Seen
            var body: some View {
                TimelineView(.animation(paused: !player.isPlaying)) { _ in
                    let _ = seen.frames.append(player.currentFrame)
                    Text("\(player.currentFrame)")
                }
            }
        }
        let p = PlayerEngine(), seen = Seen()
        p.load(trackURLs: [url], clickURL: nil, length: length, startAt: length / 2)
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.first as? UIWindowScene)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIHostingController(rootView: Screen(player: p, seen: seen))
        window.isHidden = false
        defer { window.isHidden = true }
        func shows(_ f: Int64) async throws -> Bool {
            for _ in 0..<50 where seen.frames.last != f { try await Task.sleep(nanoseconds: 100_000_000) }
            return seen.frames.last == f
        }
        let before = try await shows(length / 2)
        XCTAssertTrue(before)
        p.seek(to: 0)
        let after = try await shows(0)
        XCTAssertTrue(after)
    }

    // MARK: - the sound itself

    private func render(_ p: PlayerEngine, frames: Int, block: Int = 512) throws -> [Float] {
        let b = AVAudioPCMBuffer(pcmFormat: p.engine.manualRenderingFormat, frameCapacity: AVAudioFrameCount(block))!
        var out: [Float] = []
        while out.count < frames {
            XCTAssertEqual(try p.engine.renderOffline(AVAudioFrameCount(block), to: b), .success)
            out += UnsafeBufferPointer(start: b.floatChannelData![0], count: Int(b.frameLength))
        }
        return out
    }

    private func sixTracks(offline: Bool) -> PlayerEngine {
        let p = PlayerEngine(offline: offline)
        p.load(trackURLs: Array(repeating: url, count: 6), clickURL: nil, length: length)
        return p
    }

    /// What's shown has to match what's heard: a click has to come out when the player says its frame is heard.
    func testScreenAndSoundAgree() throws {
        let clicks = FileManager.default.temporaryDirectory.appendingPathComponent("clicks-\(UUID().uuidString).caf")
        defer { try? FileManager.default.removeItem(at: clicks) }
        let n = Int(6 * kSampleRate), every = Int(kSampleRate)
        do {
            let f = try AVAudioFile(forWriting: clicks, settings: audioSettings(for: clicks), commonFormat: .pcmFormatFloat32, interleaved: false)
            let b = AVAudioPCMBuffer(pcmFormat: floatStereo, frameCapacity: AVAudioFrameCount(n))!
            b.frameLength = AVAudioFrameCount(n)
            for i in 0..<n {
                let k = i % every, v = i >= every && k < 400 ? Float(sin(Double(k) * 0.3) * exp(-Double(k) / 80)) : 0
                b.floatChannelData![0][i] = v; b.floatChannelData![1][i] = v
            }
            try f.write(from: b)
        }
        for rate in [1.0, 0.75, 0.5, 1.25] {
            let p = PlayerEngine(offline: true)
            p.load(trackURLs: Array(repeating: clicks, count: 6), clickURL: nil, length: Int64(n))
            p.setTempo(rate)
            p.setGains([1, 0, 0, 0, 0, 0])
            p.play(countIn: nil)
            var out: [(level: Float, frame: Int64)] = []
            for _ in 0..<Int(4.5 * kSampleRate / rate / 256) {
                let x = try render(p, frames: 256, block: 256)
                out.append((x.map(abs).max() ?? 0, p.currentFrame))
            }
            let loud = out.map(\.level).max() ?? 0
            var held: [Double] = []
            for c in 1...4 {
                // each click, loudest in the second around where it should be
                let around = out.filter { abs(Double($0.frame) - Double(c * every)) < Double(every) * 0.45 }
                if let top = around.map(\.level).max(), top > loud * 0.3, let at = around.first(where: { $0.level > top * 0.5 }) {
                    held.append(Double(at.frame) - Double(c * every))
                }
            }
            let unit = AVAudioUnitTimePitch(); unit.overlap = 8; unit.rate = Float(rate)
            let mean = held.reduce(0, +) / Double(max(1, held.count)), want = PlayerEngine.held(rate: rate)
            print("player test: speed \(rate): heard \(held.map { Int($0) }) frames behind, expected \(Int(want)); the effect says \(unit.auAudioUnit.latency * 1000) ms")
            XCTAssertGreaterThanOrEqual(held.count, 3)
            XCTAssertEqual(mean, want, accuracy: 0.015 * kSampleRate)
        }
    }

    /// Muting used to change the sound only after about 0.1 s, because the speed effect came after the volume.
    func testMuteAndUnmuteAreHeardAtOnce() throws {
        for rate in [1.0, 0.7] {
            let p = sixTracks(offline: true)
            p.setTempo(rate)
            p.setGains([1, 0, 0, 0, 0, 0])
            p.play(countIn: nil)
            XCTAssertTrue(p.isPlaying)
            let before = try render(p, frames: 30_000)
            let loud = before.suffix(4000).map(abs).max() ?? 0
            XCTAssertGreaterThan(loud, 0.005)
            p.setGains([0, 0, 0, 0, 0, 0])
            let muted = try render(p, frames: 8000)
            let lastSound = muted.lastIndex { abs($0) > loud * 0.05 } ?? 0
            p.setGains([1, 0, 0, 0, 0, 0])
            let back = try render(p, frames: 8000)
            let firstSound = back.firstIndex { abs($0) > loud * 0.5 } ?? back.count
            let joined = [before.last!] + muted + back
            let step = zip(joined, joined.dropFirst()).map { abs($0 - $1) }.max() ?? 0
            print("player test: speed \(rate): silent after \(Double(lastSound) / 44.1) ms, back after \(Double(firstSound) / 44.1) ms, largest step \(step / loud) of the level")
            // The mixer fades over about 25 ms so there's no click. The speed effect alone holds 93 ms or more.
            XCTAssertLessThan(lastSound, 2205)   // 50 ms
            XCTAssertLessThan(firstSound, 2205)
            XCTAssertLessThan(step / loud, 0.2)  // no click (the tone itself moves 0.05 per sample)
        }
    }

    /// Six speed effects at once have to be cheap enough for older phones.
    func testSixTracksRenderFasterThanRealTime() throws {
        let p = sixTracks(offline: true)
        p.setTempo(0.8); p.setSemitones(1)
        p.play(countIn: nil)
        let t = PlayerEngine.nowSec
        _ = try render(p, frames: Int(kSampleRate * 2))
        let used = (PlayerEngine.nowSec - t) / 2
        print("player test: six tracks use \(Int(used * 100))% of one core")
        XCTAssertLessThan(used, 0.5)
    }

    // MARK: - never stuck

    private func moves(_ p: PlayerEngine, within sec: Double = 4) async throws -> Bool {
        let from = p.currentFrame
        for _ in 0..<Int(sec * 20) {
            try await Task.sleep(nanoseconds: 50_000_000)
            if p.isPlaying && p.currentFrame != from { return true }
        }
        return false
    }

    /// The engine dies without telling anyone: the song used to sit there "playing" until it was closed and opened again.
    func testAPlayerThatStandsStillRecovers() async throws {
        let p = try playing(from: 0)
        let ok = try await moves(p)
        if !ok { throw XCTSkip("player test skipped: this simulator doesn't play audio in real time") }
        let dead = p.engine
        p.engine.stop()
        for _ in 0..<60 where p.engine === dead { try await Task.sleep(nanoseconds: 50_000_000) }
        XCTAssertFalse(p.engine === dead)
        XCTAssertTrue(p.isPlaying)
        let again = try await moves(p)
        XCTAssertTrue(again)
        p.pause()
    }

    func testStandingStillAtTheEndFinishesTheSong() throws {
        let p = try playing(from: length - 1000)
        p.standsStill()
        XCTAssertFalse(p.isPlaying)
        XCTAssertEqual(p.currentFrame, 0)
    }

    func testAPlayerThatNeverMovesStops() throws {
        let p = try playing(from: 1000)
        for _ in 0..<3 { p.standsStill() }
        XCTAssertFalse(p.isPlaying)
    }

    func testTracksStayTogetherWhenTheSpeedChanges() async throws {
        let p = sixTracks(offline: false)
        p.setLoop((0, length))
        p.play(countIn: nil)
        if !p.isPlaying { throw XCTSkip("player test skipped: no audio output on this simulator") }
        for i in 0..<60 { p.setTempo(i % 2 == 0 ? 0.5 : 1.3); try await Task.sleep(nanoseconds: 13_000_000) }
        let raw = p.spread ?? -1
        try await Task.sleep(nanoseconds: 900_000_000)
        let settled = try XCTUnwrap(p.spread)
        print("player test: tracks \(raw) frames apart during speed changes, \(settled) after")
        XCTAssertLessThanOrEqual(settled, 8)
        p.pause()
    }

    /// A new engine after a speed change is a short skip in the music, so one step should rarely need it.
    func testOneSpeedStepAtATime() async throws {
        let p = sixTracks(offline: false)
        p.setLoop((0, length))
        p.play(countIn: nil)
        if !p.isPlaying { throw XCTSkip("player test skipped: no audio output on this simulator") }
        try await Task.sleep(nanoseconds: 500_000_000)
        var skips = 0
        for i in 1...12 {
            let before = p.engine
            p.setTempo(1 - Double(i % 6) * 0.05)
            try await Task.sleep(nanoseconds: 700_000_000)
            if p.engine !== before { skips += 1 }
            let apart = try XCTUnwrap(p.spread)
            XCTAssertLessThanOrEqual(apart, 8)
        }
        print("player test: \(skips) of 12 single speed steps needed a new engine")
        p.pause()
    }

    func testFinishedSongGoesBackToTheStart() async throws {
        let p = try playing(from: length / 2)
        for _ in 0..<100 where p.isPlaying { try await Task.sleep(nanoseconds: 100_000_000) }
        if p.isPlaying { p.pause(); throw XCTSkip("player test skipped: this simulator doesn't play audio in real time") }
        XCTAssertEqual(p.currentFrame, 0)
        // the second time gets a new engine, as if the song had been opened again, and really moves
        let old = p.engine
        p.play(countIn: nil)
        XCTAssertTrue(p.isPlaying)
        XCTAssertFalse(p.engine === old)
        let again = try await moves(p)
        XCTAssertTrue(again)
        p.pause()
    }
}
