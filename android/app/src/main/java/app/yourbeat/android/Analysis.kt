package app.yourbeat.android

import kotlin.math.PI
import kotlin.math.ceil
import kotlin.math.cos
import kotlin.math.exp
import kotlin.math.floor
import kotlin.math.ln1p
import kotlin.math.log2
import kotlin.math.max
import kotlin.math.min
import kotlin.math.pow
import kotlin.math.roundToInt
import kotlin.math.sin
import kotlin.math.sqrt
import kotlinx.serialization.Serializable

// Music analysis with no Android dependencies: tempo, chords, note onsets. The same methods as the iPhone app.

/** Magnitudes of a Hann-windowed real FFT of size [n] (a power of two), scaled like Apple's vDSP (twice the plain DFT). */
class Spectrum(private val n: Int) {
    private val m = n / 2
    private val window = FloatArray(n) { (0.5 - 0.5 * cos(2 * PI * it / n)).toFloat() }
    private val cosT = FloatArray(m) { cos(2 * PI * it / n).toFloat() }
    private val sinT = FloatArray(m) { sin(2 * PI * it / n).toFloat() }
    private val bits = Integer.numberOfTrailingZeros(m)
    private val swap = IntArray(m) { Integer.reverse(it) ushr (32 - bits) }
    private val re = FloatArray(m)
    private val im = FloatArray(m)

    /** Fills [mag] (n / 2 bins) from x[at, at + n). Bin 0 is left at zero. Returns the windowed frame's mean square. */
    fun magnitudes(x: FloatArray, at: Int, mag: FloatArray): Float {
        var sq = 0f
        for (i in 0 until m) {
            val a = x[at + 2 * i] * window[2 * i]
            val b = x[at + 2 * i + 1] * window[2 * i + 1]
            sq += a * a + b * b
            val j = swap[i]
            re[j] = a
            im[j] = b
        }
        var len = 2
        while (len <= m) {
            val half = len / 2
            val step = n / len
            var s = 0
            while (s < m) {
                for (k in 0 until half) {
                    val c = cosT[k * step]
                    val d = -sinT[k * step]
                    val p = s + k
                    val q = p + half
                    val tr = re[q] * c - im[q] * d
                    val ti = re[q] * d + im[q] * c
                    re[q] = re[p] - tr
                    im[q] = im[p] - ti
                    re[p] += tr
                    im[p] += ti
                }
                s += len
            }
            len *= 2
        }
        mag[0] = 0f
        for (k in 1 until m) {     // unpack the half-size transform; the usual factor 1/2 is left out (see the class comment)
            val r = m - k
            val er = re[k] + re[r]
            val ei = im[k] - im[r]
            val or = im[k] + im[r]
            val oi = re[r] - re[k]
            val c = cosT[k]
            val d = -sinT[k]
            val x1 = er + or * c - oi * d
            val y1 = ei + or * d + oi * c
            mag[k] = sqrt(x1 * x1 + y1 * y1)
        }
        return sq / n
    }
}

/** Mono sum of several sources over [from, from + count), read forward in overlapping windows. */
class MonoWindows(private val sources: List<PcmSource>, private val from: Int, private val count: Int, private val size: Int, private val hop: Int) {
    val windows = if (count > size) (count - size) / hop + 1 else 0
    private val buf = FloatArray(size + hop * 32)
    private val l = FloatArray(buf.size)
    private val r = FloatArray(buf.size)
    private var start = 0      // first song frame (relative to `from`) held in buf
    private var held = 0

    /** Calls [use] with the buffer and the window's position in it, for each window in turn. */
    inline fun forEach(use: (index: Int, x: FloatArray, at: Int) -> Unit) {
        for (w in 0 until windows) use(w, buffer(), locate(w))
    }

    fun buffer() = buf

    fun locate(w: Int): Int {
        val a = w * hop
        if (w == 0 || a + size > start + held) {
            val keep = if (w == 0) 0 else max(0, start + held - a)
            if (keep > 0) buf.copyInto(buf, 0, a - start, a - start + keep)
            start = a
            val n = min(buf.size - keep, count - a - keep)
            monoInto(sources, from + a + keep, n, buf, keep, l, r)
            held = keep + n
        }
        return a - start
    }
}

