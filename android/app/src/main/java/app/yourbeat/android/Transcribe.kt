package app.yourbeat.android

import ai.onnxruntime.OnnxTensor
import ai.onnxruntime.OrtEnvironment
import ai.onnxruntime.OrtSession
import java.nio.ByteBuffer
import java.nio.ByteOrder
import kotlin.math.PI
import kotlin.math.abs
import kotlin.math.ceil
import kotlin.math.cos
import kotlin.math.exp
import kotlin.math.floor
import kotlin.math.ln
import kotlin.math.log10
import kotlin.math.log2
import kotlin.math.max
import kotlin.math.min
import kotlin.math.pow
import kotlin.math.roundToInt
import kotlin.math.sin
import kotlin.math.sqrt

// Finds the beats and the notes in the separated stems, for writing them down. The same methods as the iPhone app.

/** A note as it was played, in seconds, before it's put on the beat. */
data class PlayedNote(val start: Double, val length: Double, val midi: Int)

/** Drums, by their General MIDI numbers. */
enum class Drum(val midi: Int) {
    KICK(36), SNARE(38), CLOSED_HAT(42), FLOOR_TOM(43), OPEN_HAT(46), MID_TOM(47), CRASH(49), HIGH_TOM(50);

    companion object { fun of(midi: Int) = entries.firstOrNull { it.midi == midi } }
}

data class DrumHit(val time: Double, val drum: Drum)

fun hertz(midi: Double) = 440 * 2.0.pow((midi - 69) / 12)

/** A source with silence before and after it. */
private class Padded(private val src: PcmSource, private val front: Int, back: Int) : PcmSource {
    override val frames = front + src.frames + back
    override fun read(from: Int, count: Int, left: FloatArray, right: FloatArray) {
        val a = max(from, front)
        val n = min(from + count, front + src.frames) - a
        val at = a - from
        if (n > 0) {
            src.read(a - front, n, left, right)
            if (at > 0) for (x in listOf(left, right)) x.copyInto(x, at, 0, n)
        }
        for (x in listOf(left, right)) {
            x.fill(0f, 0, if (n > 0) at else count)
            if (n > 0) x.fill(0f, at + n, count)
        }
    }
}

/** The mono mix of [src] at a [factor] times lower rate. Low-pass filtered, with the times unchanged. */
internal fun decimate(src: List<PcmSource>, factor: Int, taps: Int, cutoff: Double): FloatArray {
    val h = DoubleArray(taps) { i ->
        val n = i - taps / 2
        (if (n == 0) 2 * cutoff else sin(2 * PI * cutoff * n) / (PI * n)) * (0.5 - 0.5 * cos(2 * PI * (i + 0.5) / taps))
    }
    val sum = h.sum()
    val filter = FloatArray(taps) { (h[it] / sum).toFloat() }
    // half a filter of silence in front keeps the times the same
    val padded = src.map { Padded(it, taps / 2, taps) }
    val win = MonoWindows(padded, 0, padded.maxOf { it.frames }, taps, factor)
    val out = FloatArray(win.windows)
    win.forEach { k, x, at -> var s = 0f; for (i in 0 until taps) s += filter[i] * x[at + i]; out[k] = s }
    return out
}

/** Follows the pitch of a one-note-at-a-time part: YIN at 5.5 kHz, with a Viterbi pass so it doesn't jump octaves. */
object BassPitch {
    private const val DOWN = 8
    private const val HOP = 64
    private const val WINDOW = 512
    private const val LOW = 23      // B0
    private const val HIGH = 67     // G4
    private const val RATE = SAMPLE_RATE / DOWN.toDouble()

