package app.yourbeat.android

import java.io.File
import java.util.UUID
import kotlin.math.PI
import kotlin.math.abs
import kotlin.math.atan2
import kotlin.math.cos
import kotlin.math.floor
import kotlin.math.max
import kotlin.math.min
import kotlin.math.roundToInt
import kotlin.math.sin
import kotlin.math.sqrt
import kotlinx.serialization.Serializable
import kotlinx.serialization.json.Json

// Writing a part down as tab and sheet music. No Android dependencies. The same rules as the iPhone app.

/** The parts YourBeat can write down. */
enum class ScorePart(val stem: Stem) { BASS(Stem.BASS), GUITAR(Stem.GUITAR), DRUMS(Stem.DRUMS) }

/** The beats and bar lines of a song, shared by every written part so they always agree. */
@Serializable
data class ScoreGrid(
    /** The tempo the beats were tracked from. A different tempo means tracking again. */
    val bpm: Double,
    /** Frame of every beat. Tracked from the playing, so it follows a band that speeds up or slows down. */
    val beats: List<Int>,
    val beatsPerBar: Int,
    /** Which beat (0 until [beatsPerBar]) is the first "beat 1". */
    val phase: Int,
    /** Ties the saved parts to these beats: parts written on older beats are found again. */
    val id: String = UUID.randomUUID().toString(),
    val version: Int = VERSION) {
    val at by lazy { beats.toIntArray() }

    /** Position in beats (fractional) of a frame of the song. */
    fun position(frame: Int) = BeatGrid.position(frame.toDouble(), at)

    /** Frame of a position in beats. */
    fun frame(position: Double): Int {
        val i = floor(position).toInt().coerceIn(0, at.size - 2)
        return (at[i] + (position - i) * (at[i + 1] - at[i])).roundToInt()
    }

    companion object { const val VERSION = 1 }
}

/** One part written down: which notes, on which sixteenth of which beat. Notes that start together are a chord. */
@Serializable
data class ScoreChart(val grid: String, val notes: List<Note>, val version: Int = VERSION) {
    /** Times are in sixteenths from the first tracked beat. Pitches are as they sound; for drums, General MIDI numbers. */
    @Serializable
    data class Note(val start: Int, val end: Int, val midi: Int)

    companion object { const val VERSION = 1 }
}

/** The written parts of a song, saved in its folder. */
class ScoreStore(private val dir: File) {
    private val json = Json { ignoreUnknownKeys = true }
    private val gridFile = File(dir, "grid.json")
    private fun file(p: ScorePart) = File(dir, p.name.lowercase() + ".json")

    fun grid(song: Song): ScoreGrid? = runCatching { json.decodeFromString<ScoreGrid>(gridFile.readText()) }.getOrNull()?.takeIf {
        it.version == ScoreGrid.VERSION && it.beats.size > 1 && it.beatsPerBar == max(1, song.beatsPerBar) && song.bpm != null && abs(it.bpm - song.bpm) < song.bpm * 0.005
    }

    fun chart(p: ScorePart, grid: ScoreGrid): ScoreChart? = runCatching { json.decodeFromString<ScoreChart>(file(p).readText()) }.getOrNull()
        ?.takeIf { it.version == ScoreChart.VERSION && it.grid == grid.id }

    fun save(g: ScoreGrid) = write(gridFile, json.encodeToString(ScoreGrid.serializer(), g))
    fun save(p: ScorePart, c: ScoreChart) = write(file(p), json.encodeToString(ScoreChart.serializer(), c))

    private fun write(f: File, text: String) {
        val part = File(dir, f.name + ".part")
        part.writeText(text)
        part.renameTo(f)
    }

    /** Forgets every written part, because the stems changed. */
    fun clear() { gridFile.delete(); ScorePart.entries.forEach { file(it).delete() } }
}

