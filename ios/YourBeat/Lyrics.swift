import SwiftUI

/// Lyrics you paste or type in. Lyrics are copyrighted, so YourBeat doesn't download them;
/// you can copy them from a site you have access to. Tap along once to sync them to the song.
struct LyricsCard: View {
    let song: Song
    @ObservedObject var player: PlayerEngine
    var onSave: (String?, [Int64]?) -> Void

    @State private var editing = false
    @State private var syncing = false
    @State private var stamps: [Int64] = []
    @State private var expanded = true

    private var lines: [String] {
        (song.lyrics ?? "").components(separatedBy: .newlines).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }

    var body: some View {
        Card(title: "Lyrics") {
            if lines.isEmpty {
                Text("Paste or type the lyrics to sing along. Sync them once and the current line lights up while the song plays.")
                    .font(.footnote).foregroundStyle(.secondary)
                Button { editing = true } label: { Label("Add lyrics", systemImage: "text.quote") }.buttonStyle(.bordered)
            } else {
                HStack {
                    Button { editing = true } label: { Label("Edit", systemImage: "pencil") }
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
                                        Text(line)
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
        .sheet(isPresented: $editing) {
            LyricsEditor(text: song.lyrics ?? "") { t in
                let clean = t.trimmingCharacters(in: .whitespacesAndNewlines)
                // changed text means the old sync no longer lines up
                let keep = clean == (song.lyrics ?? "") ? song.lyricTimes : nil
                onSave(clean.isEmpty ? nil : clean, keep)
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

    private func startSync() {
        stamps = []
        syncing = true
        if !player.isPlaying { player.seek(to: 0); player.play(countIn: nil) }
    }

    private func stamp() {
        stamps.append(player.currentFrame)
        if stamps.count >= lines.count {
            syncing = false
            onSave(song.lyrics, stamps)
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
