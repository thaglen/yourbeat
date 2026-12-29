import XCTest
import AVFoundation
@testable import YourBeat

@MainActor
final class SpreadProbe: XCTestCase {
    private var url: URL!
    private let length = Int64(kSampleRate * 30)
    override func setUp() async throws {
        url = FileManager.default.temporaryDirectory.appendingPathComponent("probe-\(UUID().uuidString).caf")
        let f = try AVAudioFile(forWriting: url, settings: audioSettings(for: url), commonFormat: .pcmFormatFloat32, interleaved: false)
        let b = AVAudioPCMBuffer(pcmFormat: floatStereo, frameCapacity: AVAudioFrameCount(length))!
        b.frameLength = AVAudioFrameCount(length)
        for ch in 0..<2 { for i in 0..<Int(length) { b.floatChannelData![ch][i] = 0.1 * sin(Float(i) * 0.05) } }
        try f.write(from: b)
    }
    private func sleep(_ s: Double) async throws { try await Task.sleep(nanoseconds: UInt64(s * 1e9)) }
    private func say(_ p: PlayerEngine, _ what: String) {
        let e = ObjectIdentifier(p.engine).hashValue & 0xffff
        print("PROBE \(what): engine \(e) margin \(p.startMargin) spread \(p.spread ?? -1) at \(p.positions)")
    }
    func testFreshStarts() async throws {
        for i in 0..<6 {
            let p = PlayerEngine()
            p.load(trackURLs: Array(repeating: url, count: 6), clickURL: nil, length: length)
            if i % 2 == 1 { p.setTempo(0.7) }
            if i >= 4 { p.setLoop((0, Int64(kSampleRate * 2))) }
            p.play(countIn: nil)
            try await sleep(0.5); say(p, "fresh \(i) 0.5s")
            try await sleep(1); say(p, "fresh \(i) 1.5s")
            p.seek(to: 0); try await sleep(0.5); say(p, "seek \(i) 0.5s")
            p.pause()
        }
    }
    func testSpeedChanges() async throws {
        let p = PlayerEngine()
        p.load(trackURLs: Array(repeating: url, count: 6), clickURL: nil, length: length)
        p.play(countIn: nil); try await sleep(0.5); say(p, "speed before")
        for i in 0..<12 {
            p.setTempo(i % 2 == 0 ? 0.5 : 1.3)
            try await sleep(0.1); say(p, "speed \(i) 0.1s")
            try await sleep(0.9); say(p, "speed \(i) 1.0s")
        }
        for i in 0..<60 { p.setTempo(i % 2 == 0 ? 0.5 : 1.3); try await sleep(0.013) }
        for k in 1...8 { say(p, "burst +\(k)"); try await sleep(0.2) }
        p.pause()
    }
}
// run 3
// run 4
