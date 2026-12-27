package app.yourbeat.android

import java.io.File
import java.nio.ByteBuffer
import java.nio.ByteOrder
import kotlin.math.PI
import kotlin.math.abs
import kotlin.math.sin
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Assume.assumeTrue
import org.junit.Test

class LyricsTest {
    private fun tone(seconds: Double, rate: Int = 16_000) = FloatArray((seconds * rate).toInt()) { sin(2 * PI * 220 * it / rate).toFloat() * 0.3f }

    @Test fun piecesSkipSilenceAndStayShort() {
        val c = Whisper.pieces(tone(3.0) + FloatArray(4 * 16_000) + tone(40.0))
        assertTrue("$c", c.size >= 3)
        assertTrue(c.all { it.count() <= 30 * 16_000 })
        assertTrue("the silence is skipped: $c", c.none { it.first > 4 * 16_000 && it.last < 6 * 16_000 })
        assertTrue(Whisper.pieces(FloatArray(100)).isEmpty())
    }

    @Test fun preparesTheVocals() {
        val x = LyricsWriter.prepare(MonoArray(tone(7.3, SAMPLE_RATE)))!!
        assertEquals(7.3, x.size / 16_000.0, 0.01)
        assertEquals(0.9f, x.max(), 0.03f)       // turned up
        assertNull(LyricsWriter.prepare(MonoArray(FloatArray(SAMPLE_RATE))))
    }

    @Test fun chorusCopiesAgree() {
        val lines = listOf("Hold on to the night", "Every star is burning bright", "Walking through the city lights", "Hold on to the nite(?)",
            "Every star is bright", "Something new in a different verse", "Hold on to the night", "Every stair(?) is burning bright")
        val out = LyricsWriter.harmonize(lines)
        assertEquals("Hold on to the night", out[3])
        assertEquals("Every star is burning bright", out[4])
        assertEquals("Every star is burning bright", out[7])
        assertEquals(lines[2], out[2])
        assertEquals(lines[5], out[5])
    }

    @Test fun wordsBecomeLines() {
        fun seg(a: Double, b: Double, vararg w: Pair<String, Float>) = HeardSegment(a, b, w.map { HeardSegment.Word(it.first, it.second) })
        // singing from 1 to 3 s and from 6 to 12 s, but no words were heard after 8 s
        val audio = FloatArray(16_000) + tone(2.0) + FloatArray(3 * 16_000) + tone(6.0)
        val lines = LyricsWriter.lines(listOf(seg(1.0, 3.0, "hello" to 0.9f, "there" to 0.2f), seg(6.0, 8.0, "again," to 0.9f, "friend" to 0.8f)), audio)
        assertEquals(listOf("Hello there(?)", "Again, friend [?]"), lines.map { it.text })
        assertEquals(1.0, lines[0].start, 1e-6)
        assertEquals(listOf("♪", "there"), LyricsWriter.singable("[?] there(?)"))
    }

    @Test fun editingKeepsTimes() {
        val old = LyricRow.of("one\ntwo(?)\nthree", listOf(10, 20, 30))
        assertEquals(listOf(10, 20, 30), LyricRow.merge(listOf("one", "2", "three"), old).map { it.time })
        assertEquals(listOf(10, null, null, 30), LyricRow.merge(listOf("one", "x", "y", "three"), old).map { it.time })
        assertEquals("two", old[1].accepted().text)
        val s = SAMPLE_RATE
        assertEquals(listOf(0, 2 * s, 3 * s, 4 * s, 4 * s + s * 5 / 2), LyricRow.fillTimes(listOf(null, 2 * s, null, 4 * s, null), 60 * s))
        assertNull(LyricRow.fillTimes(listOf(null, null), s))
    }

    @Test fun editsCanBeUndone() {
        val s = Song("a", "a", 0, 1000, emptyList()).withLyrics("Heard this", listOf(5), LyricsFrom.VOCALS)
        assertTrue(s.lyricsByAI && !s.lyricsEdited)
        val e = s.withLyrics("Fixed this\nand that", listOf(5, 9), LyricsFrom.EDIT)
        assertTrue(e.lyricsByAI && e.lyricsEdited)
        assertEquals("Heard this", e.lyricsWritten)
        assertEquals(listOf(null, 0, 0, 1), listOf(4, 5, 8, 900).map(e::lyricAt))
        assertNull(e.withLyrics(" ", listOf(5), LyricsFrom.EDIT).lyricTimes)
    }

    @Test fun karaokeFollowsTheSong() {
        val s = SAMPLE_RATE
        val lines = listOf("one two three four", "five six", "last [?] line")
        fun at(sec: Double, speed: Float = 1f) = KaraokeMoment.at((sec * s).toInt(), listOf(5 * s, 8 * s, 20 * s), lines, speed)
        assertEquals(KaraokeMoment(0, 0, false, 4), at(1.0))
        assertEquals(KaraokeMoment(0, 0, false, 2), at(3.5))
        assertEquals(KaraokeMoment(0, 2, true, null), at(6.0))       // 2.5 s to sing four words
        assertEquals(KaraokeMoment(1, 2, true, 4), at(12.0))         // an instrumental break
        assertEquals(KaraokeMoment(1, 2, true, null), at(12.0, 4f))  // which is short at high speed
        assertEquals(KaraokeMoment(2, 3, true, null), at(59.0))
    }

    @Test fun beatsFallInBars() {
        fun at(sec: Double) = Beat.at((sec * SAMPLE_RATE).toInt(), 120.0, SAMPLE_RATE, 3)
        assertEquals(Beat(1, 0, 0.0), at(1.0))
        assertEquals(Beat(2, 1, 0.5), at(3.25))
        assertEquals(0 to 2, at(0.6).let { it.bar to it.inBar })
    }

    /** Runs the real model when WHISPER_DIR points at the files of release whisper-v1, including whisper_test.wav. */
    @Test fun transcribesSpeech() {
        val dir = System.getenv("WHISPER_DIR")?.let(::File)
        assumeTrue(dir != null)
        val wav = File(dir, "whisper_test.wav").readBytes()
        val pcm = ByteBuffer.wrap(wav, 44, wav.size - 44).slice().order(ByteOrder.LITTLE_ENDIAN).asShortBuffer()
        val audio = FloatArray(pcm.remaining()) { pcm.get(it) / 32768f }
        val t0 = System.nanoTime()
        Whisper(dir!!, 4).use { w ->
            val t1 = System.nanoTime()
            val heard = w.transcribe(audio)
            val text = heard.flatMap { s -> s.words.map { it.text } }.joinToString(" ")
            println("start %.1f s, transcribe %.1f s: %s".format((t1 - t0) / 1e9, (System.nanoTime() - t1) / 1e9, text))
            println(File("/proc/self/status").readLines().filter { it.startsWith("VmHWM") || it.startsWith("VmRSS") })
            fun words(s: String) = s.lowercase().filter { it.isLetterOrDigit() || it == ' ' }.split(' ').filter { it.isNotEmpty() }
            val truth = words(File(dir, "whisper_test.txt").readText())
            assertTrue(text, truth.count { it in words(text) } >= truth.size * 0.8)
            assertTrue(abs(heard.last().end - audio.size / 16_000.0) < 1.5)
        }
    }
}