private fun monoInto(sources: List<PcmSource>, from: Int, count: Int, out: FloatArray, at: Int, l: FloatArray, r: FloatArray) {
    out.fill(0f, at, at + count)
    for (s in sources) {
        val n = min(count, s.frames - from)
        if (n <= 0) continue
        s.read(from, n, l, r)
        for (i in 0 until n) out[at + i] += (l[i] + r[i]) * 0.5f
    }
}

/** A mono mix of the sources over [from, from + count). */
fun readMono(sources: List<PcmSource>, from: Int, count: Int): FloatArray {
    val out = FloatArray(count)
    val block = min(count, 65_536)
    val l = FloatArray(block)
    val r = FloatArray(block)
    var at = 0
    while (at < count) { val n = min(block, count - at); monoInto(sources, from + at, n, out, at, l, r); at += n }
    return out
}

/** Audio held in memory. */
class MonoArray(private val x: FloatArray) : PcmSource {
    override val frames = x.size
    override fun read(from: Int, count: Int, left: FloatArray, right: FloatArray) {
        x.copyInto(left, 0, from, from + count)
        x.copyInto(right, 0, from, from + count)
    }
}

// Tempo

data class Tempo(val bpm: Double, val offset: Int)

/**
 * Tempo and first-beat estimate (the drum stem after splitting, or the whole song at import). Onsets come from
 * spectral flux in three bands every 10 ms. The beat period is the strongest autocorrelation peak between 60 and
 * 200 BPM, weighted towards common tempos, then fine-tuned so a steady grid lines up with the whole song.
 */
object BeatTracker {
    private const val HOP = 441
    private const val N = 1024
    // band edges in FFT bins (43 Hz each): 30-120 Hz, 150-4000 Hz, 5-16 kHz
    private val bands = arrayOf(1 to 3, 4 to 93, 116 to 372)

    fun estimate(src: PcmSource): Tempo? = estimate(envelope(src))

    fun envelope(src: PcmSource): FloatArray {
        val win = MonoWindows(listOf(src), 0, src.frames, N, HOP)
        val flux = Array(3) { FloatArray(win.windows) }
        val fft = Spectrum(N)
        val mag = FloatArray(N / 2)
        val prev = FloatArray(N / 2)
        win.forEach { w, x, at ->
            fft.magnitudes(x, at, mag)
            for (b in 0..2) {
                var f = 0f
                for (k in bands[b].first until bands[b].second) {
                    val v = ln1p(mag[k] * 50)
                    f += max(0f, v - prev[k])
                    prev[k] = v
                }
                flux[b][w] = f
            }
        }
        fun spread(x: FloatArray): Float {
            if (x.isEmpty()) return 1f
            val m = x.average()
            return max(1e-6, sqrt(x.sumOf { (it - m) * (it - m) } / x.size)).toFloat()
        }
        val a = spread(flux[0])
        val b = spread(flux[1])
        val c = spread(flux[2])
        return FloatArray(win.windows) { flux[0][it] / a + flux[1][it] / b + 0.5f * flux[2][it] / c }
    }

    private fun preference(lag: Double) = exp(-0.5 * (log2(6000 / lag / 105) / 0.6).pow(2))

    fun estimate(env: FloatArray): Tempo? {
        val n = env.size
        if (n < 400) return null
        val m = env.average().toFloat()
        val e = FloatArray(n) { env[it] - m }
        // autocorrelation for lags 29 to 102 frames (206 to 59 BPM)
        val ac = DoubleArray(104)
        for (lag in 29..102) {
            var c = 0.0
            for (i in 0 until n - lag) c += e[i] * e[i + lag]
            ac[lag] = c / (n - lag)
        }
        fun at(l: Double): Double { val i = l.toInt(); val f = l - i; return ac[i] * (1 - f) + ac[i + 1] * f }
        var lag = 60.0
        var best = Double.NEGATIVE_INFINITY
        for (l10 in 300..1000) {
            val l = l10 / 10.0
            val s = at(l) * preference(l)
            if (s > best) { best = s; lag = l }
        }
        // A syncopated groove can repeat most strongly every three eighths (or three quarters) and pass for a slower or
        // faster beat. The real beat splits into sixteenths that the other hits land on, so a relative wins if it does
        // that far better.
        var bestAlignment = alignment(env, lag) * 2
        var relative: Double? = null
        for (r in doubleArrayOf(3.0 / 4, 4.0 / 3, 2.0 / 3, 3.0 / 2)) {
            var l = 0.0
            var s = Double.NEGATIVE_INFINITY
            for (d in -8..8) {
                val q = lag * r * (1 + d * 0.0025)
                if (q < 30 || q > 100) continue
                val v = at(q) * preference(q)
                if (v > s) { s = v; l = q }
            }
            if (l <= 0 || s < best * 0.6) continue
            val a = alignment(env, l)
            if (a > bestAlignment) { bestAlignment = a; relative = l }
        }
        val (period, phase) = fit(env, relative ?: lag)
        return Tempo((6000 / period * 100).roundToInt() / 100.0, (phase * HOP).toInt() + N / 2)
    }

