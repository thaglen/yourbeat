package app.yourbeat.android

import kotlin.math.abs
import kotlin.math.max
import kotlin.math.min
import kotlin.math.sqrt

// Turning recognised words into lyric lines, and editing them. No Android dependencies.

data class LyricLine(val text: String, val start: Double)

enum class LyricsFrom { VOCALS, PASTE, EDIT, SYNC }

/** The song with new lyrics. Only lyrics from the vocals replace the version that edits can go back to. */
fun Song.withLyrics(text: String?, times: List<Int>?, from: LyricsFrom): Song {
    val words = text?.ifBlank { null }
    val t = if (words == null) null else times
    val s = copy(lyrics = words, lyricTimes = t)
    return when (from) {
        LyricsFrom.VOCALS -> s.copy(lyricsByAI = true, lyricsEdited = false, lyricsWritten = words, lyricsWrittenTimes = t)
        LyricsFrom.PASTE -> s.copy(lyricsByAI = false, lyricsEdited = false)
        LyricsFrom.EDIT -> s.copy(lyricsEdited = true)
        LyricsFrom.SYNC -> s
    }
}

/** The line being sung at [frame], or null before the first one. */
fun Song.lyricAt(frame: Int): Int? = lyricTimes?.indexOfLast { it <= frame }?.takeIf { it >= 0 }?.coerceAtMost(lyricLines.size - 1)

/** A stretch of singing with the words heard in it. [Word.prob] is how sure the model was (0 to 1). */
class HeardSegment(val start: Double, val end: Double, val words: List<Word>) { class Word(val text: String, val prob: Float) }

class LyricsProblem(message: String) : Exception(message)

object LyricsWriter {
    const val RATE = 16_000

    /** In the lyrics text, a word the recogniser wasn't sure of ends with this. */
    const val UNSURE = "(?)"

    /** Stands for a sung stretch where no words could be made out. */
    const val UNHEARD = "[?]"

    /** The vocals as 16 kHz mono, turned up so quiet singing is clear, or null if there are hardly any vocals. */
    fun prepare(src: PcmSource): FloatArray? {
        val block = 65_536
        val l = FloatArray(block)
        val r = FloatArray(block)
        var peak = 0f
        var sum = 0.0
        fun blocks(use: (Int) -> Unit) {
            var at = 0
            while (at < src.frames) { val n = min(block, src.frames - at); src.read(at, n, l, r); use(n); at += n }
        }
        blocks { n -> for (i in 0 until n) { peak = max(peak, max(abs(l[i]), abs(r[i]))); sum += l[i] * l[i] + r[i] * r[i] } }
        if (sqrt(sum / max(1, 2 * src.frames)) < 0.004 || peak < 0.02) return null
        val gain = min(8f, 0.9f / peak)
        val out = FloatArray((src.frames.toLong() * RATE / SAMPLE_RATE + 2).toInt())
        var n = 0
        val rs = Resampler(SAMPLE_RATE, RATE) { a, _ -> if (n < out.size) out[n++] = a }
        blocks { k -> for (i in 0 until k) { val v = (l[i] + r[i]) * 0.5f * gain; rs.feed(v, v) } }
        rs.finish()
        return out.copyOf(n)
    }

    class Timed(var text: String, val start: Double, val end: Double, val prob: Float = 1f, val newLine: Boolean = false)

    /** Lyric lines with start times, from what was heard in [audio] (16 kHz). */
    fun lines(heard: List<HeardSegment>, audio: FloatArray): List<LyricLine> {
        val words = heard.flatMap { s ->
            val length = max(0.2, s.end - s.start)
            s.words.mapIndexed { i, w ->
                Timed(w.text, s.start + length * i / s.words.size, s.start + length * (i + 1) / s.words.size, w.prob, i == 0)
            }
        }
        val lines = group(markUnclear(words, audio))
        return lines.zip(harmonize(lines.map { it.text })) { line, text -> line.copy(text = text) }
    }

