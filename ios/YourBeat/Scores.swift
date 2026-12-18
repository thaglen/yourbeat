import SwiftUI
import Charts

/// Game mode history, streaks and the leaderboard. Scores stay on this iPhone; sharing them
/// with other players needs Game Center, which comes with a paid Apple Developer account.
enum Scores {
    /// Days in a row, ending today or yesterday, with at least one take on this instrument.
    static func streak(_ takes: [GameTake], stem: String? = nil) -> Int {
        let cal = Calendar.current
        let days = Set(takes.filter { stem == nil || $0.stem == stem }.map { cal.startOfDay(for: $0.date) })
        var day = cal.startOfDay(for: Date())
        if !days.contains(day) { day = cal.date(byAdding: .day, value: -1, to: day)! }
        var n = 0
        while days.contains(day) { n += 1; day = cal.date(byAdding: .day, value: -1, to: day)! }
        return n
    }
}

struct ScorePrivacySection: View {
    @AppStorage("playerName") private var name = ""
    @AppStorage("scoresPrivate") private var isPrivate = true
    var body: some View {
        Section {
            TextField("Player name", text: $name)
            Toggle("Keep my scores private", isOn: $isPrivate)
        } header: { Text("Game mode") } footer: {
            Text("Your score history and streaks stay on this iPhone. Sharing scores on a public leaderboard needs Apple's Game Center, which arrives with the App Store version. Private scores will never be shared.")
        }
    }
}

struct ScoresView: View {
    @EnvironmentObject var library: Library
    @AppStorage("playerName") private var name = ""
    @State private var stem = "All"

    private struct Row: Identifiable { let id: String; let song: Song; let stem: String; let best: Int; let takes: Int; let streak: Int; let combo: Int }

    private var allTakes: [(Song, GameTake)] {
        library.songs.flatMap { s in (s.takes ?? []).map { (s, $0) } }.filter { stem == "All" || $0.1.stem == stem }
    }

    private var rows: [Row] {
        var out: [Row] = []
        for s in library.songs {
            let byStem = Dictionary(grouping: s.takes ?? [], by: \.stem)
            for (st, ts) in byStem where stem == "All" || st == stem {
                out.append(Row(id: s.id + st, song: s, stem: st, best: ts.map(\.score).max() ?? 0, takes: ts.count, streak: Scores.streak(ts), combo: ts.compactMap(\.streak).max() ?? 0))
            }
        }
        return out.sorted { $0.best > $1.best }
    }

    var body: some View {
        List {
            Section {
                Picker("Instrument", selection: $stem) {
                    Text("All").tag("All")
                    ForEach([Stem.guitar, .drums, .bass, .vocals, .piano]) { Text($0.name).tag($0.name) }
                }
                .pickerStyle(.segmented)
                let takes = allTakes.map(\.1)
                HStack {
                    stat("\(takes.count)", "takes")
                    stat("\(Scores.streak(takes))", "day streak")
                    stat(takes.isEmpty ? "–" : "\(takes.map(\.score).reduce(0, +) / takes.count)", "average")
                }
                if takes.count >= 2 {
                    Chart(takes.sorted { $0.date < $1.date }.suffix(60), id: \.date) { t in
                        LineMark(x: .value("Date", t.date), y: .value("Score", t.score))
                            .foregroundStyle(Color.accentOrange)
                        PointMark(x: .value("Date", t.date), y: .value("Score", t.score))
                            .foregroundStyle(Color.accentOrange)
                    }
                    .chartYScale(domain: 0...100)
                    .frame(height: 160)
                }
            } header: { Text(name.isEmpty ? "Your progress" : "\(name)'s progress") }

            Section {
                if rows.isEmpty {
                    Text("No scores yet. Open a split song and start a take in Game mode.").foregroundStyle(.secondary)
                }
                ForEach(Array(rows.enumerated()), id: \.element.id) { i, r in
                    HStack {
                        Text("\(i + 1)").font(.headline.monospacedDigit()).frame(width: 28)
                            .foregroundStyle(i == 0 ? .yellow : i == 1 ? .gray : i == 2 ? .orange : .secondary)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(r.song.name).font(.subheadline.bold()).lineLimit(1)
                            Text("\(r.stem) · \(r.takes) take\(r.takes == 1 ? "" : "s")" + (r.combo > 0 ? " · \(r.combo) in a row" : "") + (r.streak > 1 ? " · \(r.streak)-day streak" : ""))
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Text("\(r.best)").font(.title3.bold().monospacedDigit()).foregroundStyle(Color.accentOrange)
                    }
                }
            } header: { Text("Leaderboard: best scores") } footer: {
                Text("Leaderboards with other players come with Game Center in the App Store version. You can keep your scores private in Settings.")
            }
        }
        .scrollContentBackground(.hidden)
        .background(StageBackground())
        .navigationTitle("Scores")
    }

    private func stat(_ v: String, _ l: String) -> some View {
        VStack { Text(v).font(.title3.bold().monospacedDigit()); Text(l).font(.caption).foregroundStyle(.secondary) }
            .frame(maxWidth: .infinity)
    }
}

/// A mixing-desk style fader: drag up and down, double-tap to reset to 100.
struct VerticalFader: View {
    @Binding var value: Double
    var color: Color
    var dimmed = false
    @State private var start: Double?

    var body: some View {
        GeometryReader { g in
            let h = g.size.height, knob: CGFloat = 26
            let y = (1 - CGFloat(value)) * (h - knob)
            ZStack(alignment: .top) {
                Capsule().fill(Color.well).frame(width: 8)
                Capsule().fill(color.opacity(dimmed ? 0.3 : 0.9)).frame(width: 8, height: h - y - knob / 2)
                    .frame(maxHeight: .infinity, alignment: .bottom)
                ForEach(0..<5) { k in
                    Rectangle().fill(Color.secondary.opacity(0.4)).frame(width: 22, height: 1)
                        .offset(y: knob / 2 + CGFloat(k) / 4 * (h - knob))
                }
                RoundedRectangle(cornerRadius: 5)
                    .fill(LinearGradient(colors: [Color(white: 0.85), Color(white: 0.55)], startPoint: .top, endPoint: .bottom))
                    .overlay(Rectangle().fill(Color.black.opacity(0.6)).frame(height: 2))
                    .frame(width: 34, height: knob)
                    .shadow(radius: 2, y: 1)
                    .offset(y: y)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0)
                .onChanged { d in
                    if start == nil { start = value }
                    let v = (start ?? value) - Double(d.translation.height / (h - knob))
                    value = min(1, max(0, (v * 100).rounded() / 100))
                }
                .onEnded { _ in start = nil })
            .onTapGesture(count: 2) { value = 1 }
        }
        .accessibilityElement()
        .accessibilityLabel("Volume")
        .accessibilityValue("\(Int(value * 100)) percent")
        .accessibilityAdjustableAction { dir in
            value = min(1, max(0, value + (dir == .increment ? 0.05 : -0.05)))
        }
    }
}
