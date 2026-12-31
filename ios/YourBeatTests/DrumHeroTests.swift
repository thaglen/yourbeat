import AVFoundation
import CoreMIDI
import XCTest
@testable import YourBeat

/// Drum Hero: judging notes while you play, and the score afterwards, on made-up drums where the right answer is known.
final class DrumHeroTests: XCTestCase {
    private func at(_ sec: Double) -> Int64 { Int64(sec * kSampleRate) }

    private func moments(_ d: [[Drum]], every sec: Double = 0.5) -> [DrumMoment] {
        d.enumerated().map { DrumMoment(frame: at(1 + Double($0) * sec), drums: $1) }
    }

    func testJudgeNeedsTheRightDrumInTime() {
        var j = DrumJudge(moments: moments([[.kick, .closedHat], [.snare], [.kick], [.highTom]]), from: 0)
        j.advance(to: at(1.2))
        j.hear(.cymbal, at: at(1.03))
        XCTAssertEqual(j.verdicts[0], .hit(ms: 30))
        XCTAssertEqual(j.played[0], [.cymbal])
        j.hear(.kick, at: at(0.98))               // the other half of the same note
        XCTAssertEqual(j.played[0], [.cymbal, .kick])
        XCTAssertEqual(j.combo, 1)
        j.advance(to: at(1.7))
        j.hear(.kick, at: at(1.5))                // wrong drum for a snare note
        XCTAssertNil(j.verdicts[1])
        j.hear(.snare, at: at(1.7))               // too late
        XCTAssertNil(j.verdicts[1])
        j.advance(to: at(2.1))
        XCTAssertEqual(j.verdicts[1], .missed)
        XCTAssertEqual(j.combo, 0)
        j.hear(.kick, at: at(1.88))
        XCTAssertEqual(j.verdicts[2]?.label, "EARLY")
        j.advance(to: at(2.6))
        j.hear(.snare, at: at(2.5))               // a tom may sound like a snare
        XCTAssertEqual(j.verdicts[3], .hit(ms: 0))
        XCTAssertEqual(j.combo, 2)
        XCTAssertEqual([j.hits, j.misses, j.best], [3, 1, 2])
    }

    func testJudgeFollowsLoopsSpeedAndTheStartingPoint() {
        var j = DrumJudge(moments: moments([[.kick], [.snare], [.kick], [.snare]]), from: at(1.4))
        j.advance(to: at(1.9))
        XCTAssertNil(j.verdicts[0])               // before the take began, so not a miss
        j.hear(.snare, at: at(1.5)); j.hear(.kick, at: at(2)); j.hear(.snare, at: at(2.5))
        j.advance(to: at(2.6))
        XCTAssertEqual(j.combo, 3)
        j.advance(to: at(1.4))                    // the loop starts over, and the run goes on
        XCTAssertTrue(j.verdicts.isEmpty)
        j.hear(.snare, at: at(1.5))
        XCTAssertEqual(j.combo, 4)
        // at half speed, 200 ms of playing is only 100 ms of the song
        var slow = DrumJudge(moments: moments([[.kick]]), from: 0)
        slow.rate = 0.5
        slow.hear(.kick, at: at(1.1))
        XCTAssertNil(slow.verdicts[0])
        slow.hear(.kick, at: at(1.05))
        XCTAssertEqual(slow.verdicts[0], .hit(ms: 100))
    }

    func testMomentsAndLevels() {
        let m = DrumChart.group([DrumHit(time: 1, drum: .closedHat), DrumHit(time: 1.01, drum: .kick), DrumHit(time: 1.02, drum: .crash), DrumHit(time: 1.2, drum: .closedHat)])
        XCTAssertEqual(m.map { Set($0.drums) }, [[.kick, .crash], [.closedHat]])
        XCTAssertEqual(DrumChart(moments: m).moments(.easy).map(\.drums), [[.kick]])
        XCTAssertEqual(DrumChart(moments: m).moments(.full).count, 2)
    }

