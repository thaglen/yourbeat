import SwiftUI

/// Full-screen beat mode: a big pulse on every beat (the first beat of each bar stands out), the beat count,
/// bar number, section and chord, and a lane where the hits of one part scroll towards a line as they come up.
struct BeatModeView: View {
    let song: Song
    @ObservedObject var player: PlayerEngine
    var toggleClick: () -> Void

    @Environment(\.dismiss) private var dismiss
    @AppStorage("beatLaneStem") private var laneStem = Stem.drums.rawValue
    @AppStorage("beatFlash") private var flash = true
    @State private var hits: [Int64] = []
    @State private var loadingHits = false

    private static let downbeat = Color(hex: 0xff7a45)
    private static let beat = Color(hex: 0xfeca57)

    private var laneSource: Stem? { song.separated ? (Stem(rawValue: laneStem) ?? .drums) : nil }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            if let bpm = song.bpm, bpm > 0 {
                TimelineView(.animation(paused: !player.isPlaying)) { _ in
                    content(bpm: bpm, frame: player.audibleFrame)
                }
            } else {
                VStack(spacing: 0) {
                    topBar(bpm: nil)
                    Spacer()
                    VStack(spacing: 12) {
                        Image(systemName: "metronome").font(.system(size: 54)).foregroundStyle(Self.beat)
                        Text("No tempo yet").font(.title2.bold())
                        Text("Close this and use Detect tempo or Tap under Metronome and count-in. Then beat mode can follow the song.")
                            .multilineTextAlignment(.center).foregroundStyle(.white.opacity(0.7))
                    }
                    .padding(30)
                    Spacer()
                }
            }
        }
        .foregroundStyle(.white)
        .preferredColorScheme(.dark)
        .statusBarHidden()
        .persistentSystemOverlays(.hidden)
        .onAppear { UIApplication.shared.isIdleTimerDisabled = true }
        .onDisappear { PlayerEngine.updateIdleTimer(playing: player.isPlaying) }
        .task(id: laneStem) { await loadHits() }
    }

    // MARK: - layout

    private func content(bpm: Double, frame: Int64) -> some View {
        let bpb = max(1, song.beatsPerBar)
        let beatLen = 60 / bpm * kSampleRate
        let pos = Double(frame - song.beatOffset) / beatLen
        let idx = Int(floor(pos))
        let phase = pos - floor(pos)
        let inBar = ((idx % bpb) + bpb) % bpb
        let bar = idx >= 0 ? idx / bpb + 1 : 0
        let isDown = inBar == 0
        let decay = pow(1 - phase, 3)
        let color = isDown ? Self.downbeat : Self.beat
        let counting = player.isPlaying && player.countingIn
        let section = song.markers.last { $0.frame <= frame }?.label

        return ZStack {
            if flash && player.isPlaying {
                color.opacity((isDown ? 0.32 : 0.12) * pow(1 - phase, 4)).ignoresSafeArea()
            }
            VStack(spacing: 0) {
                topBar(bpm: bpm)
                HStack {
                    Text(bar > 0 ? "BAR \(bar)" : "PICKUP").font(.headline.monospacedDigit()).foregroundStyle(.white.opacity(0.7))
                    if let section { Text("· \(section.uppercased())").font(.headline).foregroundStyle(Self.beat).lineLimit(1) }
                    Spacer()
                    if counting { Text("COUNT-IN").font(.headline).foregroundStyle(Self.downbeat) }
                }
                .padding(.top, 10)
                Spacer(minLength: 6)
                ZStack {
                    Circle().stroke(color.opacity(0.25), lineWidth: 3)
                    Circle().fill(color.opacity(player.isPlaying ? 0.15 + 0.6 * decay : 0.15))
                        .scaleEffect(player.isPlaying ? 0.78 + 0.22 * decay : 0.85)
                    Text("\(inBar + 1)")
                        .font(.system(size: 120, weight: .heavy, design: .rounded).monospacedDigit())
                        .foregroundStyle(player.isPlaying ? (decay > 0.3 ? Color.black : .white) : .white)
                }
                .frame(maxWidth: 300, maxHeight: 300)
                .accessibilityLabel("Beat \(inBar + 1) of \(bpb), bar \(bar)")
                Spacer(minLength: 6)
                beatDots(bpb: bpb, current: inBar, decay: decay)
                if let ch = song.chords, !ch.isEmpty {
                    ChordLane(chords: ch, frame: frame, semis: song.state.semis, bpm: song.bpm, rate: song.state.tempo)
                        .padding(.top, 12)
                }
                lane(frame: frame, beatLen: beatLen, bpb: bpb)
                    .frame(height: 110)
                    .padding(.top, 12)
                bottomBar
            }
            .padding(.horizontal, 18)
        }
    }

    private func topBar(bpm: Double?) -> some View {
        HStack(spacing: 10) {
            Button { dismiss() } label: {
                Image(systemName: "xmark").font(.headline).frame(width: 40, height: 40).background(Circle().fill(.white.opacity(0.12)))
            }
            .accessibilityLabel("Close beat mode")
            VStack(alignment: .leading, spacing: 1) {
                Text(song.name).font(.headline).lineLimit(1)
                if let bpm {
                    let speed = song.state.tempo
                    Text("\(Int(bpm.rounded())) BPM · \(song.beatsPerBar)/4" + (abs(speed - 1) > 0.001 ? " · \(Int((speed * 100).rounded()))% speed = \(Int((bpm * speed).rounded())) BPM" : ""))
                        .font(.caption.monospacedDigit()).foregroundStyle(.white.opacity(0.6)).lineLimit(1)
                }
            }
            Spacer()
            if bpm != nil {
                Button { flash.toggle() } label: {
                    Image(systemName: flash ? "light.max" : "light.min").font(.headline)
                        .frame(width: 40, height: 40).background(Circle().fill(.white.opacity(flash ? 0.25 : 0.12)))
                }
                .accessibilityLabel(flash ? "Screen flash on" : "Screen flash off")
                Button { toggleClick() } label: {
                    Label(song.state.metroOn ? "Click on" : "Click off", systemImage: "metronome.fill").font(.subheadline.bold())
                        .padding(.horizontal, 12).frame(height: 36)
                        .background(Capsule().fill(song.state.metroOn ? Self.beat : Color.white.opacity(0.12)))
                        .foregroundStyle(song.state.metroOn ? .black : .white)
                }
            }
        }
        .padding(.top, 8)
    }

    private func beatDots(bpb: Int, current: Int, decay: Double) -> some View {
        HStack(spacing: bpb > 7 ? 6 : 12) {
            ForEach(0..<bpb, id: \.self) { k in
                let on = k == current
                let c = k == 0 ? Self.downbeat : Self.beat
                Circle()
                    .fill(on ? c : c.opacity(0.18))
                    .frame(width: k == 0 ? 26 : 20, height: k == 0 ? 26 : 20)
                    .scaleEffect(on && player.isPlaying ? 1 + 0.3 * decay : 1)
            }
        }
    }

    /// Upcoming hits of one part scroll from right to left and land on the line as they sound.
    private func lane(frame: Int64, beatLen: Double, bpb: Int) -> some View {
        let color = Color(hex: laneSource?.colorHex ?? 0xff7a45)
        return VStack(alignment: .leading, spacing: 6) {
            HStack {
                Menu {
                    if song.separated {
                        ForEach(Stem.displayOrder) { s in
                            Button { laneStem = s.rawValue } label: { Label(s.name, systemImage: s.rawValue == laneStem ? "checkmark" : "circle") }
                        }
                    }
                } label: {
                    HStack(spacing: 4) {
                        Text(laneSource.map { "\($0.name.uppercased()) HITS" } ?? "SONG HITS").font(.caption.bold()).foregroundStyle(color)
                        if song.separated { Image(systemName: "chevron.down").font(.caption2) }
                    }
                }
                .disabled(!song.separated)
                if loadingHits { ProgressView().controlSize(.mini) }
                Spacer()
            }
            Canvas { ctx, size in
                let rateFrames = kSampleRate * max(0.25, player.rate)
                let ahead = 3.0 * rateFrames, behind = 0.6 * rateFrames
                let hitX = size.width * 0.16
                let pxPerFrame = (size.width - hitX) / ahead
                func x(_ f: Double) -> Double { hitX + (f - Double(frame)) * pxPerFrame }
                // lane
                ctx.fill(Path(roundedRect: CGRect(origin: .zero, size: size), cornerRadius: 12), with: .color(.white.opacity(0.06)))
                // beat lines
                let first = Int(floor((Double(frame) - behind - Double(song.beatOffset)) / beatLen))
                let last = Int(ceil((Double(frame) + ahead - Double(song.beatOffset)) / beatLen))
                if first <= last {
                    for b in first...last {
                        let bx = x(Double(song.beatOffset) + Double(b) * beatLen)
                        guard bx >= 0, bx <= size.width else { continue }
                        let down = ((b % bpb) + bpb) % bpb == 0
                        ctx.fill(Path(CGRect(x: bx - (down ? 1.5 : 0.5), y: 6, width: down ? 3 : 1, height: size.height - 12)),
                                 with: .color(down ? Self.downbeat.opacity(0.7) : .white.opacity(0.2)))
                    }
                }
                // hits
                let lo = Int64(Double(frame) - behind), hi = Int64(Double(frame) + ahead)
                var i = hits.partitionIndex { $0 >= lo }
                while i < hits.count, hits[i] <= hi {
                    let hx = x(Double(hits[i]))
                    let d = abs(Double(hits[i] - frame)) / rateFrames
                    let now = d < 0.08
                    let past = hits[i] < frame
                    let r: Double = now ? 15 : 10
                    let rect = CGRect(x: hx - r, y: size.height / 2 - r, width: 2 * r, height: 2 * r)
                    ctx.fill(Path(ellipseIn: rect), with: .color(color.opacity(past && !now ? 0.25 : 1)))
                    if now { ctx.stroke(Path(ellipseIn: rect.insetBy(dx: -5, dy: -5)), with: .color(.white.opacity(0.8)), lineWidth: 2) }
                    i += 1
                }
                // the line where hits land
                ctx.fill(Path(CGRect(x: hitX - 2, y: 0, width: 4, height: size.height)), with: .color(.white))
            }
        }
    }

    private var bottomBar: some View {
        HStack(spacing: 26) {
            Button { player.seek(to: player.currentFrame - Int64(5 * kSampleRate)) } label: { Image(systemName: "gobackward.5").font(.title2) }
            Button {
                if player.isPlaying { player.pause() } else {
                    let c = song.state.countIn > 0 ? (beats: song.state.countIn, bpm: song.bpm ?? 100, beatsPerBar: song.beatsPerBar) : nil
                    player.play(countIn: c)
                }
            } label: {
                Image(systemName: player.isPlaying ? "pause.fill" : "play.fill").font(.system(size: 30, weight: .bold))
                    .frame(width: 76, height: 60).background(Capsule().fill(Self.downbeat)).foregroundStyle(.black)
            }
            Button { player.seek(to: player.currentFrame + Int64(5 * kSampleRate)) } label: { Image(systemName: "goforward.5").font(.title2) }
        }
        .padding(.vertical, 14)
    }

    // MARK: - hits

    private func loadHits() async {
        let key = "\(song.id)-\(laneSource?.rawValue ?? -1)"
        if let cached = HitCache.store[key] { hits = cached; return }
        loadingHits = true
        let url = laneSource.map { Paths.stem(song.id, $0.rawValue) } ?? Paths.original(song.id)
        let length = song.length
        let found = await Task.detached(priority: .userInitiated) { HitCache.find(url: url, length: length) }.value
        HitCache.store[key] = found
        hits = found
        loadingHits = false
    }
}

/// Note and hit onsets of a part, found once per song and part while the app runs.
enum HitCache {
    @MainActor static var store: [String: [Int64]] = [:]

    static func find(url: URL, length: Int64) -> [Int64] {
        guard length > 0, let x = try? GameScorer.readMono([url], from: 0, count: length) else { return [] }
        let f = GameScorer.features(x, rate: kSampleRate)
        return GameScorer.onsets(f, minRel: 0.08).map { Int64($0 * kSampleRate) }
    }
}

extension Array where Element == Int64 {
    /// First index whose element matches, for a sorted array.
    func partitionIndex(where pred: (Int64) -> Bool) -> Int {
        var lo = 0, hi = count
        while lo < hi {
            let mid = (lo + hi) / 2
            if pred(self[mid]) { hi = mid } else { lo = mid + 1 }
        }
        return lo
    }
}
