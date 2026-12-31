import SwiftUI

/// Settings › Storage: what YourBeat uses on the iPhone, and ways to free space.
enum StorageInfo {
    static func size(_ url: URL) -> Int64 {
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: url.path, isDirectory: &isDir) else { return 0 }
        if !isDir.boolValue { return (try? fm.attributesOfItem(atPath: url.path)[.size] as? Int64) ?? 0 }
        let e = fm.enumerator(at: url, includingPropertiesForKeys: [.fileSizeKey])
        var total: Int64 = 0
        while let u = e?.nextObject() as? URL { total += Int64((try? u.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) }
        return total
    }

    static func hasRawFiles(_ id: String) -> Bool {
        let files = (try? FileManager.default.contentsOfDirectory(atPath: Paths.dir(id).path)) ?? []
        return files.contains { $0.hasSuffix(".caf") }
    }

    /// Re-encodes a song's raw .caf files with the Storage quality setting. Click tracks are rebuilt on open.
    static func compress(_ id: String) throws {
        let d = Paths.dir(id)
        let fm = FileManager.default
        for name in ["original"] + (0..<6).map({ "stem\($0)" }) {
            let caf = d.appendingPathComponent(name + ".caf")
            guard fm.fileExists(atPath: caf.path) else { continue }
            let m4a = d.appendingPathComponent(name + ".m4a")
            let tmp = d.appendingPathComponent(name + ".tmp.m4a")
            try transcode(caf, to: tmp)
            try? fm.removeItem(at: m4a)
            try fm.moveItem(at: tmp, to: m4a)
            try fm.removeItem(at: caf)
        }
        try? fm.removeItem(at: d.appendingPathComponent("click.caf"))
    }

    static func format(_ b: Int64) -> String { ByteCountFormatter.string(fromByteCount: b, countStyle: .file) }
}

struct StorageView: View {
    @EnvironmentObject var library: Library
    @AppStorage("storageQuality") private var quality = StorageQuality.standard.rawValue
    @State private var sizes: [String: Int64] = [:]
    @State private var modelSize: Int64 = 0
    @State private var working: String?
    @State private var confirmModel = false
    @State private var pendingDelete: Song?

    private var songsTotal: Int64 { sizes.values.reduce(0, +) }
    private var rawSongs: [Song] { library.songs.filter { StorageInfo.hasRawFiles($0.id) } }

    var body: some View {
        List {
            Section {
                HStack { Text("Songs"); Spacer(); Text(StorageInfo.format(songsTotal)).foregroundStyle(.secondary) }
                HStack { Text("Separation model"); Spacer(); Text(StorageInfo.format(modelSize)).foregroundStyle(.secondary) }
                HStack { Text("Lyrics models"); Spacer(); Text(StorageInfo.format(LyricsModel.allCases.reduce(0) { $0 + $1.bytesOnDisk })).foregroundStyle(.secondary) }
            } header: { Text("Used on this iPhone") }

            Section {
                Picker("Quality for new songs", selection: $quality) {
                    ForEach(StorageQuality.allCases) { Text($0.label).tag($0.rawValue) }
                }
                .pickerStyle(.inline).labelsHidden()
            } header: { Text("Audio quality") } footer: {
                let q = StorageQuality(rawValue: quality) ?? .standard
                Text("About \(Int(q.mbPerMinute * 4)) MB for a 4-minute split song. Standard sounds the same as the original for practice. Songs added before version 0.6 used about 300 MB each.")
            }

            if let working {
                Section { HStack { ProgressView(); Text(working) } }
            } else {
                Section {
                    if !rawSongs.isEmpty {
                        Button { compressAll() } label: {
                            Label("Compress \(rawSongs.count) older song\(rawSongs.count == 1 ? "" : "s")", systemImage: "arrow.down.right.and.arrow.up.left")
                        }
                    }
                    Button { offloadOld() } label: { Label("Remove stems from songs not opened in 60 days", systemImage: "clock.arrow.circlepath") }
                    if modelSize > 0 {
                        Button(role: .destructive) { confirmModel = true } label: { Label("Remove the separation model", systemImage: "trash") }
                    }
                } header: { Text("Free up space") } footer: {
                    Text("Removing stems keeps the song, its lyrics, chords, markers and mixes. Split it again any time. The separation model downloads again the next time you split.")
                }
            }

            Section("Songs by size") {
                ForEach(library.songs.sorted { (sizes[$0.id] ?? 0) > (sizes[$1.id] ?? 0) }) { s in
                    HStack {
                        VStack(alignment: .leading) {
                            Text(s.name).lineLimit(1)
                            if StorageInfo.hasRawFiles(s.id) { Text("Not compressed yet").font(.caption).foregroundStyle(Color.accentOrange) }
                        }
                        Spacer()
                        Text(StorageInfo.format(sizes[s.id] ?? 0)).font(.subheadline.monospacedDigit()).foregroundStyle(.secondary)
                    }
                    .swipeActions {
                        Button(role: .destructive) { pendingDelete = s } label: { Label("Delete", systemImage: "trash") }
                        if s.separated && !s.isBundledDemo { Button { offload(s) ; measure() } label: { Label("Remove stems", systemImage: "square.stack.3d.down.right") }.tint(.orange) }
                    }
                }
            }
        }
        .scrollContentBackground(.hidden)
        .background(StageBackground())
        .navigationTitle("Storage")
        .onAppear(perform: measure)
        .confirmationDialog("Delete \"\(pendingDelete?.name ?? "")\"?", isPresented: Binding(get: { pendingDelete != nil }, set: { if !$0 { pendingDelete = nil } }), titleVisibility: .visible) {
            Button("Delete song", role: .destructive) { if let s = pendingDelete { library.delete(s) }; pendingDelete = nil; measure() }
        }
        .confirmationDialog("Remove the separation model?", isPresented: $confirmModel, titleVisibility: .visible) {
            Button("Remove (downloads again when you split)", role: .destructive) {
                for spec in [ModelSpec.full, ModelSpec.lite] { try? FileManager.default.removeItem(at: spec.localURL) }
                measure()
            }
        }
    }

    private func measure() {
        var s: [String: Int64] = [:]
        for song in library.songs { s[song.id] = StorageInfo.size(Paths.dir(song.id)) }
        sizes = s
        modelSize = [ModelSpec.full, ModelSpec.lite].map { StorageInfo.size($0.localURL) }.reduce(0, +)
    }

    private func compressAll() {
        let ids = rawSongs.map { ($0.id, $0.name) }
        Task {
            for (n, (id, name)) in ids.enumerated() {
                working = "Compressing \(n + 1) of \(ids.count): \(name)…"
                try? await Task.detached(priority: .userInitiated) { try StorageInfo.compress(id) }.value
                measure()
            }
            working = nil
        }
    }

    private func offload(_ s: Song) {
        for k in 0..<6 { try? FileManager.default.removeItem(at: Paths.stem(s.id, k)) }
        library.edit(s.id) { $0.separated = false }
    }

    private func offloadOld() {
        let cutoff = Date().addingTimeInterval(-60 * 86_400)
        for s in library.songs where s.separated && !s.isBundledDemo && (s.lastOpened ?? s.createdAt) < cutoff { offload(s) }
        measure()
    }
}
