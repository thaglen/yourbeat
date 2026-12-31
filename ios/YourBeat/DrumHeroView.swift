import SwiftUI

/// Where a drum's notes fall. The kick has no lane: it's a bar across all of them, as it's played with the foot.
private enum HeroLane: Int, CaseIterable {
    case crash, hat, snare, tom, floor

    init?(_ d: Drum) {
        switch d {
        case .kick: return nil
        case .crash: self = .crash
        case .closedHat, .openHat: self = .hat
        case .snare: self = .snare
        case .highTom, .midTom: self = .tom
        case .floorTom: self = .floor
        }
    }
    var name: String { ["Crash", "Hi-hat", "Snare", "Tom", "Floor tom"][rawValue] }
    var color: Color { Color(hex: [0x1dd1a1, 0xfeca57, 0xff5b5b, 0x54a0ff, 0xa29bfe][rawValue]) }
    var isCymbal: Bool { self == .crash || self == .hat }
}

/// Drum Hero: notes for each drum fall down the lanes and reach the rhythm bar when it's time to play them.
/// During a take the drums are muted, and the notes you hit light up.
struct DrumHeroView: View {
    let song: Song
    @ObservedObject var player: PlayerEngine
    @ObservedObject var game: GameController
    let allTakes: [GameTake]
    @Binding var offsetMs: Int
    var onResult: (GameResult) -> Void
    var onPractice: (Int64, Int64) -> Void

    @Environment(\.dismiss) private var dismiss
    @AppStorage("heroLevel") private var levelRaw = HeroLevel.full.rawValue
    @AppStorage("heroAhead") private var ahead = 2.0            // seconds a note takes to fall
    @AppStorage("heroLeftHanded") private var leftHanded = false
    @State private var chart: DrumChart?
    @State private var notes: [DrumMoment] = []
    @State private var problem: String?
    @State private var showHelp = false
    @State private var showSettings = false
    @State private var grid: ScoreGrid?
    @ObservedObject private var midi = MidiDrums.shared

    private static let kick = Color(hex: 0xff7a45)
    private var level: HeroLevel { HeroLevel(rawValue: levelRaw) ?? .full }
    private var busy: Bool { game.state != .idle }

    private var lanes: [HeroLane] {
        let used = Set(notes.flatMap(\.drums).compactMap { HeroLane($0) })
        let l = HeroLane.allCases.filter { used.contains($0) || $0 == .snare || ($0 == .hat && level == .full) }
        return leftHanded ? l.reversed() : l
    }

    var body: some View {
        ZStack {
            LinearGradient(colors: [Color(hex: 0x1a1030), .black], startPoint: .top, endPoint: .bottom).ignoresSafeArea()
            VStack(spacing: 0) {
                topBar
                if let problem {
                    Spacer()
                    Text(problem).multilineTextAlignment(.center).foregroundStyle(.white.opacity(0.8)).padding(30)
                    Spacer()
                } else if chart == nil {
                    Spacer()
                    ProgressView().controlSize(.large).tint(.white)
                    Text("Finding the notes for each drum…").foregroundStyle(.white.opacity(0.7)).padding(.top, 12)
                    Spacer()
                } else {
                    TimelineView(.animation(paused: !player.isPlaying)) { _ in highway }
                        .frame(maxWidth: 640)
                }
                controls
            }
            .padding(.horizontal, 14)
        }
        .foregroundStyle(.white)
        .preferredColorScheme(.dark)
        .statusBarHidden()
        .persistentSystemOverlays(.hidden)
        .onAppear { UIApplication.shared.isIdleTimerDisabled = true; midi.start() }
        .sheet(isPresented: $showSettings) { DrumHeroSettings(offsetMs: $offsetMs) }
        .onDisappear { PlayerEngine.updateIdleTimer(playing: player.isPlaying) }
        .onChange(of: levelRaw) { _, _ in notes = chart?.moments(level) ?? [] }
        .task { await load() }
        .sheet(item: $game.result) { r in
            GameResultView(result: r, offsetMs: $offsetMs, onPractice: onPractice).onDisappear { onResult(r) }
        }
        .alert("How Drum Hero works", isPresented: $showHelp) { Button("OK", role: .cancel) {} } message: {
            Text("Hit each drum when its note reaches the bright bar. The wide orange bars are the kick. Round notes are cymbals, and a ring is an open hi-hat.\n\nStart a take to mute the song's drums and get a score. With an electronic kit, plug its USB port into the iPhone and every hit is recognized exactly. Otherwise the phone listens through its mic, so put it near your kit and use headphones if you can.\n\nIf the notes don't line up with what you hear, set the sound delay in the settings.\n\nThe notes are found by listening to the song, so expect a few wrong ones, mostly on toms and fast hi-hats. A ride cymbal shows up as hi-hat.")
        }
    }

