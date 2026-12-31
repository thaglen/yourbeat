import AVFoundation

/// Screenshot support for CI: launched with -YBDemo, an empty library gets a few sample songs
/// (one of them a real, short synthetic song split into stems). -YBOpenFirst opens that song.
enum DemoSeed {
    static var enabled: Bool { ProcessInfo.processInfo.arguments.contains("-YBDemo") }
    static var openFirst: Bool { ProcessInfo.processInfo.arguments.contains("-YBOpenFirst") }

    static var karaoke: Bool { ProcessInfo.processInfo.arguments.contains("-YBKaraoke") }
    static var beat: Bool { ProcessInfo.processInfo.arguments.contains("-YBBeat") }
    static var hero: Bool { ProcessInfo.processInfo.arguments.contains("-YBHero") }
    /// -YBBass, -YBGuitar and -YBDrums open a made-up part as tab and sheet music.
    static var score: ScorePart? { ScorePart.allCases.first { ProcessInfo.processInfo.arguments.contains("-YB\($0.name)") } }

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
            if k == 0, s.separated {
                scoreGrid.save(id)
                for p in ScorePart.allCases { chart(p).save(id, p) }
                DrumChart(moments: DrumChart.group(chart(.drums).notes.compactMap { n in
                    Drum(rawValue: n.midi).map { DrumHit(time: Double(n.start) * 0.125, drum: $0) }
                })).save(id)
            }
        }
    }

    static let scoreGrid = ScoreGrid(id: "demo", bpm: 120, beats: (0..<72).map { Int64(Double($0) * 0.5 * kSampleRate) }, beatsPerBar: 4, phase: 0)

    /// A bit of everything the page can draw: long notes, ties, eighths, sixteenths, chords, accidentals, rests.
    static func chart(_ part: ScorePart) -> ScoreChart {
        let bars: [[(Int, Int, [Int])]]  // start and length in sixteenths, notes
        switch part {
        case .bass:
            bars = [
                [(0, 4, [36]), (4, 2, [36]), (6, 2, [40]), (8, 4, [43]), (12, 2, [40]), (14, 2, [38])],
                [(0, 6, [31]), (6, 2, [31]), (8, 2, [35]), (10, 2, [38]), (12, 4, [43])],
                [(0, 3, [33]), (3, 1, [33]), (4, 4, [45]), (8, 1, [33]), (9, 1, [35]), (10, 1, [36]), (11, 1, [37]), (12, 4, [38])],
                [(0, 8, [29]), (10, 2, [29]), (12, 2, [36]), (14, 4, [34])],
                [(2, 2, [36]), (4, 4, [48]), (8, 2, [36]), (10, 4, [43]), (14, 2, [42])],
                [(0, 16, [28])],
            ]
        case .guitar:
            let c = [48, 52, 55, 60, 64], g = [43, 47, 50, 55, 59, 67], am = [45, 52, 57, 60, 64], f = [41, 48, 53, 57, 60, 65]
            bars = [
                [(0, 4, c), (4, 2, [48]), (6, 2, [52]), (8, 2, [55]), (10, 2, [60]), (12, 4, [55, 64])],
                [(0, 6, g), (6, 2, g), (8, 4, [55, 59]), (12, 2, [57, 60]), (14, 2, [59, 62])],
                [(0, 2, am), (2, 2, [57]), (4, 2, [60]), (6, 2, [64]), (8, 1, [69]), (9, 1, [67]), (10, 1, [66]), (11, 1, [64]), (12, 4, [60, 64])],
                [(0, 8, f), (10, 2, [53]), (12, 2, [57]), (14, 4, [58, 62])],
                [(2, 2, [72]), (4, 4, [76]), (8, 2, [74]), (10, 4, [79]), (14, 2, [81])],
                [(0, 16, c)],
            ]
        case .drums:
            let k = 36, s = 38, h = 42, o = 46, crash = 49
            let groove: [(Int, Int, [Int])] = [(0, 2, [k, h]), (2, 2, [h]), (4, 2, [s, h]), (6, 2, [k, h]), (8, 2, [k, h]), (10, 2, [h]), (12, 2, [s, h]), (14, 2, [o])]
            bars = [
                [(0, 2, [k, crash])] + groove.dropFirst(), groove,
                [(0, 1, [k, h]), (1, 1, [h]), (2, 1, [h]), (3, 1, [k, h]), (4, 1, [s, h]), (5, 1, [h]), (6, 1, [k, h]), (7, 1, [h]), (8, 2, [k, h]), (10, 2, [h]), (12, 4, [s, h])],
                [(0, 2, [k, h]), (2, 2, [h]), (4, 2, [s, h]), (6, 2, [k, h]), (8, 1, [s]), (9, 1, [s]), (10, 1, [50]), (11, 1, [50]), (12, 1, [47]), (13, 1, [47]), (14, 1, [43]), (15, 1, [43])],
                [(0, 4, [k, crash]), (4, 4, [s]), (10, 2, [k]), (12, 4, [s])],
                [(0, 4, [k, h]), (4, 4, [h]), (8, 4, [s, h]), (12, 4, [h])],
            ]
        }
        var notes: [ScoreChart.Note] = []
        for r in 0..<3 { for (b, bar) in bars.enumerated() { for n in bar {
            let at = (r * bars.count + b) * 16 + n.0
            for m in n.2 { notes.append(.init(start: at, end: at + n.1, midi: m)) }
        } } }
        return ScoreChart(gridID: scoreGrid.id, notes: notes)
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