    fun notes(src: PcmSource): List<PlayedNote> {
        if (src.frames == 0) return emptyList()
        val x = decimate(listOf(src), DOWN, 97, 0.42 / DOWN)
        val maxLag = ceil(RATE / hertz(LOW - 0.6)).toInt() + 2
        val middle = (WINDOW + maxLag) / 2
        val frames = (x.size - WINDOW - maxLag) / HOP
        if (frames <= 8) return emptyList()
        val count = HIGH - LOW + 1
        val lags = List(count) { m ->
            val a = RATE / hertz(LOW + m + 0.5)
            val b = RATE / hertz(LOW + m - 0.5)
            val lo = ceil(a).toInt()
            val hi = min(maxLag, floor(b).toInt())
            if (lo <= hi) max(1, lo)..hi else ((a + b) / 2).roundToInt().let { it..it }
        }
        val cost = FloatArray(frames * count)
        val rms = FloatArray(frames)
        val c = FloatArray(maxLag + 1) { 1f }
        for (f in 0 until frames) {
            val o = f * HOP
            var e = 0f
            for (i in o + middle - 128 until o + middle + 128) e += x[i] * x[i]
            rms[f] = sqrt(e / 256)
            var run = 0f
            for (t in 1..maxLag) {
                val a = o + (maxLag - t) / 2       // both halves centred on the same moment
                var d = 0f
                for (i in a until a + WINDOW) { val v = x[i] - x[i + t]; d += v * v }
                run += d
                c[t] = if (run > 0) d * t / run else 1f
            }
            for (m in 0 until count) {
                var b = 9f
                for (t in lags[m]) b = min(b, c[t])
                cost[f * count + m] = min(1f, b + if (LOW + m < 28) 0.06f else 0f)       // below a four-string's low E is rare
            }
        }
        val loud = rms.sortedArray()[(frames * 0.95).toInt()]
        if (loud <= 0.0005f) return emptyList()
        val gate = loud * 10f.pow(-32f / 20)

        // the best path through the pitches, plus "no note"
        val jump = 0.6f
        val silent = 0.38f
        val states = count + 1
        fun lowest(v: FloatArray): Int { var b = 0; for (i in v.indices) if (v[i] < v[b]) b = i; return b }
        val best = FloatArray(states)
        val back = ByteArray(frames * states)
        for (f in 0 until frames) {
            val top = lowest(best)
            val move = best[top] + jump
            val quiet = rms[f] < gate
            for (s in 0 until states) {
                val stay = best[s] <= move
                back[f * states + s] = (if (stay) s else top).toByte()
                best[s] = (if (stay) best[s] else move) + if (s == count) (if (quiet) 0f else silent) else if (quiet) 1f else cost[f * count + s]
            }
            val least = best[lowest(best)]         // keeps the totals small enough for a Float on long songs
            for (s in 0 until states) best[s] -= least
        }
        val path = IntArray(frames)
        var s = lowest(best)
        for (f in frames - 1 downTo 0) { path[f] = s; s = back[f * states + s].toInt() }

        val rise = attack(x, frames, middle)
        fun sec(f: Int) = (f * HOP + middle) / RATE
        val shortest = (0.07 * RATE / HOP).roundToInt()
        val out = ArrayList<PlayedNote>()
        var a = 0
        for (f in 1..frames) {
            val same = f < frames && path[f] == path[a]
            // the same pitch played again shows as a fresh attack
            val again = same && path[a] != count && f - a >= shortest && rise[f] > 5 && rise[f] >= rise[f - 1] && (f + 1 >= frames || rise[f] > rise[f + 1])
            if (same && !again) continue
            if (path[a] != count && f - a >= shortest) out.add(PlayedNote(sec(a), (f - a) * HOP / RATE, LOW + path[a]))
            a = f
        }
        return out
    }

    /** How much the (brighter part of the) sound jumps up at each frame, in dB. */
    private fun attack(x: FloatArray, frames: Int, middle: Int): FloatArray {
        val e = FloatArray(frames) { f ->
            val o = f * HOP + middle - 64
            var s = 0f
            for (i in max(1, o) until min(x.size, o + 128)) { val v = x[i] - x[i - 1]; s += v * v }
            s
        }
        val floor = e.max() * 1e-5f + 1e-12f
        for (f in e.indices) e[f] = 10 * log10(e[f] + floor)
        return FloatArray(frames) { if (it < 3) 0f else e[it] - min(e[it - 1], min(e[it - 2], e[it - 3])) }
    }
}

/** The time of every beat, following small tempo changes. A fixed BPM slides off the bar lines within a minute on live playing. */
object BeatGrid {
    private const val HOP = 441     // 10 ms