    private func load() async {
        let id = song.id, length = song.length
        let r = await Task.detached(priority: .userInitiated) { Result { try DrumChart.find(id, length: length) } }.value
        switch r {
        case .success(let c) where c.moments.isEmpty: problem = "YourBeat couldn't find any drums in this song."
        case .success(let c): chart = c; notes = c.moments(level)
        case .failure(let e): problem = "YourBeat couldn't read the drum part: \(e.localizedDescription)"
        }
        if let c = chart, let bpm = song.bpm, bpm > 0, !c.moments.isEmpty {
            // the bar lines follow the band, which rarely keeps exactly the same tempo for a whole song
            let ask = ScoreFinder.Request(songId: id, length: length, bpm: bpm, beatsPerBar: song.beatsPerBar, beatOffset: song.beatOffset,
                                          beatOneIsYours: song.bpmSource == "you")
            grid = await Task.detached(priority: .utility) { try? ScoreFinder.find(.drums, ask).grid }.value
        }
        if DemoSeed.hero { game.showDemo(notes, at: player.currentFrame) }
    }

    // MARK: - bars above and below

    private var topBar: some View {
        HStack(spacing: 10) {
            Button { if game.state == .listening { game.finish() } else { player.pause(); dismiss() } } label: {
                Image(systemName: "xmark").font(.headline).frame(width: 40, height: 40).background(Circle().fill(.white.opacity(0.12)))
            }
            .disabled(game.state == .scoring || game.state == .preparing)
            .accessibilityLabel(game.state == .listening ? "Stop and score" : "Close Drum Hero")
            VStack(alignment: .leading, spacing: 1) {
                Text(song.name).font(.headline).lineLimit(1)
                let speed = song.state.tempo
                Text(level.name + (midi.isConnected ? " · kit plugged in" : "") + (abs(speed - 1) > 0.001 ? " · \(Int((speed * 100).rounded()))% speed" : "")
                     + (song.bestScores?[level.scoreName].map { " · best \($0)" } ?? ""))
                    .font(.caption.monospacedDigit()).foregroundStyle(.white.opacity(0.6)).lineLimit(1)
            }
            Spacer()
            Button { showHelp = true } label: {
                Image(systemName: "questionmark").font(.headline).frame(width: 40, height: 40).background(Circle().fill(.white.opacity(0.12)))
            }
            .accessibilityLabel("How Drum Hero works")
            Button { showSettings = true } label: {
                Image(systemName: "slider.horizontal.3").font(.headline).frame(width: 40, height: 40).background(Circle().fill(.white.opacity(0.12)))
            }
            .disabled(busy)
            .accessibilityLabel("Drum Hero settings")
        }
        .padding(.vertical, 8)
    }