    // MARK: - whole takes

    /// A song whose drum stem is the made-up groove.
    private func song() throws -> (id: String, x: [Float], hits: [(q: Int, t: Double, drum: Drum)]) {
        let g = ScoreTests().groove(bpm: 110, bars: 8, start: 0.6)
        let id = "hero-test-\(UUID().uuidString)"
        try FileManager.default.createDirectory(at: Paths.dir(id), withIntermediateDirectories: true)
        let url = Paths.dir(id).appendingPathComponent("stem0.caf")
        let f = try AVAudioFile(forWriting: url, settings: audioSettings(for: url), commonFormat: .pcmFormatFloat32, interleaved: false)
        let b = AVAudioPCMBuffer(pcmFormat: floatStereo, frameCapacity: AVAudioFrameCount(g.audio.count))!
        b.frameLength = AVAudioFrameCount(g.audio.count)
        for ch in 0..<2 { for i in g.audio.indices { b.floatChannelData![ch][i] = g.audio[i] } }
        try f.write(from: b)
        return (id, g.audio, g.hits)
    }

    /// The sound at the mic: later, quieter, with some noise.
    private func mic(_ x: [Float], late: Double, level: Float = 0.4) -> [Float] {
        var rng = ScoreTests.Rng(s: 11)
        let d = Int(late * kSampleRate)
        return x.indices.map { i in (i >= d ? x[i - d] * level : 0) + Float(rng.next() - 0.5) * 0.002 }
    }

    private func score(_ id: String, _ level: HeroLevel, _ x: [Float]) throws -> GameResult {
        let chart = try DrumChart.find(id, length: GameScorer.songLength(id))
        let end = 1000 + Double(x.count) / kSampleRate
        let seg = PlayerEngine.PlaySegment(hostSec: 1000, startFrame: 0, leadFrames: 0, rate: 1, loop: nil, stopped: false)
        return try DrumScorer.score(songId: id, chart: chart, level: level, mic: x, micRate: kSampleRate, micFirstHost: 1000, endHost: end,
                                    timeline: [seg], latency: 0).get()
    }

    func testTakes() throws {
        let s = try song()
        defer { try? FileManager.default.removeItem(at: Paths.dir(s.id)) }
        func show(_ name: String, _ r: GameResult) {
            print("drum hero \(name): score \(r.score), timing \(r.timing), right drum \(r.notes ?? -1), hits \(r.hits)/\(r.expected), extras \(r.extras), offset \(r.offsetMs ?? 0) ms, " + r.drums.map { "\($0.group) \($0.hits)/\($0.expected)" }.joined(separator: " "))
        }
        let good = try score(s.id, .full, mic(s.x, late: 0.02))
        show("good take", good)
        XCTAssertGreaterThan(good.score, 80)
        XCTAssertEqual(Double(good.offsetMs ?? 0), 20, accuracy: 12)
        XCTAssertEqual(good.label, "Drums")
        XCTAssertEqual(good.parts.map(\.expected).reduce(0, +), good.expected)

        let easy = try score(s.id, .easy, mic(s.x, late: 0.02))
        show("easy take", easy)
        XCTAssertGreaterThan(easy.score, 80)
        XCTAssertLessThan(easy.expected, good.expected)
        XCTAssertNotEqual(easy.label, good.label)
        XCTAssertLessThan(easy.extras, 5)         // playing the other drums too is fine

        // every note played on the snare: in time, but mostly the wrong drum
        var rng = ScoreTests.Rng(s: 5)
        var y = [Float](repeating: 0, count: s.x.count)
        for t in Set(s.hits.map { Int($0.t * 1000) }) { ScoreTests().hit(&y, Double(t) / 1000, .snare, &rng) }
        let wrong = try score(s.id, .full, mic(y, late: 0))
        show("all on the snare", wrong)
        XCTAssertLessThan(wrong.drums.first { $0.group == .kick }?.hits ?? 99, 5)
        XCTAssertLessThan(wrong.score, good.score - 20)

        // nobody playing
        do {
            let none = try score(s.id, .full, mic([Float](repeating: 0, count: s.x.count), late: 0))
            show("empty room", none)
            XCTAssertLessThan(none.score, 10)
        } catch let e as GameError { XCTAssertTrue(e.text.contains("couldn't hear you play")) }
    }

