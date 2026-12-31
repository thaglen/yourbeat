import SwiftUI
import UIKit

/// A change to a song's lyrics, saved by SongView.
struct LyricsSave {
    enum Source { case written, pasted, edited, synced, restored }
    var text: String?
    var times: [Int64]?
    var ai: Bool
    var source: Source
    /// Start of every word, line by line, when they were timed to the vocals.
    var words: [[Int64]]? = nil
    /// The lines are new: listen to the vocals and time them.
    var retime = false
}

extension Song {
    /// Non-empty lyric lines, trimmed.
    var lyricLines: [String] {
        (lyrics ?? "").components(separatedBy: .newlines).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }

    /// When each word of a line is sung, if it was timed to the vocals and hasn't changed its start or number of words since.
    func wordTimes(_ line: Int) -> [Int64]? {
        guard let t = lyricTimes, line < t.count, let all = lyricWordTimes, let w = all.first(where: { $0.first == t[line] }) else { return nil }
        let lines = lyricLines
        return line < lines.count && LyricsSync.words(lines[line]).count == w.count ? w : nil
    }
}

/// Lyrics for singing along: written on the iPhone from the separated vocals (already synced),
/// or pasted in and timed to the vocals (or synced by tapping along). YourBeat never downloads lyrics.
struct LyricsCard: View {
    let song: Song
    @ObservedObject var player: PlayerEngine
    @Binding var autoWrite: Bool
    @Binding var autoTime: Bool
    var onSave: (LyricsSave) -> Void
    var onFullScreen: () -> Void = {}

    @State private var writing = false
    @State private var writingText = ""
    @State private var askDownload = false
    @State private var problem: String?
    @State private var confirmRewrite = false

    @State private var editing = false
    @State private var pasting = false
    @State private var afterDownload: [String]?   // lines waiting for the lyrics model, to be timed
    @State private var syncing = false
    @State private var stamps: [Int64] = []
    @State private var expanded = true

    private var lines: [String] { song.lyricLines }