/** Listens to the stems and writes a part down: beats first, then notes, then the notes onto the beats. */
object ScoreFinder {
    /** The part and the beats it's written on. An empty chart means there's nothing to write down. */
    fun find(part: ScorePart, song: Song, stems: List<PcmSource>, store: ScoreStore, guitarModel: () -> ByteArray, threads: Int, again: Boolean = false): Pair<ScoreGrid, ScoreChart> {
        fun stem(s: Stem) = stems[s.ordinal]
        fun melody(beats: IntArray) = Quantizer.melody(BassPitch.notes(stem(Stem.BASS)), beats)
        fun drums(beats: IntArray) = Quantizer.drums(DrumTranscriber.hits(stem(Stem.DRUMS)), beats)
        fun chart(g: ScoreGrid, notes: List<ScoreChart.Note>) = ScoreChart(g.id, if (notes.size > 3) notes else emptyList())
        val bpm = song.bpm!!
        val grid = (if (again) null else store.grid(song)) ?: run {
            var beats = BeatGrid.track(stem(Stem.DRUMS), listOf(stem(Stem.GUITAR), stem(Stem.BASS)), bpm)
            if (beats.size < 8) {       // nothing to follow: a steady beat from the tempo
                val step = 60 / bpm * SAMPLE_RATE
                val first = song.beatOffset % step
                beats = IntArray(((song.frames - first) / step).toInt() + 2) { (first + it * step).roundToInt() }
            }
            // the bass and drums decide where the bars start, so both are written down on the way
            val low = melody(beats)
            val hits = drums(beats)
            val perBar = max(1, song.beatsPerBar)
            // if you set the tempo yourself, the first beat is where you put it
            val phase = if (song.tempoSource == TempoSource.YOU) Math.floorMod(BeatGrid.position(song.beatOffset.toDouble(), beats).roundToInt(), perBar)
                else Quantizer.firstBeat(low, hits, perBar)
            ScoreGrid(bpm, beats.asList(), perBar, phase).also {
                store.save(it)
                store.save(ScorePart.BASS, chart(it, low))
                store.save(ScorePart.DRUMS, chart(it, hits))
            }
        }
        store.chart(part, grid)?.let { return grid to it }
        val c = chart(grid, when (part) {
            ScorePart.BASS -> melody(grid.at)
            ScorePart.DRUMS -> drums(grid.at)
            ScorePart.GUITAR -> Quantizer.chords(GuitarTranscriber.notes(stem(Stem.GUITAR), guitarModel(), threads), grid.at)
        })
        store.save(part, c)
        return grid to c
    }
}

/** Puts played notes on sixteenths of the beat. */
object Quantizer {
    /** Finds the nearest sixteenth, leaning towards beats and eighths, which are far more common. */
    private class Snap(positions: List<Double>) {
        /** How far (in beats) the player sits behind or ahead of the drums, by feel or because low notes take time to build. */
        private val lag: Double

        init {
            val re = positions.sumOf { cos(4 * PI * it) }
            val im = positions.sumOf { sin(4 * PI * it) }
            val steady = if (positions.isEmpty()) 0.0 else sqrt(re * re + im * im) / positions.size
            lag = if (steady > 0.2) (atan2(im, re) / (4 * PI)).coerceIn(-0.2, 0.2) else 0.0
        }

        fun start(p: Double): Int {
            val v = (p - lag) * 4
            val lo = floor(v).toInt()
            fun cost(q: Int) = abs(v - q) + if (q and 1 != 0) 0.35 else if (q and 2 != 0) 0.08 else 0.0
            return if (cost(lo) <= cost(lo + 1)) lo else lo + 1
        }

        fun end(p: Double) = ((p - lag) * 4).roundToInt()
    }

    private fun position(sec: Double, beats: IntArray) = BeatGrid.position(sec * SAMPLE_RATE, beats)

