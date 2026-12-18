import SwiftUI
import UIKit

// MARK: - New records and funny lines for game mode results

/// A personal best set by a take.
struct GameRecord: Identifiable, Hashable {
    enum Kind: String { case firstTake, bestScore, bestEver, bestStreak, bestTiming, bestNotes, flawless, dayStreak }
    let kind: Kind
    let title: String
    let detail: String
    var id: String { kind.rawValue }
    /// Records worth confetti (a first take is just the bar to beat).
    var celebrates: Bool { kind != .firstTake }
    var icon: String {
        switch kind {
        case .firstTake: return "flag.checkered"
        case .bestScore: return "trophy.fill"
        case .bestEver: return "crown.fill"
        case .bestStreak: return "flame.fill"
        case .bestTiming: return "metronome.fill"
        case .bestNotes: return "music.note"
        case .flawless: return "sparkles"
        case .dayStreak: return "calendar.badge.checkmark"
        }
    }
}

enum GameFeedback {
    /// Compares a take with the earlier takes on this song (`songTakes`) and on every song (`allTakes`), same instrument.
    static func records(for r: GameResult, songTakes: [GameTake], allTakes: [GameTake], bestScore: Int?) -> [GameRecord] {
        let inst = r.stem.name.lowercased()
        let mine = songTakes.filter { $0.stem == r.stem.name }
        let everywhere = allTakes.filter { $0.stem == r.stem.name }
        var out: [GameRecord] = []
        if mine.isEmpty {
            out.append(GameRecord(kind: .firstTake, title: "First \(inst) take on this song",
                                  detail: "\(r.score) is the score to beat next time."))
        } else {
            let prevBest = max(bestScore ?? 0, mine.map(\.score).max() ?? 0)
            if r.score > prevBest {
                out.append(GameRecord(kind: .bestScore, title: "New high score!", detail: "\(r.score), up from \(prevBest). +\(r.score - prevBest)"))
            }
            let prevStreak = mine.compactMap(\.streak).max() ?? 0
            if r.longestStreak > prevStreak, r.longestStreak >= 5, mine.contains(where: { $0.streak != nil }) {
                out.append(GameRecord(kind: .bestStreak, title: "Longest streak yet!", detail: "\(r.longestStreak) notes in a row (was \(prevStreak))"))
            }
            let prevTiming = mine.map(\.timing).max() ?? 0
            if r.timing > prevTiming, r.score <= prevBest {
                out.append(GameRecord(kind: .bestTiming, title: "Best timing yet", detail: "\(r.timing), up from \(prevTiming)"))
            }
            if let n = r.notes, let prevNotes = mine.compactMap(\.notes).max(), n > prevNotes, r.score <= prevBest {
                out.append(GameRecord(kind: .bestNotes, title: "Best notes yet", detail: "\(n), up from \(prevNotes)"))
            }
        }
        // best on any song (only once there's something to compare with on other songs)
        if let prevEver = everywhere.map(\.score).max(), everywhere.count > mine.count, r.score > prevEver {
            out.append(GameRecord(kind: .bestEver, title: "Your best \(inst) score ever", detail: "Higher than any take on any song (was \(prevEver))"))
        }
        if r.expected >= 8, r.missed == 0 {
            out.append(GameRecord(kind: .flawless, title: "Flawless!", detail: "You hit every single note: \(r.hits) of \(r.expected)"))
        }
        // first take today that extends a run of days
        let cal = Calendar.current
        if !everywhere.contains(where: { cal.isDateInToday($0.date) }) {
            let days = Scores.streak(everywhere + [GameTake(date: Date(), stem: r.stem.name, score: r.score, timing: r.timing, notes: r.notes)])
            if days >= 2 {
                out.append(GameRecord(kind: .dayStreak, title: "\(days) days in a row", detail: "You've played \(inst) every day for \(days) days. Keep it going!"))
            }
        }
        return out
    }

    /// One line about the take: celebratory for a new record, otherwise a (hopefully) funny one.
    static func quip(for r: GameResult) -> String {
        if r.records.contains(where: { $0.celebrates }) { return celebrate.randomElement()! }
        var special: [String] = []
        if let off = r.offsetMs, off > 45 { special += dragging }
        if let off = r.offsetMs, off < -45 { special += rushing }
        if r.extras > max(4, r.expected / 3) { special += extras }
        if r.longestStreak >= 25 { special.append("\(r.longestStreak) in a row? Your fingers have unionized and they're demanding encores.") }
        if r.expected > 0, r.hits * 10 < r.expected { special += silent }
        switch r.stem {
        case .drums: special += r.score >= 75 ? drumsGood : drumsBad
        case .vocals: special += r.score >= 75 ? vocalsGood : vocalsBad
        case .bass: special += r.score >= 75 ? bassGood : bassBad
        default: break
        }
        let tier: [String]
        switch r.score {
        case 90...: tier = legendary
        case 75..<90: tier = great
        case 60..<75: tier = good
        case 40..<60: tier = meh
        default: tier = rough
        }
        if !special.isEmpty, Bool.random() { return special.randomElement()! }
        return tier.randomElement()!
    }

