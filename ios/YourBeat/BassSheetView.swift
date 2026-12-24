import SwiftUI

/// The bass part as a page of music: standard notation, tab, or both, with a cursor that follows the song.
struct BassSheetView: View {
    let song: Song
    @ObservedObject var player: PlayerEngine

    enum Show: String, CaseIterable, Identifiable {
        case both, tab, notes
        var id: String { rawValue }
        var label: String { self == .both ? "Both" : self == .tab ? "Tab" : "Sheet music" }
    }

    @Environment(\.dismiss) private var dismiss
    @AppStorage("bassShow") private var show = Show.both
    @AppStorage("bassTuning") private var tuning = BassTuning.auto
    @State private var chart: BassChart?
    @State private var page: BassPage?
    @State private var working = false
    @State private var problem: String?
    @State private var currentLine = 0

    private static let accent = Color(hex: Stem.bass.colorHex)

    var body: some View {
        ZStack {
            Color(hex: 0x101318).ignoresSafeArea()
            VStack(spacing: 0) {
                topBar
                if let page, let chart {
                    Picker("Show", selection: $show) { ForEach(Show.allCases) { Text($0.label).tag($0) } }
                        .pickerStyle(.segmented).padding(.vertical, 10)
                    GeometryReader { geo in sheet(page, chart, width: geo.size.width) }
                    bottomBar
                } else {
                    Spacer()
                    message
                    Spacer()
                }
            }
            .padding(.horizontal, 14)
        }
        .foregroundStyle(.white)
        .preferredColorScheme(.dark)
        .onAppear { UIApplication.shared.isIdleTimerDisabled = true }
        .onDisappear { PlayerEngine.updateIdleTimer(playing: player.isPlaying) }
        .task {
            if let c = BassChart.load(song.id) { chart = c; rebuild() } else { await find() }
        }
        .onChange(of: tuning) { _, _ in rebuild() }
    }

    // MARK: - page

    private func sheet(_ page: BassPage, _ chart: BassChart, width: CGFloat) -> some View {
        let layout = BassLineLayout(page: page, width: width, show: show)
        let lines = (page.bars.count + layout.perLine - 1) / layout.perLine
        return ScrollViewReader { scroll in
            ScrollView {
                LazyVStack(spacing: 18) {
                    ForEach(0..<lines, id: \.self) { i in
                        line(i, layout: layout, chart: chart)
                            .id(i)
                    }
                    Text("Worked out by ear from the separated bass part, so expect some mistakes. For your own practice.")
                        .font(.caption).foregroundStyle(.white.opacity(0.5)).multilineTextAlignment(.center)
                        .padding(.vertical, 12)
                }
                .padding(.top, 4)
            }
            .background {
                // watches the song and moves the page a line at a time
                TimelineView(.periodic(from: .now, by: 0.1)) { t in
                    let l = layout.line(at: chart.position(of: player.audibleFrame), lines: lines)
                    Color.clear.onChange(of: t.date) { _, _ in if l != currentLine { currentLine = l } }
                }
            }
            .onChange(of: currentLine) { _, l in
                withAnimation(.easeInOut(duration: 0.35)) { scroll.scrollTo(l, anchor: UnitPoint(x: 0.5, y: 0.25)) }
            }
            .onChange(of: layout.perLine) { _, _ in scroll.scrollTo(currentLine, anchor: UnitPoint(x: 0.5, y: 0.25)) }
        }
    }

    private func line(_ i: Int, layout: BassLineLayout, chart: BassChart) -> some View {
        ZStack(alignment: .topLeading) {
            Canvas { ctx, _ in layout.draw(line: i, in: &ctx) }
            if i == currentLine {
                TimelineView(.animation(paused: !player.isPlaying)) { _ in
                    let pos = chart.position(of: player.audibleFrame)
                    if let x = layout.x(of: pos, line: i) {
                        Capsule().fill(Self.accent).frame(width: 3, height: layout.height)
                            .offset(x: x - 1.5)
                            .shadow(color: Self.accent.opacity(0.8), radius: 5)
                    }
                }
                .allowsHitTesting(false)
            }
        }
        .frame(height: layout.height)
        .frame(maxWidth: .infinity)
        .contentShape(Rectangle())
        .onTapGesture { p in
            if let beat = layout.beat(atX: p.x, line: i) { player.seek(to: chart.frame(at: beat)); currentLine = i }
        }
        .accessibilityLabel("Bars \(layout.firstBar(i)) to \(layout.firstBar(i) + layout.perLine - 1)")
    }