    /** Where a frame falls between the beats, carrying on past both ends at the nearest tempo. */
    fun position(frame: Double, b: IntArray): Double {
        if (b.size < 2) return 0.0
        var lo = 0
        var hi = b.size - 1
        if (frame <= b[0]) return (frame - b[0]) / (b[1] - b[0])
        if (frame >= b[hi]) return hi + (frame - b[hi]) / (b[hi] - b[hi - 1])
        while (hi - lo > 1) { val m = (lo + hi) / 2; if (b[m] <= frame) lo = m else hi = m }
        return lo + (frame - b[lo]) / (b[hi] - b[lo])
    }

    fun track(drums: PcmSource, others: List<PcmSource>, bpm: Double): IntArray {
        val energy = FloatArray(max(1, drums.frames / HOP))
        val s = strength(listOf(drums), energy)
        val g = strength(others, null)
        val level = loudness(energy)
        val quiet = max(level.sortedArray()[level.size / 2] * 0.05, level.max() * 1e-4)
        for (f in s.indices) if (level[f] < quiet) s[f] = 0.6 * g[min(g.size - 1, f + 3)]
        return track(s, bpm)
    }

    /** Dynamic programming (after Ellis, 2007): beats on strong onsets, spaced as evenly as the playing allows. */
    private fun track(o: DoubleArray, bpm: Double): IntArray {
        if (bpm <= 0 || o.isEmpty()) return IntArray(0)
        val guess = 60 / bpm * SAMPLE_RATE / HOP
        if (o.size <= (guess * 20).toInt()) return IntArray(ceil(o.size / guess).toInt()) { (it * guess * HOP).roundToInt() }
        // the exact period, within 3%, from how well the song lines up with itself 4, 8 and 16 beats later
        var period = guess
        var top = -1.0
        for (k in -30..30) {
            val p = guess * (1 + k * 0.001)
            var sum = 0.0
            for (m in intArrayOf(4, 8, 16)) {
                val lag = p * m
                val l = lag.toInt()
                val w = lag - l
                var a = 0.0
                for (i in 0 until o.size - l - 1) a += o[i] * ((1 - w) * o[i + l] + w * o[i + l + 1])
                sum += a / (o.size - lag)
            }
            if (sum > top) { top = sum; period = p }
        }
        val lo = (period * 0.8).roundToInt()
        val hi = (period * 1.2).roundToInt()
        val penalty = DoubleArray(hi - lo + 1) { 400 * ln((lo + it) / period).pow(2) }
        val c = DoubleArray(o.size)
        val from = IntArray(o.size)
        for (f in o.indices) {
            var b = 0.0
            var at = -1
            for (l in lo..min(hi, f)) {
                val v = c[f - l] - penalty[l - lo]
                if (at < 0 || v > b) { b = v; at = f - l }
            }
            val use = at >= 0 && b > 0
            c[f] = o[f] + if (use) b else 0.0
            from[f] = if (use) at else -1
        }
        var f = (max(0, o.size - hi) until o.size).maxBy { c[it] }
        val out = ArrayList<Int>()
        while (f >= 0) { out.add(f * HOP); f = from[f] }
        return out.reversed().toIntArray()
    }

    /** Jumps in loudness every 10 ms, for the low end and the bright end together. [energy] is filled with the loudness itself. */
    private fun strength(src: List<PcmSource>, energy: FloatArray?): DoubleArray {
        val win = MonoWindows(src, 0, src.maxOf { it.frames }, HOP, HOP)
        val n = win.windows
        if (n <= 4) return DoubleArray(max(1, n))
        val low = DoubleArray(n)
        val high = DoubleArray(n)
        var lp = 0f
        var prev = 0f
        win.forEach { f, x, at ->
            var a = 0f
            var b = 0f
            var e = 0f
            for (i in at until at + HOP) {
                val v = x[i]
                lp += 0.02f * (v - lp)
                val d = v - prev
                prev = v
                a += lp * lp
                b += d * d
                e += v * v
            }
            low[f] = a.toDouble()
            high[f] = b.toDouble()
            if (energy != null && f < energy.size) energy[f] = e
        }
        val out = DoubleArray(n)
        for (e in listOf(low, high)) {
            val floor = e.max() * 1e-4 + 1e-12
            for (i in e.indices) e[i] = log10(e[i] + floor)
            for (f in 2 until n) out[f] += max(0.0, e[f] - (e[f - 1] + e[f - 2]) / 2)
        }
        val mean = out.average()
        val sd = sqrt(out.sumOf { (it - mean) * (it - mean) } / n)
        if (sd > 0) for (i in out.indices) out[i] /= sd
        return out
    }