    /** The share of the onsets (0 to 1) that repeat every sixteenth of a beat this long, over 8-second stretches. */
    internal fun alignment(env: FloatArray, lag: Double): Double {
        var sum = 0.0
        var count = 0
        for (a in 0..env.size - 800 step 400) {
            var energy = 0.0
            for (i in a until a + 800) energy += env[i]
            if (energy <= 0) continue
            var top = 0.0
            for (d in -6..6) {
                val w = 8 * PI / (lag * (1 + d * 0.0025))
                val c = cos(w)
                val s = sin(w)
                var x = 1.0
                var y = 0.0
                var re = 0.0
                var im = 0.0
                for (i in a until a + 800) {
                    re += env[i] * x
                    im += env[i] * y
                    val nx = x * c - y * s
                    y = x * s + y * c
                    x = nx
                }
                top = max(top, sqrt(re * re + im * im))
            }
            sum += top / energy
            count++
        }
        return if (count > 0) sum / count else 0.0
    }

    /** Best period (frames) within 1.5% of [lag], and its phase, by the mean onset strength on the grid. */
    private fun fit(env: FloatArray, lag: Double): Pair<Double, Double> {
        var best = Double.NEGATIVE_INFINITY
        var result = lag to 0.0
        for (k in 0..60) {
            val l = lag * (0.985 + 0.0005 * k)
            var phase = 0.0
            while (phase < l) {
                var s = 0.0
                var n = 0
                var pos = phase
                while (pos < env.size - 2) {
                    val i = pos.toInt()
                    val f = (pos - i).toFloat()
                    s += env[i] * (1 - f) + env[i + 1] * f
                    n++
                    pos += l
                }
                if (n > 0 && s / n > best) { best = s / n; result = l to phase }
                phase += 0.5
            }
        }
        return result
    }
}

/** The metronome's clicks: 30 ms beeps, higher on the first beat of each bar. */
class ClickTrack(val bpm: Double, val offset: Int, val beatsPerBar: Int) {
    private val beat = 60.0 / bpm * SAMPLE_RATE

    /** Adds the clicks that fall in song frames [from, from + count) to an interleaved stereo mix. */
    fun mixInto(mix: FloatArray, from: Int, count: Int, level: Float) {
        if (level == 0f) return
        var b = max(floor((from - LENGTH - offset) / beat).toLong(), ceil(-offset / beat).toLong())
        while (true) {
            val start = Math.round(offset + b * beat).toInt() - from
            if (start >= count) return
            add(mix, start, count, Math.floorMod(b, beatsPerBar.toLong()) == 0L, level)
            b++
        }
    }

    companion object {
        const val LENGTH = 1323
        private fun wave(hz: Double, amp: Float) = FloatArray(LENGTH) {
            val env = (LENGTH - it) / LENGTH.toFloat()
            sin(2 * PI * hz * it / SAMPLE_RATE).toFloat() * env * env * amp
        }
        private val accent = wave(1600.0, 0.9f)
        private val normal = wave(1000.0, 0.65f)

        /** Adds one click that starts at mix frame [start], which can be before the mix begins. */
        fun add(mix: FloatArray, start: Int, count: Int, first: Boolean, level: Float) {
            val w = if (first) accent else normal
            for (i in max(0, -start) until min(LENGTH, count - start)) {
                val v = w[i] * level
                mix[2 * (start + i)] += v
                mix[2 * (start + i) + 1] += v
            }
        }
    }
}