    var body: some View {
        Card(title: "Lyrics") {
            if let problem { Text(problem).font(.footnote).foregroundStyle(.red) }
            if writing {
                HStack { ProgressView(); Text(writingText.isEmpty ? "Listening to the vocals…" : writingText).font(.footnote) }
            } else if lines.isEmpty {
                Text(song.separated
                     ? "YourBeat can write the lyrics by listening to the vocals, on your iPhone. If the singer screams or shouts, paste the real lyrics instead: YourBeat times every word to the vocals by itself."
                     : "Split the song first and YourBeat can write the lyrics from the vocals. You can also paste them in.")
                    .font(.footnote).foregroundStyle(.secondary)
                HStack {
                    if song.separated {
                        Button { writeLyrics() } label: { Label("Write from vocals", systemImage: "waveform.and.mic") }.buttonStyle(.borderedProminent)
                    }
                    Button { pasting = true } label: { Label("Paste lyrics", systemImage: "text.quote") }.buttonStyle(.bordered)
                }
            } else {
                if song.lyricsEdited == true {
                    Label("Edited by you and saved", systemImage: "checkmark.seal.fill").font(.caption).foregroundStyle(Color(hex: 0x1dd1a1))
                } else if song.lyricsByAI == true {
                    Text("Written from the vocals. Words with an orange ? were hard to make out, and [?] marks singing where no words could be heard. Tap Edit to fix them. If a lot is wrong, paste the real lyrics and YourBeat times them by itself.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                if song.separated && !syncing && song.lyricTimes?.isEmpty == false && song.wordTimes(0) == nil {
                    Button { timeLyrics(lines) } label: { Label("Time each word for karaoke", systemImage: "wand.and.stars").frame(maxWidth: .infinity) }
                        .buttonStyle(.bordered)
                    Text("Karaoke is guessing when each word of this song is sung. This listens to the vocals and sets the real times. The words stay as they are.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Button { onFullScreen() } label: {
                    Label("Karaoke: full screen", systemImage: "music.mic").frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent).tint(Color(hex: 0xff6b9a))
                HStack {
                    Button { editing = true } label: { Label("Edit", systemImage: "pencil") }
                    if song.separated && !syncing {
                        Menu {
                            Button { pasting = true } label: { Label("Paste the real lyrics", systemImage: "text.quote") }
                            Button { if song.lyricsEdited == true || song.lyricsByAI != true { confirmRewrite = true } else { writeLyrics() } } label: {
                                Label("Write again from the vocals", systemImage: "waveform.and.mic")
                            }
                        } label: { Label("Replace", systemImage: "text.quote") }
                    }
                    if syncing {
                        Button { stamp() } label: { Label("Next line", systemImage: "hand.tap") }.buttonStyle(.borderedProminent)
                        Button("Cancel") { syncing = false; stamps = [] }
                    } else {
                        Menu {
                            if song.separated {
                                Button { timeLyrics(lines) } label: { Label("Time to the vocals by itself", systemImage: "wand.and.stars") }
                            }
                            Button { startSync() } label: { Label("Tap along instead", systemImage: "hand.tap") }
                        } label: { Label("Sync", systemImage: "metronome") }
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
                        let cur = currentLine(player.audibleFrame)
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
                                            .onLongPressGesture { editLine = i; editing = true }
                                    }
                                }
                            }
                            .frame(height: 260)
                            .onChange(of: cur) { _, c in if let c { withAnimation { proxy.scrollTo(c, anchor: .center) } } }
                        }
                    }
                    Text(song.lyricTimes != nil ? "Tap a line to jump there. Touch and hold a line to edit it." : "Touch and hold a line to edit it.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
        }
        .onAppear { checkAuto() }
        .onChange(of: autoWrite) { _, _ in checkAuto() }
        .onChange(of: autoTime) { _, _ in checkAuto() }
        .sheet(isPresented: $editing, onDismiss: { editLine = nil }) {
            LyricsLineEditor(song: song, player: player, focusLine: editLine, onSave: onSave)
        }
        .sheet(isPresented: $pasting) {
            LyricsLineEditor(song: song, player: player, startInText: true, pasteNew: true, onSave: onSave)
        }
        .confirmationDialog("Download the lyrics model?", isPresented: $askDownload, titleVisibility: .visible) {
            if let l = afterDownload {
                Button("Download (about \(LyricsModel.timer.size)) and time the lyrics") { timeLyrics(l, allowDownload: true) }
            } else {
                Button("Download (about \((LyricsModel.writer ?? .whisper).size)) and write") { writeLyrics(allowDownload: true) }
                Button("Use Apple's speech recognition instead") {
                    UserDefaults.standard.set("apple", forKey: "lyricsEngine")
                    writeLyrics()
                }
            }
            Button("Not now", role: .cancel) { afterDownload = nil }
        } message: {
            Text(downloadNote)
        }
        .confirmationDialog("Replace your edited lyrics?", isPresented: $confirmRewrite, titleVisibility: .visible) {
            Button("Write again from the vocals", role: .destructive) { writeLyrics() }
            Button("Keep my edits", role: .cancel) {}
        } message: { Text("Writing the lyrics again from the vocals replaces the changes you made.") }
    }

    @State private var editLine: Int?

    /// What the download is for, how big it is and what to do without it.
    private var downloadNote: String {
        let timing = afterDownload != nil
        let m = timing ? LyricsModel.timer : LyricsModel.writer ?? .whisper
        let what = timing ? "To time lyrics, YourBeat listens to the vocals with \(m.name)" : "YourBeat writes lyrics with \(m.name)"
        let without = timing ? "Without it you can still tap along to sync." : "Apple's built-in recognition needs no download but gets more words wrong. You can switch in Settings."
        return "\(what), a speech model that runs on your iPhone, so your music never leaves it. It's a one-time download of about \(m.size), so use Wi-Fi. \(without)"
    }

    /// During syncing, show the line being stamped; otherwise the line playing now.
    private func currentLine(_ frame: Int64) -> Int? {
        if syncing { return stamps.isEmpty ? nil : stamps.count - 1 }
        guard let t = song.lyricTimes, !t.isEmpty, frame >= t[0] else { return nil }
        return (t.lastIndex { $0 <= frame }).map { min($0, lines.count - 1) }
    }

    /// Right after a split, write the lyrics if the song has none yet, or time the ones it has. New pasted lyrics are timed right away.
    private func checkAuto() {
        if autoTime {
            autoTime = false
            // once the editor has slid away, in case the model has to be downloaded first (it asks)
            Task { try? await Task.sleep(for: .seconds(0.7)); timeLyrics(lines) }
        }
        guard autoWrite else { return }
        autoWrite = false
        guard song.separated else { return }
        if lines.isEmpty { writeLyrics() } else if song.lyricTimes == nil { timeLyrics(lines) }
    }

    /// Listens to the vocals and gives every word of these lines its time.
    private func timeLyrics(_ lines: [String], allowDownload: Bool = false) {
        guard !lines.isEmpty else { return }
        if !LyricsModel.timer.ready && !allowDownload { afterDownload = lines; askDownload = true; return }
        afterDownload = nil
        let ai = song.lyricsByAI == true
        work("Timing lyrics", with: LyricsModel.timer, saying: "Matching the lyrics to the vocals") { id, stage in
            let timed = try await LyricsWriter.sync(songId: id, lines: lines, progress: stage)
            return LyricsSave(text: lines.joined(separator: "\n"), times: timed.map { Int64($0.start * kSampleRate) }, ai: ai, source: .synced,
                              words: timed.map { $0.words.map { Int64($0 * kSampleRate) } })
        }
    }

    private func writeLyrics(allowDownload: Bool = false) {
        if let m = LyricsModel.writer, !m.ready, !allowDownload { afterDownload = nil; askDownload = true; return }
        work("Writing lyrics", with: LyricsModel.writer, saying: "Listening to the vocals") { id, stage in
            let lines = try await LyricsWriter.write(songId: id, progress: stage)
            return LyricsSave(text: lines.map(\.text).joined(separator: "\n"), times: lines.map { Int64($0.start * kSampleRate) }, ai: true, source: .written,
                              words: lines.map { $0.words.map { Int64($0 * kSampleRate) } })
        }
    }

    private func work(_ name: String, with model: LyricsModel?, saying: String, _ job: @escaping (String, @escaping @Sendable (LyricsWriter.Stage) -> Void) async throws -> LyricsSave) {
        guard !writing else { return }
        writing = true
        writingText = ""
        problem = nil
        let id = song.id
        // keep the screen on while it works, and ask iOS for a little more time if the phone is locked anyway
        PlayerEngine.lyricsKeepsScreenOn = true
        let bg = BackgroundTime(name: name)
        Task {
            defer {
                PlayerEngine.lyricsKeepsScreenOn = false
                bg.end()
            }
            do {
                let result = try await job(id) { stage in
                    Task { @MainActor in
                        switch stage {
                        case .downloading(let p):
                            writingText = "Downloading the lyrics model (one time only): \(Int(p * Double(model?.approxMB ?? 0))) of \(model?.approxMB ?? 0) MB"
                        case .listening(let k, let n):
                            writingText = "\(saying): part \(k) of \(n)…"
                        }
                    }
                }
                onSave(result)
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
        stamps.append(player.audibleFrame)
        if stamps.count >= lines.count {
            syncing = false
            onSave(LyricsSave(text: song.lyrics, times: stamps, ai: song.lyricsByAI == true, source: .synced))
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

/// Asks iOS for extra time to finish work if the app leaves the screen, and gives it back when done.
@MainActor final class BackgroundTime {
    private var id = UIBackgroundTaskIdentifier.invalid
    init(name: String) {
        id = UIApplication.shared.beginBackgroundTask(withName: name) { [weak self] in
            MainActor.assumeIsolated { self?.end() }
        }
    }
    func end() {
        guard id != .invalid else { return }
        UIApplication.shared.endBackgroundTask(id)
        id = .invalid
    }
}
