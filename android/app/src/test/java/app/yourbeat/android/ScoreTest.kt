package app.yourbeat.android

import java.io.File
import kotlin.math.PI
import kotlin.math.abs
import kotlin.math.exp
import kotlin.math.min
import kotlin.math.sin
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/** Tab and sheet music, on made-up parts where the right answer is known. */
class ScoreTest {
    private class Rng(private var s: Int = 1) { fun next(): Double { s = s * 1_664_525 + 1_013_904_223; return s.toUInt().toDouble() / 4_294_967_296.0 } }
    private class Struck(val q: Int, val t: Double, val drum: Drum)

    private fun hit(x: FloatArray, t: Double, d: Drum, rng: Rng) {
        val o = (t * SAMPLE_RATE).toInt()
        val ring = d == Drum.CRASH || d == Drum.OPEN_HAT
        var ph = 0.0
        var ph2 = 0.0
        var body = 0.0
        var hp = 0.0
        var p = 0.0
        for (i in 0 until (SAMPLE_RATE * if (ring) 1.2 else 0.35).toInt()) {
            if (o + i >= x.size) break
            val u = i / SAMPLE_RATE.toDouble()
            val n = rng.next() * 2 - 1
            val turn = 2 * PI / SAMPLE_RATE
            val v = when (d) {
                Drum.KICK -> { ph += turn * (55 + 90 * exp(-u * 45)); 0.9 * sin(ph) * exp(-u * 14) + 0.12 * n * exp(-u * 300) }
                Drum.SNARE -> {
                    ph += turn * 190; ph2 += turn * 304; body += 0.5 * (n - body)
                    0.4 * (sin(ph) + 0.5 * sin(ph2)) * exp(-u * 25) + 0.5 * (0.7 * body + 0.3 * n) * exp(-u * 18)
                }
                Drum.FLOOR_TOM, Drum.MID_TOM, Drum.HIGH_TOM -> {
                    ph += turn * ((if (d == Drum.FLOOR_TOM) 90 else if (d == Drum.MID_TOM) 130 else 190) + 30 * exp(-u * 30))
                    0.7 * sin(ph) * exp(-u * 9) + 0.08 * n * exp(-u * 150)
                }
                else -> {
                    val e = n - p; p = n; hp = 0.45 * (hp + e)
                    (if (d == Drum.CRASH) 0.5 else 0.28) * hp * exp(-u * (if (d == Drum.CLOSED_HAT) 45 else if (d == Drum.OPEN_HAT) 6 else 3))
                }
            }
            x[o + i] += (v * min(1.0, i / 20.0)).toFloat()
        }
    }

    /** Rock beat with an open hi-hat, a crash every 4 bars and a tom fill before it. */
    private fun groove(bpm: Double, bars: Int, start: Double): Pair<FloatArray, List<Struck>> {
        val six = 60 / bpm / 4
        val rng = Rng()
        val x = FloatArray(((start + bars * 16 * six + 1) * SAMPLE_RATE).toInt())
        val ref = ArrayList<Struck>()
        for (b in 0 until bars) for (q in 0 until 16) {
            val t = start + (b * 16 + q) * six + (rng.next() - 0.5) * 0.01
            val now = ArrayList<Drum>()
            val fill = b % 4 == 3 && q >= 12
            if (q == 0 || q == 8 || q == 10) now += Drum.KICK
            if (q == 4 || q == 12 && !fill) now += Drum.SNARE
            if (fill) now += listOf(Drum.HIGH_TOM, Drum.HIGH_TOM, Drum.MID_TOM, Drum.FLOOR_TOM)[q - 12]
            else if (q == 0 && b % 4 == 0 && b > 0) now += Drum.CRASH
            else if (q == 14) now += Drum.OPEN_HAT else if (q % 2 == 0) now += Drum.CLOSED_HAT
            for (d in now) { hit(x, t, d, rng); ref += Struck(b * 16 + q, t, d) }
        }
        return x to ref
    }

