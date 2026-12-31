import SwiftUI
import AVFoundation

extension PlayerEngine {
    /// The song position you are hearing now: the playing position minus what is still inside the speed effect and the
    /// output delay (large with Bluetooth), so on-screen timing lines up with the sound.
    var audibleFrame: Int64 { max(0, heardFrame) }

    /// The same, but below 0 in the moment before the start of the song is heard.
    var heardFrame: Int64 {
        let f = currentFrame
        guard isPlaying else { return f }
        return f - Int64(PlayerEngine.held(rate: rate) + AVAudioSession.sharedInstance().outputLatency * kSampleRate * rate)
    }
}

/// Full-screen karaoke: big synced lyrics with the words filling in as they're sung, vocals on, quiet or off,
/// and quick editing of any line.
struct KaraokeView: View {
    let song: Song
    @ObservedObject var player: PlayerEngine
    var onSave: (LyricsSave) -> Void
    var setVocals: (Float) -> Void

    @Environment(\.dismiss) private var dismiss
    @AppStorage("karaokeTextSize") private var textSize = 34.0
    @State private var editing = false
    @State private var editLine: Int?

    private var lines: [String] { song.lyricLines }
    private var times: [Int64]? {
        guard let t = song.lyricTimes, !t.isEmpty else { return nil }
        return t
    }
    private var vocalLevel: Float { song.state.mute[Stem.vocals.rawValue] ? 0 : song.state.vol[Stem.vocals.rawValue] }

    var body: some View {
        ZStack {
            LinearGradient(colors: [Color(hex: 0x1a0f1f), Color.black, Color(hex: 0x0d1420)], startPoint: .top, endPoint: .bottom)
                .ignoresSafeArea()
            RadialGradient(colors: [Color(hex: 0xff6b9a).opacity(0.22), .clear], center: .center, startRadius: 10, endRadius: 420)
                .ignoresSafeArea()
            VStack(spacing: 0) {
                topBar
                Spacer(minLength: 8)
                if lines.isEmpty {
                    empty
                } else if let times {
                    TimelineView(.animation(minimumInterval: 1 / 30, paused: !player.isPlaying)) { _ in
                        synced(times: times, frame: player.audibleFrame)
                    }
                } else {
                    unsynced
                }
                Spacer(minLength: 8)
                bottomBar
            }
            .padding(.horizontal, 18)
        }
        .preferredColorScheme(.dark)
        .statusBarHidden()
        .persistentSystemOverlays(.hidden)
        .onAppear { UIApplication.shared.isIdleTimerDisabled = true }
        .onDisappear { PlayerEngine.updateIdleTimer(playing: player.isPlaying) }
        .sheet(isPresented: $editing, onDismiss: { editLine = nil }) {
            LyricsLineEditor(song: song, player: player, focusLine: editLine, onSave: onSave)
        }
    }

    // MARK: - bars

    private var topBar: some View {
        HStack(spacing: 12) {
            Button { dismiss() } label: {
                Image(systemName: "xmark").font(.headline).frame(width: 40, height: 40).background(Circle().fill(.white.opacity(0.12)))
            }
            .accessibilityLabel("Close karaoke")
            VStack(alignment: .leading, spacing: 1) {
                Text(song.name).font(.headline).lineLimit(1)
                if let a = song.artist, !a.isEmpty { Text(a).font(.caption).foregroundStyle(.secondary).lineLimit(1) }
            }
            Spacer()
            if song.separated {
                Menu {
                    Button { setVocals(0) } label: { Label("Vocals off (karaoke)", systemImage: vocalLevel == 0 ? "checkmark" : "speaker.slash") }
                    Button { setVocals(0.2) } label: { Label("Guide vocals (quiet)", systemImage: vocalLevel > 0 && vocalLevel < 0.5 ? "checkmark" : "speaker.wave.1") }
                    Button { setVocals(1) } label: { Label("Vocals on", systemImage: vocalLevel >= 0.5 ? "checkmark" : "speaker.wave.3") }
                } label: {
                    Label(vocalLevel == 0 ? "Vocals off" : vocalLevel < 0.5 ? "Guide" : "Vocals on", systemImage: "music.mic")
                        .font(.subheadline.bold()).padding(.horizontal, 12).frame(height: 36)
                        .background(Capsule().fill(Color(hex: 0xff6b9a).opacity(vocalLevel == 0 ? 0.9 : 0.25)))
                        .foregroundStyle(vocalLevel == 0 ? .black : .white)
                }
            }
            Button { editLine = currentIndex(player.audibleFrame); editing = true } label: {
                Image(systemName: "pencil").font(.headline).frame(width: 40, height: 40).background(Circle().fill(.white.opacity(0.12)))
            }
            .accessibilityLabel("Edit lyrics")
        }
        .foregroundStyle(.white)
        .padding(.top, 8)
    }

