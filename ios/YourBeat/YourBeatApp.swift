import SwiftUI
import UniformTypeIdentifiers
import MediaPlayer

@main
struct YourBeatApp: App {
    @StateObject private var library = Library()
    @AppStorage("theme") private var theme = "dark"
    @Environment(\.scenePhase) private var phase
    var body: some Scene {
        WindowGroup {
            LibraryView()
                .environmentObject(library)
                .preferredColorScheme(theme == "light" ? .light : theme == "system" ? nil : .dark)
                .tint(Color(hex: 0xff7a45))
                .onAppear { PlayerEngine.activateSession(); Premium.shared.start() }
                .onChange(of: phase) { _, now in if now == .active { Task { await Premium.shared.refresh() } } }   // it may have ended meanwhile
        }
    }
}

extension Color {
    init(hex: UInt32) {
        self.init(red: Double(hex >> 16 & 0xff) / 255, green: Double(hex >> 8 & 0xff) / 255, blue: Double(hex & 0xff) / 255)
    }
    /// A colour that follows the light or dark theme.
    init(dark: UInt32, light: UInt32) {
        self.init(UIColor { t in
            let h = t.userInterfaceStyle == .light ? light : dark
            return UIColor(red: CGFloat(h >> 16 & 0xff) / 255, green: CGFloat(h >> 8 & 0xff) / 255, blue: CGFloat(h & 0xff) / 255, alpha: 1)
        })
    }
    // colours from the Split logo
    static let stage = Color(dark: 0x12151a, light: 0xf3f5f8)       // screen background
    static let stageTop = Color(dark: 0x1c2229, light: 0xffffff)    // top of the background glow
    static let panel = Color(dark: 0x1e252e, light: 0xffffff)
    static let panelEdge = Color(dark: 0x313b48, light: 0xdde2e9)
    static let well = Color(dark: 0x2a323c, light: 0xe8ebef)       // waveform and fader backgrounds
    static let idleBar = Color(dark: 0x4a5562, light: 0xb3bcc7)
    static let muted = Color(hex: 0x7d8896)
    static let accentOrange = Color(hex: 0xff7a45)
}

extension UTType {
    static let yourbeatPack = UTType(filenameExtension: "yourbeat") ?? .data
}

struct Card<Content: View>: View {
    var title: String
    /// Give this to make the card fold away: tapping its title shows or hides the content.
    var open: Binding<Bool>? = nil
    @ViewBuilder var content: Content

    /// Each card gets an icon and one of the logo's stem colours.
    private static var style: [String: (String, UInt32)] {[
        "Mixer": ("slider.vertical.3", 0xff9f43), "Game mode": ("gamecontroller.fill", 0x1dd1a1),
        "Lyrics": ("text.quote", 0xff6b9a), "Chords": ("pianokeys", 0xa29bfe),
        "Speed and key": ("gauge.with.needle", 0x54a0ff), "Loop and markers": ("repeat", 0xfeca57),
        "Metronome and count-in": ("metronome", 0xfeca57), "Saved mixes": ("square.stack.3d.up.fill", 0xff9f43),
        "Song": ("music.note", 0x7d8896), "Split into stems": ("wand.and.stars", 0xff7a45),
    ]}

