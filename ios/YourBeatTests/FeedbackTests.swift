import XCTest
@testable import YourBeat

/// Game mode records and lines, the parts a take is scored in, and the lyric editor's timing helpers.
final class FeedbackTests: XCTestCase {
    private func result(score: Int, timing: Int = 70, streak: Int = 10, hits: Int = 20, expected: Int = 24) -> GameResult {
        var r = GameResult(stem: .guitar, score: score, timing: timing, notes: 60, hits: hits, expected: expected, extras: 0,
                           offsetMs: 10, sections: [], seconds: 30)
        r.longestStreak = streak
        return r
    }

    private func take(_ score: Int, streak: Int?, daysAgo: Int = 0) -> GameTake {
        GameTake(date: Calendar.current.date(byAdding: .day, value: -daysAgo, to: Date())!, stem: "Guitar", score: score, timing: 60, notes: 50, streak: streak)
    }

    func testFirstTakeIsNotCelebrated() {
        let recs = GameFeedback.records(for: result(score: 50), songTakes: [], allTakes: [], bestScore: nil)
        XCTAssertEqual(recs.first?.kind, .firstTake)
        XCTAssertFalse(recs.contains { $0.celebrates })
    }

    func testNewHighScoreAndStreak() {
        let old = [take(60, streak: 8, daysAgo: 0)]
        var r = result(score: 72, streak: 15)
        r.records = GameFeedback.records(for: r, songTakes: old, allTakes: old, bestScore: 60)
        XCTAssertTrue(r.records.contains { $0.kind == .bestScore })
        XCTAssertTrue(r.records.contains { $0.kind == .bestStreak })
        XCTAssertTrue(GameFeedback.celebrate.contains(GameFeedback.quip(for: r)))
    }

    func testNoRecordNoCelebration() {
        let old = [take(90, streak: 30)]
        var r = result(score: 40, timing: 40, streak: 5)
        r.records = GameFeedback.records(for: r, songTakes: old, allTakes: old, bestScore: 90)
        XCTAssertTrue(r.records.isEmpty)
        XCTAssertFalse(GameFeedback.quip(for: r).isEmpty)
        XCTAssertFalse(GameFeedback.celebrate.contains(GameFeedback.quip(for: r)))
    }

    func testFlawlessAndDayStreak() {
        let old = [take(50, streak: 3, daysAgo: 1), take(55, streak: 3, daysAgo: 2)]
        let recs = GameFeedback.records(for: result(score: 80, hits: 24, expected: 24), songTakes: old, allTakes: old, bestScore: 55)
        XCTAssertTrue(recs.contains { $0.kind == .flawless })
        XCTAssertTrue(recs.contains { $0.kind == .dayStreak && $0.title.hasPrefix("3 days") })
    }

    func testPartsFromMarkersAndSlices() {
        let s = Int64(kSampleRate)
        let named = GameScorer.partBounds(lo: 0, hi: 60 * s, markers: [Marker(frame: 10 * s, label: "Verse"), Marker(frame: 30 * s, label: "Chorus"),
                                                                       Marker(frame: 45 * s, label: "Chorus")])
        XCTAssertEqual(named.map { $0.name }, ["Intro", "Verse", "Chorus 1", "Chorus 2"])
        XCTAssertEqual(named.last?.to, 60 * s)
        let sliced = GameScorer.partBounds(lo: 0, hi: 60 * s, markers: [])
        XCTAssertEqual(sliced.count, 4)
        XCTAssertEqual(sliced.first?.from, 0)
        XCTAssertEqual(sliced.last?.to, 60 * s)
    }

    func testLyricTimesFillAndKeep() {
        XCTAssertEqual(LyricsLineEditor.fillTimes([100, nil, 300, nil], length: 1_000_000), [100, 200, 300, 300 + Int64(2.5 * kSampleRate)])
        XCTAssertEqual(LyricsLineEditor.fillTimes([500, 400], length: 1000), [500, 500])
        let old = [LyricsLineEditor.Row(text: "one", time: 1), LyricsLineEditor.Row(text: "two", time: 2), LyricsLineEditor.Row(text: "three", time: 3)]
        // same count: times stay with their positions
        XCTAssertEqual(LyricsLineEditor.rows(from: ["One", "two", "three"], old: old).map(\.time), [1, 2, 3])
        // a line added: unchanged lines keep their times
        XCTAssertEqual(LyricsLineEditor.rows(from: ["one", "new", "two", "three"], old: old).map(\.time), [1, nil, 2, 3])
        XCTAssertEqual(LyricsLineEditor.accept("Sun is rising(?) over [?] town"), "Sun is rising over town")
        XCTAssertEqual(KaraokeView.displayWords("Sun(?) [?] town"), ["Sun", "♪", "town"])
    }
}