    /** Flags words the model wasn't sure of, and adds [?] where someone is clearly singing but no words came out. */
    private fun markUnclear(input: List<Timed>, audio: FloatArray): List<Timed> {
        val words = input.sortedBy { it.start }
        for (w in words) if (w.prob > 0 && w.prob < 0.35f) w.text += UNSURE
        val hop = RATE / 20
        val voiced = BooleanArray(audio.size / hop) { f ->
            var e = 0f
            for (i in f * hop until (f + 1) * hop) e += audio[i] * audio[i]
            sqrt(e / hop) > 0.05f
        }
        fun singing(a: Double, b: Double) = (max(0, (a / 0.05).toInt()) until min(voiced.size, (b / 0.05).toInt())).count { voiced[it] } * 0.05
        val out = ArrayList<Timed>()
        var prevEnd = 0.0
        for (w in words + Timed("", voiced.size * 0.05, 0.0)) {
            if (w.start - prevEnd > 1 && singing(prevEnd + 0.2, w.start - 0.2) > 0.7) out.add(Timed(UNHEARD, prevEnd + 0.2, w.start - 0.2))
            if (w.text.isNotEmpty()) { out.add(w); prevEnd = w.end }
        }
        return out
    }

    /** Starts a new line after a pause, after a sentence, or once a line gets long. */
    private fun group(words: List<Timed>): List<LyricLine> {
        val lines = ArrayList<LyricLine>()
        val cur = ArrayList<Timed>()
        fun flush() {
            if (cur.isEmpty()) return
            lines.add(LyricLine(capital(cur.joinToString(" ") { it.text }), cur[0].start))
            cur.clear()
        }
        for (w in words.sortedBy { it.start }) {
            cur.lastOrNull()?.let { last ->
                if (w.newLine || w.start - last.end > 0.6 || (last.text.last() in ".!?" && cur.size >= 3) || cur.size >= 12) flush()
            }
            cur.add(w)
        }
        flush()
        return lines
    }

    private fun capital(s: String) = s.replaceFirstChar { it.uppercase() }

    /**
     * Makes lines that repeat (a chorus, a hook) agree with each other. Each copy is recognised on its own, so one may
     * miss a word or spell it differently. The words most copies agree on win, and sure words count more than words
     * marked (?). Lines that are only somewhat alike are left alone.
     */
    fun harmonize(lines: List<String>): List<String> {
        val words = lines.map { it.split(' ').filter(String::isNotEmpty) }
        val keys = words.map { it.map(::key) }
        val group = IntArray(lines.size) { it }
        fun root(i: Int): Int { var k = i; while (group[k] != k) k = group[k]; return k }
        fun enough(i: Int) = keys[i].count { it.isNotEmpty() } >= 3
        for (i in lines.indices) if (enough(i)) for (j in i + 1 until lines.size) if (enough(j)) {
            val d = distances(keys[i], keys[j]).last().last()
            if (1 - d.toDouble() / max(keys[i].size, keys[j].size) >= 0.7) group[root(j)] = root(i)
        }
        class Vote(var weight: Double, var word: String, var sure: Boolean)
        val out = lines.toMutableList()
        for (g in lines.indices.groupBy(::root).values) {
            if (g.size < 2) continue
            // the copy with the most sure words is the reference
            val ref = g.maxBy { i -> words[i].count { !it.endsWith(UNSURE) && it != UNHEARD } }
            val votes = List(words[ref].size) { LinkedHashMap<String, Vote>() }
            for (i in g) align(keys[ref], keys[i]).forEachIndexed { r, j ->
                if (j == null) { votes[r].getOrPut("") { Vote(0.0, "", true) }.weight += 1; return@forEachIndexed }
                val w = words[i][j]
                if (w == UNHEARD) return@forEachIndexed
                val sure = !w.endsWith(UNSURE)
                val v = votes[r].getOrPut(keys[i][j]) { Vote(0.0, w.removeSuffix(UNSURE), false) }
                v.weight += if (sure) 1.0 else 0.35
                if (sure && !v.sure) { v.word = w; v.sure = true }
            }
            val text = votes.mapNotNull { c -> c.maxByOrNull { it.value.weight }?.takeIf { it.key.isNotEmpty() }?.value }
                .joinToString(" ") { if (it.sure) it.word else it.word + UNSURE }
            if (text.isNotEmpty()) for (i in g) out[i] = capital(text)
        }
        return out
    }