    var body: some View {
        let st = Card.style[title] ?? ("circle.fill", 0x7d8896)
        VStack(alignment: .leading, spacing: 12) {
            if let open {
                Button { withAnimation(.easeInOut(duration: 0.2)) { open.wrappedValue.toggle() } } label: {
                    HStack {
                        header(st)
                        Spacer()
                        Image(systemName: "chevron.down").font(.footnote.weight(.bold)).foregroundStyle(.secondary)
                            .rotationEffect(.degrees(open.wrappedValue ? 180 : 0))
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityValue(open.wrappedValue ? "Expanded" : "Collapsed")
            } else {
                header(st)
            }
            if open?.wrappedValue ?? true { content }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 18).fill(Color.panel))
        .overlay(RoundedRectangle(cornerRadius: 18).strokeBorder(Color.panelEdge, lineWidth: 1))
    }

    private func header(_ st: (String, UInt32)) -> some View {
        HStack(spacing: 8) {
            Image(systemName: st.0).font(.caption.weight(.bold)).foregroundStyle(Color(hex: st.1))
                .frame(width: 24, height: 24)
                .background(RoundedRectangle(cornerRadius: 7).fill(Color(hex: st.1).opacity(0.16)))
            Text(title).font(.subheadline.weight(.bold))
        }
    }
}

/// The screen background: the logo's dark stage with a soft glow at the top.
struct StageBackground: View {
    var body: some View {
        RadialGradient(colors: [Color.stageTop, Color.stage], center: UnitPoint(x: 0.5, y: 0.0), startRadius: 0, endRadius: 520)
            .ignoresSafeArea()
    }
}

/// The YourBeat logo: a speaker outline in the accent orange, with the six stem lines
/// running flat through its back and bending once to follow the cone. Same geometry as
/// design/logo/icon-speaker.svg (drawn in a 604 x 680 box).
struct LogoMark: View {
    var lineWidth: CGFloat = 3
    private static let colors: [UInt32] = [0xff6b9a, 0x54a0ff, 0xfeca57, 0xa29bfe, 0xff9f43, 0x1dd1a1]
    var body: some View {
        Canvas { ctx, size in
            let s = min(size.width / 604, size.height / 680)
            let ox = (size.width - 604 * s) / 2, oy = (size.height - 680 * s) / 2
            func pt(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: ox + x * s, y: oy + y * s) }
            // outline: back 0, cone starts at 174, mouth at 604; magnet half-height 140, mouth 340 (centre y 340)
            var o = Path()
            o.move(to: pt(604, 0)); o.addLine(to: pt(174, 200)); o.addLine(to: pt(0, 200))
            o.addLine(to: pt(0, 480)); o.addLine(to: pt(174, 480)); o.addLine(to: pt(604, 680)); o.closeSubpath()
            let ow = max(30 * s, 1.2)
            ctx.stroke(o, with: .color(Color.accentOrange), style: StrokeStyle(lineWidth: ow, lineCap: .round, lineJoin: .round))
            let iw = max(28 * s, 1.1)
            for (i, c) in LogoMark.colors.enumerated() {
                let k = CGFloat(i) - 2.5
                var p = Path()
                p.move(to: pt(62, 340 + 38 * k)); p.addLine(to: pt(174, 340 + 38 * k)); p.addLine(to: pt(542, 340 + 96 * k))
                ctx.stroke(p, with: .color(Color(hex: c)), style: StrokeStyle(lineWidth: iw, lineCap: .round, lineJoin: .round))
            }
        }
        .padding(lineWidth / 2)
    }
}

struct Wordmark: View {
    var size: CGFloat = 22
    var body: some View {
        HStack(spacing: 8) {
            LogoMark(lineWidth: max(2, size / 9)).frame(width: size * 1.1, height: size * 1.2)
            (Text("Your").foregroundStyle(Color.primary) + Text("Beat").foregroundStyle(Color.accentOrange))
                .font(.system(size: size, weight: .heavy, design: .rounded))
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("YourBeat")
    }
}

/// Six small bars in the stem colours: a split song at a glance.
struct StemStrip: View {
    var body: some View {
        HStack(alignment: .bottom, spacing: 2) {
            ForEach(Array(Stem.displayOrder.enumerated()), id: \.offset) { i, s in
                Capsule().fill(Color(hex: s.colorHex)).frame(width: 4, height: CGFloat(8 + (i * 5) % 11))
            }
        }
        .frame(height: 18)
        .accessibilityLabel("Split into 6 stems")
    }
}

struct LibraryView: View {
    @EnvironmentObject var library: Library
    @State private var path: [String] = []
    @State private var showScores = false
    @State private var showSettings = false
    @State private var showImporter = false
    @State private var importingPack = false
    @State private var showMusic = false
    @State private var showRecord = false
    @State private var busy: String? = nil
    @State private var error: String? = nil
    @State private var search = ""
    @State private var editMode: EditMode = .inactive
    @State private var selected = Set<String>()
    @State private var confirmBulkDelete = false
    @State private var pendingDelete: Song?
    @AppStorage("librarySort") private var sort = LibrarySort.added.rawValue
    @State private var filter = LibraryFilter.all
    @State private var editing: Song? = nil
    @State private var newFolderFor: String? = nil
    @State private var newFolderName = ""