    // MARK: - controls

    private var topBar: some View {
        HStack(spacing: 10) {
            Button { dismiss() } label: {
                Image(systemName: "xmark").font(.headline).frame(width: 40, height: 40).background(Circle().fill(.white.opacity(0.12)))
            }
            .accessibilityLabel("Close bass music")
            VStack(alignment: .leading, spacing: 1) {
                Text(song.name).font(.headline).lineLimit(1)
                Text(page.map { "Bass · \($0.tuning.label)" } ?? "Bass").font(.caption).foregroundStyle(.white.opacity(0.6)).lineLimit(1)
            }
            Spacer()
            if chart != nil {
                Menu {
                    Picker("Bass", selection: $tuning) { ForEach(BassTuning.allCases) { Text($0.label).tag($0) } }
                    Section("Bar lines in the wrong place?") {
                        Button { shiftBars(1) } label: { Label("Move them one beat later", systemImage: "arrow.right") }
                        Button { shiftBars(-1) } label: { Label("Move them one beat earlier", systemImage: "arrow.left") }
                    }
                    Button { Task { await find() } } label: { Label("Find the notes again", systemImage: "arrow.clockwise") }
                } label: {
                    Image(systemName: "ellipsis").font(.headline).frame(width: 40, height: 40).background(Circle().fill(.white.opacity(0.12)))
                }
                .accessibilityLabel("Bass options")
            }
        }
        .padding(.top, 8)
    }

    private var message: some View {
        VStack(spacing: 12) {
            if working {
                ProgressView().controlSize(.large)
                Text("Listening to the bass…").font(.title3.bold())
                Text("Finding the notes and the beat. This takes a few seconds.").foregroundStyle(.white.opacity(0.7))
            } else if let problem {
                Image(systemName: "music.note").font(.system(size: 50)).foregroundStyle(Self.accent)
                Text(problem).foregroundStyle(.white.opacity(0.8))
                if song.bpm != nil { Button("Try again") { Task { await find() } }.buttonStyle(.borderedProminent) }
            }
        }
        .multilineTextAlignment(.center)
        .padding(30)
    }

    private var bottomBar: some View {
        HStack(spacing: 26) {
            Button { player.seek(to: player.currentFrame - Int64(5 * kSampleRate)) } label: { Image(systemName: "gobackward.5").font(.title2) }
                .accessibilityLabel("Back 5 seconds")
            Button {
                if player.isPlaying { player.pause() } else {
                    let c = song.state.countIn > 0 ? (beats: song.state.countIn, bpm: song.bpm ?? 100, beatsPerBar: song.beatsPerBar) : nil
                    player.play(countIn: c)
                }
            } label: {
                Image(systemName: player.isPlaying ? "pause.fill" : "play.fill").font(.system(size: 26, weight: .bold))
                    .frame(width: 76, height: 52).background(Capsule().fill(Self.accent)).foregroundStyle(.black)
            }
            .accessibilityLabel(player.isPlaying ? "Pause" : "Play")
            Button { player.seek(to: player.currentFrame + Int64(5 * kSampleRate)) } label: { Image(systemName: "goforward.5").font(.title2) }
                .accessibilityLabel("Forward 5 seconds")
        }
        .padding(.vertical, 10)
    }

    // MARK: - work

