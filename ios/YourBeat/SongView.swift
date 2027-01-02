import SwiftUI
import UIKit

struct SongView: View {
    let songId: String
    @EnvironmentObject var library: Library
    @ObservedObject private var premium = Premium.shared
    @Environment(\.dismiss) private var dismiss
    @State private var confirmDelete = false
    @State private var deleted = false
    @StateObject private var player = PlayerEngine()
    @State private var song: Song?
    @State private var splitting = false
    @State private var splitText = ""
    @State private var splitValue = 0.0
    @State private var separator: Separator?
    @State private var alert: String?
    @State private var taps: [Date] = []
    @State private var markerName = ""
    @State private var askMarker = false
    @State private var mixName = ""
    @State private var shareURL: URL?
    @State private var renaming = false
    @State private var newName = ""
    @State private var detecting = false
    @State private var autoLyrics = false
    @State private var autoTime = false   // new lyrics were pasted: time them to the vocals
    @State private var findingChords = false
    @State private var stage: StageMode?
    @State private var saveSoon: Task<Void, Never>?

    enum StageMode: String, Identifiable { case karaoke, beat, bass, guitar, drums; var id: String { rawValue } }

    var body: some View {
        Group {
            if let song {
                ScrollView {
                    VStack(spacing: 12) {
                        transport(song)
                        if let c = song.credit {
                            Text(c).font(.caption).foregroundStyle(.secondary)
                                .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 4)
                        }
                        if isLocked(song) {
                            PremiumCard(song: song)
                        } else {
                        stageButtons(song)
                        if !song.separated || splitting { splitCard(song) }
                        if song.separated && !splitting { mixer(song) }
                        if song.separated && !splitting {
                            GameCard(song: song, player: player) { r in
                                update { s in
                                    var b = s.bestScores ?? [:]
                                    if r.score > (b[r.label] ?? -1) { b[r.label] = r.score }
                                    s.bestScores = b
                                    s.takes = (s.takes ?? []) + [GameTake(date: Date(), stem: r.label, score: r.score, timing: r.timing, notes: r.notes, streak: r.longestStreak)]
                                }
                            } onPractice: { a, b in
                                update { $0.state.loopA = a; $0.state.loopB = b; $0.state.loopOn = true }
                                syncLoop()
                                player.seek(to: a)
                            }
                        }
                        if song.separated && !splitting {
                            ChordsCard(song: song, finding: findingChords, onFind: findChords) { player.seek(to: $0) }
                        }
                        if !splitting {
                            LyricsCard(song: song, player: player, autoWrite: $autoLyrics, autoTime: $autoTime, onSave: saveLyrics) { stage = .karaoke }
                        }
                        speedKey(song)
                        loopMarkers(song)
                        metronome(song)
                        mixes(song)
                        }
                        songActions(song)
                    }
                    .padding(.horizontal, 14)
                    .padding(.bottom, 30)
                    .frame(maxWidth: 900)
                    .frame(maxWidth: .infinity)
                }
                .background(StageBackground())
                .navigationTitle(song.name)
                .navigationBarTitleDisplayMode(.inline)
            } else {
                ProgressView()
            }
        }
        .onAppear(perform: setup)
        .onChange(of: premium.status) { _, _ in if let s = song { applyAll(s) } }   // bought or ended while this song is open
        .onDisappear { player.pause(); if !deleted, let s = song { library.save(s) } }
        .alert("YourBeat", isPresented: Binding(get: { alert != nil }, set: { if !$0 { alert = nil } })) {
            Button("OK", role: .cancel) {}
        } message: { Text(alert ?? "") }
        .alert("Add marker", isPresented: $askMarker) {
            TextField("Verse, Chorus, Solo…", text: $markerName)
            Button("Add") { addMarker() }
            Button("Cancel", role: .cancel) {}
        }
        .alert("Rename song", isPresented: $renaming) {
            TextField("Name", text: $newName)
            Button("Save") { if !newName.trimmingCharacters(in: .whitespaces).isEmpty { update { $0.name = newName } } }
            Button("Cancel", role: .cancel) {}
        }
        .fullScreenCover(item: $stage) { mode in
            if let song {
                switch mode {
                case .karaoke:
                    KaraokeView(song: song, player: player, onSave: saveLyrics, setVocals: setVocals)
                case .beat:
                    BeatModeView(song: song, player: player, toggleClick: toggleClick)
                case .bass, .guitar, .drums:
                    ScoreSheetView(song: song, part: ScorePart(rawValue: mode.rawValue) ?? .bass, player: player)
                }
            }
        }
        .sheet(item: Binding(get: { shareURL.map { ShareItem(url: $0) } }, set: { shareURL = $0?.url })) { item in
            ShareSheet(items: [item.url])
        }
    }

    // MARK: - setup & state

    private func setup() {
        guard song == nil, var s = library.song(songId) else { return }
        s.lastOpened = Date()
        library.save(s)
        song = s
        loadTracks(s, at: 0)
        if s.bpm == nil { detectTempo() }  // songs imported before automatic tempo detection
        if DemoSeed.enabled && (DemoSeed.karaoke || DemoSeed.beat || DemoSeed.hero || DemoSeed.score != nil) {
            player.seek(to: Int64((DemoSeed.karaoke ? 4.4 : 8.3) * kSampleRate))
            stage = DemoSeed.karaoke ? .karaoke : DemoSeed.beat ? .beat : StageMode(rawValue: DemoSeed.score?.rawValue ?? "")
        }
    }

    private func loadTracks(_ s: Song, at frame: Int64) {
        let urls = s.separated ? (0..<6).map { Paths.stem(s.id, $0) } : [Paths.original(s.id)]
        let click: URL? = s.bpm != nil ? Paths.click(s.id) : nil
        if let bpm = s.bpm, !FileManager.default.fileExists(atPath: Paths.click(s.id).path) {
            try? ClickTrack.write(to: Paths.click(s.id), length: s.length, bpm: bpm, offset: s.beatOffset, beatsPerBar: s.beatsPerBar)
        }
        player.title = s.name
        player.load(trackURLs: urls, clickURL: click, length: s.length, startAt: frame)
        player.updateNowPlaying()
        applyAll(s)
    }

    /// A song of your own without YourBeat Premium: it plays as recorded, and the practice tools are closed.
    /// A split that is already running finishes.
    private func isLocked(_ s: Song) -> Bool { premium.locks(s) && !splitting }

    private func applyAll(_ saved: Song) {
        var s = saved
        if isLocked(s) { s.state = MixState() }
        player.setGains(s.state.gains)
        player.setTempo(s.state.tempo)
        player.setSemitones(s.state.semis)
        player.setClickVolume(s.state.metroOn ? s.state.metroVol : 0)
        player.setLoop(loopRange(s))
    }

    private func loopRange(_ s: Song) -> (Int64, Int64)? {
        guard s.state.loopOn, let a = s.state.loopA, let b = s.state.loopB, b > a else { return nil }
        return (a, b)
    }

    private func update(_ change: (inout Song) -> Void) {
        guard !deleted, var s = song else { return }
        change(&s)
        song = s
        library.save(s)
    }

    private func rebuildClick() {
        guard let s = song, let bpm = s.bpm else { return }
        try? ClickTrack.write(to: Paths.click(s.id), length: s.length, bpm: bpm, offset: s.beatOffset, beatsPerBar: s.beatsPerBar)
        player.setClick(url: Paths.click(s.id))
        player.setClickVolume(s.state.metroOn ? s.state.metroVol : 0)
    }

    // MARK: - transport

    private func transport(_ saved: Song) -> some View {
        let locked = isLocked(saved)
        var s = saved
        if locked { s.state = MixState() }
        return transportBody(s, locked: locked)
    }

    private func transportBody(_ s: Song, locked: Bool) -> some View {
        VStack(spacing: 8) {
            TimelineView(.animation(minimumInterval: 1 / 30, paused: !player.isPlaying)) { _ in
                let frame = player.currentFrame
                VStack(spacing: 4) {
                    Waveform(song: s, frame: frame) { f in player.seek(to: f) }
                        .frame(height: 110)
                    if let ch = s.chords, !ch.isEmpty {
                        ChordLane(chords: ch, frame: frame, semis: s.state.semis, bpm: s.bpm, rate: s.state.tempo)
                    }
                    HStack {
                        Text(formatTime(Double(frame) / kSampleRate, tenths: true))
                        Spacer()
                        if let a = s.state.loopA {
                            Text("A \(formatTime(Double(a) / kSampleRate))" + (s.state.loopB.map { " – B \(formatTime(Double($0) / kSampleRate))" } ?? ""))
                        }
                        Spacer()
                        Text(formatTime(s.duration))
                    }
                    .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                    if player.isPlaying && player.countingIn {
                        Text("Count-in…").font(.caption.bold()).foregroundStyle(Color.accentOrange)
                    }
                }
            }
            HStack(spacing: 14) {
                roundButton("backward.end.fill") { player.seek(to: s.state.loopOn ? (s.state.loopA ?? 0) : 0) }
                roundButton("gobackward.5") { player.seek(to: player.currentFrame - Int64(5 * kSampleRate)) }
                Button {
                    if player.isPlaying { player.pause() } else {
                        let c = s.state.countIn > 0 ? (beats: s.state.countIn, bpm: (s.bpm ?? 100) , beatsPerBar: s.beatsPerBar) : nil
                        player.play(countIn: c)
                    }
                } label: {
                    Image(systemName: player.isPlaying ? "pause.fill" : "play.fill")
                        .font(.system(size: 30, weight: .bold))
                        .frame(width: 76, height: 64)
                        .background(Capsule().fill(Color.accentOrange))
                        .foregroundStyle(.black)
                }
                roundButton("goforward.5") { player.seek(to: player.currentFrame + Int64(5 * kSampleRate)) }
                if !locked { Button {
                    update { $0.state.countIn = $0.state.countIn > 0 ? 0 : 4 }
                } label: {
                    Text(s.state.countIn > 0 ? "\(s.state.countIn) ♩" : "Count")
                        .font(.subheadline.bold()).frame(width: 54, height: 44)
                        .background(RoundedRectangle(cornerRadius: 10).fill(s.state.countIn > 0 ? Color.accentOrange : Color.panel))
                        .foregroundStyle(s.state.countIn > 0 ? .black : .primary)
                } }
            }
        }
        .padding(.top, 6)
    }

    /// Full-screen views: karaoke lyrics, the visual beat, and each written part.
    private func stageButtons(_ s: Song) -> some View {
        VStack(spacing: 10) {
            HStack(spacing: 10) {
                stageButton("Karaoke", icon: "music.mic", color: 0xff6b9a) { stage = .karaoke }
                stageButton("Beat mode", icon: "metronome.fill", color: 0xfeca57) { stage = .beat }
            }
            if s.separated && !splitting {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Tab and sheet music").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                    HStack(spacing: 10) {
                        ForEach(ScorePart.allCases) { part in
                            stageButton(part.name, icon: "music.quarternote.3", color: part.stem.colorHex) { stage = StageMode(rawValue: part.rawValue) }
                                .accessibilityLabel("\(part.name) tab and sheet music")
                        }
                    }
                }
            }
        }
    }

    private func stageButton(_ title: String, icon: String, color: UInt32, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Image(systemName: icon)
                Text(title).font(.subheadline.bold()).lineLimit(1).minimumScaleFactor(0.8)
                Image(systemName: "arrow.up.left.and.arrow.down.right").font(.caption2)
            }
            .frame(maxWidth: .infinity).frame(height: 40)
            .background(RoundedRectangle(cornerRadius: 12).fill(Color(hex: color).opacity(0.16)))
            .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Color(hex: color).opacity(0.45), lineWidth: 1))
            .foregroundStyle(Color(hex: color))
        }
        .buttonStyle(.plain)
    }

    private func saveLyrics(_ l: LyricsSave) {
        // the lyrics were edited while they were being timed: these times no longer fit
        if l.source == .synced, l.words != nil, song?.lyricLines.joined(separator: "\n") != l.text { return }
        if l.retime { autoTime = true }
        update { s in
            s.lyrics = l.text
            s.lyricTimes = l.times
            if let w = l.words { s.lyricWordTimes = w } else if l.text == nil { s.lyricWordTimes = nil }
            s.lyricsByAI = l.ai
            switch l.source {
            case .written: s.lyricsWritten = l.text; s.lyricsWrittenTimes = l.times; s.lyricsEdited = false
            case .pasted: s.lyricsEdited = false
            case .edited, .restored: s.lyricsEdited = true
            case .synced: break
            }
        }
    }

    /// Karaoke vocals: 0 mutes them, otherwise sets their level.
    private func setVocals(_ level: Float) {
        let v = Stem.vocals.rawValue
        setMix { st in
            if level == 0 { st.mute[v] = true } else { st.mute[v] = false; st.vol[v] = level }
        }
    }

    private func toggleClick() {
        guard song?.bpm != nil else { return }
        update { $0.state.metroOn.toggle() }
        if let st = song?.state { player.setClickVolume(st.metroOn ? st.metroVol : 0) }
    }

    private func roundButton(_ icon: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon).font(.title3).frame(width: 50, height: 44)
                .background(RoundedRectangle(cornerRadius: 10).fill(Color.panel))
        }.foregroundStyle(.primary)
    }

    // MARK: - splitting

    private func splitCard(_ s: Song) -> some View {
        Card(title: "Split into stems") {
            if splitting {
                ProgressView(value: splitValue)
                Text(splitText).font(.footnote).foregroundStyle(.secondary)
                Button("Cancel", role: .cancel) { separator?.cancelled = true }
            } else {
                Text(Separator().modelReady
                     ? "Splitting runs on this iPhone and takes a few minutes. Keep YourBeat open on screen while it works."
                     : "The first time, YourBeat downloads the 250 MB separation model, so use Wi-Fi. Splitting then runs on this iPhone. Keep YourBeat open on screen while it works.")
                    .font(.footnote).foregroundStyle(.secondary)
                Button { startSplit(s) } label: {
                    Label(s.separated ? "Split again" : "Split into 6 stems", systemImage: "wand.and.stars").frame(maxWidth: .infinity)
                }.buttonStyle(.borderedProminent).controlSize(.large)
            }
        }
    }

    private func startSplit(_ s: Song) {
        player.pause()
        let sep = Separator()
        separator = sep
        // if iOS kills the app mid-split, the next launch sees this and switches to the low-memory model
        UserDefaults.standard.set(sep.spec.file, forKey: "splitInProgress")
        SplitLog.begin(SplitLog.header(spec: sep.spec, songName: s.name, seconds: s.duration))
        SplitLog.add("Split mode \(SplitMode.current.label)")
        splitting = true
        splitValue = 0
        splitText = "Getting ready…"
        PlayerEngine.splitKeepsScreenOn = true
        // @Sendable: called from background threads (download delegate, separation loop).
        // A plain closure here would be inferred as main-actor isolated and crash when called off the main thread.
        let report: @Sendable (Separator.Phase) -> Void = { phase in
            Task { @MainActor in
                switch phase {
                case .download(let v):
                    splitValue = v
                    splitText = "Downloading the separation model (one time only): \(Int(v * 250)) of 250 MB"
                case .loading:
                    splitValue = 0; splitText = "Starting the separation model…"
                case .separating(let v, let t):
                    splitValue = v; splitText = t
                }
            }
        }
        let id = s.id, length = s.length
        Task.detached(priority: .userInitiated) {
            do {
                try await sep.ensureModel(progress: report)
                let r = try sep.separate(songId: id, length: length, progress: report)
                await MainActor.run {
                    UserDefaults.standard.removeObject(forKey: "splitInProgress")
                    PlayerEngine.splitKeepsScreenOn = false
                    splitting = false
                    update { song in
                        song.separated = true
                        // the drum stem gives a cleaner tempo than the full mix; keep a tempo you set yourself
                        if song.bpmSource != "you", let bpm = r.bpm { song.bpm = bpm; song.beatOffset = r.beatOffset; song.bpmSource = "drums" }
                    }
                    if let cur = song {
                        try? FileManager.default.removeItem(at: Paths.click(cur.id))
                        ScoreGrid.clear(cur.id)  // new stems, new written parts
                        loadTracks(cur, at: 0)
                    }
                    alert = "Split into 6 stems in \(Separator.eta(r.seconds))." + ((song?.lyrics ?? "").isEmpty ? " YourBeat is now writing the lyrics from the vocals." : "")
                    autoLyrics = true
                    findChords()
                }
            } catch {
                SplitLog.add("Stopped with an error: \(error.localizedDescription)")
                await MainActor.run {
                    UserDefaults.standard.removeObject(forKey: "splitInProgress")
                    PlayerEngine.splitKeepsScreenOn = false
                    splitting = false
                    alert = error is CancellationError ? "Split cancelled." : "Split failed: \(error.localizedDescription)"
                }
            }
        }
    }

    // MARK: - mixer

    private func mixer(_ s: Song) -> some View {
        Card(title: "Mixer") {
            HStack(alignment: .top, spacing: 6) {
                ForEach(Stem.displayOrder) { stem in
                    let i = stem.rawValue
                    let off = s.state.gains[i] == 0
                    VStack(spacing: 6) {
                        toggle("S", on: s.state.solo[i], color: .yellow) { setMix { $0.solo[i].toggle() } }
                        Text("\(Int(s.state.vol[i] * 100))").font(.caption2.monospacedDigit()).foregroundStyle(.secondary)
                        VerticalFader(value: Binding(get: { Double(s.state.vol[i]) }, set: { v in setMix { $0.vol[i] = Float(v) } }),
                                      color: Color(hex: stem.colorHex), dimmed: off)
                            .frame(height: 190)
                        Text(stem.name).font(.caption.bold()).lineLimit(1).minimumScaleFactor(0.7).opacity(off ? 0.45 : 1)
                        toggle("M", on: s.state.mute[i], color: .red) { setMix { $0.mute[i].toggle() } }
                    }
                    .frame(maxWidth: .infinity)
                }
            }
            Text("S plays only the soloed parts. M mutes a part. Double-tap a fader to reset it to 100.")
                .font(.caption).foregroundStyle(.secondary)
            HStack {
                Menu {
                    ForEach(Stem.displayOrder) { stem in
                        Button("Mute \(stem.name.lowercased())") { setMix { st in st.solo = Array(repeating: false, count: 6); st.mute = Array(repeating: false, count: 6); st.mute[stem.rawValue] = true } }
                    }
                } label: { Label("Play along", systemImage: "music.mic") }
                Menu {
                    ForEach(Stem.displayOrder) { stem in
                        Button("Only \(stem.name.lowercased())") { setMix { st in st.mute = Array(repeating: false, count: 6); st.solo = Array(repeating: false, count: 6); st.solo[stem.rawValue] = true } }
                    }
                } label: { Label("Isolate", systemImage: "ear") }
                Spacer()
                Button("Reset") { setMix { $0.vol = Array(repeating: 1, count: 6); $0.mute = Array(repeating: false, count: 6); $0.solo = Array(repeating: false, count: 6) } }
            }
            .buttonStyle(.bordered)
        }
    }

    private func toggle(_ t: String, on: Bool, color: Color, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(t).font(.subheadline.bold()).frame(maxWidth: 48).frame(height: 34)
                .background(RoundedRectangle(cornerRadius: 8).fill(on ? color : Color.gray.opacity(0.22)))
                .foregroundStyle(on ? .black : .primary)
        }.buttonStyle(.plain)
    }

    private func setMix(_ change: (inout MixState) -> Void) {
        guard !deleted, var s = song else { return }
        change(&s.state)
        player.setGains(s.state.gains)  // the sound first: saving takes long enough to notice
        song = s
        saveSoon?.cancel()
        saveSoon = Task {
            try? await Task.sleep(nanoseconds: 500_000_000)
            if !Task.isCancelled, !deleted, let s = song { library.save(s) }
        }
    }

    // MARK: - speed & key

    private func speedKey(_ s: Song) -> some View {
        Card(title: "Speed and key") {
            HStack {
                Text("Speed").frame(width: 50, alignment: .leading)
                stepButton("minus") { setTempo(s.state.tempo - 0.05) }
                Slider(value: Binding(get: { s.state.tempo }, set: { setTempo(($0 * 20).rounded() / 20) }), in: 0.25...1.5)
                stepButton("plus") { setTempo(s.state.tempo + 0.05) }
                Text("\(Int((s.state.tempo * 100).rounded()))%").monospacedDigit().frame(width: 48, alignment: .trailing)
            }
            HStack {
                Text("Key").frame(width: 50, alignment: .leading)
                stepButton("minus") { setSemis(s.state.semis - 1) }
                Slider(value: Binding(get: { Double(s.state.semis) }, set: { setSemis(Int($0.rounded())) }), in: -12...12, step: 1)
                stepButton("plus") { setSemis(s.state.semis + 1) }
                Text((s.state.semis > 0 ? "+" : "") + "\(s.state.semis)").monospacedDigit().frame(width: 48, alignment: .trailing)
            }
            Text("Speed keeps the pitch. Key shifts in semitones, for example −1 for half-step-down tuning.")
                .font(.footnote).foregroundStyle(.secondary)
            Button("Reset speed and key") { setTempo(1); setSemis(0) }.buttonStyle(.bordered)
        }
    }

    private func stepButton(_ icon: String, action: @escaping () -> Void) -> some View {
        Button(action: action) { Image(systemName: icon).frame(width: 30, height: 30) }.buttonStyle(.bordered)
    }

    private func setTempo(_ t: Double) {
        let v = min(1.5, max(0.25, (t * 100).rounded() / 100))
        update { $0.state.tempo = v }
        player.setTempo(v)
    }

    private func setSemis(_ v: Int) {
        let x = min(12, max(-12, v))
        update { $0.state.semis = x }
        player.setSemitones(x)
    }

    // MARK: - loop & markers

    private func loopMarkers(_ s: Song) -> some View {
        Card(title: "Loop and markers") {
            HStack {
                Button("Set A") { let f = player.currentFrame; update { $0.state.loopA = f; if let b = $0.state.loopB, b <= f { $0.state.loopB = nil } }; syncLoop() }
                Button("Set B") {
                    let f = player.currentFrame
                    guard let a = s.state.loopA, f > a else { alert = "Set A first, then B later in the song."; return }
                    update { $0.state.loopB = f; $0.state.loopOn = true }; syncLoop()
                }
                Button(s.state.loopOn ? "Loop on" : "Loop off") {
                    guard s.state.loopA != nil, s.state.loopB != nil else { alert = "Set A and B first."; return }
                    update { $0.state.loopOn.toggle() }; syncLoop()
                }
                .tint(s.state.loopOn ? Color.accentOrange : nil)
                Button("Clear") { update { $0.state.loopA = nil; $0.state.loopB = nil; $0.state.loopOn = false }; syncLoop() }
            }
            .buttonStyle(.bordered)
            Button { markerName = "Marker \(s.markers.count + 1)"; askMarker = true } label: { Label("Marker here", systemImage: "plus") }
                .buttonStyle(.bordered)
            ForEach(Array(s.markers.enumerated()), id: \.element.id) { k, m in
                HStack {
                    Text(formatTime(Double(m.frame) / kSampleRate)).font(.caption.monospacedDigit()).foregroundStyle(.secondary).frame(width: 44, alignment: .leading)
                    Text(m.label).lineLimit(1)
                    Spacer()
                    Button("Go") { player.seek(to: m.frame) }
                    Button("Loop") {
                        let end = k + 1 < s.markers.count ? s.markers[k + 1].frame : s.length
                        update { $0.state.loopA = m.frame; $0.state.loopB = end; $0.state.loopOn = true }
                        syncLoop(); player.seek(to: m.frame)
                    }
                    Button(role: .destructive) { update { song in song.markers.removeAll { mk in mk.id == m.id } } } label: { Image(systemName: "xmark") }
                }
                .buttonStyle(.borderless)
                Divider()
            }
        }
    }

    private func syncLoop() {
        guard let s = song else { return }
        player.setLoop(loopRange(s))
        if let r = loopRange(s) {
            let f = player.currentFrame
            if f < r.0 || f > r.1 { player.seek(to: r.0) }
        }
    }

    private func addMarker() {
        let f = player.currentFrame
        let label = markerName.isEmpty ? "Marker" : markerName
        update { song in song.markers.append(Marker(frame: f, label: label)); song.markers.sort { x, y in x.frame < y.frame } }
    }

    // MARK: - metronome

    private func metronome(_ s: Song) -> some View {
        Card(title: "Metronome and count-in") {
            HStack {
                Button(s.state.metroOn ? "Click on" : "Click off") {
                    guard s.bpm != nil else { alert = "Set the tempo first: type it or tap along."; return }
                    update { $0.state.metroOn.toggle() }
                    if let st = song?.state { player.setClickVolume(st.metroOn ? st.metroVol : 0) }
                }
                .tint(s.state.metroOn ? Color.accentOrange : nil)
                TextField("BPM", value: Binding(get: { s.bpm }, set: { v in
                    update { song in song.bpm = v.flatMap { x in (30...300).contains(x) ? x : nil }; song.bpmSource = "you" }; rebuildClick()
                }), format: .number.precision(.fractionLength(0...1)))
                .keyboardType(.decimalPad).textFieldStyle(.roundedBorder).frame(width: 80)
                Text("BPM").foregroundStyle(.secondary)
                Button("Tap") { tap() }
            }
            .buttonStyle(.bordered)
            HStack {
                Button("Beat 1 is now") {
                    guard s.bpm != nil else { alert = "Set the tempo first."; return }
                    let f = player.currentFrame
                    update { $0.beatOffset = f }; rebuildClick()
                }
                Picker("Beats per bar", selection: Binding(get: { s.beatsPerBar }, set: { v in update { $0.beatsPerBar = v }; rebuildClick() })) {
                    ForEach([2, 3, 4, 5, 6, 7, 12], id: \.self) { Text("\($0) / bar").tag($0) }
                }
                Picker("Count-in", selection: Binding(get: { s.state.countIn }, set: { v in update { $0.state.countIn = v } })) {
                    Text("No count-in").tag(0); Text("Count-in 2").tag(2); Text("Count-in 4").tag(4); Text("Count-in 8").tag(8)
                }
            }
            .buttonStyle(.bordered)
            HStack {
                Text("Click volume").font(.subheadline)
                Slider(value: Binding(get: { Double(s.state.metroVol) }, set: { v in
                    update { $0.state.metroVol = Float(v) }
                    if let st = song?.state { player.setClickVolume(st.metroOn ? st.metroVol : 0) }
                }), in: 0...1)
            }
            HStack {
                Button { detectTempo() } label: { Label("Detect tempo", systemImage: "waveform.badge.magnifyingglass") }
                    .buttonStyle(.bordered).disabled(detecting)
                if detecting { ProgressView() }
                Spacer()
                if let bpm = s.bpm {
                    // detection can land on double or half the felt tempo; one tap fixes it
                    Button("½×") { scaleTempo(bpm / 2) }.buttonStyle(.bordered).disabled(bpm / 2 < 30)
                        .accessibilityLabel("Half the tempo")
                    Button("2×") { scaleTempo(bpm * 2) }.buttonStyle(.bordered).disabled(bpm * 2 > 300)
                        .accessibilityLabel("Double the tempo")
                }
            }
            Text(tempoNote(s) + "If the click feels twice as fast (or slow) as the song, tap ½× (or 2×). Tap along to set the tempo, and press “Beat 1 is now” on a downbeat while playing to line up the click.")
                .font(.footnote).foregroundStyle(.secondary)
        }
    }

    private func findChords() {
        guard let s = song, s.separated, !findingChords else { return }
        findingChords = true
        let id = s.id, len = s.length, bpm = s.bpm, off = s.beatOffset
        Task {
            let r = await Task.detached(priority: .userInitiated) { try? ChordDetector.detect(songId: id, length: len, bpm: bpm, beatOffset: off) }.value
            findingChords = false
            if let r { update { $0.chords = r } } else { alert = "Couldn't find the chords in this song." }
        }
    }

    private func tempoNote(_ s: Song) -> String {
        guard s.bpm != nil else { return "" }
        switch s.bpmSource {
        case "drums": return "Tempo detected from the drums. "
        case "mix": return "Tempo detected from the song. Splitting refines it using the drums. "
        case "you": return "Tempo set by you. "
        default: return "Tempo detected automatically. "
        }
    }

    private func detectTempo() {
        guard let s = song else { return }
        detecting = true
        let url = s.separated ? Paths.stem(s.id, Stem.drums.rawValue) : Paths.original(s.id)
        let source = s.separated ? "drums" : "mix"
        Task {
            let t = await Task.detached(priority: .userInitiated) { TempoDetector.estimate(url) }.value
            detecting = false
            guard let t else { alert = "Couldn't find a steady beat in this song. Tap along to set the tempo."; return }
            update { $0.bpm = t.bpm; $0.beatOffset = t.offset; $0.bpmSource = source }
            rebuildClick()
        }
    }

    /// Halves or doubles the tempo, keeping the beat grid on the same downbeat.
    private func scaleTempo(_ bpm: Double) {
        update { $0.bpm = (bpm * 100).rounded() / 100; $0.bpmSource = "you" }
        rebuildClick()
    }

    private func tap() {
        let now = Date()
        taps = taps.filter { now.timeIntervalSince($0) < 3 } + [now]
        guard taps.count >= 3, let first = taps.first, let s = song else { return }
        let iv = now.timeIntervalSince(first) / Double(taps.count - 1)
        let bpm = (60 / iv / (player.isPlaying ? s.state.tempo : 1) * 10).rounded() / 10
        update { $0.bpm = bpm; $0.bpmSource = "you" }
        rebuildClick()
    }

    // MARK: - saved mixes

    private func mixes(_ s: Song) -> some View {
        Card(title: "Saved mixes") {
            HStack {
                TextField("Name, e.g. Drums out, 80%", text: $mixName).textFieldStyle(.roundedBorder)
                Button("Save") {
                    let st = s.state
                    let name = mixName.isEmpty ? "Mix \(s.mixes.count + 1)" : mixName
                    var m = SavedMix(name: name, vol: st.vol, mute: st.mute, solo: st.solo, tempo: st.tempo, semis: st.semis)
                    m.loopA = st.loopA; m.loopB = st.loopB; m.loopOn = st.loopOn; m.metroOn = st.metroOn; m.countIn = st.countIn
                    update { $0.mixes.append(m) }
                    mixName = ""
                }.buttonStyle(.bordered)
            }
            Text("Your faders, speed, key and loop are kept automatically, so the song opens as you left it. Save a mix to switch back to it with one tap. It also remembers the A-B loop, click and count-in.")
                .font(.footnote).foregroundStyle(.secondary)
            ForEach(s.mixes) { m in
                HStack {
                    Button {
                        setMix { st in
                            st.vol = m.vol; st.mute = m.mute; st.solo = m.solo
                            if let a = m.loopA { st.loopA = a; st.loopB = m.loopB; st.loopOn = m.loopOn ?? false }
                            if let c = m.countIn { st.countIn = c }
                            if let on = m.metroOn, song?.bpm != nil { st.metroOn = on }
                        }
                        setTempo(m.tempo); setSemis(m.semis)
                        if let s = song { applyAll(s) }
                    } label: {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(m.name).font(.subheadline.bold()).lineLimit(1)
                            Text(m.summary(bpm: s.bpm)).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .buttonStyle(.plain)
                    Button(role: .destructive) { update { song in song.mixes.removeAll { x in x.id == m.id } } } label: { Image(systemName: "xmark") }
                }
                .buttonStyle(.borderless)
                Divider()
            }
        }
    }

    // MARK: - song actions

    private func songActions(_ s: Song) -> some View {
        Card(title: "Song") {
            OtherAudioPicker()
            HStack {
                Button("Rename") { newName = s.name; renaming = true }
                if s.separated && !isLocked(s) {
                    Button("Export stem pack") {
                        Task.detached {
                            do {
                                let u = try StemPack.exportPack(song: s)
                                await MainActor.run { shareURL = u }
                            } catch { await MainActor.run { alert = error.localizedDescription } }
                        }
                    }
                    Button("Split again") { startSplit(s) }
                }
            }
            .buttonStyle(.bordered)
            Button(role: .destructive) { confirmDelete = true } label: {
                Label("Delete song", systemImage: "trash").frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered)
            .confirmationDialog("Delete \"\(s.name)\"?", isPresented: $confirmDelete, titleVisibility: .visible) {
                Button("Delete song", role: .destructive) {
                    player.pause()
                    deleted = true
                    library.delete(s)
                    dismiss()
                }
            } message: { Text("This removes the song, its stems, lyrics, chords and scores from this iPhone.") }
        }
    }
}

