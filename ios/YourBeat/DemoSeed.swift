import AVFoundation

/// Screenshot support for CI: launched with -YBDemo, an empty library gets a few sample songs
/// (one of them a real, short synthetic song split into stems). -YBOpenFirst opens that song.
enum DemoSeed {
    static var enabled: Bool { ProcessInfo.processInfo.arguments.contains("-YBDemo") }
    static var openFirst: Bool { ProcessInfo.processInfo.arguments.contains("-YBOpenFirst") }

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
            }
            library.save(s)
        }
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