// Chords

/** A chord starting at [frame]. Names are like "C", "Am" or "F#", with "N" for no chord. */
@Serializable
data class ChordEvent(val frame: Int, val name: String)

/**
 * Finds the chords from the separated stems. Harmony comes from guitar, piano, bass and other. Each beat gets a
 * 12-note profile that is matched against major and minor chords, with the bass weighting the root, then smoothed.
 */
object ChordDetector {
    val noteNames = listOf("C", "C#", "D", "Eb", "E", "F", "F#", "G", "Ab", "A", "Bb", "B")
    private const val N = 8192
    private const val HOP = 2048

    /** [stems] in model order. */
    fun detect(stems: List<PcmSource>, frames: Int, bpm: Double?, beatOffset: Int): List<ChordEvent> {
        val harmony = listOf(Stem.GUITAR, Stem.PIANO, Stem.OTHER, Stem.BASS).map { stems[it.ordinal] }
        val (hc, he) = chroma(harmony, frames, 2000.0)
        val (bc, _) = chroma(listOf(stems[Stem.BASS.ordinal]), frames, 300.0)
        if (hc.isEmpty()) return emptyList()

        // every beat when the tempo is known, else every half second
        val step = if (bpm != null) 60 / bpm * SAMPLE_RATE else SAMPLE_RATE / 2.0
        val bounds = ArrayList<Int>()
        var t = beatOffset % step
        if (t > 0) bounds.add(0)
        while (t < frames) { bounds.add(max(0, t.toInt())); t += step }
        bounds.add(frames)
        val segments = bounds.size - 1
        if (segments < 1) return emptyList()

        val labels = noteNames + noteNames.map { it + "m" } + "N"
        val templates = Array(24) { c ->
            val root = c % 12
            val v = FloatArray(12)
            v[root] = 1f
            v[(root + if (c < 12) 4 else 3) % 12] = 0.8f
            v[(root + 7) % 12] = 0.9f
            normalize(v)
        }
        val loudest = he.max()
        val score = Array(segments) { k ->
            val a = bounds[k] / HOP
            val z = min(max(a + 1, bounds[k + 1] / HOP), hc.size)
            val h = FloatArray(12)
            val b = FloatArray(12)
            var e = 0f
            for (f in a until z) { for (i in 0 until 12) { h[i] += hc[f][i]; b[i] += bc[f][i] }; e += he[f] }
            normalize(h)
            normalize(b)
            val loud = z > a && e / (z - a) > loudest * 0.04f
            FloatArray(25) { c ->
                if (c == 24) { if (loud) 0.35f else 2f }
                else { var d = 0f; for (i in 0 until 12) d += h[i] * templates[c][i]; d + 0.25f * b[c % 12] }
            }
        }
        // Viterbi: staying on a chord is favoured over switching every beat
        var best = score[0]
        val back = Array(segments) { IntArray(25) }
        for (k in 1 until segments) {
            val top = best.indices.maxBy { best[it] }
            val prev = best
            best = FloatArray(25) { c ->
                val stay = prev[c]
                val move = prev[top] - 0.18f
                back[k][c] = if (stay >= move) c else top
                max(stay, move) + score[k][c]
            }
        }
        val path = IntArray(segments)
        path[segments - 1] = best.indices.maxBy { best[it] }
        for (k in segments - 1 downTo 1) path[k - 1] = back[k][path[k]]

        val out = ArrayList<ChordEvent>()
        for (k in 0 until segments) if (out.lastOrNull()?.name != labels[path[k]]) out.add(ChordEvent(bounds[k], labels[path[k]]))
        return out
    }