    private fun key(w: String) = if (w == UNHEARD) "" else w.removeSuffix(UNSURE).lowercase().filter { it.isLetterOrDigit() || it == '\'' }

    /** Word-level edit distances between every pair of prefixes. */
    private fun distances(a: List<String>, b: List<String>): Array<IntArray> {
        val d = Array(a.size + 1) { i -> IntArray(b.size + 1) { j -> if (i == 0) j else if (j == 0) i else 0 } }
        for (i in 1..a.size) for (j in 1..b.size)
            d[i][j] = min(min(d[i - 1][j], d[i][j - 1]) + 1, d[i - 1][j - 1] + if (a[i - 1] == b[j - 1]) 0 else 1)
        return d
    }

    /** For each word of [a], the matching (or substituted) word in [b], or null if [b] left it out. */
    private fun align(a: List<String>, b: List<String>): List<Int?> {
        val d = distances(a, b)
        val map = arrayOfNulls<Int>(a.size)
        var i = a.size
        var j = b.size
        while (i > 0 && j > 0) when (d[i][j]) {
            d[i - 1][j - 1] + (if (a[i - 1] == b[j - 1]) 0 else 1) -> { map[i - 1] = j - 1; i--; j-- }
            d[i - 1][j] + 1 -> i--
            else -> j--
        }
        return map.toList()
    }

    /** The words of a line for the karaoke screen, with a note for a stretch nobody could make out. */
    fun singable(line: String) = line.split(' ').filter(String::isNotEmpty).map { if (it == UNHEARD) "♪" else it.replace(UNSURE, "") }
}

/** One line in the lyrics editor. */
data class LyricRow(val text: String, val time: Int?, val id: Long = next()) {
    val marked get() = LyricsWriter.UNSURE in text || LyricsWriter.UNHEARD in text

    /** Takes the words as they are: drops the unsure marks, and the stand-ins for words nobody could hear. */
    fun accepted() = copy(text = text.replace(LyricsWriter.UNSURE, "").split(' ').filter { it.isNotEmpty() && it != LyricsWriter.UNHEARD }.joinToString(" "))

    companion object {
        private var last = 0L
        private fun next() = synchronized(this) { ++last }

        fun split(text: String) = text.lines().map { it.trim() }.filter { it.isNotEmpty() }

        fun of(text: String, times: List<Int>?) = split(text).mapIndexed { i, t -> LyricRow(t, times?.getOrNull(i)) }

        /** Rows for edited text. Unchanged lines keep their time, and all lines do when their number is the same. */
        fun merge(lines: List<String>, old: List<LyricRow>): List<LyricRow> {
            val pool = old.filter { it.text.isNotBlank() }
            if (lines.size == pool.size) return lines.mapIndexed { i, t -> pool[i].copy(text = t) }
            var from = 0        // later lines match only later rows, which keeps the order
            return lines.map { t ->
                val k = (from until pool.size).firstOrNull { pool[it].text.trim() == t }
                if (k != null) { from = k + 1; LyricRow(t, pool[k].time) } else LyricRow(t, null)
            }
        }

        /** Fills missing times between known ones and keeps them in order. Null if no line has a time. */
        fun fillTimes(t: List<Int?>, frames: Int): List<Int>? {
            val known = t.indices.filter { t[it] != null }
            if (known.isEmpty()) return null
            val gap = 5 * SAMPLE_RATE / 2
            val first = known.first()
            val last = known.last()
            val out = IntArray(t.size) { i ->
                t[i] ?: when {
                    i < first -> max(0, t[first]!! - (first - i) * gap)
                    i > last -> min(frames, t[last]!! + (i - last) * gap)
                    else -> {
                        val a = known.last { it < i }
                        val b = known.first { it > i }
                        (t[a]!! + (t[b]!! - t[a]!!).toLong() * (i - a) / (b - a)).toInt()
                    }
                }
            }
            for (i in 1 until out.size) out[i] = max(out[i], out[i - 1])
            return out.toList()
        }
    }
}