    /// Before the drums come in, a split leaves faint traces of the other instruments in the drum track.
    func testNoNotesFromFaintLeftovers() {
        let g = ScoreTests().groove(bpm: 110, bars: 8, start: 0.6), quiet = Int(8 * kSampleRate)
        let x = g.audio.prefix(quiet).map { $0 * 0.02 } + g.audio
        let faint = g.hits.filter { $0.t < 7.8 }.map { DrumHit(time: $0.t, drum: $0.drum) }
        let real = g.hits.map { DrumHit(time: $0.t + 8, drum: $0.drum) }
        let kept = DrumListener.loudEnough(faint + real, x)
        XCTAssertGreaterThan(faint.count, 30)
        XCTAssertEqual(kept.filter { $0.time < 7.9 }.count, 0)
        XCTAssertEqual(kept.count, real.count)
        XCTAssertTrue(DrumListener.loudEnough(faint, g.audio.map { $0 * 0.005 }).isEmpty)   // a song without drums
        XCTAssertGreaterThan(DrumListener.song(x).count, 70)
    }

    /// Hits from a kit over USB, with the song on a Bluetooth speaker that plays it late.
    func testKitTakes() throws {
        let s = try song()
        defer { try? FileManager.default.removeItem(at: Paths.dir(s.id)) }
        let chart = try DrumChart.find(s.id, length: GameScorer.songLength(s.id)), end = Double(s.x.count) / kSampleRate
        let seg = PlayerEngine.PlaySegment(hostSec: 1000, startFrame: 0, leadFrames: 0, rate: 1, loop: nil, stopped: false)
        func take(_ hits: [DrumHit]) throws -> GameResult {
            let r = try DrumScorer.score(songId: s.id, chart: chart, level: .full, hits: hits, first: 1000, seconds: end, endHost: 1000 + end,
                                         timeline: [seg], latency: 0).get()
            print("drum hero kit take: score \(r.score), hits \(r.hits)/\(r.expected), offset \(r.offsetMs ?? 0) ms, delay \(r.delayMs ?? 0) ms")
            return r
        }
        let good = try take(s.hits.map { DrumHit(time: $0.t, drum: $0.drum) })
        XCTAssertGreaterThan(good.score, 90)
        XCTAssertNil(good.delayMs)
        let late = try take(s.hits.map { DrumHit(time: $0.t + 0.21, drum: $0.drum) })
        XCTAssertEqual(Double(late.delayMs ?? 0) + Double(late.offsetMs ?? 0), 210, accuracy: 15)
        XCTAssertGreaterThan(late.score, 85)
        var rng = ScoreTests.Rng(s: 9)
        let random = try take((0..<80).map { _ in DrumHit(time: rng.next() * end, drum: [.kick, .snare, .closedHat][Int(rng.next() * 3)]) }.sorted { $0.time < $1.time })
        XCTAssertLessThan(random.score, 40)
    }

    func testMidiMessages() {
        XCTAssertEqual(MidiDrums.noteOn(0x2099_2664)?.note, 38)            // channel 10, snare
        XCTAssertEqual(MidiDrums.noteOn(0x2099_2664)?.velocity, 100)
        XCTAssertNil(MidiDrums.noteOn(0x2099_2600))                        // strength 0 is the note's end
        XCTAssertNil(MidiDrums.noteOn(0x2089_2664))
        XCTAssertNil(MidiDrums.noteOn(0x20b9_0440))                        // hi-hat pedal position
        XCTAssertEqual([36, 38, 40, 42, 46, 49, 51, 43].map { MidiDrums.usual($0) }, [.kick, .snare, .snare, .closedHat, .openHat, .crash, .closedHat, .floorTom])
        XCTAssertNil(MidiDrums.usual(44))
    }