    @Test fun findsDrumHits() {
        val (x, ref) = groove(110.0, 16, 0.3)
        val got = DrumTranscriber.hits(MonoArray(x))
        fun kind(d: Drum) = when (d) { Drum.HIGH_TOM, Drum.MID_TOM, Drum.FLOOR_TOM -> "tom"; Drum.CLOSED_HAT, Drum.OPEN_HAT -> "hat"; else -> d.name }
        for ((name, least) in listOf("KICK" to 0.95, "SNARE" to 0.95, "tom" to 0.75, "CRASH" to 0.6, "hat" to 0.5)) {
            val want = ref.filter { kind(it.drum) == name }
            val found = got.filter { kind(it.drum) == name }
            val right = want.count { w -> found.any { abs(it.time - w.t) < 0.03 } }
            val wrong = found.count { f -> want.none { abs(it.t - f.time) < 0.03 } }
            println("$name: $right of ${want.size} right, $wrong extra")
            assertTrue("$name $right of ${want.size}", right >= least * want.size)
            assertTrue("$name $wrong extra", wrong <= maxOf(1, want.size / 10))
        }
        // hi-hats under a kick or snare can't be heard; writing the part down fills them in
        val written = Quantizer.drums(got, IntArray(70) { ((0.3 + it * 60 / 110.0) * SAMPLE_RATE).toInt() })
        val want = ref.filter { kind(it.drum) == "hat" }.map { it.q }.toSet()
        val have = written.filter { kind(Drum.of(it.midi)!!) == "hat" }.map { it.start }.toSet()
        assertTrue("${(want intersect have).size} of ${want.size}", (want intersect have).size >= want.size * 85 / 100)
        assertTrue("${have - want}", (have - want).size <= 4)
        assertTrue(DrumTranscriber.hits(MonoArray(FloatArray(200_000))).isEmpty())
        assertTrue(DrumTranscriber.hits(MonoArray(FloatArray(0))).isEmpty())
    }

    private val halfSeconds = IntArray(64) { it * SAMPLE_RATE / 2 }

    @Test fun drumsLandOnTheBeat() {
        val hits = (0 until 32).flatMap { b ->
            val t = b * 0.5
            listOfNotNull(DrumHit(t, if (b % 2 == 0) Drum.SNARE else Drum.KICK), if (b % 2 == 1) DrumHit(t, Drum.CLOSED_HAT) else null, DrumHit(t + 0.25, Drum.CLOSED_HAT))
        }
        val n = Quantizer.drums(hits, halfSeconds)
        assertEquals(1, Quantizer.firstBeat(emptyList(), n, 4) % 2)
        assertTrue(n.count { it.midi == Drum.CLOSED_HAT.midi } >= 60)
        assertTrue("nothing crosses a beat", n.all { it.start / 4 == (it.end - 1) / 4 && it.end > it.start })
    }

    @Test fun strumsBecomeChords() {
        val notes = (0 until 16).flatMap { b -> listOf(48, 52, 55, 60).mapIndexed { i, m -> PlayedNote(b + i * 0.012, 1.1, m) } }
        val q = Quantizer.chords(notes, halfSeconds)
        assertEquals(64, q.size)
        assertEquals((0 until 16).map { it * 8 }.toSet(), q.map { it.start }.toSet())
        assertTrue(q.dropLast(4).all { it.end - it.start == 8 })
    }

