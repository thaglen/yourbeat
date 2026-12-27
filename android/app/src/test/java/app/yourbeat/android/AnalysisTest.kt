package app.yourbeat.android

import java.util.Random
import kotlin.math.PI
import kotlin.math.abs
import kotlin.math.cos
import kotlin.math.exp
import kotlin.math.hypot
import kotlin.math.sin
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

class AnalysisTest {
    @Test fun spectrumMatchesThePlainTransform() {
        val n = 64
        val rnd = Random(1)
        val x = FloatArray(n + 3) { rnd.nextFloat() - 0.5f }
        val mag = FloatArray(n / 2)
        Spectrum(n).magnitudes(x, 3, mag)
        for (k in 1 until n / 2) {
            var re = 0.0
            var im = 0.0
            for (i in 0 until n) {
                val v = x[3 + i] * (0.5 - 0.5 * cos(2 * PI * i / n))
                re += v * cos(2 * PI * k * i / n)
                im -= v * sin(2 * PI * k * i / n)
            }
            assertEquals(2 * hypot(re, im), mag[k].toDouble(), 1e-4)
        }
    }

    @Test fun windowsReadTheRightSamples() {
        val x = FloatArray(200_000) { it.toFloat() }
        var seen = 0
        MonoWindows(listOf(MonoArray(x)), 100, 150_000, 1024, 441).forEach { w, buf, at ->
            assertEquals(100f + w * 441, buf[at], 0f)
            assertEquals(100f + w * 441 + 1023, buf[at + 1023], 0f)
            seen++
        }
        assertEquals((150_000 - 1024) / 441 + 1, seen)
    }

    /** Kick, snare on 2 and 4, eighth or sixteenth hi-hats, with a little human timing. */
    private fun groove(bpm: Double, sixteenths: Boolean): FloatArray {
        val rnd = Random(5)
        val y = FloatArray(60 * SAMPLE_RATE)
        fun noise() = rnd.nextDouble() * 2 - 1
        fun hit(t: Double, kind: Int, amp: Double) {
            val s = ((t + noise() * 0.008) * SAMPLE_RATE).toInt()
            for (i in 0 until 16_000) {
                if (s + i !in y.indices) continue
                val u = i / SAMPLE_RATE.toDouble()
                y[s + i] += (amp * when (kind) {
                    0 -> sin(2 * PI * (50 + 80 * exp(-u * 30)) * u) * exp(-u * 12)
                    1 -> (noise() * 0.5 + sin(2 * PI * 190 * u) * 0.4) * exp(-u * 18)
                    else -> noise() * exp(-u * 60) * 0.3
                }).toFloat()
            }
        }
        val beat = 60 / bpm
        var b = 0
        while (0.05 + b * beat < 60) {
            val t = 0.05 + b * beat
            if (b % 2 == 0) hit(t, 0, 0.3) else hit(t, 1, 0.25)
            val subs = if (sixteenths) 4 else 2
            for (k in 0 until subs) hit(t + k * beat / subs, 2, 0.12)
            b++
        }
        return y
    }

    @Test fun tempoIsPreciseAndNotDoubled() {
        for ((bpm, six) in listOf(84.5 to true, 97.3 to false, 108.3 to true, 120.0 to false, 133.3 to true)) {
            assertEquals(bpm, BeatTracker.estimate(MonoArray(groove(bpm, six)))!!.bpm, 0.3)
        }
        assertEquals(null, BeatTracker.estimate(MonoArray(FloatArray(SAMPLE_RATE))))
    }

    @Test fun syncopatedGrooveKeepsItsBeat() {
        val six = 60 / 83.0 / 4
        val env = FloatArray(9000)
        for (q in 0 until (89 / six).toInt()) env[Math.round(q * six * 100).toInt()] += if (q % 3 == 0) 3f else 1f
        val right = BeatTracker.alignment(env, 6000 / 83.0)
        val wrong = BeatTracker.alignment(env, 6000 / 83.0 * 0.75)
        assertTrue("$right $wrong", right > wrong * 2)
    }

    @Test fun findsAChordProgression() {
        val prog = listOf(
            Triple("C", doubleArrayOf(261.63, 329.63, 392.00), 65.41), Triple("G", doubleArrayOf(196.00, 246.94, 293.66), 98.00),
            Triple("Am", doubleArrayOf(220.00, 261.63, 329.63), 110.00), Triple("F", doubleArrayOf(174.61, 220.00, 261.63), 87.31))
        val frames = 16 * SAMPLE_RATE
        val silent = MonoArray(FloatArray(frames))
        val stems = MutableList<PcmSource>(6) { silent }
        fun part(f: (Triple<String, DoubleArray, Double>, Double) -> Double) = MonoArray(FloatArray(frames) { i ->
            val t = i / SAMPLE_RATE.toDouble()
            (f(prog[(t / 2).toInt() % 4], t) * exp(-(t % 2) * 1.5)).toFloat()
        })
        stems[Stem.GUITAR.ordinal] = part { c, t -> c.second.sumOf { f -> (1..3).sumOf { h -> sin(2 * PI * f * h * t) / (h * h) } } * 0.12 }
        stems[Stem.BASS.ordinal] = part { c, t -> sin(2 * PI * c.third * t) * 0.3 }
        val found = ChordDetector.detect(stems, frames, 120.0, 0)
        val right = (0 until 8).count { n -> found.last { it.frame <= (n * 2 + 1) * SAMPLE_RATE }.name == prog[n % 4].first }
        assertTrue("$right of 8: $found", right >= 7)
        // a beat that starts in the last 0.05 s, after the last full analysis window
        assertTrue(ChordDetector.detect(stems, frames, 120.0, (0.45 * SAMPLE_RATE).toInt()).isNotEmpty())
        assertEquals("Bm", ChordDetector.transpose("Am", 2))
        assertEquals("G", ChordDetector.transpose("Bb", -3))
    }

    @Test fun findsNoteOnsets() {
        val x = FloatArray(5 * SAMPLE_RATE)
        val at = listOf(0.5, 1.0, 1.4, 2.2, 3.0, 4.1)
        for (t in at) for (i in 0 until 12_000) x[(t * SAMPLE_RATE).toInt() + i] += (0.5 * sin(2 * PI * 220 * i / SAMPLE_RATE) * exp(-i / 1500.0)).toFloat()
        val found = Onsets.find(Onsets.features(listOf(MonoArray(x)), 0, x.size), 0.08f)
        assertEquals("$found", at.size, found.size)
        at.zip(found).forEach { (a, b) -> assertTrue("$a $b", abs(a - b) < 0.03) }
    }

    @Test fun clicksFollowTheBeat() {
        val mix = FloatArray(2 * SAMPLE_RATE * 3)
        val c = ClickTrack(120.0, 11_025, 4)
        // written in pieces, the way the player does it
        for (from in 0 until 3 * SAMPLE_RATE step 1000) {
            val n = minOf(1000, 3 * SAMPLE_RATE - from)
            val part = FloatArray(2 * n)
            c.mixInto(part, from, n, 1f)
            part.copyInto(mix, 2 * from)
        }
        val starts = (0 until 3 * SAMPLE_RATE).filter { i -> mix[2 * i] != 0f && (maxOf(0, i - 100) until i).all { mix[2 * it] == 0f } }
        assertEquals(listOf(11_026, 33_076, 55_126, 77_176, 99_226, 121_276), starts)
    }
}
