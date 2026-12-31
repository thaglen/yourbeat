import Foundation

let kSampleRate: Double = 44100

/// Model output order of HT-Demucs 6-stem. Stem files on disk use this order.
enum Stem: Int, CaseIterable, Identifiable {
    case drums = 0, bass, other, vocals, guitar, piano
    var id: Int { rawValue }
    var name: String {
        switch self {
        case .drums: return "Drums"
        case .bass: return "Bass"
        case .other: return "Other"
        case .vocals: return "Vocals"
        case .guitar: return "Guitar"
        case .piano: return "Piano"
        }
    }
    var colorHex: UInt32 {
        switch self {
        case .vocals: return 0xff6b9a
        case .guitar: return 0xff9f43
        case .bass: return 0x54a0ff
        case .drums: return 0xfeca57
        case .piano: return 0xa29bfe
        case .other: return 0x1dd1a1
        }
    }
    /// Order shown in the mixer.
    static let displayOrder: [Stem] = [.vocals, .guitar, .bass, .drums, .piano, .other]
}

struct Marker: Codable, Identifiable, Hashable {
    var id = UUID()
    var frame: Int64
    var label: String
}

struct GameTake: Codable, Hashable {
    var date: Date
    var stem: String
    var score: Int
    var timing: Int
    var notes: Int?
    var streak: Int? = nil     // most notes hit in a row (builds from 0.7)
}

struct SavedMix: Codable, Identifiable, Hashable {
    var id = UUID()
    var name: String
    var vol: [Float]
    var mute: [Bool]
    var solo: [Bool]
    var tempo: Double
    var semis: Int
    var loopA: Int64? = nil
    var loopB: Int64? = nil
    var loopOn: Bool? = nil
    var metroOn: Bool? = nil
    var countIn: Int? = nil

    func summary(bpm: Double?) -> String {
        var parts: [String] = []
        let muted = Stem.displayOrder.filter { mute[$0.rawValue] }.map { $0.name.lowercased() }
        let solo = Stem.displayOrder.filter { self.solo[$0.rawValue] }.map { $0.name.lowercased() }
        if !solo.isEmpty { parts.append("only " + solo.joined(separator: ", ")) }
        else if !muted.isEmpty { parts.append("no " + muted.joined(separator: ", ")) }
        if abs(tempo - 1) > 0.001 { parts.append("\(Int((tempo * 100).rounded()))% speed") }
        if semis != 0 { parts.append(semis > 0 ? "+\(semis) semitones" : "\(semis) semitones") }
        if loopOn == true, let a = loopA, let b = loopB { parts.append("loop \(formatTime(Double(a) / kSampleRate))–\(formatTime(Double(b) / kSampleRate))") }
        if let c = countIn, c > 0 { parts.append("count-in \(c)") }
        return parts.isEmpty ? "full mix" : parts.joined(separator: " · ")
    }
}

struct MixState: Codable, Hashable {
    var vol: [Float] = Array(repeating: 1, count: 6)
    var mute: [Bool] = Array(repeating: false, count: 6)
    var solo: [Bool] = Array(repeating: false, count: 6)
    var tempo: Double = 1
    var semis: Int = 0
    var loopA: Int64? = nil
    var loopB: Int64? = nil
    var loopOn = false
    var metroOn = false
    var metroVol: Float = 0.6
    var countIn = 0

    /// Effective gain per stem (model order) after mute and solo.
    var gains: [Float] {
        let anySolo = solo.contains(true)
        return (0..<6).map { i in anySolo ? (solo[i] ? vol[i] : 0) : (mute[i] ? 0 : vol[i]) }
    }
}

struct Song: Codable, Identifiable, Hashable {
    var id: String
    var name: String
    var createdAt: Date
    var length: Int64          // frames at 44.1 kHz
    var peaks: [Float]
    var separated = false
    var bpm: Double? = nil
    var beatOffset: Int64 = 0
    var beatsPerBar = 4
    var markers: [Marker] = []
    var mixes: [SavedMix] = []
    var state = MixState()
    // library organization (optional so songs saved by older builds still load)
    var artist: String? = nil
    var folder: String? = nil
    var favorite: Bool? = nil
    var lastOpened: Date? = nil
    var bestScores: [String: Int]? = nil   // game mode: best score per instrument
    var lyrics: String? = nil
    var chords: [ChordEvent]? = nil
    var lyricsByAI: Bool? = nil            // written from the vocals, not typed in
    var takes: [GameTake]? = nil           // game mode history
    var lyricTimes: [Int64]? = nil         // start frame of each lyric line, once synced
    var bpmSource: String? = nil           // "mix" (detected at import), "drums" (after splitting) or "you" (typed or tapped)
    var lyricsEdited: Bool? = nil          // you've edited the lyrics since they were written or pasted
    var lyricsWritten: String? = nil       // the version written from the vocals, kept so edits can be undone
    var lyricsWrittenTimes: [Int64]? = nil
    var lyricWordTimes: [[Int64]]? = nil   // start frame of each word, line by line, for lines timed to the vocals (see wordTimes)
    var credit: String? = nil              // demo songs: the attribution their license asks for