    @Test fun notesLandOnTheRightBeat() {
        // chord roots on beat 3 of the tracked beats, played 40 ms late: bar lines should move there and the lateness go
        val notes = (0 until 14).flatMap { bar ->
            val t = 1.04 + bar * 2
            val root = listOf(33, 29, 36, 31)[bar % 4]
            listOf(PlayedNote(t, 0.9, root), PlayedNote(t + 1, 0.2, root), PlayedNote(t + 1.25, 0.7, root))
        }
        val q = Quantizer.melody(notes, halfSeconds)
        assertEquals(2, Quantizer.firstBeat(q, emptyList(), 4))
        assertEquals(listOf(8, 16, 18), q.take(3).map { it.start })
        assertEquals(notes.map { it.midi }, q.map { it.midi })
        val g = ScoreGrid(120.0, halfSeconds.asList(), 4, 2)
        for (p in listOf(10.25, -1.5, 70.0)) assertEquals(p, g.position(g.frame(p)), 0.001)
    }

    @Test fun findsBassNotes() {
        val pitches = listOf(33, 33, 40, 36, 31, 31, 38, 35, 29, 41, 36, 28, 45, 43, 40, 52)
        for ((step, fundamental) in listOf(0.5 to 1.0, 0.25 to 1.0, 0.25 to 0.3)) {
            val x = FloatArray(12 * SAMPLE_RATE)
            val ref = generateSequence(0.5) { it + step }.takeWhile { it < 11 }.toList().mapIndexed { i, t -> PlayedNote(t, step * 0.85, pitches[i % 16]) }
            for (n in ref) {
                val f = hertz(n.midi.toDouble())
                for (h in 1 until 12) if (f * h < 3000) {
                    val g = 0.4 * sin(PI * h * 0.22) / h * if (h == 1) fundamental else 1.0
                    for (i in 0 until ((n.length + 0.03) * SAMPLE_RATE).toInt()) {
                        val u = i / SAMPLE_RATE.toDouble()
                        val fade = if (u > n.length) maxOf(0.0, 1 - (u - n.length) / 0.03) else 1.0
                        x[(n.start * SAMPLE_RATE).toInt() + i] += (g * sin(2 * PI * f * h * u + 0.7 * h) * exp(-u * (1.2 + h * 0.9)) * min(1.0, u / 0.004) * fade).toFloat()
                    }
                }
            }
            val got = BassPitch.notes(MonoArray(x))
            val hits = ref.count { r -> got.any { it.midi == r.midi && abs(it.start - r.start) < 0.06 } }
            println("bass: $hits of ${ref.size} right, ${got.size} found")
            assertTrue(hits >= ref.size * 9 / 10 && got.size <= ref.size * 11 / 10 + 1)
        }
        assertTrue(BassPitch.notes(MonoArray(FloatArray(200_000))).isEmpty())
        assertTrue(BassPitch.notes(MonoArray(FloatArray(0))).isEmpty())
    }

    @Test fun beatsFollowADrummerWhoSpeedsUp() {
        // 118 to 122 BPM over 40 seconds; one fixed tempo ends up most of a beat out
        val times = generateSequence(0.4) { it + 60 / (118 + 4 * it / 40) }.takeWhile { it < 40 }.toList()
        val rng = Rng(5)
        val drums = FloatArray(41 * SAMPLE_RATE)
        for (b in times) for (i in 0 until 4000) {
            val u = i / SAMPLE_RATE.toDouble()
            drums[(b * SAMPLE_RATE).toInt() + i] += (0.6 * sin(2 * PI * 70 * u) * exp(-u * 25) + (rng.next() * 0.4 - 0.2) * exp(-u * 80)).toFloat()
        }
        val beats = BeatGrid.track(MonoArray(drums), listOf(MonoArray(FloatArray(drums.size))), 119.5).map { it / SAMPLE_RATE.toDouble() }
        val good = times.count { b -> beats.any { abs(it - b) < 0.035 } }
        assertTrue("$good of ${times.size}", good >= times.size * 95 / 100 && abs(beats.size - times.size) <= 2)
    }

