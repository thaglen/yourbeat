import Foundation

/// Demo songs that ship inside the app, already split into 6 stems, so a new user can try
/// everything right away. Their audio stays in the app bundle (Demos/<slug>/original.m4a and
/// stem0…5.m4a): only the song's details are written to Documents, so they take no extra space.
/// Each demo is added once. If you delete one, it isn't added back.
enum BundledDemos {
    struct Entry: Codable {
        var slug: String
        var name: String
        var artist: String?
        var length: Int64
        var peaks: [Float]
        /// Attribution the song's license asks for, shown on the song and in Settings › Demo song credits.
        var credit: String?
    }
    struct Manifest: Codable { var version: Int; var demos: [Entry] }

    static let idPrefix = "bundled-"
    static let folder = "Demo songs"
    private static let seenKey = "bundledDemosAdded"

    static var directory: URL? { Bundle.main.url(forResource: "Demos", withExtension: nil) }

    static var manifest: Manifest? {
        guard let u = directory?.appendingPathComponent("demos.json"), let d = try? Data(contentsOf: u) else { return nil }
        return try? JSONDecoder().decode(Manifest.self, from: d)
    }

    /// The bundled file for a demo song's audio, such as "stem3", or nil if `id` isn't a demo.
    static func file(_ id: String, _ name: String) -> URL? {
        guard id.hasPrefix(idPrefix), let dir = directory else { return nil }
        let u = dir.appendingPathComponent(String(id.dropFirst(idPrefix.count))).appendingPathComponent(name + ".m4a")
        return FileManager.default.fileExists(atPath: u.path) ? u : nil
    }

    static var credits: [String] { manifest?.demos.compactMap { $0.credit } ?? [] }

    /// Adds demos this iPhone hasn't had yet, then finds their tempo and chords in the background.
    @MainActor static func seed(_ library: Library) {
        guard !DemoSeed.enabled, let m = manifest else { return }
        var seen = Set(UserDefaults.standard.stringArray(forKey: seenKey) ?? [])
        var added: [String] = []
        let now = Date()
        for (k, e) in m.demos.enumerated() where !seen.contains(e.slug) {
            let id = idPrefix + e.slug
            seen.insert(e.slug)
            guard library.song(id) == nil else { continue }
            var s = Song(id: id, name: e.name, createdAt: now.addingTimeInterval(Double(-k)), length: e.length, peaks: e.peaks)
            s.artist = e.artist
            s.credit = e.credit
            s.folder = folder
            s.separated = true
            library.save(s)
            added.append(id)
        }
        UserDefaults.standard.set(Array(seen).sorted(), forKey: seenKey)
        if !added.isEmpty { analyse(added, library) }
        // tempo detection got better: listen again to demos added before that (a tempo you set yourself stays)
        let old = UserDefaults.standard.integer(forKey: tempoKey) < tempoVersion ? library.songs.filter { $0.isBundledDemo && $0.bpmSource == "drums" && !added.contains($0.id) }.map(\.id) : []
        UserDefaults.standard.set(tempoVersion, forKey: tempoKey)
        if !old.isEmpty { refreshTempo(old, library) }
    }

    private static let tempoKey = "demoTempoVersion", tempoVersion = 2

    @MainActor private static func refreshTempo(_ ids: [String], _ library: Library) {
        Task {
            for id in ids {
                let t = await Task.detached(priority: .utility) { TempoDetector.estimate(Paths.stem(id, Stem.drums.rawValue)) }.value
                guard let t, let s = library.song(id), s.bpmSource == "drums", let bpm = s.bpm, abs(bpm - t.bpm) > bpm * 0.02 else { continue }
                try? FileManager.default.removeItem(at: Paths.click(id))
                library.edit(id) { $0.bpm = t.bpm; $0.beatOffset = t.offset }
            }
        }
    }

    /// Tempo from the drum stem, then chords, for each new demo. A song opened in the meantime finds its own tempo.
    @MainActor private static func analyse(_ ids: [String], _ library: Library) {
        Task {
            for id in ids {
                guard let s = library.song(id) else { continue }
                let len = s.length
                let t = await Task.detached(priority: .utility) { TempoDetector.estimate(Paths.stem(id, Stem.drums.rawValue)) }.value
                if let t, library.song(id)?.bpm == nil {
                    library.edit(id) { $0.bpm = t.bpm; $0.beatOffset = t.offset; $0.bpmSource = "drums" }
                }
                let bpm = library.song(id)?.bpm, off = library.song(id)?.beatOffset ?? 0
                let c = await Task.detached(priority: .utility) { try? ChordDetector.detect(songId: id, length: len, bpm: bpm, beatOffset: off) }.value
                if let c, library.song(id)?.chords == nil { library.edit(id) { $0.chords = c } }
            }
        }
    }
}