    var duration: Double { Double(length) / kSampleRate }
    var isFavorite: Bool { favorite ?? false }
    /// A demo song that ships with the app; its audio lives in the app bundle and takes no space.
    var isBundledDemo: Bool { id.hasPrefix(BundledDemos.idPrefix) }
}

enum Paths {
    static var documents: URL { FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0] }
    static var songs: URL { documents.appendingPathComponent("Songs", isDirectory: true) }
    static var support: URL {
        let u = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        try? FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
        return u
    }
    static var model: URL { support.appendingPathComponent("htdemucs_6s.onnx") }
    static func dir(_ id: String) -> URL { songs.appendingPathComponent(id, isDirectory: true) }
    static func meta(_ id: String) -> URL { dir(id).appendingPathComponent("song.json") }
    // Songs are stored compressed (.m4a). Songs from builds before 0.6 have raw .caf files,
    // which are used until they're compressed in Settings › Storage.
    // Demo songs that ship with the app read their audio from the app bundle (see BundledDemos).
    static func original(_ id: String) -> URL { existing(id, "original") }
    static func stem(_ id: String, _ i: Int) -> URL { existing(id, "stem\(i)") }
    static func click(_ id: String) -> URL { existing(dir(id), "click") }
    private static func existing(_ id: String, _ name: String) -> URL {
        let u = existing(dir(id), name)
        if !FileManager.default.fileExists(atPath: u.path), let b = BundledDemos.file(id, name) { return b }
        return u
    }
    private static func existing(_ d: URL, _ name: String) -> URL {
        let caf = d.appendingPathComponent(name + ".caf")
        return FileManager.default.fileExists(atPath: caf.path) ? caf : d.appendingPathComponent(name + ".m4a")
    }
}

func formatTime(_ sec: Double, tenths: Bool = false) -> String {
    let s = max(0, sec)
    let m = Int(s) / 60, r = Int(s) % 60
    if tenths { return String(format: "%d:%02d.%d", m, r, Int((s * 10).truncatingRemainder(dividingBy: 10))) }
    return String(format: "%d:%02d", m, r)
}

@MainActor
final class Library: ObservableObject {
    @Published var songs: [Song] = []

    init() { reload() }

    func reload() {
        let fm = FileManager.default
        try? fm.createDirectory(at: Paths.songs, withIntermediateDirectories: true)
        let dirs = (try? fm.contentsOfDirectory(at: Paths.songs, includingPropertiesForKeys: nil)) ?? []
        var list: [Song] = []
        let dec = JSONDecoder()
        for d in dirs {
            if let data = try? Data(contentsOf: d.appendingPathComponent("song.json")),
               let s = try? dec.decode(Song.self, from: data) { list.append(s) }
        }
        songs = list.sorted { $0.createdAt > $1.createdAt }
    }

    func save(_ song: Song) {
        try? FileManager.default.createDirectory(at: Paths.dir(song.id), withIntermediateDirectories: true)
        if let data = try? JSONEncoder().encode(song) { try? data.write(to: Paths.meta(song.id), options: .atomic) }
        if let i = songs.firstIndex(where: { $0.id == song.id }) { songs[i] = song } else { songs.insert(song, at: 0) }
    }

    func delete(_ song: Song) {
        try? FileManager.default.removeItem(at: Paths.dir(song.id))
        songs.removeAll { $0.id == song.id }
    }

    func song(_ id: String) -> Song? { songs.first { $0.id == id } }

    /// Folder names in use, sorted.
    var folders: [String] {
        Array(Set(songs.compactMap { $0.folder }.filter { !$0.isEmpty })).sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }

    func edit(_ id: String, _ change: (inout Song) -> Void) {
        guard var s = song(id) else { return }
        change(&s)
        save(s)
    }
}