    @Test fun everyBarAddsUp() {
        val rnd = java.util.Random(4)
        for (perBar in 3..5) for (phase in 0 until perBar) {
            var q = rnd.nextInt(10)
            val notes = List(80) { val e = q + 1 + rnd.nextInt(23); (q until e).also { q = e + listOf(0, 0, 2, 5)[rnd.nextInt(4)] } }
            val bars = ScoreNotation.bars(notes, perBar, phase).bars
            for (bar in bars) {
                var at = 0
                for (i in bar) { assertEquals(at, i.at); at += i.length; assertTrue(i.length in listOf(1, 2, 3, 4, 6, 8, 12, 16)) }
                assertEquals(perBar * 4, at)
            }
            assertEquals(80, bars.flatten().count { it.note != null && !it.tiedFromPrevious })
        }
    }

    @Test fun fingersStayPut() {
        assertEquals(List(4) { FretSpot(it, 0) }, BassFingering.spots(listOf(28, 33, 38, 43), BassTuning.STANDARD))
        val run = listOf(36, 38, 40, 41, 43, 45, 47, 48)
        val spots = BassFingering.spots(run, BassTuning.STANDARD)
        run.zip(spots) { m, s -> assertEquals(m, BassTuning.STANDARD.open[s.string] + s.fret) }
        assertTrue(spots.maxOf { it.fret } <= 7)
        assertEquals(2, BassFingering.spots(listOf(20, 90), BassTuning.STANDARD).size)
        assertEquals(listOf(BassTuning.STANDARD, BassTuning.DROP_D, BassTuning.FIVE), listOf(listOf(33, 36, 28), listOf(26, 26, 26, 33), listOf(23, 24, 23, 33)).map(BassTuning.AUTO::resolved))

        val chords = listOf(listOf(40, 47, 52, 55, 59, 64), listOf(48, 52, 55, 60, 64), listOf(45, 52, 57), listOf(41, 48, 53, 57, 60, 65), listOf(76), (40..47).toList())
        val got = GuitarFingering.spots(chords, GuitarTuning.STANDARD)
        for (g in got) {
            assertEquals("one note to a string", g.spots.size, g.spots.map { it.string }.toSet().size)
            g.midi.zip(g.spots) { m, s -> assertEquals(m, GuitarTuning.STANDARD.open[s.string] + s.fret) }
            val f = g.spots.map { it.fret }.filter { it > 0 }
            assertTrue(f.isEmpty() || f.max() - f.min() <= 4)
        }
        fun frets(i: Int) = got[i].spots.map { it.fret }
        assertEquals("E minor", listOf(0, 2, 2, 0, 0, 0), frets(0))
        assertEquals("C", listOf(3, 2, 0, 1, 0), frets(1))
        assertEquals("F", listOf(1, 3, 3, 2, 1, 1), frets(3))
        assertEquals(GuitarTuning.DROP_D, GuitarTuning.AUTO.resolved(listOf(38, 38, 38, 45)))
        assertEquals(2, GuitarFingering.spots(listOf(listOf(20), listOf(110)), GuitarTuning.STANDARD).size)
    }

    @Test fun keysAndSpelling() {
        fun key(root: Int) = ScoreNotation.keySignature(listOf(0, 2, 4, 5, 7, 9, 11, 0, 7).map { ScoreChart.Note(0, 4, root + it) })
        assertEquals(listOf(0, 1, -3), listOf(36, 31, 39).map(::key))
        assertEquals(ScoreNotation.Spelling(3, 1, 1), ScoreNotation.spell(30, 2))
        assertEquals(ScoreNotation.Spelling(6, -1, 1), ScoreNotation.spell(34, -2))
        assertEquals(listOf(3, 0), ScoreNotation.signatureLetters(2))
        assertEquals(listOf(6, 2), ScoreNotation.signatureLetters(-2))
    }