    private func find() async {
        guard !working else { return }
        guard let bpm = song.bpm, bpm > 0 else {
            problem = "This song has no tempo yet. Close this and use Detect tempo or Tap under Metronome and count-in, then come back."
            return
        }
        working = true; problem = nil; chart = nil; page = nil
        let id = song.id, len = song.length, bpb = song.beatsPerBar
        let one: Int64? = song.bpmSource == "you" ? song.beatOffset : nil
        let found = await Task.detached(priority: .userInitiated) {
            try? BassTranscriber.chart(songId: id, length: len, bpm: bpm, beatsPerBar: bpb, beatOne: one)
        }.value
        working = false
        if let c = found {
            c.save(id)
            chart = c
            rebuild()
        } else { problem = "YourBeat couldn't find a bass part to write down in this song." }
    }

    private func rebuild() { page = chart.map { BassPage(chart: $0, semitones: song.state.semis, tuning: tuning) } }

    private func shiftBars(_ by: Int) {
        guard var c = chart else { return }
        c.phase = BassTranscriber.mod(c.phase + by, c.beatsPerBar)
        c.save(song.id)
        chart = c
        rebuild()
    }
}

/// Everything about the music that doesn't depend on the size of the screen.
struct BassPage {
    let chart: BassChart
    let tuning: BassTuning
    let midi: [Int]          // as heard, with the Key setting applied
    let spots: [FretSpot]
    let key: Int
    let firstBar: Int
    let bars: [[ScoreItem]]
    /// Some bars are full of sixteenths, so bars need more room.
    let busy: Bool

    init(chart: BassChart, semitones: Int, tuning: BassTuning) {
        self.chart = chart
        midi = chart.notes.map { $0.midi + semitones }
        self.tuning = tuning.resolved(for: midi)
        spots = BassFingering.spots(midi, tuning: self.tuning)
        key = BassNotation.keySignature(zip(midi, chart.notes).map { (midi: $0, length: $1.end - $1.start) })
        let b = BassNotation.bars(chart)
        firstBar = b.first; bars = b.bars
        // many notes, or runs of sixteenths that would touch: give each bar more room
        busy = bars.filter { bar in
            bar.filter { $0.note != nil && !$0.tiedFromPrevious }.count > 8
                || zip(bar, bar.dropFirst()).contains { $0.note != nil && $1.note != nil && $0.length == 1 }
        }.count * 8 > bars.count
    }
}

/// Sizes and drawing for one line of the page.
struct BassLineLayout {
    let page: BassPage
    let width: CGFloat
    let show: BassSheetView.Show
    let perLine: Int
    let gutter: CGFloat
    let height: CGFloat

    private let gap: CGFloat = 9            // between staff lines
    private let tabGap: CGFloat = 13        // between strings
    private let ink = Color.white
    private var staffTop: CGFloat { 38 }
    private var staffBottom: CGFloat { staffTop + 4 * gap }
    private var strings: Int { page.tuning.open.count }
    private var tabTop: CGFloat { show == .tab ? 26 : staffBottom + 46 }
    private var tabBottom: CGFloat { tabTop + CGFloat(strings - 1) * tabGap }
    private var barWidth: CGFloat { (width - gutter) / CGFloat(perLine) }
    private var perBar: Int { page.chart.beatsPerBar * 4 }

    init(page: BassPage, width: CGFloat, show: BassSheetView.Show) {
        self.page = page; self.width = width; self.show = show
        gutter = show == .tab ? 24 : 34 + CGFloat(abs(page.key)) * 8
        let beats = CGFloat(page.chart.beatsPerBar)
        perLine = max(1, min(8, Int((width - gutter) / (beats * (page.busy ? 72 : 38)))))
        let tab = CGFloat(page.tuning.open.count - 1) * 13 + 14
        height = show == .tab ? 26 + tab : show == .notes ? 38 + 36 + 36 : 38 + 36 + 46 + tab
    }

    func firstBar(_ line: Int) -> Int { page.firstBar + line * perLine + 1 }

    // MARK: beats and places

    private func barPosition(_ beat: Double) -> Double { (beat - Double(page.chart.phase)) / Double(page.chart.beatsPerBar) - Double(page.firstBar) }