    /** One note at a time. */
    fun melody(notes: List<PlayedNote>, beats: IntArray): List<ScoreChart.Note> {
        if (beats.size < 2 || notes.isEmpty()) return emptyList()
        val pos = notes.map { position(it.start, beats) }
        val snap = Snap(pos)
        val out = ArrayList<ScoreChart.Note>()
        var held = 0.0
        notes.forEachIndexed { k, n ->
            val q = snap.start(pos[k])
            val e = max(q + 1, snap.end(position(n.start + n.length, beats)))
            val l = out.lastOrNull()
            if (l != null && l.start >= q) {
                // two notes on one sixteenth: keep the longer
                if (held < n.length) { out[out.size - 1] = l.copy(midi = n.midi, end = max(l.start + 1, e)); held = n.length }
                return@forEachIndexed
            }
            if (l != null && q - l.end <= 1) out[out.size - 1] = l.copy(end = q)       // no overlaps, no tiny gaps
            out.add(ScoreChart.Note(q, e, n.midi))
            held = n.length
        }
        return out
    }

    /**
     * Several notes at a time. Notes struck together (a strum takes a moment) share a start and an end. A chord is
     * written until the next one starts, though on the guitar it may well ring on.
     */
    fun chords(notes: List<PlayedNote>, beats: IntArray): List<ScoreChart.Note> {
        if (beats.size < 2 || notes.isEmpty()) return emptyList()
        val groups = ArrayList<ArrayList<PlayedNote>>()
        for (n in notes.sortedWith(compareBy({ it.start }, { it.midi }))) {
            val g = groups.lastOrNull()
            if (g != null && n.start - g[0].start < 0.05) g.add(n) else groups.add(arrayListOf(n))
        }
        val pos = groups.map { g -> position(g.sumOf { it.start } / g.size, beats) }
        val snap = Snap(pos)
        class Chord(val start: Int, var end: Int, val midi: MutableSet<Int>)
        val out = ArrayList<Chord>()
        groups.forEachIndexed { k, g ->
            val l = out.lastOrNull()
            val q = max(snap.start(pos[k]), l?.start ?: Int.MIN_VALUE)
            val e = max(q + 1, g.maxOf { snap.end(position(it.start + it.length, beats)) })
            val midi = g.mapTo(sortedSetOf()) { it.midi }
            if (l != null && l.start == q) { l.midi += midi; l.end = max(l.end, e); return@forEachIndexed }
            if (l != null && q - l.end <= 1) l.end = q
            out.add(Chord(q, e, midi))
        }
        return out.flatMap { c -> c.midi.map { ScoreChart.Note(c.start, c.end, it) } }
    }

    /** Drum hits last until the next hit, or to the end of the beat: a drum has no length of its own to write. */
    fun drums(hits: List<DrumHit>, beats: IntArray): List<ScoreChart.Note> {
        if (beats.size < 2 || hits.isEmpty()) return emptyList()
        val pos = hits.map { position(it.time, beats) }
        val snap = Snap(pos)
        val at = java.util.TreeMap<Int, MutableSet<Drum>>()
        hits.forEachIndexed { k, h -> at.getOrPut(snap.start(pos[k])) { sortedSetOf() }.add(h.drum) }
        val hats = setOf(Drum.CLOSED_HAT, Drum.OPEN_HAT)
        fun ticks(q: Int) = at[q]?.any { it in hats } == true
        // a louder drum hides a hi-hat that keeps going on both sides of it, even a few in a row
        fun hides(q: Int) = at[q]?.let { d -> d.none { it in hats || it == Drum.CRASH } && d.any { it == Drum.KICK || it == Drum.SNARE } } == true
        val covered = ArrayList<Int>()
        for (step in 1..2) for (q in at.keys) {
            if (!ticks(q) || !hides(q + step)) continue
            var next = q + step
            while (hides(next) && next - q <= 4 * step) next += step
            if (ticks(next) && next - q <= 4 * step && (-8..8).count { ticks(q + it * step) } >= 5) for (x in q + step until next step step) covered.add(x)
        }
        for (q in covered) at[q]!!.add(Drum.CLOSED_HAT)
        val starts = at.keys.toList()
        return starts.flatMapIndexed { k, q ->
            val d = at[q]!!
            if (Drum.CRASH in d) d.removeAll(hats) else if (Drum.OPEN_HAT in d) d.remove(Drum.CLOSED_HAT)
            val end = min((Math.floorDiv(q, 4) + 1) * 4, starts.getOrElse(k + 1) { Int.MAX_VALUE })
            d.map { ScoreChart.Note(q, end, it.midi) }
        }
    }