    private var visibleSongs: [Song] {
        var list = library.songs
        switch filter {
        case .all: break
        case .favorites: list = list.filter { $0.isFavorite }
        case .split: list = list.filter { $0.separated }
        case .notSplit: list = list.filter { !$0.separated }
        case .folder(let f): list = list.filter { $0.folder == f }
        }
        let q = search.trimmingCharacters(in: .whitespaces)
        if !q.isEmpty {
            list = list.filter { s in
                [s.name, s.artist ?? "", s.folder ?? ""].contains { $0.localizedCaseInsensitiveContains(q) }
            }
        }
        let byName: (String, String) -> Bool = { $0.localizedStandardCompare($1) == .orderedAscending }
        switch LibrarySort(rawValue: sort) ?? .added {
        case .added: list.sort { $0.createdAt > $1.createdAt }
        case .opened: list.sort { ($0.lastOpened ?? $0.createdAt) > ($1.lastOpened ?? $1.createdAt) }
        case .name: list.sort { byName($0.name, $1.name) }
        case .artist: list.sort { ($0.artist ?? "~") == ($1.artist ?? "~") ? byName($0.name, $1.name) : byName($0.artist ?? "~", $1.artist ?? "~") }
        case .bpm: list.sort { ($0.bpm ?? 999) < ($1.bpm ?? 999) }
        }
        return list
    }

    /// Selection only while editing: a List with a selection turns taps into selection instead of opening the song.
    private var listSelection: Binding<Set<String>>? { editMode.isEditing ? $selected : nil }

    private var songList: some View {
        // Selection only while editing: a List with a selection turns taps into selection instead of opening the song.
        List(selection: listSelection) {
            Section {
                LibraryHeader(songs: library.songs, onScores: { showScores = true }, onSettings: { showSettings = true })
                    .listRowInsets(EdgeInsets(top: 4, leading: 0, bottom: 8, trailing: 0))
                    .listRowBackground(Color.clear)
            }
            if library.songs.isEmpty {
                Section {
                    Text("No songs yet. Tap + to import a song you own, pick one from your Music library, or record one playing out loud.")
                        .foregroundStyle(.secondary)
                        .listRowBackground(Color.panel)
                }
            }
            if !library.songs.isEmpty {
                Section {
                    LibraryFilterBar(filter: $filter, sort: $sort, folders: library.folders)
                        .listRowInsets(EdgeInsets(top: 6, leading: 0, bottom: 6, trailing: 0))
                        .listRowBackground(Color.clear)
                }
            }
            Section {
                ForEach(visibleSongs) { s in
                    row(s)
                }
                .onDelete { idx in pendingDelete = idx.first.map { visibleSongs[$0] } }  // asks first
            } header: {
                if !library.songs.isEmpty { SectionTitle(text: "Your songs", icon: "music.note.list", color: 0xff7a45) }
            } footer: {
                if !library.songs.isEmpty && visibleSongs.isEmpty {
                    Text(search.isEmpty ? "No songs here yet." : "No songs match \"\(search)\".")
                } else if !library.songs.isEmpty {
                    Text("Swipe left to delete, or tap Select to remove several. Swipe right to favorite. Touch and hold a song to move it to a folder or edit its artist.")
                }
            }
            Section {
                Label("Apple Music streaming songs are copy-protected and can't be used. Songs bought on the iTunes Store, and files you own, work.", systemImage: "info.circle")
                    .font(.footnote).foregroundStyle(.secondary)
                    .listRowBackground(Color.panel)
                Label("Listen and record captures a song playing on another device through the mic.", systemImage: "mic")
                    .font(.footnote).foregroundStyle(.secondary)
                    .listRowBackground(Color.panel)
            } header: { SectionTitle(text: "Getting songs in", icon: "square.and.arrow.down", color: 0x54a0ff) } footer: {
                Text(AppVersion.text)
                    .font(.footnote.monospacedDigit())
                    .frame(maxWidth: .infinity)
                    .padding(.top, 24)
            }
        }
    }

    private func row(_ s: Song) -> some View {
                    NavigationLink(value: s.id) { SongRow(song: s) }
                        .tag(s.id)
                        .listRowBackground(Color.panel)
                        .listRowSeparatorTint(Color.panelEdge)
                        .swipeActions(edge: .leading) {
                            Button { library.edit(s.id) { $0.favorite = !$0.isFavorite } } label: {
                                Image(systemName: s.isFavorite ? "star.slash" : "star.fill")
                            }.tint(.yellow)
                        }
                        .contextMenu {
                            Button { library.edit(s.id) { $0.favorite = !$0.isFavorite } } label: {
                                Label(s.isFavorite ? "Remove from favorites" : "Add to favorites", systemImage: "star")
                            }
                            Menu {
                                ForEach(library.folders, id: \.self) { f in
                                    Button(f) { library.edit(s.id) { $0.folder = f } }
                                }
                                Button { newFolderFor = s.id; newFolderName = "" } label: { Label("New folder…", systemImage: "folder.badge.plus") }
                                if s.folder != nil { Button("Remove from folder") { library.edit(s.id) { $0.folder = nil } } }
                            } label: { Label("Move to folder", systemImage: "folder") }
                            Button { editing = s } label: { Label("Edit name and artist", systemImage: "pencil") }
                            Button(role: .destructive) { pendingDelete = s } label: { Label("Delete", systemImage: "trash") }
                        }
    }