    func line(at beat: Double, lines: Int) -> Int { min(max(0, lines - 1), max(0, Int((barPosition(beat) / Double(perLine)).rounded(.down)))) }

    private func x(bar: Int, sixteenth: Double) -> CGFloat {
        let left: CGFloat = 13, right: CGFloat = 3
        return gutter + CGFloat(bar) * barWidth + left + CGFloat(sixteenth / Double(perBar)) * (barWidth - left - right)
    }

    /// Where the cursor goes on a line, or nil when the song is somewhere else.
    func x(of beat: Double, line: Int) -> CGFloat? {
        let p = barPosition(beat) - Double(line * perLine)
        guard p >= 0, p < Double(perLine) else { return nil }
        return x(bar: Int(p), sixteenth: (p - p.rounded(.down)) * Double(perBar))
    }

    /// The beat to jump to for a tap.
    func beat(atX px: CGFloat, line: Int) -> Double? {
        let b = min(perLine - 1, max(0, Int((px - gutter) / barWidth)))
        guard line * perLine + b < page.bars.count else { return nil }
        let inBar = Double((px - x(bar: b, sixteenth: 0)) / (barWidth - 16)) * Double(page.chart.beatsPerBar)
        let whole = min(Double(page.chart.beatsPerBar - 1), max(0, inBar.rounded(.down)))
        return Double((page.firstBar + line * perLine + b) * page.chart.beatsPerBar + page.chart.phase) + whole
    }

    // MARK: drawing

    func draw(line: Int, in ctx: inout GraphicsContext) {
        let from = line * perLine, to = min(page.bars.count, from + perLine)
        guard from < to else { return }
        let end = gutter + CGFloat(to - from) * barWidth
        let faint = ink.opacity(0.35)
        if show != .tab {
            for k in 0..<5 { rule(&ctx, 0, end, staffTop + CGFloat(k) * gap, faint) }
            bassClef(&ctx)
            signature(&ctx)
        }
        if show != .notes {
            for (k, name) in page.tuning.names.reversed().enumerated() {
                let y = tabTop + CGFloat(k) * tabGap
                rule(&ctx, 16, end, y, faint)
                ctx.draw(Text(name).font(.system(size: 10, weight: .semibold)).foregroundColor(ink.opacity(0.6)), at: CGPoint(x: 7, y: y))
            }
        }
        let top = show == .tab ? tabTop : staffTop, bottom = show == .notes ? staffBottom : tabBottom
        for b in 0...(to - from) {
            let bx = b == 0 && show != .tab ? 0 : gutter + CGFloat(b) * barWidth
            ctx.fill(Path(CGRect(x: bx - 0.5, y: top, width: 1.2, height: bottom - top)), with: .color(ink.opacity(0.6)))
            if b < to - from {
                ctx.draw(Text("\(page.firstBar + from + b + 1)").font(.system(size: 10).monospacedDigit()).foregroundColor(ink.opacity(0.45)),
                         at: CGPoint(x: gutter + CGFloat(b) * barWidth + 4, y: 6), anchor: .leading)
                if show != .tab { staffBar(&ctx, page.bars[from + b], bar: b) }
                if show != .notes { tabBar(&ctx, page.bars[from + b], bar: b) }
            }
        }
    }

    private func rule(_ ctx: inout GraphicsContext, _ a: CGFloat, _ b: CGFloat, _ y: CGFloat, _ c: Color) {
        ctx.fill(Path(CGRect(x: a, y: y - 0.4, width: b - a, height: 0.8)), with: .color(c))
    }

