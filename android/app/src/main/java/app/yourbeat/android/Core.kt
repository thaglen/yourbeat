package app.yourbeat.android

import java.nio.FloatBuffer
import kotlin.math.PI
import kotlin.math.abs
import kotlin.math.ceil
import kotlin.math.cos
import kotlin.math.max
import kotlin.math.min
import kotlin.math.sin
import kotlin.math.sqrt

// Audio logic with no Android dependencies, so it can be unit-tested on a computer.

const val SAMPLE_RATE = 44_100

/** Model output order of HT-Demucs 6-stem. Stem files on disk use this order. */
enum class Stem(val label: String, val color: Long) {
    DRUMS("Drums", 0xFFFECA57), BASS("Bass", 0xFF54A0FF), OTHER("Other", 0xFF1DD1A1),
    VOCALS("Vocals", 0xFFFF6B9A), GUITAR("Guitar", 0xFFFF9F43), PIANO("Piano", 0xFFA29BFE);

    companion object {
        /** Order shown in the mixer. */
        val display = listOf(VOCALS, GUITAR, BASS, DRUMS, PIANO, OTHER)
    }
}

/** Stereo audio that can be read from any position. */
interface PcmSource {
    val frames: Int
    fun read(from: Int, count: Int, left: FloatArray, right: FloatArray)
}

/** Runs one window: input is [2 x segment], output is [6 stems x 2 x segment], both channel by channel. */
interface StemModel {
    val segment: Int
    fun run(input: FloatBuffer, output: FloatBuffer)
}

/**
 * Splits a song in overlapping windows (25% overlap, triangular fade), the same way as the iPhone app.
 * Each finished piece goes straight to [write], so memory use doesn't grow with the length of the song.
 */
class SplitLoop(private val model: StemModel, private val input: FloatBuffer, private val output: FloatBuffer) {
    val stride = (model.segment * 0.75).toInt()

    fun parts(frames: Int) = max(1, ceil(max(frames - model.segment, 0) / stride.toDouble()).toInt() + 1)

    fun run(
        src: PcmSource,
        write: (stem: Int, left: FloatArray, right: FloatArray, count: Int) -> Unit,
        onPart: (done: Int, total: Int) -> Unit,
        cancelled: () -> Boolean = { false },
    ): Boolean {
        val seg = model.segment
        val total = src.frames
        val left = FloatArray(seg)
        val right = FloatArray(seg)

        // the model expects the song at zero mean and unit spread
        var sum = 0.0
        var sum2 = 0.0
        var at = 0
        while (at < total) {
            val n = min(seg, total - at)
            src.read(at, n, left, right)
            for (i in 0 until n) { val v = (left[i] + right[i]) / 2.0; sum += v; sum2 += v * v }
            at += n
        }
        val mean = sum / max(total, 1)
        val std = max(sqrt(max(sum2 / max(total, 1) - mean * mean, 1e-10)), 1e-5).toFloat()
        val meanF = mean.toFloat()

        val half = seg / 2
        val fade = FloatArray(seg) { (if (it < half) it + 1 else seg - it) / half.toFloat() }
        val acc = Array(12) { FloatArray(seg) }
        val weight = FloatArray(seg)
        val chan = FloatArray(seg)
        val parts = parts(total)
        val keep = seg - stride
        var off = 0
        for (p in 0 until parts) {
            if (cancelled()) return false
            val n = min(seg, total - off)
            src.read(off, n, left, right)
            for (c in 0..1) {
                val x = if (c == 0) left else right
                for (i in 0 until n) chan[i] = (x[i] - meanF) / std
                chan.fill(0f, n, seg)
                input.position(c * seg)
                input.put(chan)
            }
            input.rewind()
            output.rewind()
            model.run(input, output)
            for (c in 0 until 12) {
                output.position(c * seg)
                output.get(chan)
                val a = acc[c]
                for (i in 0 until n) a[i] += fade[i] * chan[i]
            }
            output.rewind()
            for (i in 0 until n) weight[i] += fade[i]

            val last = p == parts - 1
            val fin = if (last) n else min(stride, n)
            for (s in 0 until 6) {
                val l = acc[2 * s]
                val r = acc[2 * s + 1]
                for (i in 0 until fin) {
                    left[i] = (l[i] / weight[i] * std + meanF / 6).coerceIn(-1f, 1f)
                    right[i] = (r[i] / weight[i] * std + meanF / 6).coerceIn(-1f, 1f)
                }
                write(s, left, right, fin)
            }
            if (!last) {
                for (a in acc) { a.copyInto(a, 0, stride, seg); a.fill(0f, keep, seg) }
                weight.copyInto(weight, 0, stride, seg)
                weight.fill(0f, keep, seg)
            }
            off += stride
            onPart(p + 1, parts)
        }
        return true
    }
}