    /** Which beat the bars start on: where the bass moves to a new note, with the snare on 2 and 4 and the kick on 1. */
    fun firstBeat(bass: List<ScoreChart.Note>, drums: List<ScoreChart.Note>, perBar: Int): Int {
        if (perBar < 2) return 0
        val low = DoubleArray(perBar)
        val hits = DoubleArray(perBar)
        var last = -1
        for (n in bass) {
            if (n.midi % 12 != last && n.start % 4 == 0) low[Math.floorMod(n.start / 4, perBar)] += 1 + min(1.0, (n.end - n.start) / 8.0)
            last = n.midi % 12
        }
        for (n in drums) if (n.start % 4 == 0) {
            val b = n.start / 4
            when (Drum.of(n.midi)) {
                Drum.SNARE -> if (perBar == 4) for (k in intArrayOf(1, 3)) hits[Math.floorMod(b - k, 4)] += 1.0
                Drum.KICK -> hits[Math.floorMod(b, perBar)] += 0.5
                Drum.CRASH -> hits[Math.floorMod(b, perBar)] += 3.0
                else -> {}
            }
        }
        fun share(v: DoubleArray, i: Int) = v.sum().let { if (it > 0) v[i] / it else 0.0 }
        return (0 until perBar).maxBy { share(low, it) + share(hits, it) }
    }
}

// Where to play it

data class FretSpot(val string: Int, val fret: Int)

/** [open] strings and their [names], lowest first. */
enum class BassTuning(val label: String, val open: List<Int>, val names: List<String>) {
    AUTO("Choose for me", listOf(28, 33, 38, 43), listOf("E", "A", "D", "G")),
    STANDARD("4-string (E A D G)", listOf(28, 33, 38, 43), listOf("E", "A", "D", "G")),
    DROP_D("4-string, drop D", listOf(26, 33, 38, 43), listOf("D", "A", "D", "G")),
    FIVE("5-string (B E A D G)", listOf(23, 28, 33, 38, 43), listOf("B", "E", "A", "D", "G"));

    /** The simplest bass that reaches the low notes. A stray one or two are more likely mistakes than a different bass. */
    fun resolved(notes: List<Int>): BassTuning {
        if (this != AUTO) return this
        val few = max(1, notes.size / 50)
        return listOf(STANDARD, DROP_D).firstOrNull { t -> notes.count { it < t.open[0] } <= few } ?: FIVE
    }
}

enum class GuitarTuning(val label: String, val open: List<Int>, val names: List<String>) {
    AUTO("Choose for me", listOf(40, 45, 50, 55, 59, 64), listOf("E", "A", "D", "G", "B", "E")),
    STANDARD("Standard (E A D G B E)", listOf(40, 45, 50, 55, 59, 64), listOf("E", "A", "D", "G", "B", "E")),
    HALF_DOWN("Half a step down", listOf(39, 44, 49, 54, 58, 63), listOf("E♭", "A♭", "D♭", "G♭", "B♭", "E♭")),
    DROP_D("Drop D", listOf(38, 45, 50, 55, 59, 64), listOf("D", "A", "D", "G", "B", "E")),
    DROP_C("Drop C", listOf(36, 43, 48, 53, 57, 62), listOf("C", "G", "C", "F", "A", "D"));