struct ShareItem: Identifiable { let url: URL; var id: String { url.path } }

struct Waveform: View {
    let song: Song
    let frame: Int64
    var onSeek: (Int64) -> Void

    var body: some View {
        GeometryReader { g in
            Canvas { ctx, size in
                let w = size.width, h = size.height
                let X: (Int64) -> CGFloat = { CGFloat(Double($0) / Double(max(song.length, 1))) * w }
                if let a = song.state.loopA {
                    let b = song.state.loopB.map(X) ?? X(a) + 2
                    ctx.fill(Path(CGRect(x: X(a), y: 0, width: max(2, b - X(a)), height: h)),
                             with: .color(song.state.loopOn ? Color.accentOrange.opacity(0.22) : Color.white.opacity(0.08)))
                }
                let px = X(frame)
                let n = max(song.peaks.count, 1)
                for (i, p) in song.peaks.enumerated() {
                    let x = CGFloat(i) / CGFloat(n) * w
                    let bh = max(1, CGFloat(p) * (h - 10))
                    ctx.fill(Path(CGRect(x: x, y: (h - bh) / 2, width: max(1, w / CGFloat(n) - 0.5), height: bh)),
                             with: .color(x < px ? Color.accentOrange : Color.idleBar))
                }
                for m in song.markers { ctx.fill(Path(CGRect(x: X(m.frame), y: 0, width: 2, height: 12)), with: .color(Color(hex: 0xffd27a))) }
                ctx.fill(Path(CGRect(x: px - 1, y: 0, width: 2, height: h)), with: .color(.white))
            }
            .background(RoundedRectangle(cornerRadius: 10).fill(Color.well))
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0).onChanged { v in
                let x = min(max(0, v.location.x / g.size.width), 1)
                onSeek(Int64(Double(x) * Double(song.length)))
            })
        }
    }
}