/** Streaming windowed-sinc sample rate converter for stereo audio. */
class Resampler(private val fromRate: Int, private val toRate: Int, private val emit: (Float, Float) -> Unit) {
    private val step = fromRate.toDouble() / toRate
    private val cutoff = min(1.0, toRate.toDouble() / fromRate) * 0.95
    private val reach = ceil(16 / cutoff).toInt()
    private val size = 2 * reach
    private val phases = 512
    private val table = Array(phases + 1) { p ->
        val frac = p / phases.toDouble()
        val h = DoubleArray(size) { k ->
            val x = k - (reach - 1) - frac
            val s = if (abs(x) < 1e-9) 1.0 else sin(PI * x * cutoff) / (PI * x * cutoff)
            val w = 0.42 + 0.5 * cos(PI * x / reach) + 0.08 * cos(2 * PI * x / reach)
            if (abs(x) >= reach) 0.0 else s * w
        }
        val total = h.sum()
        FloatArray(size) { (h[it] / total).toFloat() }
    }
    private val ringL = FloatArray(size)
    private val ringR = FloatArray(size)
    private var fed = 0L         // input frames seen
    private var next = 0.0       // input position of the next output frame

    fun feed(l: Float, r: Float) {
        if (fromRate == toRate) { emit(l, r); return }
        val i = (fed % size).toInt()
        ringL[i] = l
        ringR[i] = r
        fed++
        // an output frame at `next` needs input up to floor(next) + reach
        while (next.toLong() + reach < fed) {
            val base = next.toLong()
            val h = table[((next - base) * phases + 0.5).toInt()]
            var a = 0f
            var b = 0f
            for (k in 0 until size) {
                val at = base - (reach - 1) + k
                if (at < 0) continue
                val j = (at % size).toInt()
                a += h[k] * ringL[j]
                b += h[k] * ringR[j]
            }
            emit(a, b)
            next += step
        }
    }

    fun finish() {
        if (fromRate == toRate) return
        val end = fed
        while (next < end) feed(0f, 0f)
    }
}

/** A short made-up tune (drums, bass and plucked guitar), so a phone can be tested without a music file. */
object TestTune {
    fun render(seconds: Int = 30): Pair<FloatArray, FloatArray> {
        val n = seconds * SAMPLE_RATE
        val left = FloatArray(n)
        val right = FloatArray(n)
        val rnd = java.util.Random(7)
        val beat = SAMPLE_RATE * 60 / 100
        val roots = doubleArrayOf(110.0, 87.31, 130.81, 98.0)          // A F C G
        val chords = arrayOf(doubleArrayOf(1.0, 1.1892, 1.4983), doubleArrayOf(1.0, 1.2599, 1.4983),
            doubleArrayOf(1.0, 1.2599, 1.4983), doubleArrayOf(1.0, 1.2599, 1.4983))
        fun add(at: Int, len: Int, pan: Float, f: (Int) -> Double) {
            for (i in 0 until min(len, n - at)) {
                val v = f(i).toFloat()
                left[at + i] += v * (1 - pan)
                right[at + i] += v * pan
            }
        }
        for (b in 0 until n / beat) {
            val at = b * beat
            val bar = b / 4 % 4
            // kick on 1 and 3, snare on 2 and 4, hi-hat on eighths
            if (b % 2 == 0) add(at, 9000, 0.5f) { i ->
                val t = i / SAMPLE_RATE.toDouble()
                sin(2 * PI * (50 * t + 4 * (1 - Math.exp(-t * 30)))) * 0.9 * Math.exp(-t * 14)
            } else add(at, 7000, 0.5f) { i ->
                val t = i / SAMPLE_RATE.toDouble()
                (rnd.nextGaussian() * 0.22 + sin(2 * PI * 190 * t) * 0.3) * Math.exp(-t * 22)
            }
            var prev = 0.0
            for (h in 0..1) add(at + h * beat / 2, 2200, 0.6f) { i ->
                val x = rnd.nextGaussian()
                val v = (x - prev) * 0.08 * Math.exp(-i / 500.0)
                prev = x
                v
            }
            // bass on every beat
            add(at, beat, 0.5f) { i ->
                val t = i / SAMPLE_RATE.toDouble()
                val f = roots[bar] / 2
                (sin(2 * PI * f * t) + 0.4 * sin(4 * PI * f * t) + 0.15 * sin(6 * PI * f * t)) * 0.3 *
                    min(1.0, i / 200.0) * Math.exp(-t * 3)
            }
            // plucked guitar chord, one string after another (Karplus-Strong)
            for ((k, ratio) in chords[bar].withIndex()) {
                val period = (SAMPLE_RATE / (roots[bar] * 2 * ratio)).toInt()
                val string = DoubleArray(period) { rnd.nextDouble() * 2 - 1 }
                var j = 0
                add(at + k * 500, beat - 1600, 0.3f + 0.1f * k) {
                    val v = string[j]
                    val nx = (j + 1) % period
                    string[j] = (v + string[nx]) * 0.498
                    j = nx
                    v * 0.18
                }
            }
        }
        for (i in 0 until n) { left[i] = left[i].coerceIn(-0.98f, 0.98f); right[i] = right[i].coerceIn(-0.98f, 0.98f) }
        return left to right
    }
}

fun formatTime(sec: Double, tenths: Boolean = false): String {
    val t = (max(0.0, sec) * 10).toInt()
    val base = "%d:%02d".format(t / 600, t / 10 % 60)
    return if (tenths) "$base.${t % 10}" else base
}

fun formatEta(sec: Double): String = when {
    !sec.isFinite() -> "…"
    sec < 60 -> "${ceil(sec).toInt()} s"
    else -> "${sec.toInt() / 60} min ${sec.toInt() % 60} s"
}