    @ViewBuilder private var controls: some View {
        VStack(spacing: 10) {
            if let p = game.problem { Text(p).font(.footnote).foregroundStyle(Color(hex: 0xff8a8a)).multilineTextAlignment(.center) }
            switch game.state {
            case .idle:
                Picker("Drums", selection: $levelRaw) {
                    ForEach(HeroLevel.allCases) { Text($0.name).tag($0.rawValue) }
                }
                .pickerStyle(.segmented)
                HStack(spacing: 12) {
                    small("backward.end.fill", "Back to the start") { player.seek(to: song.state.loopOn ? (song.state.loopA ?? 0) : 0) }
                    small(player.isPlaying ? "pause.fill" : "play.fill", player.isPlaying ? "Pause" : "Watch and listen") {
                        if player.isPlaying { player.pause() } else { player.play(countIn: nil) }
                    }
                    Button {
                        // there's always a count-in, to get your sticks up
                        let c = (beats: max(song.beatsPerBar, song.state.countIn), bpm: song.bpm ?? 100, beatsPerBar: song.beatsPerBar)
                        Task { await game.start(stem: .drums, song: song, allTakes: allTakes, player: player, countIn: c, level: level) }
                    } label: {
                        Label("Start a take", systemImage: "gamecontroller.fill").font(.headline).frame(maxWidth: .infinity).frame(height: 50)
                            .background(Capsule().fill(Self.kick)).foregroundStyle(.black)
                    }
                    .disabled(notes.isEmpty)
                }
            case .preparing:
                HStack { ProgressView().tint(.white); Text("Getting ready…") }.frame(height: 50)
            case .listening:
                Button { game.finish() } label: {
                    Label("Stop and score", systemImage: "stop.fill").font(.headline).frame(maxWidth: .infinity).frame(height: 50)
                        .background(Capsule().fill(.red))
                }
            case .scoring:
                HStack { ProgressView().tint(.white); Text("Scoring your take…") }.frame(height: 50)
            }
        }
        .padding(.vertical, 10)
    }