    /// A made-up kit on this same phone: it has to show up, and its hits have to arrive with their time.
    @MainActor func testAKitIsFoundAndHeard() async throws {
        let midi = MidiDrums.shared
        midi.start()
        var client = MIDIClientRef(), kit = MIDIEndpointRef()
        guard MIDIClientCreate("kit test" as CFString, nil, nil, &client) == noErr,
              MIDISourceCreateWithProtocol(client, "Test Kit" as CFString, ._1_0, &kit) == noErr else { throw XCTSkip("no MIDI on this simulator") }
        defer { MIDIEndpointDispose(kit); MIDIClientDispose(client) }
        for _ in 0..<50 where !midi.isConnected { try await Task.sleep(nanoseconds: 100_000_000) }
        print("drum hero kits: \(midi.kits)")
        XCTAssertTrue(midi.kits.contains { $0.contains("Test Kit") })
        var got: [MidiDrums.Hit] = []
        midi.onHit = { got.append($0) }
        defer { midi.onHit = nil }
        let now = mach_absolute_time()
        var list = MIDIEventList(), word: UInt32 = 0x2099_2664
        let packet = MIDIEventListInit(&list, ._1_0)
        _ = MIDIEventListAdd(&list, MemoryLayout<MIDIEventList>.size, packet, now, 1, &word)
        XCTAssertEqual(MIDIReceivedEventList(kit, &list), noErr)
        for _ in 0..<30 where got.isEmpty { try await Task.sleep(nanoseconds: 100_000_000) }
        XCTAssertEqual(got.first?.note, 38)
        XCTAssertEqual(got.first?.host ?? 0, AVAudioTime.seconds(forHostTime: now), accuracy: 0.002)
        XCTAssertEqual(midi.drum(for: 38), .snare)
    }

    /// Listening a few seconds at a time, as during a take.
    func testHearsHitsAsTheyHappen() throws {
        let g = ScoreTests().groove(bpm: 110, bars: 6, start: 0.6)
        let x = mic(g.audio, late: 0)
        let live = LiveDrums()
        var heard: [(host: Double, group: DrumGroup)] = [], calls = 0
        let clock = Date()
        for t in stride(from: 0.5, to: Double(x.count) / kSampleRate, by: 0.12) {
            let end = Int(t * kSampleRate)
            let new = live.hits(in: Array(x[max(0, end - Int(4 * kSampleRate))..<end]), rate: kSampleRate, end: 50 + t)
            for h in new { XCTAssertLessThan(50 + t - h.host, 0.3) }
            heard += new; calls += 1
        }
        let per = Date().timeIntervalSince(clock) / Double(calls) * 1000
        for group in [DrumGroup.kick, .snare] {
            let want = g.hits.filter { $0.drum.group == group && $0.t > 1.5 }
            let right = want.filter { w in heard.contains { $0.group == group && abs($0.host - 50 - w.t) < 0.05 } }.count
            print("drum hero live: \(group) \(right) of \(want.count), \(String(format: "%.0f", per)) ms a time")
            XCTAssertGreaterThanOrEqual(right, want.count * 85 / 100, "\(group)")
        }
        let extra = heard.filter { h in !g.hits.contains { abs($0.t + 50 - h.host) < 0.06 } }.count
        print("drum hero live: \(heard.count) heard, \(extra) extra")
        XCTAssertLessThan(extra, heard.count / 5)
        // a quiet room has no hits
        let quiet = LiveDrums()
        XCTAssertLessThan(quiet.hits(in: mic([Float](repeating: 0, count: 176_400), late: 0), rate: kSampleRate, end: 10).count, 3)
    }
}
