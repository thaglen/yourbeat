import SwiftUI

/// Lyrics for singing along: written on the iPhone from the separated vocals (already synced),
/// or pasted in and synced by tapping along once. YourBeat never downloads lyrics.
struct LyricsCard: View {
    let song: Song
    @ObservedObject var player: PlayerEngine
    @Binding var autoWrite: Bool
    var onSave: (String?, [Int64]?, Bool) -> Void

    @State private var writing = false
    @State private var problem: String?

    @State private var editing = false
    @State private var syncing = false
    @State private var stamps: [Int64] = []
    @State private var expanded = true

    private var lines: [String] {
        (song.lyrics ?? "").components(separatedBy: .newlines).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }

    var body: some View {
        Card(title: "Lyrics") {
            if let problem { Text(problem).font(.footnote).foregroundStyle(.red) }
            if writing {
                HStack { ProgressView(); Text("Listening to the vocals and writing the lyrics…").font(.footnote) }
            } else if lines.isEmpty {
                Text(song.separated
                     ? "YourBeat can write the lyrics by listening to the vocals, on your iPhone. Or paste them in, and tap along once to sync them."
                     : "Split the song first and YourBeat can write the lyrics from the vocals. You can also paste them in.")
                    .font(.footnote).foregroundStyle(.secondary)
                HStack {
                    if song.separated {
                        Button { writeLyrics() } label: { Label("Write from vocals", systemImage: "waveform.and.mic") }.buttonStyle(.borderedProminent)
                    }
                    Button { editing = true } label: { Label("Paste lyrics", systemImage: "text.quote") }.buttonStyle(.bordered)
                }
            } else {
                if song.lyricsByAI == true {
                    Text("Written from the vocals. Words with an orange ? were hard to make out, and [?] marks singing where no words could be heard. Tap Edit to fix them.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                HStack {
                    Button { editing = true } label: { Label("Edit", systemImage: "pencil") }
                    if song.separated && !syncing {
                        Button { writeLyrics() } label: { Image(systemName: "waveform.and.mic") }.accessibilityLabel("Write again from vocals")
                    }
                    if syncing {
                        Button { stamp() } label: { Label("Next line", systemImage: "hand.tap") }.buttonStyle(.borderedProminent)
                        Button("Cancel") { syncing = false; stamps = [] }
                    } else {
                        Button { startSync() } label: { Label(song.lyricTimes == nil ? "Sync" : "Sync again", systemImage: "metronome") }
                    }
                    Spacer()
                    Button { withAnimation { expanded.toggle() } } label: { Image(systemName: expanded ? "chevron.up" : "chevron.down") }
                }
                .buttonStyle(.bordered)
                if syncing {
                    Text("Tap Next line as each line starts. Line \(min(stamps.count + 1, lines.count)) of \(lines.count).")
                        .font(.footnote).foregroundStyle(Color.accentOrange)
                }
                if expanded {
                    TimelineView(.animation(minimumInterval: 0.2, paused: !player.isPlaying)) { _ in
                        let cur = currentLine(player.currentFrame)
                        ScrollViewReader { proxy in
                            ScrollView {
                                VStack(alignment: .leading, spacing: 8) {
                                    ForEach(Array(lines.enumerated()), id: \.offset) { i, line in
                                        LyricLineText(line: line)
                                            .font(i == cur ? .title3.bold() : .body)
                                            .foregroundStyle(i == cur ? Color.accentOrange : (cur != nil && i < cur! ? Color.secondary : Color.primary))
                                            .frame(maxWidth: .infinity, alignment: .leading)
                                            .id(i)
                                            .onTapGesture { if let t = song.lyricTimes, i < t.count { player.seek(to: t[i]) } }
                                    }
                                }
                            }
                            .frame(height: 260)
                            .onChange(of: cur) { _, c in if let c { withAnimation { proxy.scrollTo(c, anchor: .center) } } }
                        }
                    }
                    if song.lyricTimes != nil { Text("Tap a line to jump there.").font(.caption).foregroundStyle(.secondary) }
                }
            }
        }
        .onAppear { checkAuto() }
        .onChange(of: autoWrite) { _, _ in checkAuto() }
        .sheet(isPresented: $editing) {
            LyricsEditor(text: song.lyrics ?? "") { t in
                let clean = t.trimmingCharacters(in: .whitespacesAndNewlines)
                // changed text means the old sync no longer lines up
                let keep = clean == (song.lyrics ?? "") ? song.lyricTimes : nil
                onSave(clean.isEmpty ? nil : clean, keep, keep != nil && song.lyricsByAI == true)
                editing = false
            }
        }
    }

    /// During syncing, show the line being stamped; otherwise the line playing now.
    private func currentLine(_ frame: Int64) -> Int? {
        if syncing { return stamps.isEmpty ? nil : stamps.count - 1 }
        guard let t = song.lyricTimes, !t.isEmpty, frame >= t[0] else { return nil }
        return (t.lastIndex { $0 <= frame }).map { min($0, lines.count - 1) }
    }

    /// Right after a split, write the lyrics if the song has none yet.
    private func checkAuto() {
        guard autoWrite else { return }
        autoWrite = false
        if song.separated && (song.lyrics ?? "").isEmpty { writeLyrics() }
    }

    private func writeLyrics() {
        guard !writing else { return }
        writing = true
        problem = nil
        let id = song.id
        Task {
            do {
                let lines = try await LyricsWriter.write(songId: id)
                onSave(lines.map(\.text).joined(separator: "\n"), lines.map { Int64($0.start * kSampleRate) }, true)
            } catch {
                problem = error.localizedDescription
            }
            writing = false
        }
    }

    private func startSync() {
        stamps = []
        syncing = true
        if !player.isPlaying { player.seek(to: 0); player.play(countIn: nil) }
    }

    private func stamp() {
        stamps.append(player.currentFrame)
        if stamps.count >= lines.count {
            syncing = false
            onSave(song.lyrics, stamps, song.lyricsByAI == true)
        }
    }
}

struct LyricsEditor: View {
    @State var text: String
    var onDone: (String) -> Void
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 8) {
                Text("One line per sung line. Blank lines are ignored.").font(.footnote).foregroundStyle(.secondary)
                TextEditor(text: $text)
                    .font(.body)
                    .scrollContentBackground(.hidden)
                    .background(RoundedRectangle(cornerRadius: 10).fill(Color.panel))
            }
            .padding()
            .navigationTitle("Lyrics")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .topBarLeading) {
                    Button { if let s = UIPasteboard.general.string { text = s } } label: { Label("Paste", systemImage: "doc.on.clipboard") }
                }
                ToolbarItem(placement: .confirmationAction) { Button("Save") { onDone(text) } }
            }
        }
    }
}

/// A lyric line with unsure words and unheard stretches shown in orange.
struct LyricLineText: View {
    let line: String
    var body: some View {
        line.split(separator: " ", omittingEmptySubsequences: true).enumerated().reduce(Text("")) { acc, item in
            let (k, raw) = item
            let w = String(raw)
            let sep = Text(k == 0 ? "" : " ")
            if w == LyricsWriter.unclearGap {
                return acc + sep + Text("[ ? ]").foregroundColor(Color.accentOrange).bold()
            }
            if w.hasSuffix(LyricsWriter.unsureMark) {
                let base = String(w.dropLast(LyricsWriter.unsureMark.count))
                return acc + sep + Text(base).foregroundColor(Color.accentOrange).italic() + Text("?").foregroundColor(Color.accentOrange).font(.caption2.bold())
            }
            return acc + sep + Text(w)
        }
    }
}
