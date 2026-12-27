package app.yourbeat.android

import java.util.Random
import kotlin.math.PI
import kotlin.math.cos
import kotlin.math.exp
import kotlin.math.sin
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/** Game mode scoring on synthetic audio: a guitar stem of tone bursts, and takes that follow it or don't. */
class GameTest {
    private val seconds = 12
    private val notes = List(22) { 0.5 + it * 0.5 }

    private fun bursts(at: List<Double>, freq: Double, level: Double = 0.5, noise: Double = 0.0): FloatArray {
        val x = FloatArray(seconds * SAMPLE_RATE)
        val rnd = Random(3)
        for (s in at) for (i in 0 until SAMPLE_RATE / 4) {
            val u = i / SAMPLE_RATE.toDouble()
            val fade = if (u > 0.2) 0.5 + 0.5 * cos(PI * (u - 0.2) / 0.05) else 1.0       // a smooth end, like a real note release
            val k = (s * SAMPLE_RATE).toInt() + i
            if (k < x.size) x[k] += (sin(2 * PI * freq * u) * level * exp(-u * 8) * fade).toFloat()
        }
        for (i in x.indices) x[i] += ((rnd.nextDouble() - 0.5) * noise).toFloat()
        return x
    }

    private fun stems() = List(6) { MonoArray(if (it == Stem.GUITAR.ordinal) bursts(notes, 440.0) else FloatArray(seconds * SAMPLE_RATE)) }
    private fun score(mic: FloatArray, start: Double = 0.0) =
        GameScorer.score(Stem.GUITAR, stems(), MonoArray(mic), listOf(Piece(0, seconds * SAMPLE_RATE, start, 1.0)), 0, emptyList())

    @Test fun aGoodTakeScoresHigh() {
        val r = score(bursts(notes.map { it + 0.02 }, 440.0, 0.3, 0.006))
        assertTrue("$r", r.score > 75 && r.hits > r.expected * 8 / 10 && r.streak > r.expected / 2)
        assertEquals(20.0, r.offsetMs!!.toDouble(), 15.0)
        assertEquals(r.expected, r.parts.sumOf { it.expected })
        assertEquals(r.hits, r.perfect + r.good + r.ok)
    }

    @Test fun aWrongTakeScoresLow() {
        val r = score(bursts(notes.map { it + 0.22 }, 311.0, 0.3, 0.006))
        assertTrue("$r", r.score < 40)
    }

    /** Not playing must not score, however quiet or noisy the room is. */
    @Test fun anEmptyRoomHasNoScore() {
        for (level in listOf(0.0, 0.0004, 0.01, 0.1)) for (rumble in listOf(false, true)) {
            val rnd = Random(5)
            var low = 0.0
            val mic = FloatArray(seconds * SAMPLE_RATE) {
                val n = rnd.nextGaussian()
                low = low * 0.99 + n * 0.14      // mostly below 70 Hz, as from a fan or traffic
                (level * if (rumble) low * 0.7 + n * 0.3 else n).toFloat()
            }
            val r = runCatching { score(mic) }
            assertTrue("level $level, rumble $rumble: $r", r.exceptionOrNull() is GameProblem || r.getOrThrow().score < 20)
        }
    }

    @Test fun aSoftTakeStillScores() {
        val r = score(bursts(notes.map { it + 0.02 }, 440.0, 0.01, 0.0005))
        assertTrue("$r", r.score > 75)
    }

    /** Eighth notes on a ringing string, so that the sound never dies away. */
    @Test fun ringingNotesAreHeard() {
        val mic = FloatArray(seconds * SAMPLE_RATE)
        for (s in notes) for (i in (s * SAMPLE_RATE).toInt() until mic.size) {
            val u = i / SAMPLE_RATE.toDouble() - s
            if (u < 3) mic[i] += (0.1 * sin(2 * PI * 440 * u) * exp(-u * 1.5)).toFloat()
        }
        val r = score(mic)
        assertTrue("$r", r.hits > r.expected * 7 / 10)
    }

    @Test fun loopsAndPausesMakePieces() {
        // half speed from 10 s, a loop back from 12 s to 10 s, with a silent start and jittery clocks
        val rnd = Random(1)
        val heard = ArrayList<Heard>()
        val zero = 5_000_000_000L
        for (k in 0 until 400) {
            val t = k * 0.02
            val song = when { t < 1 -> 10.0; t < 5 -> 10 + (t - 1) / 2; else -> 10 + (t - 5) / 2 }
            heard.add(Heard(zero + (t * 1e9).toLong(), ((song + rnd.nextGaussian() * 0.002) * SAMPLE_RATE).toInt(), 0.5f))
        }
        val p = GameScorer.pieces(heard, zero)
        assertEquals("$p", 2, p.size)
        val s = SAMPLE_RATE.toDouble()
        assertEquals(1.0, p[0].start - (p[0].from / s - 10) / 0.5, 0.02)
        assertEquals(5.0, p[1].start - (p[1].from / s - 10) / 0.5, 0.02)
        assertEquals(12.0, p[0].to / s, 0.05)
        assertEquals(0.5, p[1].speed, 0.0)
    }

    private fun result(score: Int, timing: Int = 70, streak: Int = 10, hits: Int = 20) = GameResult(Stem.GUITAR, score, timing, 40, hits, 24, offsetMs = 10, streak = streak)
    private fun take(score: Int, streak: Int?, daysAgo: Int = 0) = GameTake(System.currentTimeMillis() - daysAgo * 86_400_000L, "Guitar", score, 60, 50, streak)

    @Test fun aFirstTakeIsNotCelebrated() {
        val r = GameFeedback.records(result(50), emptyList(), emptyList())
        assertEquals(GameRecord.Kind.FIRST_TAKE, r.first().kind)
        assertFalse(r.any { it.celebrates })
    }

    @Test fun recordsAreCelebrated() {
        val old = listOf(take(60, 8))
        val r = result(72, streak = 15).let { it.copy(records = GameFeedback.records(it, old, old)) }
        assertEquals(setOf(GameRecord.Kind.BEST_SCORE, GameRecord.Kind.BEST_STREAK), r.records.map { it.kind }.toSet())
        assertTrue(GameFeedback.quip(r) in GameFeedback.celebrate)
        val better = listOf(take(90, 30))
        val none = result(40, 40, 5).let { it.copy(records = GameFeedback.records(it, better, better)) }
        assertTrue(none.records.isEmpty())
        assertFalse(GameFeedback.quip(none) in GameFeedback.celebrate)
    }

    @Test fun flawlessAndDaysInARow() {
        val old = listOf(take(50, 3, 1), take(55, 3, 2))
        val r = GameFeedback.records(result(80, hits = 24), old, old)
        assertTrue(r.any { it.kind == GameRecord.Kind.FLAWLESS })
        assertTrue(r.any { it.title == "3 days in a row" })
    }

    @Test fun partsComeFromMarkersOrSlices() {
        val s = SAMPLE_RATE
        val named = GameScorer.parts(0, 60 * s, listOf(Marker(10 * s, "Verse"), Marker(30 * s, "Chorus"), Marker(45 * s, "Chorus")))
        assertEquals(listOf("Intro", "Verse", "Chorus 1", "Chorus 2"), named.map { it.first })
        assertEquals(60 * s, named.last().third)
        val sliced = GameScorer.parts(0, 60 * s, emptyList())
        assertEquals(listOf(0, 15 * s, 30 * s, 45 * s), sliced.map { it.second })
        assertEquals("one marker is no better than none", 4, GameScorer.parts(0, 60 * s, listOf(Marker(0, "All"))).size)
    }
}