    var body: some View {
        NavigationStack(path: $path) {
            songList
            .navigationTitle("YourBeat")
            .environment(\.editMode, $editMode)
            .toolbar {
                if editMode.isEditing {
                    ToolbarItemGroup(placement: .bottomBar) {
                        Button(selected.count == visibleSongs.count ? "Select none" : "Select all") {
                            selected = selected.count == visibleSongs.count ? [] : Set(visibleSongs.map(\.id))
                        }
                        Spacer()
                        Button(role: .destructive) { confirmBulkDelete = true } label: {
                            Text(selected.isEmpty ? "Delete" : "Delete \(selected.count)")
                        }
                        .disabled(selected.isEmpty)
                    }
                }
            }
            .confirmationDialog("Delete \(selected.count) song\(selected.count == 1 ? "" : "s")?", isPresented: $confirmBulkDelete, titleVisibility: .visible) {
                Button("Delete", role: .destructive) {
                    for id in selected { if let s = library.song(id) { library.delete(s) } }
                    selected = []
                    editMode = .inactive
                }
            } message: { Text("This removes them, with their stems, lyrics, chords and scores, from this iPhone.") }
            .confirmationDialog("Delete \"\(pendingDelete?.name ?? "")\"?", isPresented: Binding(get: { pendingDelete != nil }, set: { if !$0 { pendingDelete = nil } }), titleVisibility: .visible) {
                Button("Delete song", role: .destructive) { if let s = pendingDelete { library.delete(s) }; pendingDelete = nil }
                Button("Cancel", role: .cancel) { pendingDelete = nil }
            } message: { Text("This removes the song, its stems, lyrics, chords and scores from this iPhone.") }
            .navigationBarTitleDisplayMode(.inline)
            .scrollContentBackground(.hidden)
            .background(StageBackground())
            .searchable(text: $search, prompt: "Search songs, artists, folders")
            .sheet(item: $editing) { s in
                SongDetailsSheet(song: s) { name, artist in
                    library.edit(s.id) { $0.name = name; $0.artist = artist.isEmpty ? nil : artist }
                    editing = nil
                }
            }
            .alert("New folder", isPresented: Binding(get: { newFolderFor != nil }, set: { if !$0 { newFolderFor = nil } })) {
                TextField("Folder name, such as Setlist or Learning", text: $newFolderName)
                Button("Create") {
                    let n = newFolderName.trimmingCharacters(in: .whitespaces)
                    if let id = newFolderFor, !n.isEmpty { library.edit(id) { $0.folder = n } }
                    newFolderFor = nil
                }
                Button("Cancel", role: .cancel) { newFolderFor = nil }
            }
            .onAppear {
                checkInterruptedSplit()
                DemoSeed.seed(library)
                BundledDemos.seed(library)
                if DemoSeed.openFirst, path.isEmpty, let first = library.songs.first(where: { $0.separated }) { path.append(first.id) }
            }
            .navigationDestination(for: String.self) { id in SongView(songId: id) }
            .navigationDestination(isPresented: $showScores) { ScoresView() }
            .navigationDestination(isPresented: $showSettings) { SettingsView() }
            .toolbar {
                ToolbarItem(placement: .principal) { Text("") }   // the header below shows the full name and logo
                ToolbarItemGroup(placement: .topBarLeading) {
                    NavigationLink { SettingsView() } label: { Image(systemName: "gearshape") }.accessibilityLabel("Settings")
                    NavigationLink { ScoresView() } label: { Image(systemName: "trophy") }.accessibilityLabel("Scores")
                }
                ToolbarItem(placement: .topBarTrailing) {
                    if !library.songs.isEmpty {
                        Button(editMode.isEditing ? "Done" : "Select") {
                            withAnimation { editMode = editMode.isEditing ? .inactive : .active }
                            selected = []
                        }
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Menu {
                        Button { importingPack = false; showImporter = true } label: { Label("Import from Files", systemImage: "folder") }
                        Button { openMusicPicker() } label: { Label("Import from Music library", systemImage: "music.note") }
                        Button { showRecord = true } label: { Label("Listen and record", systemImage: "mic") }
                        Button { importingPack = true; showImporter = true } label: { Label("Import stem pack", systemImage: "square.stack.3d.up") }
                    } label: { Image(systemName: "plus.circle.fill").font(.title2) }
                }
            }
            .overlay {
                if let busy {
                    VStack(spacing: 12) { ProgressView(); Text(busy) }
                        .padding(24).background(RoundedRectangle(cornerRadius: 16).fill(.ultraThinMaterial))
                }
            }
            // one importer only: SwiftUI ignores all but one .fileImporter per view
            .fileImporter(isPresented: $showImporter,
                          allowedContentTypes: importingPack ? [.yourbeatPack, .data] : [.audio],
                          allowsMultipleSelection: false) { r in
                guard case .success(let urls) = r, let u = urls.first else { return }
                if importingPack || u.pathExtension.lowercased() == "yourbeat" { importPack(u) } else { importFile(u) }
            }
            .sheet(isPresented: $showMusic) {
                MusicPicker { item in
                    showMusic = false
                    if let item { importMusicItem(item) }
                }.ignoresSafeArea()
            }
            .sheet(isPresented: $showRecord) {
                RecordView { url, name in
                    showRecord = false
                    if let url { importURL(url, name: name, scoped: false) }
                }
            }
            .alert("Couldn't import", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {
                Button("OK", role: .cancel) {}
            } message: { Text(error ?? "") }
        }
    }

    /// A split that was still marked as running at launch means iOS stopped the app, almost always for memory.
    private func checkInterruptedSplit() {
        let d = UserDefaults.standard
        guard let file = d.string(forKey: "splitInProgress") else { return }
        d.removeObject(forKey: "splitInProgress")
        if file == ModelSpec.full.file {
            d.set(SplitMode.lite.rawValue, forKey: SplitMode.key)
            error = "The last split was stopped by iOS because it needed more memory than this iPhone allows. YourBeat has switched Split mode back to Low memory, which splits in shorter pieces. Try the split again. The Last split log on the song list shows where it stopped."
        } else {
            error = "The last split was stopped by iOS, probably for memory. Close other apps and try again, or split on a computer and import a stem pack. The Last split log on the song list shows where it stopped."
        }
    }

    private func openMusicPicker() {
        // @Sendable: the callback arrives on a background queue
        MPMediaLibrary.requestAuthorization { @Sendable status in
            DispatchQueue.main.async {
                if status == .authorized { showMusic = true } else { error = "Allow YourBeat to use your Music library in Settings › Privacy & Security › Media & Apple Music." }
            }
        }
    }

    private func importMusicItem(_ item: MPMediaItem) {
        guard let url = item.assetURL, !item.hasProtectedAsset else {
            error = AudioFileError.protected.localizedDescription
            return
        }
        importURL(url, name: item.title ?? "Song", artist: item.artist, scoped: false)
    }

    private func importFile(_ url: URL) {
        importURL(url, name: url.deletingPathExtension().lastPathComponent, scoped: true)
    }

    private func importURL(_ url: URL, name: String, artist: String? = nil, scoped: Bool) {
        let id = UUID().uuidString
        busy = "Importing \(name)…"
        Task {
            let ok = scoped ? url.startAccessingSecurityScopedResource() : false
            defer { if ok { url.stopAccessingSecurityScopedResource() } }
            do {
                try FileManager.default.createDirectory(at: Paths.dir(id), withIntermediateDirectories: true)
                let (len, peaks) = try await AudioImporter.importAudio(from: url, to: Paths.original(id))
                var song = Song(id: id, name: name, createdAt: Date(), length: len, peaks: peaks)
                song.artist = artist
                if case .folder(let f) = filter { song.folder = f }  // new songs go in the folder being viewed
                busy = "Finding the tempo…"
                let t = await Task.detached(priority: .userInitiated) { TempoDetector.estimate(Paths.original(id)) }.value
                if let t { song.bpm = t.bpm; song.beatOffset = t.offset; song.bpmSource = "mix" }
                library.save(song)
                busy = nil
                path.append(id)
            } catch {
                try? FileManager.default.removeItem(at: Paths.dir(id))
                busy = nil
                self.error = error.localizedDescription
            }
        }
    }

    private func importPack(_ url: URL) {
        let id = UUID().uuidString
        busy = "Importing stem pack…"
        Task.detached {
            let ok = url.startAccessingSecurityScopedResource()
            defer { if ok { url.stopAccessingSecurityScopedResource() } }
            do {
                let (h, peaks) = try StemPack.importPack(from: url, into: id)
                await MainActor.run {
                    var s = Song(id: id, name: h.name, createdAt: Date(), length: h.length, peaks: peaks)
                    s.separated = true
                    s.bpm = h.bpm; s.beatOffset = h.beatOffset ?? 0; s.beatsPerBar = h.beatsPerBar ?? 4
                    library.save(s)
                    busy = nil
                    path.append(id)
                }
            } catch {
                try? FileManager.default.removeItem(at: Paths.dir(id))
                await MainActor.run { busy = nil; self.error = error.localizedDescription }
            }
        }
    }
}

struct RecordView: View {
    var onDone: (URL?, String) -> Void
    @StateObject private var rec = MicRecorder()
    @State private var name = ""
    @State private var problem: String? = nil

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 18) {
                Text("Play the song out loud on another device, such as a speaker or your computer, and hold this phone near it. The quality is lower than an imported file, but it's fine for learning parts.")
                    .foregroundStyle(.secondary)
                TextField("Name this recording", text: $name).textFieldStyle(.roundedBorder)
                GeometryReader { g in
                    ZStack(alignment: .leading) {
                        RoundedRectangle(cornerRadius: 6).fill(Color.gray.opacity(0.25))
                        RoundedRectangle(cornerRadius: 6).fill(rec.level > 0.95 ? Color.red : Color.green)
                            .frame(width: g.size.width * CGFloat(min(1, rec.level)))
                    }
                }.frame(height: 16)
                Text(formatTime(rec.elapsed, tenths: true)).font(.title.monospacedDigit())
                if let problem { Text(problem).foregroundStyle(.red) }
                HStack {
                    if rec.isRecording {
                        Button { let u = rec.stop(); onDone(u, name.isEmpty ? "Recording" : name) } label: {
                            Label("Stop and save", systemImage: "stop.fill").frame(maxWidth: .infinity)
                        }.buttonStyle(.borderedProminent).controlSize(.large)
                    } else {
                        Button {
                            Task {
                                guard await rec.requestPermission() else { problem = "Allow microphone access in Settings › YourBeat."; return }
                                do { try rec.start() } catch { problem = error.localizedDescription }
                            }
                        } label: { Label("Start recording", systemImage: "record.circle").frame(maxWidth: .infinity) }
                            .buttonStyle(.borderedProminent).controlSize(.large)
                    }
                }
                Spacer()
            }
            .padding()
            .navigationTitle("Listen and record")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { _ = rec.stop(); onDone(nil, "") } } }
            .onAppear { if name.isEmpty { name = "Recording " + Date().formatted(date: .abbreviated, time: .shortened) } }
        }
    }
}