    private var bottomBar: some View {
        VStack(spacing: 10) {
            TimelineView(.animation(minimumInterval: 0.25, paused: !player.isPlaying)) { _ in
                let f = player.currentFrame
                VStack(spacing: 3) {
                    GeometryReader { g in
                        ZStack(alignment: .leading) {
                            Capsule().fill(.white.opacity(0.15))
                            Capsule().fill(Color(hex: 0xff6b9a)).frame(width: g.size.width * CGFloat(Double(f) / Double(max(1, song.length))))
                        }
                        .contentShape(Rectangle())
                        .onTapGesture { p in player.seek(to: Int64(Double(song.length) * Double(p.x / g.size.width))) }
                    }
                    .frame(height: 6)
                    HStack {
                        Text(formatTime(Double(f) / kSampleRate)); Spacer(); Text(formatTime(song.duration))
                    }
                    .font(.caption2.monospacedDigit()).foregroundStyle(.white.opacity(0.6))
                }
            }
            HStack(spacing: 22) {
                Button { textSize = max(22, textSize - 4) } label: { Text("A").font(.system(size: 15, weight: .bold)) }
                    .accessibilityLabel("Smaller text")
                Button { player.seek(to: player.currentFrame - Int64(5 * kSampleRate)) } label: { Image(systemName: "gobackward.5").font(.title2) }
                Button { if player.isPlaying { player.pause() } else { player.play(countIn: nil) } } label: {
                    Image(systemName: player.isPlaying ? "pause.fill" : "play.fill").font(.system(size: 30, weight: .bold))
                        .frame(width: 76, height: 60).background(Capsule().fill(Color(hex: 0xff6b9a))).foregroundStyle(.black)
                }
                Button { player.seek(to: player.currentFrame + Int64(5 * kSampleRate)) } label: { Image(systemName: "goforward.5").font(.title2) }
                Button { textSize = min(60, textSize + 4) } label: { Text("A").font(.system(size: 24, weight: .bold)) }
                    .accessibilityLabel("Bigger text")
            }
            .foregroundStyle(.white)
        }
        .padding(.bottom, 10)
    }

    // MARK: - lyrics

    private func currentIndex(_ frame: Int64) -> Int? {
        guard let t = times, frame >= t[0] else { return times == nil ? nil : 0 }
        return (t.lastIndex { $0 <= frame }).map { min($0, lines.count - 1) }
    }