    /** 12 pitch classes per hop, plus loudness, from 55 Hz up to [maxHz]. */
    private fun chroma(src: List<PcmSource>, frames: Int, maxHz: Double): Pair<List<FloatArray>, FloatArray> {
        val win = MonoWindows(src, 0, frames, N, HOP)
        val pitch = pitchClasses(N, SAMPLE_RATE.toDouble(), 55.0, maxHz)
        val fft = Spectrum(N)
        val mag = FloatArray(N / 2)
        val c = ArrayList<FloatArray>(win.windows)
        val energy = FloatArray(win.windows)
        win.forEach { w, x, at ->
            fft.magnitudes(x, at, mag)
            val v = FloatArray(12)
            for (k in 1 until N / 2) if (pitch[k] >= 0) {
                v[pitch[k]] += ln1p(mag[k])       // log keeps one loud note from swamping the rest
                energy[w] += mag[k]
            }
            c.add(v)
        }
        return c to energy
    }

    private fun normalize(v: FloatArray): FloatArray {
        val n = sqrt(v.sumOf { (it * it).toDouble() }).toFloat()
        if (n > 0) for (i in v.indices) v[i] /= n
        return v
    }

    /** The chord name moved by [semis] semitones (for the Key control). */
    fun transpose(name: String, semis: Int): String {
        if (semis % 12 == 0 || name == "N") return name
        val minor = name.endsWith("m")
        val i = noteNames.indexOf(name.removeSuffix("m"))
        return if (i < 0) name else noteNames[Math.floorMod(i + semis, 12)] + if (minor) "m" else ""
    }
}

/** The pitch class (0 = C) of each FFT bin, or -1 outside the range. */
fun pitchClasses(n: Int, rate: Double, minHz: Double, maxHz: Double) = IntArray(n / 2) { k ->
    val hz = k * rate / n
    if (k > 0 && hz in minHz..maxHz) Math.floorMod((12 * log2(hz / 440)).roundToInt() + 9, 12) else -1
}

// Note onsets, for game mode and beat mode

class Features(val flux: FloatArray, val chroma: Array<FloatArray>, val rms: FloatArray, val hopSec: Double,
    /** The loudness added up over all pitches, which a rumble or a hum changes less than [rms]. */
    val body: FloatArray)

object Onsets {
    const val N = 2048
    const val HOP = 512

    /** Spectral flux, 12-note profile and loudness per frame. */
    fun features(src: List<PcmSource>, from: Int, count: Int, rate: Double = SAMPLE_RATE.toDouble()): Features {
        val win = MonoWindows(src, from, count, N, HOP)
        val pitch = pitchClasses(N, rate, 40.0, 4000.0)
        val fft = Spectrum(N)
        val mag = FloatArray(N / 2)
        val prev = FloatArray(N / 2)
        val flux = FloatArray(win.windows)
        val rms = FloatArray(win.windows)
        val body = FloatArray(win.windows)
        val chroma = Array(win.windows) { FloatArray(12) }
        win.forEach { w, x, at ->
            rms[w] = sqrt(fft.magnitudes(x, at, mag))
            var f = 0f
            for (k in 1 until N / 2) {
                val v = ln1p(mag[k])
                f += max(0f, v - prev[k])
                prev[k] = v
                if (pitch[k] >= 0) chroma[w][pitch[k]] += mag[k] * mag[k]
                body[w] += mag[k]
            }
            flux[w] = f
        }
        return Features(flux, chroma, rms, HOP / rate, body)
    }

    /** Onset times in seconds: peaks of the flux above a local average. */
    fun find(f: Features, minRel: Float): List<Double> {
        val x = f.flux
        if (x.size <= 10) return emptyList()
        val top = x.max()
        if (top <= 0) return emptyList()
        val mean = x.average()
        val sd = sqrt(x.sumOf { (it - mean) * (it - mean) } / x.size)
        val w = max(3, (0.15 / f.hopSec).toInt())
        val gap = (0.06 / f.hopSec).toInt()
        val sums = DoubleArray(x.size + 1)
        for (i in x.indices) sums[i + 1] = sums[i] + x[i]
        val out = ArrayList<Double>()
        var last = -gap - 1
        for (i in 1 until x.size - 1) {
            if (x[i] < x[i - 1] || x[i] <= x[i + 1]) continue
            val a = max(0, i - w)
            val b = min(x.size, i + w + 1)
            if (x[i] <= (sums[b] - sums[a]) / (b - a) + 0.5 * sd || x[i] <= minRel * top || i - last <= gap) continue
            out.add((i + N / HOP / 2.0) * f.hopSec)   // centre of the window
            last = i
        }
        return out
    }
}