struct OtherAudioPicker: View {
    @AppStorage("otherAudio") private var otherAudio = PlayerEngine.OtherAudio.silence.rawValue
    @AppStorage("keepScreenOn") private var keepScreenOn = true
    var body: some View {
        Picker("Other apps' sound", selection: $otherAudio) {
            ForEach(PlayerEngine.OtherAudio.allCases) { Text($0.label).tag($0.rawValue) }
        }
        .onChange(of: otherAudio) { _, _ in PlayerEngine.activateSession() }
        Toggle("Keep screen on while playing", isOn: $keepScreenOn)
            .onChange(of: keepScreenOn) { _, _ in PlayerEngine.updateIdleTimer(playing: PlayerEngine.isAnyPlaying) }
    }
}

struct SplitModePicker: View {
    @State private var mode = SplitMode.current
    var body: some View {
        Picker("Split mode", selection: $mode) {
            ForEach(SplitMode.allCases) { Text($0.label).tag($0) }
        }
        .onChange(of: mode) { _, m in UserDefaults.standard.set(m.rawValue, forKey: SplitMode.key) }
        .onAppear { mode = SplitMode.current }
    }
}

enum LibrarySort: String, CaseIterable, Identifiable {
    case added, opened, name, artist, bpm
    var id: String { rawValue }
    var label: String {
        switch self {
        case .added: return "Recently added"
        case .opened: return "Recently opened"
        case .name: return "Name"
        case .artist: return "Artist"
        case .bpm: return "Tempo (BPM)"
        }
    }
}

