import XCTest
import AVFoundation
@testable import YourBeat

/// Throwaway: how long after a restart does the song move again, and how old is a mute when you hear it?
@MainActor
final class ReplayProbe: XCTestCase {
    private var url: URL!
    private let length = Int64(kSampleRate * 40)
    override func setUp() async throws {
        url = FileManager.default.temporaryDirectory.appendingPathComponent("probe-\(UUID().uuidString).caf")
        let f = try AVAudioFile(forWriting: url, settings: audioSettings(for: url), commonFormat: .pcmFormatFloat32, interleaved: false)
        let b = AVAudioPCMBuffer(pcmFormat: floatStereo, frameCapacity: AVAudioFrameCount(length))!
        b.frameLength = AVAudioFrameCount(length)
        for ch in 0..<2 { for i in 0..<Int(length) { b.floatChannelData![ch][i] = 0.1 * sin(Float(i) * 0.05) } }
        try f.write(from: b)
    }
    private func sleep(_ s: Double) async throws { try await Task.sleep(nanoseconds: UInt64(s * 1e9)) }
    private func waitMove(_ p: PlayerEngine, from: Int64) async throws -> Double {
        let t = PlayerEngine.nowSec
        while PlayerEngine.nowSec - t < 14 { if p.isPlaying && p.currentFrame > from { return PlayerEngine.nowSec - t }; try await sleep(0.01) }
        return -1
    }
    func testRestart() async throws {
        for rate in [1.0, 0.5, 0.75, 1.5] {
            let p = PlayerEngine()
            p.load(trackURLs: [url], clickURL: nil, length: length); p.setTempo(rate); p.play(countIn: nil)
            let first = try await waitMove(p, from: 0)
            try await sleep(8)
            let at = p.currentFrame
            p.seek(to: 0)
            let again = try await waitMove(p, from: 0)
            p.pause(); try await sleep(0.5)
            p.seek(to: 0); p.play(countIn: nil)
            let third = try await waitMove(p, from: 0)
            p.pause()
            print("PROBE seek rate \(rate): first \(first) at8s \(Double(at) / kSampleRate) restart \(again) pause-play \(third)")
        }
    }
    func testFinishThenPlay() async throws {
        for rate in [1.0, 0.5, 1.5] {
            let p = PlayerEngine()
            p.load(trackURLs: [url], clickURL: nil, length: length, startAt: length - Int64(6 * kSampleRate * rate)); p.setTempo(rate); p.play(countIn: nil)
            let t = PlayerEngine.nowSec
            while p.isPlaying, PlayerEngine.nowSec - t < 15 { try await sleep(0.02) }
            let took = PlayerEngine.nowSec - t, fin = !p.isPlaying
            if !fin { p.pause() }
            p.play(countIn: nil)
            let again = try await waitMove(p, from: 0)
            p.pause()
            print("PROBE finish rate \(rate): finished \(fin) after \(took) replay \(again)")
        }
    }
    private func schedule(_ n: AVAudioPlayerNode, _ f: AVAudioFile) { n.scheduleSegment(f, startingFrame: 0, frameCount: AVAudioFrameCount(length), at: nil, completionHandler: nil) }
    /// The same graph by hand, to see the clocks and the real sound.
    func testClocks() async throws {
        for rate: Float in [1, 0.5, 1.5] {
            let e = AVAudioEngine(), mix = AVAudioMixerNode(), tp = AVAudioUnitTimePitch(), n = AVAudioPlayerNode()
            for x in [mix, tp, n] as [AVAudioNode] { e.attach(x) }
            e.connect(n, to: mix, format: floatStereo); e.connect(mix, to: tp, format: floatStereo); e.connect(tp, to: e.mainMixerNode, format: floatStereo)
            tp.rate = rate; tp.overlap = 8
            PlayerEngine.activateSession()
            e.prepare(); try e.start()
            let f = try AVAudioFile(forReading: url)
            for round in 0..<3 {
                n.stop(); schedule(n, f)
                n.play(at: AVAudioTime(hostTime: mach_absolute_time() + AVAudioTime.hostTime(forSeconds: 0.08)))
                try await sleep(4)
                let now = PlayerEngine.nowSec
                if let nt = n.lastRenderTime {
                    let ot = e.outputNode.lastRenderTime
                    print("PROBE clock rate \(rate) round \(round): node sample \(nt.sampleTime) hostValid \(nt.isHostTimeValid) host-now \(AVAudioTime.seconds(forHostTime: nt.hostTime) - now) out sample \(ot?.sampleTime ?? -1) player \(n.playerTime(forNodeTime: nt)?.sampleTime ?? -99) tpLatency \(tp.latency)")
                } else { print("PROBE clock rate \(rate) round \(round): no render time") }
            }
            e.stop()
        }
    }
}