    private func small(_ icon: String, _ label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon).font(.title3).frame(width: 54, height: 50).background(Capsule().fill(.white.opacity(0.14)))
        }
        .accessibilityLabel(label)
    }

    // MARK: - the lanes

    private var highway: some View {
        let waiting = player.countInLeft
        let start = player.heardFrame - (player.isPlaying ? Int64(Double(offsetMs) / 1000 * kSampleRate * player.rate) : 0)
        let judge = game.state == .idle && !DemoSeed.hero ? nil : game.judge
        return Canvas { ctx, size in
            draw(&ctx, size, frame: start - waiting, songFrom: waiting > 0 ? player.currentFrame : nil, judge: judge)
        }
        .overlay(alignment: .top) {
            if waiting > 0 {
                let beat = 60 / (song.bpm ?? 100) * kSampleRate
                Text("\(max(1, Int((Double(waiting) / beat).rounded(.up))))")
                    .font(.system(size: 110, weight: .heavy, design: .rounded)).foregroundStyle(Self.kick).padding(.top, 60)
            }
        }
        .overlay(alignment: .topLeading) { if let judge { score(judge) } }
        .accessibilityElement()
        .accessibilityLabel("Falling drum notes")
    }

    private func score(_ j: DrumJudge) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("\(j.combo)").font(.system(size: 40, weight: .heavy, design: .rounded).monospacedDigit())
                .foregroundStyle(j.combo >= 10 ? Self.kick : .white)
            Text("IN A ROW").font(.caption2.bold()).foregroundStyle(.white.opacity(0.6))
            if j.hits + j.misses > 0 {
                Text("\(j.hits * 100 / (j.hits + j.misses))%").font(.headline.monospacedDigit()).padding(.top, 6)
                Text("HIT").font(.caption2.bold()).foregroundStyle(.white.opacity(0.6))
            }
        }
        .padding(.top, 8)
    }

    /// How the lanes are laid out, seen at an angle: far away at the top, close by at the bottom.
    private struct Road {
        let size: CGSize
        let count: Int
        var barY: CGFloat { size.height - 54 }
        static let depth = 1.1
        /// `z`: 0 at the rhythm bar, 1 at the far end, below 0 once it's past.
        func scale(_ z: Double) -> CGFloat { CGFloat(1 / (1 + Self.depth * max(z, -0.25))) }
        func y(_ z: Double) -> CGFloat { let far = scale(1); return barY * (scale(z) - far) / (1 - far) }
        /// `lane` 0 is the left edge and `count` the right one.
        func x(_ lane: Double, _ z: Double) -> CGFloat {
            size.width / 2 + CGFloat(lane - Double(count) / 2) * (size.width * 0.94 / CGFloat(count)) * scale(z)
        }
        func strip(_ a: Double, _ b: Double, _ near: Double, _ far: Double) -> Path {
            Path { p in
                p.move(to: CGPoint(x: x(a, near), y: y(near))); p.addLine(to: CGPoint(x: x(b, near), y: y(near)))
                p.addLine(to: CGPoint(x: x(b, far), y: y(far))); p.addLine(to: CGPoint(x: x(a, far), y: y(far)))
                p.closeSubpath()
            }
        }
    }

    private func draw(_ ctx: inout GraphicsContext, _ size: CGSize, frame: Int64, songFrom: Int64?, judge: DrumJudge?) {
        let lanes = self.lanes, road = Road(size: size, count: lanes.count), n = Double(lanes.count)
        let second = kSampleRate * max(0.25, player.rate)
        let reach = ahead * second
        func z(_ f: Int64) -> Double { Double(f - frame) / reach }
        let nearest = -0.2

        // the road
        for (k, l) in lanes.enumerated() {
            ctx.fill(road.strip(Double(k), Double(k) + 1, nearest, 1),
                     with: .linearGradient(Gradient(colors: [l.color.opacity(0.03), l.color.opacity(0.2)]), startPoint: .zero, endPoint: CGPoint(x: 0, y: road.barY)))
        }
        for k in 0...lanes.count {
            var p = Path()
            p.move(to: CGPoint(x: road.x(Double(k), nearest), y: road.y(nearest))); p.addLine(to: CGPoint(x: road.x(Double(k), 1), y: road.y(1)))
            ctx.stroke(p, with: .color(.white.opacity(0.16)), lineWidth: 1)
        }
        // beats and bars
        if let grid {
            let from = frame + Int64(nearest * reach), to = frame + Int64(reach)
            var k = grid.beats.partitionIndex { $0 >= from }
            while k < grid.beats.count, grid.beats[k] <= to {
                let at = z(grid.beats[k]), bar = ScoreFinder.mod(k - grid.phase, grid.beatsPerBar) == 0
                var p = Path()
                p.move(to: CGPoint(x: road.x(0, at), y: road.y(at))); p.addLine(to: CGPoint(x: road.x(n, at), y: road.y(at)))
                ctx.stroke(p, with: .color(.white.opacity(bar ? 0.45 : 0.14)), lineWidth: bar ? 2 : 1)
                k += 1
            }
        }

        rhythmBar(&ctx, road, lanes)

        // the notes, far ones first so near ones lie on top; when a loop is about to start over, its first notes follow on
        let loop = player.loopRange.flatMap { frame < $0.b ? $0 : nil }
        let last = frame + Int64(reach)
        if let loop, last > loop.b {
            fall(&ctx, road, lanes, from: loop.a, to: min(loop.b, loop.a + last - loop.b), z: { z($0 + loop.b - loop.a) }, judge: nil)
        }
        fall(&ctx, road, lanes, from: max(songFrom ?? .min, frame + Int64(nearest * reach)), to: min(last, loop?.b ?? .max), z: z, judge: judge)

        // flashes where a drum was hit: yours in a take, otherwise the song's
        func flash(_ d: Drum, _ age: Double) {
            guard age >= 0, age < 0.25 else { return }
            let t = age / 0.25
            guard let l = HeroLane(d), let k = lanes.firstIndex(of: l) else {
                if d == .kick { ctx.fill(road.strip(0, n, -0.035, 0.035), with: .color(Self.kick.opacity(0.8 * (1 - t)))) }
                return
            }
            let w = size.width * 0.94 / CGFloat(n), r = w * (0.35 + 0.3 * t)
            let c = CGPoint(x: road.x(Double(k) + 0.5, 0), y: road.barY)
            ctx.fill(Path(ellipseIn: CGRect(x: c.x - r, y: c.y - r, width: 2 * r, height: 2 * r)), with: .color(l.color.opacity(0.55 * (1 - t))))
            ctx.stroke(Path(ellipseIn: CGRect(x: c.x - r, y: c.y - r, width: 2 * r, height: 2 * r)), with: .color(.white.opacity(0.9 * (1 - t))), lineWidth: 2)
        }
        if let judge {
            for (d, at) in judge.flashes { flash(d, Double(player.currentFrame - at) / second) }
            if let l = judge.latest, judge.moments.indices.contains(l.index) {
                let age = Double(frame - judge.moments[l.index].frame) / second
                if age < 1 {
                    let color: Color = l.verdict == .missed ? .gray : l.verdict.label == "PERFECT" ? .green : l.verdict.label == "GOOD" ? Color(hex: 0x1dd1a1) : .yellow
                    ctx.draw(Text(l.verdict.label).font(.system(size: 30, weight: .heavy, design: .rounded)).foregroundColor(color.opacity(min(1, 2 * (1 - age)))),
                             at: CGPoint(x: size.width / 2, y: road.barY - 74))
                }
            }
        } else if player.isPlaying {
            var i = DrumJudge.index(notes, frame - Int64(0.25 * second))
            while i < notes.count, notes[i].frame <= frame { notes[i].drums.forEach { flash($0, Double(frame - notes[i].frame) / second) }; i += 1 }
        }
    }

    private func rhythmBar(_ ctx: inout GraphicsContext, _ road: Road, _ lanes: [HeroLane]) {
        let loud = game.state == .listening ? Double(min(1, game.level * 1.5)) : 0
        let left = road.x(0, 0), right = road.x(Double(lanes.count), 0)
        let bar = CGRect(x: left - 6, y: road.barY - 5, width: right - left + 12, height: 10)
        ctx.fill(Path(roundedRect: bar.insetBy(dx: -4, dy: -6 - 8 * loud), cornerRadius: 12), with: .color(.white.opacity(0.12 + 0.25 * loud)))
        ctx.fill(Path(roundedRect: bar, cornerRadius: 5), with: .color(.white))
        let w = (right - left) / CGFloat(lanes.count)
        for (k, l) in lanes.enumerated() {
            let c = CGPoint(x: road.x(Double(k) + 0.5, 0), y: road.barY), r = w * 0.3
            ctx.stroke(Path(ellipseIn: CGRect(x: c.x - r, y: c.y - r * 0.55, width: 2 * r, height: 1.1 * r)), with: .color(l.color), lineWidth: 3)
            ctx.draw(Text(l.name).font(.caption.bold()).foregroundColor(l.color), at: CGPoint(x: c.x, y: road.barY + 40))
        }
    }

    private func fall(_ ctx: inout GraphicsContext, _ road: Road, _ lanes: [HeroLane], from: Int64, to: Int64, z: (Int64) -> Double, judge: DrumJudge?) {
        let a = DrumJudge.index(notes, from), n = Double(lanes.count)
        var i = DrumJudge.index(notes, to) - 1
        while i >= a {
            let m = notes[i], at = z(m.frame), s = road.scale(at), y = road.y(at)
            let missed = judge?.verdicts[i] == .missed, played = judge?.played[i] ?? []
            let fade = at > 0.85 ? (1 - at) / 0.15 : at < 0 ? max(0, 1 + at * 5) : 1
            func shade(_ c: Color) -> Color { missed ? .gray.opacity(0.5 * fade) : c.opacity(fade) }
            if m.drums.contains(.kick), !played.contains(.kick) {
                let h = 11 * s, bar = CGRect(x: road.x(0, at), y: y - h / 2, width: road.x(n, at) - road.x(0, at), height: h)
                ctx.fill(Path(roundedRect: bar, cornerRadius: h / 2), with: .color(shade(Self.kick)))
            }
            for d in m.drums where !played.contains(d.group) {
                guard let l = HeroLane(d), let k = lanes.firstIndex(of: l) else { continue }
                let w = (road.x(1, at) - road.x(0, at)) * 0.78, h = (l.isCymbal ? 0.5 : 0.36) * w, x = road.x(Double(k) + 0.5, at)
                let box = CGRect(x: x - w / 2, y: y - h / 2, width: w, height: h)
                let shape = l.isCymbal ? Path(ellipseIn: box) : Path(roundedRect: box, cornerRadius: h * 0.35)
                if d == .openHat {
                    ctx.stroke(Path(ellipseIn: box.insetBy(dx: 2.5 * s, dy: 2.5 * s)), with: .color(shade(l.color)), lineWidth: 5 * s)
                } else {
                    ctx.fill(shape, with: .color(shade(l.color)))
                    ctx.stroke(shape, with: .color(.white.opacity((missed ? 0.2 : 0.85) * fade)), lineWidth: 1.5 * s)
                }
            }
            i -= 1
        }
    }
}
