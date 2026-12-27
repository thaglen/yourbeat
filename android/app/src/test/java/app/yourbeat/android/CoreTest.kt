package app.yourbeat.android

import java.nio.FloatBuffer
import kotlin.math.PI
import kotlin.math.abs
import kotlin.math.sin
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

class CoreTest {
    private class Mem(val l: FloatArray, val r: FloatArray) : PcmSource {
        override val frames = l.size
        override fun read(from: Int, count: Int, left: FloatArray, right: FloatArray) {
            l.copyInto(left, 0, from, from + count)
            r.copyInto(right, 0, from, from + count)
        }
    }

    /** A stand-in model whose six stems are each a sixth of the input, so the stems must add up to the song. */
    private class Sixth(override val segment: Int) : StemModel {
        override fun run(input: FloatBuffer, output: FloatBuffer) {
            for (s in 0 until 6) for (i in 0 until 2 * segment) output.put(s * 2 * segment + i, input.get(i) / 6)
        }
    }

    private fun check(frames: Int) {
        val seg = 4000
        val src = Mem(FloatArray(frames) { 0.1f + 0.5f * sin(it * 0.05f) }, FloatArray(frames) { 0.4f * sin(it * 0.031f) })
        val sumL = FloatArray(frames)
        val sumR = FloatArray(frames)
        val at = IntArray(6)
        val loop = SplitLoop(Sixth(seg), FloatBuffer.allocate(2 * seg), FloatBuffer.allocate(12 * seg))
        var parts = 0
        assertTrue(loop.run(src, { s, l, r, n ->
            for (i in 0 until n) { sumL[at[s] + i] += l[i]; sumR[at[s] + i] += r[i] }
            at[s] += n
        }, { k, total -> parts = k; assertEquals(loop.parts(frames), total) }))
        assertEquals(loop.parts(frames), parts)
        assertTrue(at.all { it == frames })
        for (i in 0 until frames) {
            assertEquals(src.l[i], sumL[i], 1e-4f)
            assertEquals(src.r[i], sumR[i], 1e-4f)
        }
    }

    @Test fun stemsAddUpToTheSong() = listOf(1500, 4000, 4001, 7000, 10_000, 25_123).forEach(::check)

    @Test fun cancelStops() {
        val loop = SplitLoop(Sixth(4000), FloatBuffer.allocate(8000), FloatBuffer.allocate(48_000))
        assertTrue(!loop.run(Mem(FloatArray(9000), FloatArray(9000)), { _, _, _, _ -> }, { _, _ -> }, { true }))
    }

    @Test fun resamplerKeepsPitchLevelAndLength() {
        for (rate in listOf(48_000, 22_050, 96_000)) {
            val out = ArrayList<Float>()
            val rs = Resampler(rate, SAMPLE_RATE) { l, _ -> out.add(l) }
            for (i in 0 until rate) { val v = (0.5 * sin(2 * PI * 1000 * i / rate)).toFloat(); rs.feed(v, v) }
            rs.finish()
            assertTrue("$rate gave ${out.size}", abs(out.size - SAMPLE_RATE) <= 2)
            for (i in 500 until SAMPLE_RATE - 500) assertEquals(0.5 * sin(2 * PI * 1000 * i / SAMPLE_RATE), out[i].toDouble(), 0.003)
        }
    }

    @Test fun testTuneHasSound() {
        val (l, r) = TestTune.render(5)
        assertEquals(5 * SAMPLE_RATE, l.size)
        assertTrue(l.maxOf { abs(it) } > 0.3f && r.maxOf { abs(it) } > 0.3f)
    }

    @Test fun times() {
        assertEquals("1:05", formatTime(65.4))
        assertEquals("0:09.7", formatTime(9.75, true))
        assertEquals("2 min 5 s", formatEta(125.9))
    }
}