    /** The most usual tuning that reaches the low notes. A stray one or two are more likely mistakes. */
    fun resolved(notes: List<Int>): GuitarTuning {
        if (this != AUTO) return this
        val few = max(1, notes.size / 100)
        return listOf(STANDARD, HALF_DOWN, DROP_D).firstOrNull { t -> notes.count { it < t.open[0] } <= few } ?: DROP_C
    }
}

/** One way to play a moment of the song, on the cheapest path there. */
private class Reach(val cost: Double, val hand: Int, val from: Int)

/** The choice made at each step of the cheapest path. */
private fun trace(table: List<List<Reach>>): List<Int> {
    if (table.isEmpty()) return emptyList()
    val out = IntArray(table.size)
    var j = table.last().indices.minBy { table.last()[it].cost }
    for (k in table.indices.reversed()) { out[k] = j; j = max(0, table[k][j].from) }
    return out.asList()
}

object BassFingering {
    private const val FRETS = 20

    /** String and fret for each note, keeping the hand as still as it can. Notes the bass can't reach move an octave. */
    fun spots(midi: List<Int>, tuning: BassTuning): List<FretSpot> {
        val open = tuning.open
        val table = ArrayList<List<Reach>>()
        val choices = midi.map { note ->
            var m = note
            while (m < open.first()) m += 12
            while (m > open.last() + FRETS) m -= 12
            open.indices.filter { m - open[it] in 0..FRETS }.map { FretSpot(it, m - open[it]) }
        }
        choices.forEachIndexed { k, c ->
            table.add(c.map { spot ->
                val own = 0.12 * spot.fret
                if (k == 0) return@map Reach(own, max(1, spot.fret), -1)
                table[k - 1].mapIndexed { j, p ->
                    val move = if (spot.fret == 0) 0 else abs(spot.fret - p.hand)
                    Reach(p.cost + own + (if (move <= 3) move * 0.2 else 0.6 + (move - 3) * 0.8) + 0.25 * abs(spot.string - choices[k - 1][j].string),
                        if (spot.fret == 0) p.hand else spot.fret, j)
                }.minBy { it.cost }
            })
        }
        return trace(table).mapIndexed { k, j -> choices[k][j] }
    }
}

object GuitarFingering {
    private const val FRETS = 19

    /** The notes of a chord that can be played, lowest first, and where. */
    class Held(val midi: List<Int>, val spots: List<FretSpot>)

    /** Ways to hold these notes: one to a string, fretted notes within four frets. Lowest note first. */
    private fun shapes(midi: List<Int>, open: List<Int>): List<List<FretSpot>> {
        val out = ArrayList<List<FretSpot>>()
        fun place(k: Int, from: Int, held: List<FretSpot>, lo: Int, hi: Int) {
            if (k == midi.size) { out.add(held); return }
            if (open.size - from < midi.size - k) return
            for (s in from until open.size) {
                val f = midi[k] - open[s]
                if (f !in 0..FRETS) continue
                val l = if (f == 0) lo else min(lo, f)
                val h = if (f == 0) hi else max(hi, f)
                if (h - l <= 4) place(k + 1, s + 1, held + FretSpot(s, f), l, h)
            }
        }
        place(0, 0, emptyList(), 99, 0)
        return out
    }

    /** How awkward a shape is by itself. */
    private fun effort(shape: List<FretSpot>): Double {
        val f = shape.map { it.fret }.filter { it > 0 }
        if (f.isEmpty()) return 0.0
        val lo = f.min()
        var c = 0.08 * f.average() + if (f.max() - lo > 3) 0.8 else 0.0
        val fingers = if (f.count { it == lo } > 1) f.count { it > lo } + 1 else f.size       // the low fret can be barred
        if (fingers > 4) c += 3
        for ((a, b) in shape.zipWithNext()) c += 0.2 * (b.string - a.string - 1)
        // open strings are easy near the nut and unlikely far from it
        if (lo > 5) c += 0.4 * (shape.size - f.size)
        return c
    }

