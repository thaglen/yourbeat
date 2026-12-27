package app.yourbeat.android

import android.net.Uri
import androidx.test.core.app.ActivityScenario
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import androidx.test.uiautomator.By
import androidx.test.uiautomator.BySelector
import androidx.test.uiautomator.Configurator
import androidx.test.uiautomator.UiDevice
import androidx.test.uiautomator.Until
import java.io.File
import java.nio.ByteBuffer
import java.nio.ByteOrder
import kotlin.math.PI
import kotlin.math.abs
import kotlin.math.sin
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith

/** Drives the real app on an emulator, including the model download and a real split. */
@RunWith(AndroidJUnit4::class)
class AppTest {
    private val inst = InstrumentationRegistry.getInstrumentation()
    private val phone = UiDevice.getInstance(inst)

    init { Configurator.getInstance().waitForIdleTimeout = 0 }   // the screen keeps moving during a split and while playing

    private fun await(what: BySelector, seconds: Int = 15) =
        phone.wait(Until.findObject(what), seconds * 1000L) ?: throw AssertionError("not on screen: $what").also { shot("missing") }
    private fun tap(what: BySelector) { await(what).click(); Thread.sleep(300) }

    private fun shot(name: String) {
        Thread.sleep(700)
        inst.uiAutomation.executeShellCommand("screencap -p /sdcard/Download/$name.png").use { fd ->
            java.io.FileInputStream(fd.fileDescriptor).readBytes()
        }
    }

    private fun energy(f: PcmFile): Double {
        val l = FloatArray(f.frames)
        val r = FloatArray(f.frames)
        f.read(0, f.frames, l, r)
        return l.sumOf { it.toDouble() * it }
    }

    /** The "Test my phone" button, end to end, then the mixer and playback on the result. */
    @Test fun testMyPhone() {
        ActivityScenario.launch(MainActivity::class.java).use {
            await(By.text("Test my phone"))
            shot("1-library")
            tap(By.text("Test my phone"))
            await(By.textContains("left"), 300)
            shot("2-splitting")
            await(By.text("OK"), 600)
            android.util.Log.i("YourBeatTest", "\n" + SplitLog.text())
            assertTrue(SplitJob.finished!!.text, SplitJob.finished!!.ok)
            shot("3-result")
            tap(By.text("OK"))

            val song = Library.songs.first()
            assertTrue(song.separated)
            val stems = List(6) { PcmFile(Library.stem(song.id, it)) }
            stems.forEach { assertEquals(song.frames, it.frames) }
            val e = stems.map(::energy)
            android.util.Log.i("YourBeatTest", "stem energy " + Stem.entries.joinToString { "${it.label} ${e[it.ordinal].toInt()}" })
            assertTrue("drums and bass should lead: $e", e[Stem.DRUMS.ordinal] + e[Stem.BASS.ordinal] > e.sum() * 0.5)

            tap(By.desc("Mute Drums"))
            assertEquals(0f, Library.song(song.id)!!.state.gains[Stem.DRUMS.ordinal])
            tap(By.desc("Play"))
            // any position from 2 s on: the screen is only checked about once a second
            await(By.text(java.util.regex.Pattern.compile("0:(0[2-9]|[12]\\d)\\.\\d")))
            shot("4-mixer")
            tap(By.desc("Pause"))
        }
    }

    /** Position, seek, loop and the end of the song, on the real audio output. */
    @Test fun playerFollowsTheSong() {
        val file = File(inst.targetContext.cacheDir, "p.pcm")
        PcmWriter(file).use { w -> for (i in 0 until 4 * SAMPLE_RATE) { val v = (0.2 * sin(i * 0.06)).toFloat(); w.put(v, v) } }
        lateinit var p: Player
        inst.runOnMainSync { p = Player(inst.targetContext, listOf(file)) }
        fun secs() = p.currentFrame / 44100.0
        try {
            inst.runOnMainSync { p.play() }
            Thread.sleep(1500)
            assertTrue("after 1.5 s: ${secs()}", secs() in 0.7..1.7)
            inst.runOnMainSync { p.pause() }
            Thread.sleep(200)    // the audio hardware takes a moment to stop
            val held = secs()
            Thread.sleep(300)
            assertEquals(held, secs(), 0.01)
            inst.runOnMainSync { p.setSpeedAndKey(0.5f, 2); p.seek(SAMPLE_RATE); p.play() }
            Thread.sleep(2000)
            assertTrue("half speed for 2 s from 1 s: ${secs()}", secs() in 1.5..2.3)
            inst.runOnMainSync { p.setSpeedAndKey(1f, 0); p.setLoop(SAMPLE_RATE, SAMPLE_RATE * 3 / 2, true) }
            repeat(20) { Thread.sleep(100); assertTrue("in loop: ${secs()}", secs() in 0.99..1.51) }
            inst.runOnMainSync { p.setLoop(null, null, false); p.seek(3 * SAMPLE_RATE) }
            Thread.sleep(2500)
            inst.runOnMainSync { }
            assertTrue("stops at the end", !p.isPlaying)
            assertEquals(0.0, secs(), 0.01)
        } finally { inst.runOnMainSync { p.release() } }
    }

    /** A 48 kHz mono WAV has to come in at the right length, pitch and level. */
    @Test fun importsMusicFiles() {
        val n = 48_000 * 3
        val wav = ByteBuffer.allocate(44 + n * 2).order(ByteOrder.LITTLE_ENDIAN)
        wav.put("RIFF".toByteArray()).putInt(36 + n * 2).put("WAVEfmt ".toByteArray()).putInt(16).putShort(1).putShort(1)
            .putInt(48_000).putInt(96_000).putShort(2).putShort(16).put("data".toByteArray()).putInt(n * 2)
        for (i in 0 until n) wav.putShort((16_000 * sin(2 * PI * 440 * i / 48_000)).toInt().toShort())
        val f = File(inst.targetContext.cacheDir, "tone.wav").apply { writeBytes(wav.array()) }
        val song = Library.import(inst.targetContext, Uri.fromFile(f)) {}
        assertTrue("${song.seconds}", abs(song.seconds - 3) < 0.02)
        val src = PcmFile(Library.original(song.id))
        val l = FloatArray(src.frames)
        src.read(0, src.frames, l, FloatArray(src.frames))
        val crossings = (1 until l.size).count { l[it - 1] < 0 && l[it] >= 0 }
        assertTrue("$crossings", abs(crossings - 440 * 3) <= 3)
        assertTrue(l.max() in 0.45f..0.52f)
        Library.dir(song.id).deleteRecursively()
        assertNull(Library.song(song.id))
    }
}
