import AVFoundation

/// Screenshot support for CI: launched with -YBDemo, an empty library gets a few sample songs
/// (one of them a real, short synthetic song split into stems). -YBOpenFirst opens that song.
enum DemoSeed {
    static var enabled: Bool { ProcessInfo.processInfo.arguments.contains("-YBDemo") }
    static var openFirst: Bool { ProcessInfo.processInfo.arguments.contains("-YBOpenFirst") }

    static var karaoke: Bool { ProcessInfo.processInfo.arguments.contains("-YBKaraoke") }
    static var beat: Bool { ProcessInfo.processInfo.arguments.contains("-YBBeat") }
    /// -YBBass opens a made-up bass part as tab and sheet music.
    static var bass: Bool { ProcessInfo.processInfo.arguments.contains("-YBBass") }

    /// -YBResult shows a made-up game result with records, for screenshots.
    static var result: GameResult? {
        guard ProcessInfo.processInfo.arguments.contains("-YBResult") else { return nil }
        let s = Int64(kSampleRate)
        var r = GameResult(stem: .guitar, score: 82, timing: 79, notes: 86, hits: 41, expected: 46, extras: 3, offsetMs: -18,
                           sections: [], seconds: 60)
        r.longestStreak = 23; r.perfect = 27; r.good = 9; r.ok = 5; r.early = 17; r.onTime = 19; r.late = 5
        r.parts = [PartScore(id: 0, name: "Intro", from: 0, to: 8 * s, timing: 0.92, notes: 0.9, hits: 8, expected: 8, streak: 8),
                   PartScore(id: 1, name: "Verse", from: 8 * s, to: 24 * s, timing: 0.81, notes: 0.88, hits: 15, expected: 16, streak: 12),
                   PartScore(id: 2, name: "Chorus", from: 24 * s, to: 40 * s, timing: 0.62, notes: 0.71, hits: 12, expected: 15, streak: 6),
                   PartScore(id: 3, name: "Outro", from: 40 * s, to: 52 * s, timing: 0.86, notes: nil, hits: 6, expected: 7, streak: 5)]
        r.records = [GameRecord(kind: .bestScore, title: "New high score!", detail: "82, up from 74. +8"),
                     GameRecord(kind: .bestStreak, title: "Longest streak yet!", detail: "23 notes in a row (was 15)")]
        r.quip = GameFeedback.celebrate[0]
        return r
    }

    @MainActor static func seed(_ library: Library) {
        guard enabled, library.songs.isEmpty else { return }
        let now = Date()
        let names: [(String, String?, Bool, Double?)] = [
            ("Morning Drive", "The Example Band", true, 120), ("Slow Burn", "Sample Artist", false, 84),
            ("Garage Practice", nil, true, 132), ("Campfire Song", "Demo Trio", false, nil),
        ]
        for (k, n) in names.enumerated() {
            let id = "demo-\(k)"
            var s = Song(id: id, name: n.0, createdAt: now.addingTimeInterval(Double(-k) * 3600), length: Int64(30 * kSampleRate),
                         peaks: (0..<800).map { i in Float(0.25 + 0.6 * abs(sin(Double(i) * 0.07 + Double(k)))) })
            s.artist = n.1; s.separated = false; s.bpm = n.3; s.favorite = k == 0
            if k == 0, (try? writeStems(id)) != nil {
                s.separated = true
                s.chords = [ChordEvent(frame: 0, name: "C"), ChordEvent(frame: Int64(2 * kSampleRate), name: "G"),
                            ChordEvent(frame: Int64(4 * kSampleRate), name: "Am"), ChordEvent(frame: Int64(6 * kSampleRate), name: "F")]
                s.lyrics = "Driving down the open road\nSun is (?)rising over town\n[?]\nSinging every word we know"
                s.lyricsByAI = true
                s.lyricTimes = [0, 3, 6, 9].map { Int64($0 * kSampleRate) }
                s.markers = [Marker(frame: Int64(8 * kSampleRate), label: "Verse"), Marker(frame: Int64(16 * kSampleRate), label: "Chorus")]
            }
            library.save(s)
            if k == 0, s.separated { bassChart.save(id) }
        }
    }

    /// 120 BPM, a bit of everything the page can draw: long notes, ties, eighths, sixteenths, accidentals, rests.
    static var bassChart: BassChart {
        let bars: [[(Int, Int, Int)]] = [
            [(0, 4, 36), (4, 2, 36), (6, 2, 40), (8, 4, 43), (12, 2, 40), (14, 2, 38)],
            [(0, 6, 31), (6, 2, 31), (8, 2, 35), (10, 2, 38), (12, 4, 43)],
            [(0, 3, 33), (3, 1, 33), (4, 4, 45), (8, 1, 33), (9, 1, 35), (10, 1, 36), (11, 1, 37), (12, 4, 38)],
            [(0, 8, 29), (10, 2, 29), (12, 2, 36), (14, 4, 34)],
            [(2, 2, 36), (4, 4, 48), (8, 2, 36), (10, 4, 43), (14, 2, 42)],
            [(0, 16, 28)],
        ]
        var notes: [BassChart.Note] = []
        for r in 0..<3 { for (b, bar) in bars.enumerated() { for n in bar { let o = (r * bars.count + b) * 16; notes.append(.init(start: o + n.0, end: o + n.0 + n.1, midi: n.2)) } } }
        return BassChart(beats: (0..<72).map { Int64(Double($0) * 0.5 * kSampleRate) }, beatsPerBar: 4, phase: 0, notes: notes)
    }

    private static func writeStems(_ id: String) throws {
        try FileManager.default.createDirectory(at: Paths.dir(id), withIntermediateDirectories: true)
        let frames = Int(30 * kSampleRate)
        for k in -1..<6 {
            let url = k < 0 ? Paths.dir(id).appendingPathComponent("original.m4a") : Paths.dir(id).appendingPathComponent("stem\(k).m4a")
            let f = try AVAudioFile(forWriting: url, settings: audioSettings(for: url), commonFormat: .pcmFormatFloat32, interleaved: false)
            let b = AVAudioPCMBuffer(pcmFormat: floatStereo, frameCapacity: AVAudioFrameCount(frames))!
            b.frameLength = AVAudioFrameCount(frames)
            for i in 0..<frames {
                let t = Double(i) / kSampleRate
                let v = Float(sin(2 * .pi * Double(110 * (k + 2)) * t) * 0.08 * exp(-t.truncatingRemainder(dividingBy: 0.5) * 6))
                b.floatChannelData![0][i] = v; b.floatChannelData![1][i] = v
            }
            try f.write(from: b)
        }
    }
}