enum LibraryFilter: Hashable {
    case all, favorites, split, notSplit, folder(String)
    var label: String {
        switch self {
        case .all: return "All"
        case .favorites: return "Favorites"
        case .split: return "Split"
        case .notSplit: return "Not split"
        case .folder(let f): return f
        }
    }
    var icon: String? {
        switch self {
        case .favorites: return "star.fill"
        case .folder: return "folder"
        default: return nil
        }
    }
}

struct LibraryFilterBar: View {
    @Binding var filter: LibraryFilter
    @Binding var sort: String
    let folders: [String]
    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                Menu {
                    Picker("Sort by", selection: $sort) {
                        ForEach(LibrarySort.allCases) { Text($0.label).tag($0.rawValue) }
                    }
                } label: {
                    Label((LibrarySort(rawValue: sort) ?? .added).label, systemImage: "arrow.up.arrow.down")
                        .font(.subheadline.weight(.semibold))
                        .padding(.horizontal, 12).padding(.vertical, 7)
                        .background(Capsule().strokeBorder(Color.panelEdge, lineWidth: 1.5))
                }
                ForEach([LibraryFilter.all, .favorites, .split, .notSplit] + folders.map { .folder($0) }, id: \.self) { f in
                    Button { filter = f } label: {
                        HStack(spacing: 4) {
                            if let i = f.icon { Image(systemName: i).font(.caption2) }
                            Text(f.label).lineLimit(1)
                        }
                        .font(.subheadline.weight(.semibold))
                        .padding(.horizontal, 12).padding(.vertical, 7)
                        .background(Capsule().fill(filter == f ? Color.accentOrange : Color.panel))
                        .overlay(Capsule().strokeBorder(filter == f ? Color.clear : Color.panelEdge, lineWidth: 1))
                        .foregroundStyle(filter == f ? Color.black : Color.primary)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 16)
        }
        .onChange(of: folders) { _, fs in if case .folder(let f) = filter, !fs.contains(f) { filter = .all } }
    }
}