    /** What can be played of each chord and where, keeping the hand as still as it can. */
    fun spots(chords: List<List<Int>>, tuning: GuitarTuning): List<Held> {
        val open = tuning.open
        val table = ArrayList<List<Reach>>()
        val notes = ArrayList<List<Int>>()
        val choices = ArrayList<List<List<FretSpot>>>()
        for (chord in chords) {
            val m = chord.map { n ->
                var v = n
                while (v < open.first()) v += 12
                while (v > open.last() + FRETS) v -= 12
                v
            }.toSortedSet().toMutableList()
            while (m.size > 6) m.removeAt(spare(m))
            var s = shapes(m, open)
            while (s.isEmpty() && m.size > 1) { m.removeAt(spare(m)); s = shapes(m, open) }
            s = s.sortedBy(::effort).take(16)
            val before = table.lastOrNull()
            table.add(s.map { shape ->
                val low = shape.map { it.fret }.filter { it > 0 }.minOrNull()
                val own = effort(shape)
                if (before == null) return@map Reach(own, low ?: 1, -1)
                before.mapIndexed { j, p ->
                    val move = if (low == null) 0 else abs(low - p.hand)
                    // past a point a jump is a jump: then the easier shape wins
                    Reach(p.cost + own + if (move <= 3) move * 0.2 else min(3.0, 0.6 + (move - 3) * 0.6), low ?: p.hand, j)
                }.minBy { it.cost }
            })
            notes.add(m)
            choices.add(s)
        }
        return trace(table).mapIndexed { k, j -> Held(notes[k], choices[k][j]) }
    }

    /** The note a chord misses least: one that doubles another an octave away, else one from the middle. */
    private fun spare(m: List<Int>): Int = (m.size - 1 downTo 1).firstOrNull { i -> m.take(i).any { (it - m[i]) % 12 == 0 } } ?: (m.size / 2)
}

// How to write it

/** One symbol on the page: a note or rest with a length that has a name (sixteenths: 1, 2, 3, 4, 6, 8, 12 or 16). */
data class ScoreItem(
    /** Sixteenths from the bar line. */
    val at: Int,
    val length: Int,
    /** Index into the notes, or null for a rest. */
    val note: Int?,
    val tiedFromPrevious: Boolean = false,
    val tiedToNext: Boolean = false)

object ScoreNotation {
    class Bars(val first: Int, val bars: List<List<ScoreItem>>)

    /**
     * Bars of symbols for notes that follow one another. Long notes are split and tied at bar lines and where a reader
     * needs to see the beat.
     */
    fun bars(notes: List<IntRange>, beatsPerBar: Int, phase: Int): Bars {
        if (notes.isEmpty()) return Bars(0, emptyList())
        val per = beatsPerBar * 4
        val origin = phase * 4
        fun bar(q: Int) = Math.floorDiv(q - origin, per)
        val first = min(0, bar(notes.first().first))
        val last = max(first, bar(notes.last().last))
        val out = List(last - first + 1) { ArrayList<ScoreItem>() }
        var cursor = first * per + origin
        fun add(from: Int, to: Int, note: Int?) {
            var q = from
            while (q < to) {
                val b = bar(q)
                val at = q - origin - b * per
                val len = piece(at, min(to - q, per - at), note == null)
                out[b - first].add(ScoreItem(at, len, note, note != null && q > from, note != null && q + len < to))
                q += len
            }
        }
        notes.forEachIndexed { k, n ->
            add(cursor, n.first, null)
            add(max(cursor, n.first), n.last + 1, k)
            cursor = max(cursor, n.last + 1)
        }
        add(cursor, (last + 1) * per + origin, null)
        return Bars(first, out)
    }