    /** Loudness averaged over the 4 seconds around each 10 ms step. */
    private fun loudness(energy: FloatArray): DoubleArray {
        val sums = DoubleArray(energy.size + 1)
        for (f in energy.indices) sums[f + 1] = sums[f] + energy[f]
        return DoubleArray(energy.size) { f ->
            val a = max(0, f - 200)
            val b = min(energy.size, f + 200)
            (sums[b] - sums[a]) / (b - a)
        }
    }
}

/**
 * Finds the hits in a drum stem. The sound is split into three layers (kick, snare, cymbals) whose shapes start from what
 * those drums usually sound like and adapt to this kit. A hit is a jump in a layer that lasts as long as that drum rings,
 * which keeps the click of a kick from counting as a snare. Pitch and ringing then tell toms, open hi-hats and crashes apart.
 */
object DrumTranscriber {
    private const val N = 1024
    private const val HOP = 441
    private const val BANDS = 28
    private const val LAYERS = 3
    private val edges = DoubleArray(BANDS + 1) { 35 * (16000.0 / 35).pow(it / BANDS.toDouble()) }
    private val mid = DoubleArray(BANDS) { sqrt(edges[it] * edges[it + 1]) }

    fun hits(src: PcmSource): List<DrumHit> {
        val n = src.frames / HOP
        if (n <= 100) return emptyList()
        val v = spectrum(src, n) ?: return emptyList()
        val h = separate(v, n)
        val kicks = peaks(h, n, 0, 0, 5, 0.2, 0.5)
        val snares = peaks(h, n, 1, 2, 6, 0.22, 0.5)
        val ticks = peaks(h, n, 2, 0, 2, 0.1, 0.25)

        fun power(f: Int, lo: Double, hi: Double): Double {
            val o = f.coerceIn(0, n - 1) * BANDS
            var s = 0.0
            for (b in 0 until BANDS) if (mid[b] >= lo && mid[b] < hi) s += v[o + b] * v[o + b]
            return s
        }
        fun time(f: Int) = f * HOP / SAMPLE_RATE.toDouble()
        fun tom(hz: Double) = if (hz < 110) Drum.FLOOR_TOM else if (hz < 160) Drum.MID_TOM else Drum.HIGH_TOM
        fun near(all: List<Int>, f: Int) = all.any { abs(it - f) < 3 }
        val out = ArrayList<DrumHit>()
        // a low tom lands in the kick layer, but a kick has nearly the same pitch all through a song
        val kickHz = kicks.map { pitch(src, time(it)) }
        val usualKick = median(kickHz)
        kicks.forEachIndexed { i, f ->
            out.add(DrumHit(time(f), if (kickHz[i] > max(75.0, usualKick * 1.4) && !near(snares, f)) tom(kickHz[i]) else Drum.KICK))
        }
        // a tom sets off the snare layer, but with far less noise for its body than this kit's snare
        val noise = snares.map { f ->
            var lo = 1e-12
            var no = 1e-12
            for (i in 2..7) { lo += power(f + i, 60.0, 320.0); no += power(f + i, 1500.0, 7000.0) }
            log2(no / lo)
        }
        val usual = median(noise)
        snares.forEachIndexed { i, f ->
            out.add(DrumHit(time(f), if (noise[i] >= usual - 3.5 || near(kicks, f)) Drum.SNARE else pitch(src, time(f)).let { if (it < 75) Drum.KICK else tom(it) }))
        }
        // how long the top end rings on tells a closed hi-hat from an open one, and from a crash
        val air = DoubleArray(n) { sqrt(power(it, 7000.0, 17000.0)) }
        fun level(f: Int) = air[f.coerceIn(0, n - 1)]
        val struck = ticks.map { max(level(it), level(it + 1)) + 1e-12 }
        val typical = median(struck)
        ticks.forEachIndexed { k, f ->
            val next = if (k + 1 < ticks.size) ticks[k + 1] - f else 99
            fun left(a: Int, z: Int) = log2(((a..z).minOf { level(f + it) } + 1e-9) / struck[k])
            val before = log2((min(level(f - 3), level(f - 4)) + 1e-9) / struck[k])
            out.add(DrumHit(time(f), when {
                struck[k] > typical * 1.25 && before < -1.6 && left(8, 40) > -3.4 -> Drum.CRASH
                next >= 10 && left(4, min(12, next - 3)) > -1.6 -> Drum.OPEN_HAT
                else -> Drum.CLOSED_HAT
            }))
        }
        return out.sortedBy { it.time }
    }