    static let celebrate = [
        "New record! Somewhere, a crowd of thousands just went wild. (It was us. We're the crowd.)",
        "Personal best! Frame this one.",
        "You just beat the toughest opponent there is: yesterday's you.",
        "That's a new high. Call your mom, she'll want to know.",
        "Level up! Your practice amp is visibly proud.",
        "New personal best. The neighbors have stopped complaining and started requesting.",
        "Whoa. Somebody's been practicing. 🎉",
    ]
    static let legendary = [
        "Are you sure you're not the original recording?",
        "That was so tight it squeaked.",
        "Somebody check the stage. It might be on fire.",
        "Okay, show-off. 🔥",
        "The band wants to know if you're free on Friday.",
        "Flawless enough to make the metronome jealous.",
    ]
    static let great = [
        "Very nice! A couple of notes went for a walk, but they came back.",
        "Solid! The groove is strong with this one.",
        "That's gig-ready. Well, bar-gig-ready.",
        "You and the band were basically holding hands.",
        "Great take. Your future fans are warming up.",
    ]
    static let good = [
        "Not bad at all! The song recognized you, mostly.",
        "Good stuff. A few notes were fashionably late.",
        "Respectable! Like a cover band that has rehearsed at least twice.",
        "Decent take. The tune survived, and so did you.",
        "You were in the same song as the band for most of it. That's the main thing.",
    ]
    static let meh = [
        "Hey, the song and you are on speaking terms. That's a start.",
        "Some notes were great. Others were... jazz.",
        "That was a bold interpretation.",
        "Halfway there! The other half is just practice. And more practice.",
        "The vibe was right. The notes were on their way.",
    ]
    static let rough = [
        "Were we playing the same song? Asking for a friend.",
        "Let's call that a warm-up. Nobody heard. Probably.",
        "Did you check that your instrument is plugged in?",
        "Every legend started somewhere. Usually right about here.",
        "Bold of you to play a different song at the same time.",
        "The good news: there's lots of room to improve! 😅",
    ]
    static let dragging = [
        "You were a little behind the beat. Relaxed groove, or still finding your keys?",
        "Laid back... maybe a bit too laid back. The band left without you.",
        "Behind the beat on average. The drummer is tapping their watch.",
    ]
    static let rushing = [
        "Somebody's in a hurry! The song will still be here, promise.",
        "Ahead of the beat. Did you have a bus to catch?",
        "Rushing! The band is trying to catch up with you.",
    ]
    static let extras = [
        "Lots of bonus notes in there. Very generous of you.",
        "Some extra notes that weren't in the song. Improvising, were we?",
        "You added a few notes. The songwriter will be in touch.",
    ]
    static let silent = [
        "Hello? Is this thing on? The mic barely heard you.",
        "Very quiet take. Stealth mode is impressive, but turn it up!",
    ]
    static let drumsGood = ["Your kick drum just applied for a job at a metronome factory.", "Those drums hit harder than a Monday morning."]
    static let drumsBad = ["The drums were... enthusiastic.", "Hit the drums, not the snooze button! 🥁"]
    static let vocalsGood = ["Karaoke night is officially yours. 🎤", "Was that you or the record? Hard to tell!"]
    static let vocalsBad = ["The shower acoustics will help, trust us.", "Brave singing. The neighbors' dog agreed, loudly."]
    static let bassGood = ["That bass was so deep it had its own zip code.", "Locked in with the drums. The rhythm section salutes you."]
    static let bassBad = ["Bass is the heartbeat of the band. This one needs a doctor.", "Nobody notices the bass. Except just now."]
}

// MARK: - confetti

/// A burst of confetti that falls once and then fades. Doesn't take touches.
struct ConfettiView: View {
    private struct Bit { let x: Double; let vx: Double; let vy: Double; let spin: Double; let size: Double; let color: Color; let delay: Double }
    @State private var start = Date()
    private let bits: [Bit] = (0..<120).map { _ in
        let palette: [UInt32] = [0xff6b9a, 0xff9f43, 0x54a0ff, 0xfeca57, 0xa29bfe, 0x1dd1a1, 0xff7a45]
        return Bit(x: .random(in: 0.1...0.9), vx: .random(in: -0.25...0.25), vy: .random(in: -1.1...(-0.5)),
                   spin: .random(in: -8...8), size: .random(in: 6...11), color: Color(hex: palette.randomElement()!), delay: .random(in: 0...0.35))
    }

    var body: some View {
        TimelineView(.animation) { tl in
            let t = tl.date.timeIntervalSince(start)
            Canvas { ctx, size in
                guard t < 4 else { return }
                for b in bits {
                    let u = t - b.delay
                    guard u > 0 else { continue }
                    let x = (b.x + b.vx * u) * size.width
                    let y = size.height * 0.35 + (b.vy * u + 0.9 * u * u) * size.height * 0.5
                    var c = ctx
                    c.opacity = max(0, min(1, 3.6 - u))
                    c.translateBy(x: x, y: y)
                    c.rotate(by: .radians(b.spin * u))
                    c.fill(Path(CGRect(x: -b.size / 2, y: -b.size / 4, width: b.size, height: b.size / 2)), with: .color(b.color))
                }
            }
        }
        .allowsHitTesting(false)
        .onAppear {
            start = Date()
            UINotificationFeedbackGenerator().notificationOccurred(.success)
        }
    }
}