    private fun piece(at: Int, left: Int, rest: Boolean): Int {
        val inBeat = at % 4
        if (inBeat == 2 && left >= 4 && !rest) return 4       // the everyday off-beat quarter
        if (inBeat != 0) return min(left, 4 - inBeat)
        val sizes = if (rest) listOf(16, 8, 4, 2, 1) else listOf(16, 12, 8, 6, 4, 3, 2, 1)
        // a half rest only on the 1 or 3, a whole rest only for a whole bar
        return sizes.first { it <= left && (!rest || it < 8 || at % it == 0) }
    }

    /** Sharps (+) or flats (-) in the key that fits the notes best. */
    fun keySignature(notes: List<ScoreChart.Note>): Int {
        val w = DoubleArray(12)
        for (n in notes) w[Math.floorMod(n.midi, 12)] += min(n.end - n.start, 8).toDouble()
        val scale = setOf(0, 2, 4, 5, 7, 9, 11)
        return (-5..6).maxBy { s ->
            val tonic = Math.floorMod(s * 7, 12)
            // the home chord, major or its relative minor, separates keys that share the notes used
            (0 until 12).filter { Math.floorMod(it - tonic, 12) in scale }.sumOf { w[it] } + 0.1 * (w[tonic] + w[(tonic + 9) % 12]) - 0.001 * abs(s)
        }
    }

    /** [letter] counts from C = 0 to B = 6. */
    data class Spelling(val letter: Int, val accidental: Int, val octave: Int)

    /** A pitch, spelled the way the key would. */
    fun spell(midi: Int, key: Int): Spelling {
        val pc = Math.floorMod(midi, 12)
        val octave = (midi - pc) / 12 - 1
        val naturals = listOf(0, 2, 4, 5, 7, 9, 11)
        val l = naturals.indexOf(pc)
        return if (l >= 0) Spelling(l, 0, octave) else if (key >= 0) Spelling(naturals.indexOf(pc - 1), 1, octave) else Spelling(naturals.indexOf(pc + 1), -1, octave)
    }

    /** Letters the key signature alters, in writing order. */
    fun signatureLetters(key: Int): List<Int> = listOf(3, 0, 4, 1, 5, 2, 6).let { if (key >= 0) it.take(key) else it.reversed().take(-key) }
}

/** A note head: where it sits on the staff, in steps above the bottom line, and what it looks like. */
data class ScoreHead(val step: Int, val letter: Int = 0, val accidental: Int? = null, val shape: Shape = Shape.OVAL) {
    enum class Shape { OVAL, CROSS, OPEN_CROSS }
}

/** Notes struck together, lowest head first, with their marks on the tab (line 0 is the top one). */
class ScoreEvent(val start: Int, val end: Int, val heads: List<ScoreHead>, val marks: List<Mark>) {
    data class Mark(val line: Int, val text: String)
}

enum class Clef { BASS, TREBLE, DRUMS }

/** Everything about the music that doesn't depend on the size of the screen. */
class ScorePage(val part: ScorePart, val grid: ScoreGrid, chart: ScoreChart, semitones: Int, bass: BassTuning, guitar: GuitarTuning) {
    val clef = when (part) { ScorePart.BASS -> Clef.BASS; ScorePart.GUITAR -> Clef.TREBLE; ScorePart.DRUMS -> Clef.DRUMS }
    /** The tuning, if the part has one. */
    val detail: String
    val events: List<ScoreEvent>
    /** Tab lines, top first. */
    val lineNames: List<String>
    val key: Int
    val firstBar: Int
    val bars: List<List<ScoreItem>>
    /** Many bars are full of sixteenths, so bars need more room. */
    val busy: Boolean
    /** The staff steps that the notes reach. */
    val lowest: Int
    val highest: Int