    /** A plucked string (Karplus-Strong). */
    private fun pluck(x: FloatArray, t: Double, d: Double, midi: Int, rng: Rng) {
        val period = SAMPLE_RATE / hertz(midi.toDouble()) - 0.5
        val whole = period.toInt()
        val part = (period - whole).toFloat()
        val line = FloatArray(whole + 1)
        var soft = 0f
        var last = 0f
        var p = 0
        for (i in line.indices) { soft += 0.5f * ((rng.next() * 2 - 1).toFloat() - soft); line[i] = soft }
        val o = (t * SAMPLE_RATE).toInt()
        for (i in 0 until ((d + 0.05) * SAMPLE_RATE).toInt()) {
            if (o + i >= x.size) break
            val y = line[p] * part + line[(p + 1) % line.size] * (1 - part)
            line[p] = 0.9965f * 0.5f * (y + last)
            last = y
            p = (p + 1) % line.size
            val u = i / SAMPLE_RATE.toDouble()
            x[o + i] += 0.6f * y * (if (u > d) maxOf(0.0, 1 - (u - d) / 0.05) else 1.0).toFloat()
        }
    }

    /** From the stems to the finished page, with the guitar model. */
    @Test fun writesDownASong() {
        val six = 60 / 100.0 / 4
        val start = 0.6
        val drums = groove(100.0, 12, start).first
        val bass = FloatArray(drums.size)
        val guitar = FloatArray(drums.size)
        val rng = Rng(7)
        val picks = listOf(listOf(45, 57, 60, 64), listOf(48, 55, 60, 64), listOf(43, 55, 59, 62), listOf(50, 57, 62, 66))
        val ref = (0 until 12).flatMap { b -> (0 until 8).map { e ->
            val q = b * 16 + e * 2
            pluck(bass, start + q * six, six * 1.8, listOf(33, 36, 31, 38)[b % 4], rng)
            val m = picks[b % 4][listOf(0, 1, 2, 3, 1, 3, 2, 1)[e]]
            pluck(guitar, start + q * six, six * 1.8, m, rng)
            q to m
        } }
        val stems = List(6) { MonoArray(when (it) { 0 -> drums; 1 -> bass; Stem.GUITAR.ordinal -> guitar; else -> FloatArray(drums.size) }) }
        val dir = File(System.getProperty("java.io.tmpdir"), "score-${System.nanoTime()}").apply { mkdirs() }
        try {
            val store = ScoreStore(dir)
            val song = Song("s", "s", 0, drums.size, emptyList(), separated = true, bpm = 100.0)
            val asset = listOf("src/main/assets", "app/src/main/assets", System.getenv("ASSETS") ?: "").map { File(it, "guitar_notes.onnx") }.first { it.exists() }
            fun find(p: ScorePart) = ScoreFinder.find(p, song, stems, store, asset::readBytes, 4)
            val (grid, chart) = find(ScorePart.GUITAR)
            val first = Math.round(grid.position((start * SAMPLE_RATE).toInt())).toInt()
            assertEquals("bars start where the song's do", 0, Math.floorMod(first - grid.phase, 4))
            val right = ref.count { (q, m) -> chart.notes.any { it.midi == m && it.start == first * 4 + q } }
            println("guitar: $right of ${ref.size} right, ${chart.notes.size} written")
            assertTrue("$right of ${ref.size}, ${chart.notes.size} written", right >= ref.size * 85 / 100 && chart.notes.size <= ref.size * 13 / 10)
            for (part in ScorePart.entries) {
                assertNotNull(store.chart(part, grid))
                val f = find(part)
                assertEquals(grid, f.first)
                val page = ScorePage(part, grid, f.second, 0, BassTuning.AUTO, GuitarTuning.AUTO)
                assertTrue(page.bars.size >= 12 && page.bars.all { b -> b.sumOf { it.length } == 16 })
                assertTrue(page.events.all { e -> e.marks.all { it.line in page.lineNames.indices } })
            }
            assertNull(store.grid(song.copy(bpm = 120.0)))
            store.clear()
            assertNull(store.grid(song))
        } finally { dir.deleteRecursively() }
    }
}