struct SongRow: View {
    let song: Song
    var body: some View {
        HStack(spacing: 12) {
            SongTile(song: song)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 4) {
                    if song.isFavorite { Image(systemName: "star.fill").font(.caption).foregroundStyle(.yellow) }
                    Text(song.name).font(.headline).lineLimit(1)
                }
                Text(([song.artist, formatTime(song.duration), song.bpm.map { "\(Int($0.rounded())) BPM" }, song.folder].compactMap { $0 }).joined(separator: " · "))
                    .font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer()
            if song.separated {
                StemStrip()
            } else {
                Text("not split")
                    .font(.caption2.weight(.semibold))
                    .padding(.horizontal, 8).padding(.vertical, 3)
                    .background(Capsule().fill(Color.gray.opacity(0.2)))
                    .foregroundStyle(.secondary)
            }
        }
    }
}

struct SongDetailsSheet: View {
    let song: Song
    var onSave: (String, String) -> Void
    @State private var name = ""
    @State private var artist = ""
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        NavigationStack {
            Form {
                TextField("Song name", text: $name)
                TextField("Artist", text: $artist)
            }
            .navigationTitle("Edit song")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") { onSave(name.trimmingCharacters(in: .whitespaces), artist.trimmingCharacters(in: .whitespaces)) }
                        .disabled(name.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
            .onAppear { name = song.name; artist = song.artist ?? "" }
        }
        .presentationDetents([.medium])
    }
}