    @ViewBuilder
    private func synced(times t: [Int64], frame: Int64) -> some View {
        let started = frame >= t[0]
        let cur = currentIndex(frame) ?? 0
        let start = t[min(cur, t.count - 1)]
        let next: Int64? = cur + 1 < min(t.count, lines.count) ? t[cur + 1] : nil
        let words = Self.displayWords(lines[cur])
        // each word lights up when it's sung, if the line was timed to the vocals. Otherwise it's a guess from the line's length:
        // a line is usually sung in well under the time to the next one
        let sung = song.wordTimes(cur)
        let sungFor = Double(min((next ?? start + Int64(6 * kSampleRate)) - start, Int64((Double(words.count) * 0.42 + 0.8) * kSampleRate)))
        let progress = started ? min(1, Double(frame - start) / max(1, sungFor)) : 0
        let lit = !started ? 0 : sung.map { w in w.filter { $0 <= frame }.count } ?? Int((progress * Double(words.count)).rounded(.up))
        let lineDone = started && (sung.map { frame >= ($0.last ?? start) + Int64(0.8 * kSampleRate) } ?? (progress >= 1))
        let waitSec = Double((next ?? frame) - frame) / kSampleRate / max(0.25, player.rate)
        VStack(spacing: textSize * 0.45) {
            Group {
                if cur > 0 { lineText(Self.displayWords(lines[cur - 1]), lit: .max, size: textSize * 0.6).opacity(0.35) } else { Color.clear.frame(height: textSize * 0.6) }
            }
            // before the first line, or a long instrumental gap: a countdown to the next line
            if !started {
                countdown(Double(t[0] - frame) / kSampleRate / max(0.25, player.rate), label: "Get ready")
                lineText(words, lit: 0, size: textSize).opacity(0.6).onTapGesture { player.seek(to: t[0]) }
            } else {
                lineText(words, lit: lit, size: textSize)
                    .scaleEffect(lineDone ? 0.97 : 1)
                    .onLongPressGesture { editLine = cur; editing = true }
                if lineDone && next != nil && waitSec > 4 {
                    countdown(waitSec, label: "Instrumental")
                }
            }
            ForEach(Array(lines.indices.dropFirst(cur + 1).prefix(2)), id: \.self) { i in
                lineText(Self.displayWords(lines[i]), lit: 0, size: textSize * 0.62)
                    .opacity(i == cur + 1 ? 0.6 : 0.3)
                    .onTapGesture { if i < t.count { player.seek(to: t[i]) } }
            }
        }
        .multilineTextAlignment(.center)
        .frame(maxWidth: .infinity)
        .animation(.easeOut(duration: 0.25), value: cur)
        Text("Tap a line to jump to it. Touch and hold the current line to fix it.")
            .font(.caption2).foregroundStyle(.white.opacity(0.35)).padding(.top, 14)
    }

    private func countdown(_ sec: Double, label: String) -> some View {
        HStack(spacing: 10) {
            Text(label.uppercased()).font(.caption.bold()).foregroundStyle(.white.opacity(0.6))
            ForEach(0..<4) { k in
                Circle().fill(sec > Double(3 - k) ? Color(hex: 0xff6b9a) : Color.white.opacity(0.18)).frame(width: 10, height: 10)
            }
        }
    }

    /// Words fill in from left to right as the line goes by.
    private func lineText(_ words: [String], lit n: Int, size: Double) -> some View {
        words.enumerated().reduce(Text("")) { acc, item in
            let (k, w) = item
            let t = Text(k == 0 ? w : " " + w).foregroundColor(k < n ? Color(hex: 0xff6b9a) : .white)
            return acc + t
        }
        .font(.system(size: size, weight: .heavy, design: .rounded))
        .shadow(color: n > 0 ? Color(hex: 0xff6b9a).opacity(0.35) : .clear, radius: 10)
        .minimumScaleFactor(0.5)
        .lineLimit(4)
    }

    private var unsynced: some View {
        ScrollView {
            VStack(spacing: textSize * 0.5) {
                ForEach(Array(lines.enumerated()), id: \.offset) { i, l in
                    lineText(Self.displayWords(l), lit: 0, size: textSize * 0.75)
                        .onLongPressGesture { editLine = i; editing = true }
                }
                Text("These lyrics aren't synced yet. Use Sync on the Lyrics card to follow along line by line.")
                    .font(.footnote).foregroundStyle(.white.opacity(0.5)).padding(.top, 12)
            }
            .multilineTextAlignment(.center)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 20)
        }
    }

    private var empty: some View {
        VStack(spacing: 14) {
            Image(systemName: "music.mic").font(.system(size: 54)).foregroundStyle(Color(hex: 0xff6b9a))
            Text("No lyrics yet").font(.title2.bold())
            Text(song.separated ? "Close this and use Write from vocals on the Lyrics card, or paste them in." : "Split the song, then YourBeat can write the lyrics from the vocals. You can also paste them in.")
                .multilineTextAlignment(.center).foregroundStyle(.white.opacity(0.7))
            Button { editing = true } label: { Label("Paste or type lyrics", systemImage: "text.quote") }
                .buttonStyle(.borderedProminent).tint(Color(hex: 0xff6b9a))
        }
        .foregroundStyle(.white)
    }

    /// Words to show: unsure marks dropped, a stretch nobody could make out shown as a note.
    static func displayWords(_ line: String) -> [String] {
        line.split(separator: " ").map { w in
            let s = String(w)
            if s == LyricsWriter.unclearGap { return "♪" }
            return s.replacingOccurrences(of: LyricsWriter.unsureMark, with: "")
        }
    }
}