    private func tabBar(_ ctx: inout GraphicsContext, _ items: [ScoreItem], bar: Int) {
        for it in items {
            guard let n = it.note, !it.tiedFromPrevious else { continue }
            let s = page.spots[n]
            let p = CGPoint(x: x(bar: bar, sixteenth: Double(it.at)), y: tabTop + CGFloat(strings - 1 - s.string) * tabGap)
            let wide: CGFloat = s.fret > 9 ? 17 : 11
            // a gap in the string behind the number
            ctx.fill(Path(CGRect(x: p.x - wide / 2, y: p.y - 6, width: wide, height: 12)), with: .color(Color(hex: 0x101318)))
            ctx.draw(Text("\(s.fret)").font(.system(size: 14, weight: .bold, design: .rounded).monospacedDigit()).foregroundColor(ink), at: p)
        }
    }

    /// Staff steps above the bottom line for a pitch. Bass is written an octave above how it sounds; the bottom line is a written G2.
    private func step(_ s: (letter: Int, accidental: Int, octave: Int)) -> Int { (s.octave + 1) * 7 + s.letter - (2 * 7 + 4) }
    private func y(_ step: Int) -> CGFloat { staffBottom - CGFloat(step) * gap / 2 }

    private func staffBar(_ ctx: inout GraphicsContext, _ items: [ScoreItem], bar: Int) {
        var altered: [Int: Int] = [:]  // accidentals already shown in this bar, by staff step
        let inKey = Set(BassNotation.signatureLetters(page.key))
        let keyMark = page.key >= 0 ? 1 : -1
        struct Drawn { var item: ScoreItem; var x: CGFloat; var y: CGFloat; var step: Int }
        var drawn: [Drawn] = []
        for it in items {
            let px = x(bar: bar, sixteenth: Double(it.at))
            guard let n = it.note else { rest(&ctx, it, bar: bar, x: px); continue }
            let s = BassNotation.spell(page.midi[n], key: page.key), st = step(s)
            let py = y(st)
            // ledger lines
            if st <= -2 { for k in stride(from: -2, through: st, by: -2) { rule(&ctx, px - 8, px + 8, y(k), ink.opacity(0.7)) } }
            if st >= 10 { for k in stride(from: 10, through: st, by: 2) { rule(&ctx, px - 8, px + 8, y(k), ink.opacity(0.7)) } }
            let expected = altered[st] ?? (inKey.contains(s.letter) ? keyMark : 0)
            if s.accidental != expected, !it.tiedFromPrevious {
                let mark = s.accidental == 1 ? "♯" : s.accidental == -1 ? "♭" : "♮"
                ctx.draw(Text(mark).font(.system(size: 15)).foregroundColor(ink), at: CGPoint(x: px - 10, y: py - (s.accidental == -1 ? 2 : 0)))
                altered[st] = s.accidental
            }
            head(&ctx, CGPoint(x: px, y: py), hollow: it.length >= 8)
            if [3, 6, 12].contains(it.length) {
                let up: CGFloat = st % 2 == 0 ? gap / 2 : 0  // dots sit in spaces
                ctx.fill(Path(ellipseIn: CGRect(x: px + 8, y: py - up - 1.5, width: 3, height: 3)), with: .color(ink))
            }
            if it.tiedToNext {
                let nx = it.at + it.length >= perBar ? gutter + CGFloat(bar + 1) * barWidth + 8 : x(bar: bar, sixteenth: Double(it.at + it.length)) - 5
                tie(&ctx, from: CGPoint(x: px + 5, y: py), to: nx, below: st >= 4 ? false : true)
            }
            if it.length < 16 { drawn.append(Drawn(item: it, x: px, y: py, step: st)) }
        }
        // stems, with a beam for short notes that share a beat
        var i = 0
        while i < drawn.count {
            var j = i
            if drawn[i].item.length < 4 {
                while j + 1 < drawn.count, drawn[j + 1].item.length < 4, drawn[j + 1].item.at / 4 == drawn[i].item.at / 4,
                      drawn[j + 1].item.at == drawn[j].item.at + drawn[j].item.length { j += 1 }
            }
            let group = Array(drawn[i...j])
            let far = group.max { abs($0.step - 4) < abs($1.step - 4) }!
            let up = far.step < 4
            let side: CGFloat = up ? 5 : -5
            let reach: CGFloat = 27
            if group.count == 1 {
                let d = group[0], tip = up ? min(d.y - reach, y(4)) : max(d.y + reach, y(4))
                stroke(&ctx, CGPoint(x: d.x + side, y: d.y), CGPoint(x: d.x + side, y: tip), 1.2)
                let flags = d.item.length < 2 ? 2 : d.item.length < 4 ? 1 : 0
                for f in 0..<flags { flag(&ctx, CGPoint(x: d.x + side, y: tip + CGFloat(f) * (up ? 6 : -6)), up: up) }
            } else {
                let tip = up ? group.map(\.y).min()! - reach + 3 : group.map(\.y).max()! + reach - 3
                for d in group { stroke(&ctx, CGPoint(x: d.x + side, y: d.y), CGPoint(x: d.x + side, y: tip), 1.2) }
                beam(&ctx, group[0].x + side, group[group.count - 1].x + side, tip, up)
                // sixteenths get a second beam, joined to a neighbour or as a stub
                let second = tip + (up ? 5 : -5)
                for (k, d) in group.enumerated() where d.item.length == 1 {
                    if k + 1 < group.count, group[k + 1].item.length == 1 { beam(&ctx, d.x + side, group[k + 1].x + side, second, up) }
                    else if k == 0 { beam(&ctx, d.x + side, d.x + side + 6, second, up) }
                    else if group[k - 1].item.length != 1 { beam(&ctx, d.x + side - 6, d.x + side, second, up) }
                }
            }
            i = j + 1
        }
    }