struct SettingsView: View {
    @AppStorage("theme") private var theme = "dark"
    var body: some View {
        Form {
            PremiumSection()
            Section("Appearance") {
                Picker("Theme", selection: $theme) {
                    Text("Dark stage").tag("dark")
                    Text("Light").tag("light")
                    Text("Match iPhone").tag("system")
                }
                .pickerStyle(.inline)
                .labelsHidden()
            }
            Section {
                OtherAudioPicker()
            } header: { Text("While YourBeat plays") } footer: {
                Text("Music keeps playing when the phone locks, and you can pause or skip from the Lock Screen. Notification sounds and calls can't be blocked by an app. Turn on a Focus, such as Do Not Disturb, in Control Center for a quiet practice session.")
            }
            Section {
                SplitModePicker()
                NavigationLink { SplitLogView() } label: { Label("Last split log", systemImage: "doc.text.magnifyingglass") }
            } header: { Text("Splitting") } footer: {
                Text("Low memory splits in shorter pieces and works on current iPhones. Best quality uses longer pieces and takes longer. If iOS stops it for using too much memory, YourBeat goes back to Low memory.")
            }
            LyricsEngineSection()
            Section {
                NavigationLink { StorageView() } label: { Label("Storage", systemImage: "internaldrive") }
            }
            ScorePrivacySection()
            if !BundledDemos.credits.isEmpty {
                Section {
                    ForEach(BundledDemos.credits, id: \.self) { Text($0).font(.footnote) }
                } header: { Text("Demo song credits") } footer: {
                    Text("The demo songs are used under Creative Commons licenses. Thank you to the artists.")
                }
            }
            Section("Open source") {
                NavigationLink("Guitar notes: Basic Pitch by Spotify") { LicenseView(file: "BasicPitch-LICENSE", title: "Basic Pitch") }
            }
            Section { } footer: {
                Text(AppVersion.text).font(.footnote.monospacedDigit()).frame(maxWidth: .infinity)
            }
        }
        .scrollContentBackground(.hidden)
        .background(StageBackground())
        .navigationTitle("Settings")
    }
}

/// The licence text of something YourBeat is built with.
struct LicenseView: View {
    let file: String
    let title: String
    var body: some View {
        ScrollView {
            Text(Bundle.main.url(forResource: file, withExtension: "txt").flatMap { try? String(contentsOf: $0, encoding: .utf8) } ?? "")
                .font(.caption.monospaced()).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading).padding()
        }
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
    }
}

/// Top of the song list: the full logo and name, a summary, and shortcuts.
struct LibraryHeader: View {
    let songs: [Song]
    var onScores: () -> Void = {}
    var onSettings: () -> Void = {}
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Wordmark(size: 34)
            Text(summary).font(.subheadline).foregroundStyle(.secondary)
            HStack(spacing: 10) {
                // Buttons, not NavigationLinks: inside a List row a NavigationLink gets an extra chevron.
                Button(action: onScores) { tile("Scores", "trophy.fill", 0x1dd1a1) }
                Button(action: onSettings) { tile("Settings", "gearshape.fill", 0x54a0ff) }
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 16)
        .padding(.top, 4)
    }
    private var summary: String {
        if songs.isEmpty { return "Split any song into 6 parts and play along." }
        let split = songs.filter(\.separated).count
        return "\(songs.count) song\(songs.count == 1 ? "" : "s") · \(split) split into stems"
    }
    private func tile(_ t: String, _ icon: String, _ c: UInt32) -> some View {
        HStack(spacing: 8) {
            Image(systemName: icon).foregroundStyle(Color(hex: c))
            Text(t).font(.subheadline.weight(.semibold))
            Spacer(minLength: 0)
            Image(systemName: "chevron.right").font(.caption.bold()).foregroundStyle(.tertiary)
        }
        .padding(12)
        .frame(maxWidth: .infinity)
        .background(RoundedRectangle(cornerRadius: 14).fill(Color.panel))
        .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(Color.panelEdge, lineWidth: 1))
    }
}

/// A bold section heading with a coloured icon.
struct SectionTitle: View {
    let text: String
    let icon: String
    let color: UInt32
    var body: some View {
        Label { Text(text).font(.headline).foregroundStyle(Color.primary) } icon: {
            Image(systemName: icon).foregroundStyle(Color(hex: color))
        }
        .textCase(nil)
        .padding(.bottom, 2)
    }
}

/// A small square per song with its first letter, in one of the stem colours (stable per song).
struct SongTile: View {
    let song: Song
    private static let palette: [UInt32] = [0xff6b9a, 0x54a0ff, 0xfeca57, 0xa29bfe, 0xff9f43, 0x1dd1a1]
    var body: some View {
        let n = song.id.unicodeScalars.reduce(0) { $0 &+ Int($1.value) }
        let c = Color(hex: SongTile.palette[n % 6])
        Text(String(song.name.trimmingCharacters(in: .whitespaces).prefix(1)).uppercased())
            .font(.system(size: 20, weight: .heavy, design: .rounded))
            .foregroundStyle(c)
            .frame(width: 44, height: 44)
            .background(RoundedRectangle(cornerRadius: 11).fill(c.opacity(0.18)))
            .overlay(RoundedRectangle(cornerRadius: 11).strokeBorder(c.opacity(0.35), lineWidth: 1))
    }
}