    private fun median(v: List<Double>) = if (v.isEmpty()) 0.0 else v.sorted()[v.size / 2]

    /** Level in 28 bands from 35 Hz to 16 kHz, every 10 ms. Null if it's silent. */
    private fun spectrum(src: PcmSource, n: Int): FloatArray? {
        val out = FloatArray(n * BANDS)
        val wide = SAMPLE_RATE / N.toDouble()
        // low bands are narrower than a bin, so bins are shared between the bands they touch
        class Share(val bin: Int, val part: Float)
        val shares = List(BANDS) { b ->
            (1 until N / 2).mapNotNull { k ->
                val o = min((k + 0.5) * wide, edges[b + 1]) - max((k - 0.5) * wide, edges[b])
                if (o > 0) Share(k, (o / wide).toFloat()) else null
            }
        }
        val fft = Spectrum(N)
        val mag = FloatArray(N / 2)
        var loud = 0f
        // each frame looks a little to both sides of its moment
        val padded = Padded(src, 292, N)
        MonoWindows(listOf(padded), 0, padded.frames, N, HOP).forEach { f, x, at ->
            if (f < n) {
                for (i in at until at + HOP) loud = max(loud, x[i])
                fft.magnitudes(x, at, mag)
                for (b in 0 until BANDS) { var s = 0f; for (p in shares[b]) s += mag[p.bin] * mag[p.bin] * p.part; out[f * BANDS + b] = sqrt(s) }
            }
        }
        return if (loud > 0.001f) out else null
    }

    /** What a kick, a snare and cymbals usually sound like, band by band. */
    private fun shapes(): FloatArray {
        fun hump(b: Int, hz: Double, octaves: Double) = exp(-(log2(mid[b] / hz) / octaves).pow(2))
        val all = listOf(
            DoubleArray(BANDS) { hump(it, 65.0, 0.7) + 0.03 },
            DoubleArray(BANDS) { 0.7 * hump(it, 210.0, 0.6) + 0.8 * hump(it, 3200.0, 1.5) + 0.02 },
            DoubleArray(BANDS) { hump(it, 10500.0, 0.7) + 0.01 })
        return FloatArray(LAYERS * BANDS) { (all[it / BANDS][it % BANDS] / all[it / BANDS].sum()).toFloat() }
    }

    /** How strongly each layer sounds in each frame (non-negative matrix factorization, held near the usual shapes). */
    private fun separate(v: FloatArray, n: Int): FloatArray {
        val usual = shapes()
        val w = usual.copyOf()
        val h = FloatArray(n * LAYERS) { 0.1f }
        val eps = (1e-9 + v.average() * 1e-3).toFloat()
        val gain = FloatArray(LAYERS)
        val num = FloatArray(LAYERS * BANDS)
        for (round in 0 until 40) {
            num.fill(0f)
            for (f in 0 until n) {
                gain.fill(0f)
                val o = f * LAYERS
                for (b in 0 until BANDS) {
                    var model = eps
                    for (k in 0 until LAYERS) model += h[o + k] * w[k * BANDS + b]
                    val ratio = v[f * BANDS + b] / model
                    for (k in 0 until LAYERS) { gain[k] += ratio * w[k * BANDS + b]; num[k * BANDS + b] += h[o + k] * ratio }
                }
                for (k in 0 until LAYERS) h[o + k] *= gain[k]
            }
            if (round >= 5) for (k in 0 until LAYERS) {
                var s = 0f
                for (b in k * BANDS until (k + 1) * BANDS) { num[b] *= w[b]; s += num[b] }
                if (s > 0) for (b in k * BANDS until (k + 1) * BANDS) w[b] = 0.75f * num[b] / s + 0.25f * usual[b]
            }
        }
        return h
    }

