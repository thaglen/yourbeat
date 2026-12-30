import SwiftUI
import UIKit

/// Edit lyrics line by line without losing their timing. Each line keeps its start time, which you can
/// set to the playing position or nudge. Unsure words from the vocals can be accepted one line at a time or all
/// at once. A plain text mode is there for pasting or bigger rewrites. Save keeps the edits with the song.
struct LyricsLineEditor: View {
    let song: Song
    @ObservedObject var player: PlayerEngine
    var focusLine: Int? = nil
    var startInText = false
    /// Start with an empty page for the real lyrics, which replace what's there and are timed to the vocals.
    var pasteNew = false
    var onSave: (LyricsSave) -> Void

    struct Row: Identifiable, Equatable {
        let id = UUID()
        var text: String
        var time: Int64?
    }

    @Environment(\.dismiss) private var dismiss
    @State private var rows: [Row] = []
    @State private var textMode = false
    @State private var bulk = ""
    @State private var loaded = false
    @State private var confirmDiscard = false
    @State private var confirmRestore = false
    @FocusState private var focused: UUID?

    private var unsureCount: Int {
        rows.reduce(0) { n, r in n + r.text.components(separatedBy: LyricsWriter.unsureMark).count - 1 + r.text.components(separatedBy: LyricsWriter.unclearGap).count - 1 }
    }
    private var changed: Bool {
        let now = textMode ? Self.split(bulk) : rows.map { $0.text.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        return now != song.lyricLines || (!textMode && rows.filter { !$0.text.trimmingCharacters(in: .whitespaces).isEmpty }.map(\.time) != originalTimes)
    }
    private var originalTimes: [Int64?] {
        let t = song.lyricTimes ?? []
        return song.lyricLines.indices.map { $0 < t.count ? t[$0] : nil }
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                Picker("Edit as", selection: Binding(get: { textMode }, set: { switchMode(toText: $0) })) {
                    Text("Lines").tag(false)
                    Text("Plain text").tag(true)
                }
                .pickerStyle(.segmented).padding(.horizontal).padding(.vertical, 8)
                if textMode { textEditor } else { lineList }
                miniTransport
            }
            .background(StageBackground())
            .navigationTitle(pasteNew ? "Paste lyrics" : "Edit lyrics")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { if changed { confirmDiscard = true } else { dismiss() } }
                }
                ToolbarItem(placement: .confirmationAction) { Button("Save") { save() }.bold() }
                ToolbarItem(placement: .primaryAction) { moreMenu }
            }
            .confirmationDialog("Discard your changes?", isPresented: $confirmDiscard, titleVisibility: .visible) {
                Button("Discard changes", role: .destructive) { dismiss() }
                Button("Keep editing", role: .cancel) {}
            }
            .confirmationDialog("Go back to the lyrics as written from the vocals?", isPresented: $confirmRestore, titleVisibility: .visible) {
                Button("Restore written version", role: .destructive) {
                    let t = song.lyricsWrittenTimes ?? []
                    rows = Self.split(song.lyricsWritten ?? "").enumerated().map { Row(text: $1, time: $0 < t.count ? t[$0] : nil) }
                    bulk = rows.map(\.text).joined(separator: "\n")
                }
                Button("Cancel", role: .cancel) {}
            } message: { Text("Your edits are replaced when you save.") }
            .interactiveDismissDisabled(changed)
        }
        .onAppear(perform: load)
    }

    // MARK: - lines

    private var lineList: some View {
        ScrollViewReader { proxy in
            List {
                Section {
                    ForEach($rows) { $row in
                        lineRow($row)
                            .id(row.id)
                            .swipeActions(edge: .trailing) {
                                Button(role: .destructive) { rows.removeAll { $0.id == row.id } } label: { Label("Delete", systemImage: "trash") }
                                Button { insert(after: row.id) } label: { Label("Add line", systemImage: "plus") }.tint(Color(hex: 0x54a0ff))
                            }
                    }
                    Button { rows.append(Row(text: "", time: nil)); focused = rows.last?.id } label: { Label("Add a line", systemImage: "plus") }
                } footer: {
                    Text("Tap a line's time to set it to where the song is playing, nudge it, or play from there. Swipe left on a line to delete it or add one below. \(unsureCount > 0 ? "Orange marks show words that were hard to hear: tap ✓ to accept a line as it is." : "")")
                }
                .listRowBackground(Color.panel)
            }
            .scrollContentBackground(.hidden)
            .scrollDismissesKeyboard(.interactively)
            .onAppear {
                if let f = focusLine, f < rows.count {
                    let id = rows[f].id
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { proxy.scrollTo(id, anchor: .center); focused = id }
                }
            }
        }
    }

    private func lineRow(_ row: Binding<Row>) -> some View {
        let r = row.wrappedValue
        let marked = r.text.contains(LyricsWriter.unsureMark) || r.text.contains(LyricsWriter.unclearGap)
        return HStack(alignment: .firstTextBaseline, spacing: 8) {
            Menu {
                Button { row.wrappedValue.time = player.audibleFrame } label: {
                    Label("Starts now (\(formatTime(Double(player.currentFrame) / kSampleRate, tenths: true)))", systemImage: "scope")
                }
                if let t = r.time {
                    Button { row.wrappedValue.time = max(0, t - Int64(0.25 * kSampleRate)) } label: { Label("A bit earlier (−0.25 s)", systemImage: "backward") }
                    Button { row.wrappedValue.time = min(song.length, t + Int64(0.25 * kSampleRate)) } label: { Label("A bit later (+0.25 s)", systemImage: "forward") }
                    Button { player.seek(to: max(0, t - Int64(kSampleRate))); if !player.isPlaying { player.play(countIn: nil) } } label: {
                        Label("Play from just before", systemImage: "play.fill")
                    }
                    Button(role: .destructive) { row.wrappedValue.time = nil } label: { Label("Clear time", systemImage: "xmark") }
                }
            } label: {
                Text(r.time.map { formatTime(Double($0) / kSampleRate, tenths: true) } ?? "set time")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(r.time == nil ? Color.secondary : Color.accentOrange)
                    .frame(width: 62).padding(.vertical, 4)
                    .background(Capsule().fill(Color.well))
            }
            TextField("Lyric line", text: row.text, axis: .vertical)
                .focused($focused, equals: r.id)
                .foregroundStyle(marked ? Color.accentOrange : Color.primary)
            if marked {
                Button { row.wrappedValue.text = Self.accept(r.text) } label: { Image(systemName: "checkmark.circle.fill").foregroundStyle(Color(hex: 0x1dd1a1)) }
                    .buttonStyle(.borderless)
                    .accessibilityLabel("Accept this line as it is")
            }
        }
    }

    private func insert(after id: UUID) {
        guard let i = rows.firstIndex(where: { $0.id == id }) else { return }
        let r = Row(text: "", time: nil)
        rows.insert(r, at: i + 1)
        focused = r.id
    }

    // MARK: - plain text

    private var textEditor: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(pasteNew || song.lyricLines.isEmpty
                 ? "Paste the lyrics, one line per sung line.\(song.separated ? " When you save, YourBeat listens to the vocals and times every word by itself. Headings like [Chorus] are left out." : "")"
                 : "One line per sung line. Blank lines are ignored. Lines you leave unchanged keep their timing.")
                .font(.footnote).foregroundStyle(.secondary)
            TextEditor(text: $bulk)
                .font(.body)
                .scrollContentBackground(.hidden)
                .padding(6)
                .background(RoundedRectangle(cornerRadius: 10).fill(Color.panel))
        }
        .padding(.horizontal)
    }

    private func switchMode(toText: Bool) {
        guard toText != textMode else { return }
        if toText {
            bulk = rows.map(\.text).joined(separator: "\n")
        } else {
            rows = Self.rows(from: Self.split(bulk), old: rows)
        }
        textMode = toText
    }

    // MARK: - transport and menu

    private var miniTransport: some View {
        HStack(spacing: 14) {
            Button { player.seek(to: player.currentFrame - Int64(5 * kSampleRate)) } label: { Image(systemName: "gobackward.5") }
            Button { if player.isPlaying { player.pause() } else { player.play(countIn: nil) } } label: {
                Image(systemName: player.isPlaying ? "pause.fill" : "play.fill").font(.title2)
                    .frame(width: 52, height: 40).background(Capsule().fill(Color.accentOrange)).foregroundStyle(.black)
            }
            Button { player.seek(to: player.currentFrame + Int64(5 * kSampleRate)) } label: { Image(systemName: "goforward.5") }
            TimelineView(.animation(minimumInterval: 0.1, paused: !player.isPlaying)) { _ in
                Text(formatTime(Double(player.currentFrame) / kSampleRate, tenths: true)).font(.callout.monospacedDigit())
            }
            Spacer()
            if unsureCount > 0 {
                Text("\(unsureCount) unsure").font(.caption.bold()).foregroundStyle(Color.accentOrange)
            }
        }
        .font(.title3)
        .padding(.horizontal).padding(.vertical, 10)
        .background(Color.panel.ignoresSafeArea(edges: .bottom))
        .overlay(Rectangle().fill(Color.panelEdge).frame(height: 1), alignment: .top)
    }

    private var moreMenu: some View {
        Menu {
            Button { if let s = UIPasteboard.general.string { bulk = s; rows = Self.rows(from: Self.split(s), old: rows) } } label: {
                Label("Replace with pasted text", systemImage: "doc.on.clipboard")
            }
            if unsureCount > 0 {
                Button { accept() } label: { Label("Accept all unsure words", systemImage: "checkmark.circle") }
            }
            Button { UIPasteboard.general.string = textMode ? bulk : rows.map(\.text).joined(separator: "\n") } label: {
                Label("Copy lyrics", systemImage: "doc.on.doc")
            }
            if song.lyricsWritten != nil && song.lyricsEdited == true {
                Button { confirmRestore = true } label: { Label("Restore written version", systemImage: "arrow.uturn.backward") }
            }
            if rows.contains(where: { $0.time != nil }) {
                Button(role: .destructive) { for i in rows.indices { rows[i].time = nil } } label: { Label("Clear all times", systemImage: "clock.badge.xmark") }
            }
        } label: { Image(systemName: "ellipsis.circle") }
    }

    private func accept() {
        if textMode { bulk = Self.split(bulk).map(Self.accept).filter { !$0.isEmpty }.joined(separator: "\n") }
        for i in rows.indices { rows[i].text = Self.accept(rows[i].text) }
    }

    // MARK: - load and save

    private func load() {
        guard !loaded else { return }
        loaded = true
        let t = song.lyricTimes ?? []
        rows = song.lyricLines.enumerated().map { Row(text: $1, time: $0 < t.count ? t[$0] : nil) }
        bulk = rows.map(\.text).joined(separator: "\n")
        if pasteNew { bulk = "" }
        if startInText || pasteNew || rows.isEmpty {
            textMode = true
        }
    }

    private func save() {
        if pasteNew && (textMode ? Self.split(bulk).isEmpty : rows.isEmpty) { dismiss(); return }   // nothing pasted: keep what's there
        if pasteNew || (textMode && Self.mostlyNew(Self.split(bulk), old: song.lyricLines)) {
            // new lyrics: the old times say nothing about them. For a split song, the vocals give the new ones.
            let lines = LyricsSync.tidy(textMode ? bulk : rows.map(\.text).joined(separator: "\n"))
            onSave(LyricsSave(text: lines.isEmpty ? nil : lines.joined(separator: "\n"), times: nil, ai: false,
                              source: pasteNew || song.lyricLines.isEmpty ? .pasted : .edited, retime: song.separated && !lines.isEmpty))
            dismiss()
            return
        }
        if textMode { rows = Self.rows(from: Self.split(bulk), old: rows) }
        let kept = rows.map { Row(text: $0.text.trimmingCharacters(in: .whitespaces), time: $0.time) }.filter { !$0.text.isEmpty }
        let text = kept.map(\.text).joined(separator: "\n")
        let times = kept.contains { $0.time != nil } ? Self.fillTimes(kept.map(\.time), length: song.length) : nil
        let wasEmpty = song.lyricLines.isEmpty
        onSave(LyricsSave(text: text.isEmpty ? nil : text, times: text.isEmpty ? nil : times,
                          ai: song.lyricsByAI == true && !wasEmpty, source: wasEmpty ? .pasted : .edited))
        dismiss()
    }

    // MARK: - helpers

    static func split(_ s: String) -> [String] {
        s.components(separatedBy: .newlines).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }

    /// True when fewer than half of the lines were there before.
    static func mostlyNew(_ lines: [String], old: [String]) -> Bool {
        let had = Set(old)
        return !lines.isEmpty && lines.filter { had.contains($0) }.count * 2 < lines.count
    }

    /// Takes the words as they are: drops the unsure marks, and the [?] stand-ins for words nobody could hear.
    static func accept(_ line: String) -> String {
        line.replacingOccurrences(of: LyricsWriter.unsureMark, with: "")
            .split(separator: " ").filter { $0 != Substring(LyricsWriter.unclearGap) }.joined(separator: " ")
    }

    /// New rows for edited text, keeping the time of lines that are unchanged (or all times when the line count is the same).
    static func rows(from lines: [String], old: [Row]) -> [Row] {
        let oldClean = old.filter { !$0.text.trimmingCharacters(in: .whitespaces).isEmpty }
        if lines.count == oldClean.count { return lines.enumerated().map { Row(text: $1, time: oldClean[$0].time) } }
        var pool = oldClean
        return lines.map { l in
            if let k = pool.firstIndex(where: { $0.text.trimmingCharacters(in: .whitespaces) == l }) {
                let t = pool[k].time
                pool.removeFirst(k + 1)  // keep the order: later lines only match later rows
                return Row(text: l, time: t)
            }
            return Row(text: l, time: nil)
        }
    }

    /// Fills missing line times between known ones, and keeps them in order.
    static func fillTimes(_ t: [Int64?], length: Int64) -> [Int64] {
        let known = t.indices.filter { t[$0] != nil }
        guard let first = known.first, let last = known.last else { return [] }
        let gap = Int64(2.5 * kSampleRate)
        var out = [Int64](repeating: 0, count: t.count)
        for i in t.indices {
            if let v = t[i] { out[i] = v; continue }
            if i < first { out[i] = max(0, t[first]! - Int64(first - i) * gap); continue }
            if i > last { out[i] = min(length, t[last]! + Int64(i - last) * gap); continue }
            let a = known.last { $0 < i }!, b = known.first { $0 > i }!
            out[i] = t[a]! + (t[b]! - t[a]!) * Int64(i - a) / Int64(b - a)
        }
        for i in 1..<max(1, out.count) where out[i] < out[i - 1] { out[i] = out[i - 1] }
        return out
    }
}
