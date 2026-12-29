import SwiftUI

/// A written part as a page of music: standard notation, tab, or both, with a cursor that follows the song.
struct ScoreSheetView: View {
    let song: Song
    let part: ScorePart
    @ObservedObject var player: PlayerEngine

    enum Show: String, CaseIterable, Identifiable {
        case both, tab, notes
        var id: String { rawValue }
        var label: String { self == .both ? "Both" : self == .tab ? "Tab" : "Sheet music" }
    }

    @Environment(\.dismiss) private var dismiss
    @AppStorage("bassShow") private var show = Show.both
    @AppStorage("bassTuning") private var bassTuning = BassTuning.auto
    @AppStorage("guitarTuning") private var guitarTuning = GuitarTuning.auto
    @State private var grid: ScoreGrid?
    @State private var chart: ScoreChart?
    @State private var page: ScorePage?
    @State private var working = false
    @State private var problem: String?
    @State private var currentLine = 0

    private var accent: Color { Color(hex: part.stem.colorHex) }
    private var word: String { part.name.lowercased() }

    var body: some View {
        ZStack {
            Color(hex: 0x101318).ignoresSafeArea()
            VStack(spacing: 0) {
                topBar
                if let page {
                    Picker("Show", selection: $show) { ForEach(Show.allCases) { Text($0.label).tag($0) } }
                        .pickerStyle(.segmented).padding(.vertical, 10)
                    GeometryReader { geo in sheet(page, width: geo.size.width) }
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
        .task { await find() }
        .onChange(of: bassTuning) { _, _ in rebuild() }
        .onChange(of: guitarTuning) { _, _ in rebuild() }
    }

    // MARK: - page

    private func sheet(_ page: ScorePage, width: CGFloat) -> some View {
        let layout = ScoreLineLayout(page: page, width: width, show: show)
        let lines = (page.bars.count + layout.perLine - 1) / layout.perLine
        return ScrollViewReader { scroll in
            ScrollView {
                LazyVStack(spacing: 18) {
                    ForEach(0..<lines, id: \.self) { i in
                        line(i, layout: layout, grid: page.grid)
                            .id(i)
                    }
                    Text(footnote)
                        .font(.caption).foregroundStyle(.white.opacity(0.5)).multilineTextAlignment(.center)
                        .padding(.vertical, 12)
                }
                .padding(.top, 4)
            }
            .background {
                // watches the song and moves the page a line at a time
                TimelineView(.periodic(from: .now, by: 0.1)) { t in
                    let l = layout.line(at: page.grid.position(of: player.audibleFrame), lines: lines)
                    Color.clear.onChange(of: t.date) { _, _ in if l != currentLine { currentLine = l } }
                }
            }
            .onChange(of: currentLine) { _, l in
                withAnimation(.easeInOut(duration: 0.35)) { scroll.scrollTo(l, anchor: UnitPoint(x: 0.5, y: 0.25)) }
            }
            .onChange(of: layout.perLine) { _, _ in scroll.scrollTo(currentLine, anchor: UnitPoint(x: 0.5, y: 0.25)) }
        }
    }

    private var footnote: String {
        switch part {
        case .bass: return "Worked out by ear from the separated bass part, so expect some mistakes. For your own practice."
        case .guitar: return "A draft, worked out by ear from the separated guitar part. Chords may miss a note, and two guitars are written as one. Let chords ring where it sounds right. For your own practice."
        case .drums: return "A draft, worked out by ear from the separated drums. On the hi-hat line, x is closed and o is open. Ride cymbals are written as hi-hat. For your own practice."
        }
    }

    private func line(_ i: Int, layout: ScoreLineLayout, grid: ScoreGrid) -> some View {
        ZStack(alignment: .topLeading) {
            Canvas { ctx, _ in layout.draw(line: i, in: &ctx) }
            if i == currentLine {
                TimelineView(.animation(paused: !player.isPlaying)) { _ in
                    let pos = grid.position(of: player.audibleFrame)
                    if let x = layout.x(of: pos, line: i) {
                        Capsule().fill(accent).frame(width: 3, height: layout.height)
                            .offset(x: x - 1.5)
                            .shadow(color: accent.opacity(0.8), radius: 5)
                    }
                }
                .allowsHitTesting(false)
            }
        }
        .frame(height: layout.height)
        .frame(maxWidth: .infinity)
        .contentShape(Rectangle())
        .onTapGesture { p in
            if let beat = layout.beat(atX: p.x, line: i) { player.seek(to: grid.frame(at: beat)); currentLine = i }
        }
        .accessibilityLabel("Bars \(layout.firstBar(i)) to \(layout.firstBar(i) + layout.perLine - 1)")
    }

    // MARK: - controls

    private var topBar: some View {
        HStack(spacing: 10) {
            Button { dismiss() } label: {
                Image(systemName: "xmark").font(.headline).frame(width: 40, height: 40).background(Circle().fill(.white.opacity(0.12)))
            }
            .accessibilityLabel("Close \(word) music")
            VStack(alignment: .leading, spacing: 1) {
                Text(song.name).font(.headline).lineLimit(1)
                Text(page.map { $0.detail.isEmpty ? part.name : "\(part.name) · \($0.detail)" } ?? part.name)
                    .font(.caption).foregroundStyle(.white.opacity(0.6)).lineLimit(1)
            }
            Spacer()
            if chart != nil {
                Menu {
                    if part == .bass { Picker("Bass", selection: $bassTuning) { ForEach(BassTuning.allCases) { Text($0.label).tag($0) } } }
                    if part == .guitar { Picker("Tuning", selection: $guitarTuning) { ForEach(GuitarTuning.allCases) { Text($0.label).tag($0) } } }
                    Section("Bar lines in the wrong place?") {
                        Button { shiftBars(1) } label: { Label("Move them one beat later", systemImage: "arrow.right") }
                        Button { shiftBars(-1) } label: { Label("Move them one beat earlier", systemImage: "arrow.left") }
                    }
                    Button { Task { await find(again: true) } } label: { Label("Find the notes again", systemImage: "arrow.clockwise") }
                } label: {
                    Image(systemName: "ellipsis").font(.headline).frame(width: 40, height: 40).background(Circle().fill(.white.opacity(0.12)))
                }
                .accessibilityLabel("\(part.name) options")
            }
        }
        .padding(.top, 8)
    }

    private var message: some View {
        VStack(spacing: 12) {
            if working {
                ProgressView().controlSize(.large)
                Text("Listening to the \(word)…").font(.title3.bold())
                Text(part == .guitar ? "Finding the notes and the beat. This can take up to a minute." : "Finding the notes and the beat. This takes a few seconds.")
                    .foregroundStyle(.white.opacity(0.7))
            } else if let problem {
                Image(systemName: "music.note").font(.system(size: 50)).foregroundStyle(accent)
                Text(problem).foregroundStyle(.white.opacity(0.8))
                if song.bpm != nil { Button("Try again") { Task { await find(again: true) } }.buttonStyle(.borderedProminent) }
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
                    .frame(width: 76, height: 52).background(Capsule().fill(accent)).foregroundStyle(.black)
            }
            .accessibilityLabel(player.isPlaying ? "Pause" : "Play")
            Button { player.seek(to: player.currentFrame + Int64(5 * kSampleRate)) } label: { Image(systemName: "goforward.5").font(.title2) }
                .accessibilityLabel("Forward 5 seconds")
        }
        .padding(.vertical, 10)
    }

    // MARK: - work

    private func find(again: Bool = false) async {
        guard !working else { return }
        guard let bpm = song.bpm, bpm > 0 else {
            problem = "This song has no tempo yet. Close this and use Detect tempo or Tap under Metronome and count-in, then come back."
            return
        }
        problem = nil; grid = nil; chart = nil; page = nil
        // already written down: show it straight away
        if !again, let g = ScoreGrid.load(song.id, bpm: bpm, beatsPerBar: song.beatsPerBar), let c = ScoreChart.load(song.id, part, grid: g) {
            use(g, c)
            return
        }
        working = true
        let part = self.part
        let r = ScoreFinder.Request(songId: song.id, length: song.length, bpm: bpm, beatsPerBar: song.beatsPerBar,
                                    beatOffset: song.beatOffset, beatOneIsYours: song.bpmSource == "you")
        let found = await Task.detached(priority: .userInitiated) { Result { try ScoreFinder.find(part, r, again: again) } }.value
        working = false
        switch found {
        case .success(let f): use(f.grid, f.chart)
        case .failure(let e): problem = "YourBeat couldn't write down the \(word): \(e.localizedDescription)"
        }
    }

    private func use(_ g: ScoreGrid, _ c: ScoreChart) {
        guard !c.notes.isEmpty else { problem = "YourBeat couldn't find a \(word) part to write down in this song."; return }
        grid = g; chart = c
        rebuild()
    }

    private func rebuild() {
        guard let grid, let chart else { return }
        page = ScorePage(part: part, grid: grid, chart: chart, semitones: song.state.semis, bass: bassTuning, guitar: guitarTuning)
    }

    /// Bar lines are shared, so this moves them for the bass, guitar and drums alike.
    private func shiftBars(_ by: Int) {
        guard var g = grid else { return }
        g.phase = ScoreFinder.mod(g.phase + by, g.beatsPerBar)
        g.save(song.id)
        grid = g
        rebuild()
    }
}

/// A note head: where it sits on the staff and what it looks like.
struct ScoreHead: Equatable {
    enum Shape { case oval, cross, openCross }
    var step: Int                // staff steps above the bottom line
    var letter = 0
    var accidental: Int? = nil   // nil when the pitch has no meaning (drums)
    var shape = Shape.oval
}

/// Notes struck together, with their marks on the tab (line 0 is the top one).
struct ScoreEvent: Equatable {
    struct Mark: Equatable { var line: Int; var text: String }
    var start: Int
    var end: Int
    var heads: [ScoreHead]       // lowest first
    var marks: [Mark]
}

/// Everything about the music that doesn't depend on the size of the screen.
struct ScorePage {
    enum Clef { case bass, treble, drums }

    let part: ScorePart
    let grid: ScoreGrid
    let clef: Clef
    let detail: String           // the tuning, if the part has one
    let events: [ScoreEvent]
    let lineNames: [String]      // tab lines, top first
    let key: Int
    let firstBar: Int
    let bars: [[ScoreItem]]
    /// Some bars are full of sixteenths, so bars need more room.
    let busy: Bool
    let lowest: Int              // staff steps the notes reach
    let highest: Int

    init(part: ScorePart, grid: ScoreGrid, chart: ScoreChart, semitones: Int, bass: BassTuning, guitar: GuitarTuning) {
        self.part = part
        self.grid = grid
        let notes = chart.notes
        // notes that start together, in order
        var groups: [[ScoreChart.Note]] = []
        for n in notes {
            if let l = groups.last?.first, l.start == n.start { groups[groups.count - 1].append(n) } else { groups.append([n]) }
        }
        func signature(_ midi: [Int]) -> Int { ScoreNotation.keySignature(zip(midi, notes).map { (midi: $0, length: $1.end - $1.start) }) }
        /// Bass and guitar are written an octave above how they sound. `bottom` counts letters up to the bottom staff line.
        func head(_ midi: Int, _ key: Int, bottom: Int) -> ScoreHead {
            let s = ScoreNotation.spell(midi, key: key)
            return ScoreHead(step: (s.octave + 1) * 7 + s.letter - bottom, letter: s.letter, accidental: s.accidental)
        }
        var ev: [ScoreEvent] = []
        switch part {
        case .bass:
            clef = .bass
            let midi = notes.map { $0.midi + semitones }
            let tuning = bass.resolved(for: midi)
            let k = signature(midi)
            let spots = BassFingering.spots(midi, tuning: tuning)
            for (i, n) in notes.enumerated() {
                ev.append(ScoreEvent(start: n.start, end: n.end, heads: [head(midi[i], k, bottom: 2 * 7 + 4)],  // G2
                                     marks: [.init(line: tuning.open.count - 1 - spots[i].string, text: "\(spots[i].fret)")]))
            }
            key = k; detail = tuning.label; lineNames = tuning.names.reversed()
        case .guitar:
            clef = .treble
            let midi = notes.map { $0.midi + semitones }
            let tuning = guitar.resolved(for: midi)
            let k = signature(midi)
            let held = GuitarFingering.spots(groups.map { $0.map { $0.midi + semitones } }, tuning: tuning)
            for (g, h) in zip(groups, held) {
                ev.append(ScoreEvent(start: g[0].start, end: g[0].end, heads: h.midi.map { head($0, k, bottom: 4 * 7 + 2) },  // E4
                                     marks: h.spots.map { .init(line: 5 - $0.string, text: "\($0.fret)") }))
            }
            key = k; detail = tuning.label; lineNames = tuning.names.reversed()
        case .drums:
            clef = .drums
            let used = Set(notes.compactMap { Drum(rawValue: $0.midi) })
            let rows: [(name: String, drums: Set<Drum>, always: Bool)] = [
                ("CC", [.crash], false), ("HH", [.closedHat, .openHat], true), ("HT", [.highTom], false), ("MT", [.midTom], false),
                ("SD", [.snare], true), ("FT", [.floorTom], false), ("BD", [.kick], true),
            ]
            let shown = rows.filter { $0.always || !$0.drums.isDisjoint(with: used) }
            for g in groups {
                let d = g.compactMap { Drum(rawValue: $0.midi) }
                let marks = d.compactMap { x -> ScoreEvent.Mark? in
                    guard let l = shown.firstIndex(where: { $0.drums.contains(x) }) else { return nil }
                    return .init(line: l, text: x == .closedHat ? "x" : x == .crash ? "X" : "o")
                }
                ev.append(ScoreEvent(start: g[0].start, end: g[0].end, heads: d.map(Self.drumHead).sorted { $0.step < $1.step }, marks: marks))
            }
            key = 0; detail = ""; lineNames = shown.map(\.name)
        }
        events = ev
        let steps = ev.flatMap { $0.heads.map(\.step) }
        lowest = steps.min() ?? 0; highest = steps.max() ?? 8
        let b = ScoreNotation.bars(ev.map { (start: $0.start, end: $0.end) }, beatsPerBar: grid.beatsPerBar, phase: grid.phase)
        firstBar = b.first; bars = b.bars
        // many notes, or runs of sixteenths that would touch: give each bar more room
        busy = b.bars.filter { bar in
            bar.filter { $0.note != nil && !$0.tiedFromPrevious }.count > 8
                || zip(bar, bar.dropFirst()).contains { $0.note != nil && $1.note != nil && $0.length == 1 }
        }.count * 8 > b.bars.count
    }

    private static func drumHead(_ d: Drum) -> ScoreHead {
        switch d {
        case .kick: return ScoreHead(step: 1)
        case .floorTom: return ScoreHead(step: 3)
        case .snare: return ScoreHead(step: 5)
        case .midTom: return ScoreHead(step: 6)
        case .highTom: return ScoreHead(step: 7)
        case .closedHat: return ScoreHead(step: 9, shape: .cross)
        case .openHat: return ScoreHead(step: 9, shape: .openCross)
        case .crash: return ScoreHead(step: 10, shape: .cross)
        }
    }
}

/// Sizes and drawing for one line of the page.
struct ScoreLineLayout {
    let page: ScorePage
    let width: CGFloat
    let show: ScoreSheetView.Show
    let perLine: Int
    let gutter: CGFloat
    let height: CGFloat

    private let gap: CGFloat = 9            // between staff lines
    private let tabGap: CGFloat = 13        // between strings
    private let ink = Color.white
    private let staffTop: CGFloat           // high notes push the staff down
    private let below: CGFloat              // room under the staff, more when notes go far below it
    private var staffBottom: CGFloat { staffTop + 4 * gap }
    private var strings: Int { page.lineNames.count }
    private var tabTop: CGFloat { show == .tab ? 26 : staffBottom + below + 10 }
    private var tabBottom: CGFloat { tabTop + CGFloat(strings - 1) * tabGap }
    private var barWidth: CGFloat { (width - gutter) / CGFloat(perLine) }
    private var perBar: Int { page.grid.beatsPerBar * 4 }

    init(page: ScorePage, width: CGFloat, show: ScoreSheetView.Show) {
        self.page = page; self.width = width; self.show = show
        gutter = show == .tab ? 28 : 34 + CGFloat(abs(page.key)) * 8
        let beats = CGFloat(page.grid.beatsPerBar)
        perLine = max(1, min(8, Int((width - gutter) / (beats * (page.busy ? 72 : 38)))))
        let top = page.part == .drums ? 50 : 38 + CGFloat(max(0, page.highest - 13)) * 4.5
        let under = 36 + CGFloat(max(0, -7 - page.lowest)) * 4.5
        staffTop = top; below = under
        let tab = CGFloat(page.lineNames.count - 1) * 13 + 14
        height = show == .tab ? 26 + tab : show == .notes ? top + 36 + under : top + 36 + under + 10 + tab
    }

    func firstBar(_ line: Int) -> Int { page.firstBar + line * perLine + 1 }

    // MARK: beats and places

    private func barPosition(_ beat: Double) -> Double { (beat - Double(page.grid.phase)) / Double(page.grid.beatsPerBar) - Double(page.firstBar) }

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
        let inBar = Double((px - x(bar: b, sixteenth: 0)) / (barWidth - 16)) * Double(page.grid.beatsPerBar)
        let whole = min(Double(page.grid.beatsPerBar - 1), max(0, inBar.rounded(.down)))
        return Double((page.firstBar + line * perLine + b) * page.grid.beatsPerBar + page.grid.phase) + whole
    }

    // MARK: drawing

    func draw(line: Int, in ctx: inout GraphicsContext) {
        let from = line * perLine, to = min(page.bars.count, from + perLine)
        guard from < to else { return }
        let end = gutter + CGFloat(to - from) * barWidth
        let faint = ink.opacity(0.35)
        if show != .tab {
            for k in 0..<5 { rule(&ctx, 0, end, staffTop + CGFloat(k) * gap, faint) }
            switch page.clef {
            case .bass: bassClef(&ctx)
            case .treble: trebleClef(&ctx)
            case .drums: drumClef(&ctx)
            }
            signature(&ctx)
        }
        if show != .notes {
            for (k, name) in page.lineNames.enumerated() {
                let y = tabTop + CGFloat(k) * tabGap
                rule(&ctx, 18, end, y, faint)
                ctx.draw(Text(name).font(.system(size: name.count > 1 ? 8.5 : 9.5, weight: .semibold)).foregroundColor(ink.opacity(0.6)), at: CGPoint(x: name.count > 1 ? 10 : 8, y: y))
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
            for m in page.events[n].marks {
                let p = CGPoint(x: x(bar: bar, sixteenth: Double(it.at)), y: tabTop + CGFloat(m.line) * tabGap)
                let wide: CGFloat = m.text.count > 1 ? 17 : 11
                // a gap in the string behind the number
                ctx.fill(Path(CGRect(x: p.x - wide / 2, y: p.y - 6, width: wide, height: 12)), with: .color(Color(hex: 0x101318)))
                ctx.draw(Text(m.text).font(.system(size: 14, weight: .bold, design: .rounded).monospacedDigit()).foregroundColor(ink),
                         at: CGPoint(x: p.x, y: page.part == .drums && m.text != "X" ? p.y - 1.5 : p.y))  // small letters sit low
            }
        }
    }

    private func y(_ step: Int) -> CGFloat { staffBottom - CGFloat(step) * gap / 2 }

    /// One symbol with its heads, and which way its stem goes.
    private struct Drawn {
        var item: ScoreItem
        var x: CGFloat
        var heads: [ScoreHead]
        var up = true
        var low: Int { heads.first?.step ?? 4 }
        var high: Int { heads.last?.step ?? 4 }
    }

    private func staffBar(_ ctx: inout GraphicsContext, _ items: [ScoreItem], bar: Int) {
        var drawn: [Drawn] = []
        for it in items {
            let px = x(bar: bar, sixteenth: Double(it.at))
            if let n = it.note { drawn.append(Drawn(item: it, x: px, heads: page.events[n].heads)) } else { rest(&ctx, it, bar: bar, x: px) }
        }
        // short notes that share a beat are beamed together, and their stems go the same way
        var groups: [ClosedRange<Int>] = []
        var i = 0
        while i < drawn.count {
            var j = i
            if drawn[i].item.length < 4 {
                while j + 1 < drawn.count, drawn[j + 1].item.length < 4, drawn[j + 1].item.at / 4 == drawn[i].item.at / 4,
                      drawn[j + 1].item.at == drawn[j].item.at + drawn[j].item.length { j += 1 }
            }
            let low = drawn[i...j].map(\.low).min()!, high = drawn[i...j].map(\.high).max()!
            let up = page.part == .drums || 4 - low > high - 4  // the note furthest from the middle line decides
            for k in i...j { drawn[k].up = up }
            groups.append(i...j)
            i = j + 1
        }

        var altered: [Int: Int] = [:]  // accidentals already shown in this bar, by staff step
        let inKey = Set(ScoreNotation.signatureLetters(page.key))
        for d in drawn { heads(&ctx, d, bar: bar, altered: &altered, inKey: inKey) }

        for g in groups {
            let group = drawn[g].filter { $0.item.length < 16 }
            guard let first = group.first, let last = group.last else { continue }
            let up = first.up
            let side: CGFloat = up ? 5 : -5, reach: CGFloat = 27
            let peak = up ? group.map { y($0.high) }.min()! : group.map { y($0.low) }.max()!
            func stem(_ d: Drawn, _ tip: CGFloat) {
                stroke(&ctx, CGPoint(x: d.x + side, y: up ? y(d.low) : y(d.high)), CGPoint(x: d.x + side, y: tip), 1.2)
            }
            if group.count == 1 {
                let tip = up ? min(peak - reach, y(4)) : max(peak + reach, y(4))
                stem(first, tip)
                let flags = first.item.length < 2 ? 2 : first.item.length < 4 ? 1 : 0
                for f in 0..<flags { flag(&ctx, CGPoint(x: first.x + side, y: tip + CGFloat(f) * (up ? 6 : -6)), up: up) }
            } else {
                let tip = up ? peak - reach + 3 : peak + reach - 3
                for d in group { stem(d, tip) }
                beam(&ctx, first.x + side, last.x + side, tip, up)
                // sixteenths get a second beam, joined to a neighbour or as a stub
                let second = tip + (up ? 5 : -5)
                for (k, d) in group.enumerated() where d.item.length == 1 {
                    if k + 1 < group.count, group[k + 1].item.length == 1 { beam(&ctx, d.x + side, group[k + 1].x + side, second, up) }
                    else if k == 0 { beam(&ctx, d.x + side, d.x + side + 6, second, up) }
                    else if group[k - 1].item.length != 1 { beam(&ctx, d.x + side - 6, d.x + side, second, up) }
                }
            }
        }
    }

    /// The heads of one symbol, with ledger lines, accidentals, dots and ties.
    private func heads(_ ctx: inout GraphicsContext, _ d: Drawn, bar: Int, altered: inout [Int: Int], inKey: Set<Int>) {
        let it = d.item, px = d.x
        if d.low <= -2 { for k in stride(from: -2, through: d.low, by: -2) { rule(&ctx, px - 8, px + 8, y(k), ink.opacity(0.7)) } }
        if d.high >= 10 { for k in stride(from: 10, through: d.high, by: 2) { rule(&ctx, px - 8, px + 8, y(k), ink.opacity(0.7)) } }
        // neighbours a step apart don't fit on one side of the stem: the upper one goes right of an up stem, the lower one left of a down stem
        var shifted = [Bool](repeating: false, count: d.heads.count)
        let order = d.up ? Array(d.heads.indices) : Array(d.heads.indices.reversed())
        for (a, b) in zip(order, order.dropFirst()) where abs(d.heads[a].step - d.heads[b].step) == 1 && !shifted[a] { shifted[b] = true }
        var signs = 0
        for (k, h) in d.heads.enumerated() {
            let hx = px + (shifted[k] ? (d.up ? 10 : -10) : 0), py = y(h.step)
            if let a = h.accidental, !it.tiedFromPrevious {
                let expected = altered[h.step] ?? (inKey.contains(h.letter) ? (page.key >= 0 ? 1 : -1) : 0)
                if a != expected {
                    let left = 10 + CGFloat(signs % 2) * 8 + (shifted.contains(true) && !d.up ? 10 : 0)
                    ctx.draw(Text(a == 1 ? "♯" : a == -1 ? "♭" : "♮").font(.system(size: 15)).foregroundColor(ink), at: CGPoint(x: px - left, y: py - (a == -1 ? 2 : 0)))
                    altered[h.step] = a
                    signs += 1
                }
            }
            switch h.shape {
            case .oval: head(&ctx, CGPoint(x: hx, y: py), hollow: it.length >= 8)
            case .cross, .openCross:
                stroke(&ctx, CGPoint(x: hx - 4, y: py - 4), CGPoint(x: hx + 4, y: py + 4), 1.7)
                stroke(&ctx, CGPoint(x: hx - 4, y: py + 4), CGPoint(x: hx + 4, y: py - 4), 1.7)
                if h.shape == .openCross { ctx.stroke(Path(ellipseIn: CGRect(x: hx - 5, y: py - 13, width: 6, height: 6)), with: .color(ink), lineWidth: 1.2) }
            }
            if [3, 6, 12].contains(it.length) {
                let up: CGFloat = h.step % 2 == 0 ? gap / 2 : 0  // dots sit in spaces
                ctx.fill(Path(ellipseIn: CGRect(x: px + (shifted.contains(true) && d.up ? 18 : 8), y: py - up - 1.5, width: 3, height: 3)), with: .color(ink))
            }
            if it.tiedToNext {
                let nx = it.at + it.length >= perBar ? gutter + CGFloat(bar + 1) * barWidth + 8 : x(bar: bar, sixteenth: Double(it.at + it.length)) - 5
                // in a chord the upper ties curve up and the lower ones down
                let under = d.heads.count == 1 ? h.step < 4 : k * 2 < d.heads.count
                tie(&ctx, from: CGPoint(x: hx + 5, y: py), to: nx, below: under)
            }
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

    /// A treble clef with a small 8 below it: guitar sounds an octave lower than written.
    private func trebleClef(_ ctx: inout GraphicsContext) {
        let o = CGPoint(x: 14, y: staffTop + 3 * gap)  // the G line
        func p(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: o.x + x * gap, y: o.y + y * gap) }
        ctx.stroke(Path {
            $0.move(to: p(0.1, 0.5))
            $0.addCurve(to: p(-0.55, -0.15), control1: p(-0.35, 0.5), control2: p(-0.6, 0.2))
            $0.addCurve(to: p(0.25, -0.82), control1: p(-0.5, -0.6), control2: p(-0.1, -0.85))
            $0.addCurve(to: p(1.08, 0.08), control1: p(0.75, -0.8), control2: p(1.1, -0.4))
            $0.addCurve(to: p(0.05, 1.02), control1: p(1.05, 0.65), control2: p(0.6, 1.02))
            $0.addCurve(to: p(-1.3, -0.45), control1: p(-0.75, 1.02), control2: p(-1.35, 0.4))
            $0.addCurve(to: p(0.55, -3.1), control1: p(-1.25, -1.5), control2: p(0.1, -2.1))
            $0.addCurve(to: p(0.4, -4.75), control1: p(0.85, -3.8), control2: p(0.75, -4.75))
            $0.addCurve(to: p(-0.15, -3.2), control1: p(0, -4.75), control2: p(-0.25, -3.9))
            $0.addLine(to: p(0.5, 1.9))
            $0.addCurve(to: p(-0.2, 2.85), control1: p(0.6, 2.6), control2: p(0.2, 2.9))
            $0.addCurve(to: p(-0.62, 2.35), control1: p(-0.5, 2.8), control2: p(-0.65, 2.6))
        }, with: .color(ink), style: StrokeStyle(lineWidth: 1.9, lineCap: .round, lineJoin: .round))
        ctx.fill(Path(ellipseIn: CGRect(x: o.x - 0.64 * gap, y: o.y + 2.06 * gap, width: 0.52 * gap, height: 0.52 * gap)), with: .color(ink))
        ctx.draw(Text("8").font(.system(size: 9, weight: .bold)).foregroundColor(ink), at: CGPoint(x: o.x + 1, y: o.y + 3.6 * gap))
    }

    private func drumClef(_ ctx: inout GraphicsContext) {
        for x in [9, 15] as [CGFloat] { ctx.fill(Path(CGRect(x: x, y: staffTop + gap, width: 3.4, height: 2 * gap)), with: .color(ink)) }
    }

    private func signature(_ ctx: inout GraphicsContext) {
        // staff steps where each clef's key signature puts its marks
        let treble = page.clef == .treble
        let sharps = treble ? [8, 5, 9, 6, 3, 7, 4] : [6, 3, 7, 4, 1, 5, 2]
        let flats = treble ? [4, 7, 3, 6, 2, 5, 1] : [2, 5, 1, 4, 0, 3, -1]
        let steps = page.key >= 0 ? sharps.prefix(page.key) : flats.prefix(-page.key)
        for (k, s) in steps.enumerated() {
            ctx.draw(Text(page.key >= 0 ? "♯" : "♭").font(.system(size: 15)).foregroundColor(ink),
                     at: CGPoint(x: 33 + CGFloat(k) * 8, y: y(s) - (page.key >= 0 ? 0 : 2)))
        }
    }
}
