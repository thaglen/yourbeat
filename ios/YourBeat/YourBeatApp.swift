import SwiftUI
import UniformTypeIdentifiers
import MediaPlayer

@main
struct YourBeatApp: App {
    @StateObject private var library = Library()
    var body: some Scene {
        WindowGroup {
            LibraryView()
                .environmentObject(library)
                .preferredColorScheme(.dark)
                .tint(Color(hex: 0xff7a45))
                .onAppear { PlayerEngine.activateSession() }
        }
    }
}

extension Color {
    init(hex: UInt32) {
        self.init(red: Double(hex >> 16 & 0xff) / 255, green: Double(hex >> 8 & 0xff) / 255, blue: Double(hex & 0xff) / 255)
    }
    static let panel = Color(hex: 0x1a1f25)
    static let accentOrange = Color(hex: 0xff7a45)
}

extension UTType {
    static let yourbeatPack = UTType(filenameExtension: "yourbeat") ?? .data
}

struct Card<Content: View>: View {
    var title: String
    @ViewBuilder var content: Content
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(title.uppercased()).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            content
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 14).fill(Color.panel))
    }
}

struct LibraryView: View {
    @EnvironmentObject var library: Library
    @State private var path: [String] = []
    @State private var showImporter = false
    @State private var importingPack = false
    @State private var showMusic = false
    @State private var showRecord = false
    @State private var busy: String? = nil
    @State private var error: String? = nil

    var body: some View {
        NavigationStack(path: $path) {
            List {
                if library.songs.isEmpty {
                    Section {
                        Text("No songs yet. Tap + to import a song you own, pick one from your Music library, or record one playing out loud.")
                            .foregroundStyle(.secondary)
                    }
                }
                Section {
                    ForEach(library.songs) { s in
                        NavigationLink(value: s.id) {
                            HStack {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(s.name).font(.headline).lineLimit(1)
                                    Text(formatTime(s.duration) + (s.bpm.map { " · \(Int($0.rounded())) BPM" } ?? ""))
                                        .font(.caption).foregroundStyle(.secondary)
                                }
                                Spacer()
                                Text(s.separated ? "6 stems" : "not split")
                                    .font(.caption2.weight(.semibold))
                                    .padding(.horizontal, 8).padding(.vertical, 3)
                                    .background(Capsule().fill(s.separated ? Color.green.opacity(0.18) : Color.gray.opacity(0.2)))
                                    .foregroundStyle(s.separated ? .green : .secondary)
                            }
                        }
                    }
                    .onDelete { idx in idx.map { library.songs[$0] }.forEach(library.delete) }
                }
                Section {
                    OtherAudioPicker()
                } header: { Text("While YourBeat plays") } footer: {
                    Text("Notification sounds and calls can't be blocked by an app. Turn on a Focus, such as Do Not Disturb, in Control Center for a quiet practice session.")
                }
                Section {
                    SplitModePicker()
                    NavigationLink { SplitLogView() } label: { Label("Last split log", systemImage: "doc.text.magnifyingglass") }
                } header: { Text("Splitting") } footer: {
                    Text("Low memory splits in shorter pieces and works on current iPhones. Best quality uses longer pieces and more memory, and iOS may stop it.")
                }
                Section {
                    Label("Apple Music streaming songs are copy-protected and can't be used. Songs bought on the iTunes Store, and files you own, work.", systemImage: "info.circle")
                        .font(.footnote).foregroundStyle(.secondary)
                    Label("Listen and record captures a song playing on another device through the mic.", systemImage: "mic")
                        .font(.footnote).foregroundStyle(.secondary)
                } header: { Text("Getting songs in") } footer: {
                    Text(AppVersion.text)
                        .font(.footnote.monospacedDigit())
                        .frame(maxWidth: .infinity)
                        .padding(.top, 24)
                }
            }
            .navigationTitle("YourBeat")
            .onAppear(perform: checkInterruptedSplit)
            .navigationDestination(for: String.self) { id in SongView(songId: id) }
            .toolbar {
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
        importURL(url, name: item.title ?? "Song", scoped: false)
    }

    private func importFile(_ url: URL) {
        importURL(url, name: url.deletingPathExtension().lastPathComponent, scoped: true)
    }

    private func importURL(_ url: URL, name: String, scoped: Bool) {
        let id = UUID().uuidString
        busy = "Importing \(name)…"
        Task {
            let ok = scoped ? url.startAccessingSecurityScopedResource() : false
            defer { if ok { url.stopAccessingSecurityScopedResource() } }
            do {
                try FileManager.default.createDirectory(at: Paths.dir(id), withIntermediateDirectories: true)
                let (len, peaks) = try await AudioImporter.importAudio(from: url, to: Paths.original(id))
                let song = Song(id: id, name: name, createdAt: Date(), length: len, peaks: peaks)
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
    var body: some View {
        Picker("Other apps' sound", selection: $otherAudio) {
            ForEach(PlayerEngine.OtherAudio.allCases) { Text($0.label).tag($0.rawValue) }
        }
        .onChange(of: otherAudio) { _, _ in PlayerEngine.activateSession() }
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
