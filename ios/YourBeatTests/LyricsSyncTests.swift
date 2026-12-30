import XCTest
@testable import YourBeat

/// Timing pasted lyrics: cleaning the text, and finding which stretch of the song each word belongs to.
final class LyricsSyncTests: XCTestCase {
    private func heard(_ words: [String], _ at: [Double]) -> [(key: String, start: Double)] {
        words.indices.map { (key: words[$0], start: at[$0]) }
    }

    func testTidyDropsHeadingsAndWritesOutRepeats() {
        let text = "[Verse 1]\nHello there\nI want it (x3)\nSix sex 2\nChorus:\n\nOh yeah x2\n(Bridge)\n[?] and me\nVerse of my life"
        XCTAssertEqual(LyricsSync.tidy(text), ["Hello there", "I want it", "I want it", "I want it", "Six sex 2", "Oh yeah", "Oh yeah", "[?] and me", "Verse of my life"])
    }

    func testBadlyHeardWordsStillLandInTheRightPiece() {
        // three pieces of 10 s; the middle one was mostly misheard, and the chorus (first and last piece) is the same both times
        let chorus = ["we", "ride", "the", "thunder", "all", "night", "long"], verse = ["broken", "glass", "beneath", "my", "feet", "again"]
        let real = chorus + verse + chorus
        let said = chorus + ["token", "gas", "my", "feet", "a", "gain"] + chorus
        let at: [Double] = [1, 2, 3, 4, 5, 6, 7, 11, 12, 13, 14, 15, 16, 21, 22, 23, 24, 25, 26, 27]
        let r = LyricsSync.assign(real, heard: heard(said, at), pieces: [(0, 10), (10, 20), (20, 30)], clock: { $0 }, total: 30)
        XCTAssertEqual(r.piece, [0, 0, 0, 0, 0, 0, 0, 1, 1, 1, 1, 1, 1, 2, 2, 2, 2, 2, 2, 2])
        XCTAssertGreaterThan(r.matched, 15)
    }

    func testMissingRepeatUsesTheTime() {
        // the hook is sung in all three pieces, but only heard in the first and the last
        let hook = ["shout", "it", "out", "loud"], real = ["first", "words", "here", "now"] + hook + hook + hook + ["these", "are", "last", "ones"]
        let said = ["first", "words", "here", "now"] + hook + hook + ["these", "are", "last", "ones"]
        let at: [Double] = [1, 2, 3, 4, 6, 7, 8, 9, 21, 22, 23, 24, 26, 27, 28, 29]
        let r = LyricsSync.assign(real, heard: heard(said, at), pieces: [(0, 10), (10, 20), (20, 30)], clock: { $0 }, total: 30)
        XCTAssertEqual(r.piece[8], 1, "the unheard repeat goes to the piece in between")
        XCTAssertEqual(r.piece[12], 2)
    }

    func testFinishKeepsOrderAndFillsGaps() {
        let t = LyricsSync.finish(["a - b", "-", "c d"], [[1, nil, 2], [nil], [3, 2.5]])
        XCTAssertEqual(t.map { $0.words.count }, [3, 1, 2])
        let all = t.flatMap(\.words)
        XCTAssertTrue(zip(all, all.dropFirst()).allSatisfy { $0 <= $1 })
    }

    func testEditedLineLosesItsWordTimes() {
        var s = Song(id: "x", name: "x", createdAt: Date(), length: 1000, peaks: [])
        s.lyrics = "one two\nthree four"
        s.lyricTimes = [10, 50]
        s.lyricWordTimes = [[10, 20], [50, 60]]
        XCTAssertEqual(s.wordTimes(1), [50, 60])
        s.lyrics = "one two\nthree four five"
        XCTAssertNil(s.wordTimes(1))
        XCTAssertEqual(s.wordTimes(0), [10, 20])
    }

    func testNewLyricsAreRecognised() {
        XCTAssertTrue(LyricsLineEditor.mostlyNew(["a", "b", "c"], old: ["a", "x", "y"]))
        XCTAssertFalse(LyricsLineEditor.mostlyNew(["a", "b", "c!"], old: ["a", "b", "c"]))
    }
}