    /**
     * Frames where a layer jumps up and stays up from [from] to [to] frames later. Hits and leftovers from other drums
     * form two groups by strength; the line between them is found for each song, within [least] to [most].
     */
    private fun peaks(all: FloatArray, n: Int, layer: Int, from: Int, to: Int, least: Double, most: Double): List<Int> {
        val h = DoubleArray(n) { all[it * LAYERS + layer].toDouble() }
        val d = DoubleArray(n)
        for (f in 4 until n) d[f] = max(0.0, max(h[f], if (f + 1 < n) h[f + 1] else 0.0) - min(h[f - 1], min(h[f - 2], h[f - 3])))
        fun quantile(v: List<Double>, q: Double) = if (v.isEmpty()) 0.0 else v.sorted()[min(v.size - 1, (v.size * q).toInt())]
        var at = (3 until n - 3).filter { f ->
            d[f] > 0 && d[f] >= d[f - 1] && d[f] > d[f + 1] && d[f] >= d[f - 2] && d[f] >= d[f + 2] && d[f] >= d[f - 3] && d[f] > d[f + 3]
        }
        val gate = quantile(at.map { d[it] }, 0.9) * 0.04
        at = at.filter { d[it] > gate }
        fun mean(f: Int, a: Int, z: Int) = (a..z).sumOf { h[(f + it).coerceIn(0, n - 1)] } / (z - a + 1)
        val v = at.map { max(0.0, mean(it, from, to) - min(mean(it, -4, -2), mean(it, -3, -3))) }
        val top = v.maxOrNull() ?: 0.0
        val typical = quantile(v.filter { it > top * 0.1 }, 0.7)
        if (typical <= 0) return emptyList()
        val line = divide(v.map { it / typical }, least, most)
        return at.filterIndexed { i, _ -> v[i] / typical >= line }
    }

    /** The point that best parts the values into two groups on a log scale (Otsu's method). */
    private fun divide(v: List<Double>, least: Double, most: Double): Double {
        val a = v.filter { it > 0 }.map { ln(it) }.sorted()
        if (a.size < 8) return least
        val total = a.sum()
        var sum = 0.0
        var best = -1.0
        var at = 0.0
        for (i in 1 until a.size) {
            sum += a[i - 1]
            val gap = sum / i - (total - sum) / (a.size - i)
            val s = i.toDouble() * (a.size - i) * gap * gap
            if (s > best) { best = s; at = (a[i - 1] + a[i]) / 2 }
        }
        return exp(at).coerceIn(least, most)
    }

    /** The strongest pitch between 40 and 430 Hz just after a hit. */
    private fun pitch(src: PcmSource, t: Double): Double {
        val o = ((t + 0.015) * SAMPLE_RATE).toInt()
        val count = min(4096, src.frames - o)
        if (count <= 512) return 0.0
        val y = readMono(listOf(src), o, count)
        for (i in y.indices) y[i] *= (0.5 - 0.5 * cos(2 * PI * i / count)).toFloat()
        var top = 0.0
        var found = 0.0
        for (k in 0 until 72) {     // Goertzel; half a semitone or so apart is plenty here
            val hz = 40 * 2.0.pow(k / 21.0)
            val c = 2 * cos(2 * PI * hz / SAMPLE_RATE)
            var a = 0.0
            var b = 0.0
            for (v in y) { val s = v + c * a - b; b = a; a = s }
            val p = a * a + b * b - c * a * b
            if (p > top) { top = p; found = hz }
        }
        return found
    }
}

/**
 * Finds the notes in a guitar stem, several at a time, with Spotify's Basic Pitch model (Apache License 2.0; the licence is
 * shown in Settings). The model gives, about 86 times a second, how likely each piano key is to be sounding and to be
 * starting. The notes are then read off the way Basic Pitch does it. Runs on the phone.
 */
object GuitarTranscriber {
    private const val RATE = SAMPLE_RATE / 2.0
    private const val WINDOW = 43_844
    private const val STEP = 36_164
    private const val FRAMES = 172
    private const val TRIM = 15
    private const val KEPT = FRAMES - 2 * TRIM
    private const val KEYS = 88
    private const val LOWEST = 36       // C2, for drop C
    private const val HIGHEST = 88      // E6