    private func stroke(_ ctx: inout GraphicsContext, _ a: CGPoint, _ b: CGPoint, _ w: CGFloat) {
        ctx.stroke(Path { $0.move(to: a); $0.addLine(to: b) }, with: .color(ink), lineWidth: w)
    }

    private func beam(_ ctx: inout GraphicsContext, _ a: CGFloat, _ b: CGFloat, _ y: CGFloat, _ up: Bool) {
        ctx.fill(Path(CGRect(x: a - 0.6, y: up ? y : y - 3.4, width: b - a + 1.2, height: 3.4)), with: .color(ink))
    }

    private func head(_ ctx: inout GraphicsContext, _ p: CGPoint, hollow: Bool) {
        let turn = CGAffineTransform(translationX: p.x, y: p.y).rotated(by: -0.35)
        let oval = Path(ellipseIn: CGRect(x: -5.4, y: -3.9, width: 10.8, height: 7.8)).applying(turn)
        if hollow {
            ctx.stroke(Path(ellipseIn: CGRect(x: -4.6, y: -3.2, width: 9.2, height: 6.4)).applying(turn), with: .color(ink), lineWidth: 1.6)
        } else { ctx.fill(oval, with: .color(ink)) }
    }

    private func flag(_ ctx: inout GraphicsContext, _ p: CGPoint, up: Bool) {
        let d: CGFloat = up ? 1 : -1
        ctx.stroke(Path {
            $0.move(to: p)
            $0.addCurve(to: CGPoint(x: p.x + 6, y: p.y + 14 * d), control1: CGPoint(x: p.x + 1, y: p.y + 6 * d), control2: CGPoint(x: p.x + 9, y: p.y + 7 * d))
        }, with: .color(ink), lineWidth: 1.8)
    }

    private func tie(_ ctx: inout GraphicsContext, from p: CGPoint, to x: CGFloat, below: Bool) {
        let d: CGFloat = below ? 1 : -1, y = p.y + 6 * d
        ctx.stroke(Path {
            $0.move(to: CGPoint(x: p.x, y: y))
            $0.addQuadCurve(to: CGPoint(x: x, y: y), control: CGPoint(x: (p.x + x) / 2, y: y + 7 * d))
        }, with: .color(ink), lineWidth: 1.2)
    }