    init {
        val notes = if (part == ScorePart.DRUMS) chart.notes else chart.notes.map { it.copy(midi = it.midi + semitones) }
        val midi = notes.map { it.midi }
        val groups = notes.groupBy { it.start }.values.toList()
        key = if (part == ScorePart.DRUMS) 0 else ScoreNotation.keySignature(notes)
        /** Bass and guitar are written an octave above how they sound. [bottom] counts letters up to the bottom staff line. */
        fun head(m: Int, bottom: Int) = ScoreNotation.spell(m, key).let { ScoreHead((it.octave + 1) * 7 + it.letter - bottom, it.letter, it.accidental) }
        when (part) {
            ScorePart.BASS -> {
                val tuning = bass.resolved(midi)
                val spots = BassFingering.spots(midi, tuning)
                events = notes.mapIndexed { i, n ->
                    ScoreEvent(n.start, n.end, listOf(head(n.midi, 2 * 7 + 4)),        // G2
                        listOf(ScoreEvent.Mark(tuning.open.size - 1 - spots[i].string, "${spots[i].fret}")))
                }
                detail = tuning.label
                lineNames = tuning.names.reversed()
            }
            ScorePart.GUITAR -> {
                val tuning = guitar.resolved(midi)
                val held = GuitarFingering.spots(groups.map { g -> g.map { it.midi } }, tuning)
                events = groups.mapIndexed { i, g ->
                    ScoreEvent(g[0].start, g[0].end, held[i].midi.map { head(it, 4 * 7 + 2) },      // E4
                        held[i].spots.map { ScoreEvent.Mark(5 - it.string, "${it.fret}") })
                }
                detail = tuning.label
                lineNames = tuning.names.reversed()
            }
            ScorePart.DRUMS -> {
                class Row(val name: String, val always: Boolean, vararg val drums: Drum)
                val rows = listOf(Row("CC", false, Drum.CRASH), Row("HH", true, Drum.CLOSED_HAT, Drum.OPEN_HAT), Row("HT", false, Drum.HIGH_TOM), Row("MT", false, Drum.MID_TOM),
                    Row("SD", true, Drum.SNARE), Row("FT", false, Drum.FLOOR_TOM), Row("BD", true, Drum.KICK)).filter { r -> r.always || r.drums.any { it.midi in midi } }
                events = groups.map { g ->
                    val d = g.mapNotNull { Drum.of(it.midi) }
                    ScoreEvent(g[0].start, g[0].end, d.map(::drumHead).sortedBy { it.step }, d.map { x ->
                        ScoreEvent.Mark(rows.indexOfFirst { x in it.drums }, if (x == Drum.CLOSED_HAT) "x" else if (x == Drum.CRASH) "X" else "o")
                    })
                }
                detail = ""
                lineNames = rows.map { it.name }
            }
        }
        val steps = events.flatMap { e -> e.heads.map { it.step } }
        lowest = steps.minOrNull() ?: 0
        highest = steps.maxOrNull() ?: 8
        val b = ScoreNotation.bars(events.map { it.start until it.end }, grid.beatsPerBar, grid.phase)
        firstBar = b.first
        bars = b.bars
        // many notes, or runs of sixteenths that would touch: give each bar more room
        busy = bars.count { bar ->
            bar.count { it.note != null && !it.tiedFromPrevious } > 8 || bar.zipWithNext().any { (x, y) -> x.note != null && y.note != null && x.length == 1 }
        } * 8 > bars.size
    }

    private fun drumHead(d: Drum) = when (d) {
        Drum.KICK -> ScoreHead(1)
        Drum.FLOOR_TOM -> ScoreHead(3)
        Drum.SNARE -> ScoreHead(5)
        Drum.MID_TOM -> ScoreHead(6)
        Drum.HIGH_TOM -> ScoreHead(7)
        Drum.CLOSED_HAT -> ScoreHead(9, shape = ScoreHead.Shape.CROSS)
        Drum.OPEN_HAT -> ScoreHead(9, shape = ScoreHead.Shape.OPEN_CROSS)
        Drum.CRASH -> ScoreHead(10, shape = ScoreHead.Shape.CROSS)
    }
}