    fun notes(src: PcmSource, model: ByteArray, threads: Int): List<PlayedNote> {
        val y = decimate(listOf(src), 2, 63, 0.23)
        if ((y.maxOrNull() ?: 0f) <= 0.001f) return emptyList()
        // the first window begins with 3840 samples of silence, so the times come out right
        val count = y.size + 3840
        val windows = (count + STEP - 1) / STEP
        val sounding = FloatArray(windows * KEPT * KEYS)
        val starting = FloatArray(windows * KEPT * KEYS)
        val env = OrtEnvironment.getEnvironment()
        fun floats(n: Int) = ByteBuffer.allocateDirect(n * 4).order(ByteOrder.nativeOrder()).asFloatBuffer()
        val input = floats(WINDOW)
        val note = floats(FRAMES * KEYS)
        val onset = floats(FRAMES * KEYS)
        val shape = longArrayOf(1, FRAMES.toLong(), KEYS.toLong())
        OrtSession.SessionOptions().use { o ->
            o.setIntraOpNumThreads(threads)
            env.createSession(model, o).use { s ->
                OnnxTensor.createTensor(env, input, longArrayOf(1, WINDOW.toLong(), 1)).use { x ->
                    OnnxTensor.createTensor(env, note, shape).use { a -> OnnxTensor.createTensor(env, onset, shape).use { b ->
                        for (w in 0 until windows) {
                            for (i in 0 until WINDOW) input.put(i, y.getOrElse(w * STEP + i - 3840) { 0f })
                            s.run(mapOf("serving_default_input_2:0" to x), mapOf("StatefulPartitionedCall:1" to a, "StatefulPartitionedCall:2" to b)).close()
                            // the edges of a window hear only half of what's there: leave them to its neighbours
                            for ((from, to) in listOf(note to sounding, onset to starting))
                                from.duplicate().apply { position(TRIM * KEYS) }.get(to, w * KEPT * KEYS, KEPT * KEYS)
                        }
                    } }
                }
            }
        }
        return read(sounding, starting, min(windows * KEPT, (y.size.toLong() * KEPT / STEP).toInt()))
    }

    /** Notes begin at peaks of "starting" (or sudden jumps of "sounding") and last until "sounding" fades. */
    private fun read(sounding: FloatArray, starting: FloatArray, frames: Int): List<PlayedNote> {
        if (frames <= 4) return emptyList()
        val begin = 0.5f
        val hold = 0.3f
        val shortest = 8
        val patience = 8
        val size = frames * KEYS
        val jump = FloatArray(size)
        var topStart = 0f
        var topJump = 1e-6f
        for (i in 0 until size) {
            if (i >= 2 * KEYS) jump[i] = max(0f, min(sounding[i] - sounding[i - KEYS], sounding[i] - sounding[i - 2 * KEYS]))
            topStart = max(topStart, starting[i])
            topJump = max(topJump, jump[i])
        }
        for (i in 0 until size) jump[i] = max(starting[i], jump[i] * topStart / topJump)
        fun seconds(f: Int) = f * STEP / KEPT.toDouble() / RATE
        val out = ArrayList<PlayedNote>()
        // backwards, so a repeated note ends where the next one begins; notes already taken are wiped from `sounding`
        for (f in frames - 2 downTo 1) for (k in LOWEST - 21..HIGHEST - 21) {
            val i = f * KEYS + k
            if (jump[i] < begin || jump[i] <= jump[i - KEYS] || jump[i] < jump[i + KEYS]) continue
            var e = f + 1
            var quiet = 0
            while (e < frames - 1 && quiet < patience) { quiet = if (sounding[e * KEYS + k] < hold) quiet + 1 else 0; e++ }
            e -= quiet
            if (e - f <= shortest) continue
            for (j in f until e) for (m in max(0, k - 1)..min(KEYS - 1, k + 1)) sounding[j * KEYS + m] = 0f
            out.add(PlayedNote(seconds(f), seconds(e) - seconds(f), k + 21))
        }
        return out.sortedWith(compareBy({ it.start }, { it.midi }))
    }
}