    private func rest(_ ctx: inout GraphicsContext, _ it: ScoreItem, bar: Int, x px: CGFloat) {
        let ink = self.ink.opacity(0.75)
        if it.length == perBar || it.length >= 8 {
            // whole-bar rest hangs from the fourth line in the middle; a half rest sits on the third
            let whole = it.length == perBar || it.length == 16
            let cx = whole ? gutter + (CGFloat(bar) + 0.5) * barWidth : px
            ctx.fill(Path(CGRect(x: cx - 5, y: whole ? staffTop + gap : staffTop + 2 * gap - 4, width: 10, height: 4)), with: .color(ink))
        } else if it.length >= 4 {
            let c = staffTop + 2 * gap
            ctx.stroke(Path {
                $0.move(to: CGPoint(x: px - 2.5, y: c - 12))
                $0.addLine(to: CGPoint(x: px + 3, y: c - 5))
                $0.addLine(to: CGPoint(x: px - 2, y: c))
                $0.addLine(to: CGPoint(x: px + 3.5, y: c + 6))
                $0.addQuadCurve(to: CGPoint(x: px + 1, y: c + 12), control: CGPoint(x: px - 6, y: c + 4))
            }, with: .color(ink), style: StrokeStyle(lineWidth: 2, lineJoin: .round))
        } else {
            for f in 0..<(it.length == 1 ? 2 : 1) {
                let c = staffTop + (1.5 + CGFloat(f)) * gap
                ctx.fill(Path(ellipseIn: CGRect(x: px - 5, y: c - 2, width: 4, height: 4)), with: .color(ink))
                ctx.stroke(Path {
                    $0.move(to: CGPoint(x: px - 4, y: c + 1.5))
                    $0.addQuadCurve(to: CGPoint(x: px + 4, y: c - 2), control: CGPoint(x: px + 1, y: c + 3))
                }, with: .color(ink), lineWidth: 1.2)
            }
            let c = staffTop + 1.5 * gap
            ctx.stroke(Path { $0.move(to: CGPoint(x: px + 4, y: c - 2)); $0.addLine(to: CGPoint(x: px, y: c + (it.length == 1 ? 22 : 14))) }, with: .color(ink), lineWidth: 1.2)
            if it.length == 3 { ctx.fill(Path(ellipseIn: CGRect(x: px + 7, y: c - 1.5, width: 3, height: 3)), with: .color(ink)) }
        }
    }

    private func bassClef(_ ctx: inout GraphicsContext) {
        let f = staffTop + gap  // the F line, second from the top
        ctx.fill(Path(ellipseIn: CGRect(x: 6, y: f - 2.8, width: 5.6, height: 5.6)), with: .color(ink))
        ctx.stroke(Path {
            $0.move(to: CGPoint(x: 7, y: f - 1))
            $0.addCurve(to: CGPoint(x: 20, y: f), control1: CGPoint(x: 7, y: f - 12), control2: CGPoint(x: 20, y: f - 12))
            $0.addCurve(to: CGPoint(x: 5, y: f + 2.4 * gap), control1: CGPoint(x: 20, y: f + gap), control2: CGPoint(x: 13, y: f + 2 * gap))
        }, with: .color(ink), style: StrokeStyle(lineWidth: 2.4, lineCap: .round))
        for d in [-0.5, 0.5] as [CGFloat] { ctx.fill(Path(ellipseIn: CGRect(x: 23.5, y: f + d * gap - 1.5, width: 3, height: 3)), with: .color(ink)) }
    }

    private func signature(_ ctx: inout GraphicsContext) {
        // staff steps where a bass clef key signature puts each mark
        let sharps = [6, 3, 7, 4, 1, 5, 2], flats = [2, 5, 1, 4, 0, 3, -1]
        let steps = page.key >= 0 ? sharps.prefix(page.key) : flats.prefix(-page.key)
        for (k, s) in steps.enumerated() {
            ctx.draw(Text(page.key >= 0 ? "♯" : "♭").font(.system(size: 15)).foregroundColor(ink),
                     at: CGPoint(x: 33 + CGFloat(k) * 8, y: y(s) - (page.key >= 0 ? 0 : 2)))
        }
    }
}
