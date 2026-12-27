package app.yourbeat.android

import android.net.Uri
import android.view.accessibility.AccessibilityNodeInfo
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

    /** Drags the page by a part of the screen's height and holds still at the end, so that it doesn't fling past things. */
    private fun drag(by: Double) {
        val x = phone.displayWidth / 50     // beside the cards, because a drag that starts on a fader moves the fader
        val to = android.graphics.Point(x, (phone.displayHeight * (0.55 + by / 2)).toInt())
        phone.swipe(arrayOf(android.graphics.Point(x, (phone.displayHeight * (0.55 - by / 2)).toInt()), to, to), 20)
        Thread.sleep(300)
    }

    /** Scrolls down and then back up until it's on screen, or the other way around if it's [above]. */
    private fun scrollTo(what: BySelector, above: Boolean = false) {
        val log = StringBuilder()
        for (by in if (above) List(14) { 0.4 } + List(16) { -0.4 } else List(14) { -0.4 } + List(16) { 0.4 }) {
            val t0 = System.nanoTime()
            if (phone.hasObject(what)) return
            val t1 = System.nanoTime()
            drag(by)
            val t2 = System.nanoTime()
            inst.runOnMainSync { }
            val seen = phone.findObjects(By.text(java.util.regex.Pattern.compile(".+"))).mapNotNull { runCatching { it.text?.take(14) }.getOrNull() }
            log.append("looked ${(t1 - t0) / 1_000_000} ms, dragged ${(t2 - t1) / 1_000_000} ms, main thread ${(System.nanoTime() - t2) / 1_000_000} ms, sees ${seen.take(4)}..${seen.takeLast(2)}\n")
        }
        log.lines().forEach { android.util.Log.i("YourBeatTest", it) }
        shell("dumpsys gfxinfo ${inst.targetContext.packageName}").lines().filter { Regex("rames|ercentile|Number").containsMatchIn(it) }.take(16).forEach { android.util.Log.i("YourBeatTest", it) }
        // without touch, the way a screen reader scrolls
        fun scrollable(n: AccessibilityNodeInfo?): AccessibilityNodeInfo? =
            if (n == null || n.isScrollable) n else (0 until n.childCount).firstNotNullOfOrNull { scrollable(n.getChild(it)) }
        for (i in 0 until 14) {
            if (phone.hasObject(what)) return
            val moved = scrollable(inst.uiAutomation.rootInActiveWindow)?.performAction(AccessibilityNodeInfo.ACTION_SCROLL_FORWARD)
            android.util.Log.i("YourBeatTest", "scrolled without touch: $moved")
            Thread.sleep(500)
        }
        await(what, 1)
    }

    private fun shell(command: String) = inst.uiAutomation.executeShellCommand(command).use { fd ->
        java.io.FileInputStream(fd.fileDescriptor).readBytes().decodeToString()
    }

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
            assertTrue(PcmCache.ready(song))
            val stems = List(6) { PcmFile(PcmCache.file(song.id, "stem$it")) }
            stems.forEach { assertEquals(song.frames, it.frames) }
            val stored = sizeOf(Library.dir(song.id))
            android.util.Log.i("YourBeatTest", "the ${song.seconds.toInt()} s song takes ${stored / 1000} KB")
            assertTrue("$stored", stored < 8_000_000)
            assertEquals("tempo of the test tune", 100.0, song.bpm!!, 0.5)
            val e = stems.map(::energy)
            android.util.Log.i("YourBeatTest", "stem energy " + Stem.entries.joinToString { "${it.label} ${e[it.ordinal].toInt()}" })
            assertTrue("drums and bass should lead: $e", e[Stem.DRUMS.ordinal] + e[Stem.BASS.ordinal] > e.sum() * 0.5)

            scrollTo(By.desc("Mute Drums"))
            tap(By.desc("Mute Drums"))
            assertEquals(0f, Library.song(song.id)!!.state.gains[Stem.DRUMS.ordinal])
            scrollTo(By.desc("Play"), above = true)
            tap(By.desc("Play"))
            // any position from 2 s on: the screen is only checked about once a second
            await(By.text(java.util.regex.Pattern.compile("0:(0[2-9]|[12]\\d)\\.\\d")))
            shot("4-mixer")
            // the lock-screen controls follow the player and drive it
            val media = inst.targetContext.getSystemService(android.app.NotificationManager::class.java)
            assertTrue("no playback notification", media.activeNotifications.any { it.id == 2 })
            phone.pressHome()
            Thread.sleep(1000)
            val before = NowPlaying.player!!.currentFrame
            Thread.sleep(1000)
            assertTrue("stopped in the background", NowPlaying.player!!.currentFrame > before + SAMPLE_RATE / 2)
            inst.runOnMainSync { NowPlaying.session!!.controller.transportControls.pause() }
            Thread.sleep(500)
            assertTrue("the lock screen's pause button did nothing", !NowPlaying.player!!.isPlaying)
            android.util.Log.i("YourBeatTest", "chords " + Library.song(song.id)!!.chords?.joinToString { it.name })

            // the written parts, from the separated stems
            inst.targetContext.run { startActivity(packageManager.getLaunchIntentForPackage(packageName)) }
            for ((k, part) in ScorePart.entries.withIndex()) {
                val name = part.stem.label
                scrollTo(By.desc("$name tab and sheet music"))
                val start = System.nanoTime()
                tap(By.desc("$name tab and sheet music"))
                await(By.text("Sheet music"), 180)
                android.util.Log.i("YourBeatTest", "$name written in ${(System.nanoTime() - start) / 1_000_000} ms")
                inst.runOnMainSync { NowPlaying.player!!.seek(5 * SAMPLE_RATE) }
                shot("${15 + k}-${name.lowercase()}")
                phone.pressBack()
            }
        }
    }

    /** Position, seek, loop and the end of the song, on the real audio output. */
    @Test fun playerFollowsTheSong() {
        val file = File(inst.targetContext.cacheDir, "p.pcm")
        PcmWriter(file).use { w -> for (i in 0 until 4 * SAMPLE_RATE) { val v = (0.2 * sin(i * 0.06)).toFloat(); w.put(v, v) } }
        lateinit var p: Player
        inst.runOnMainSync { p = Player(inst.targetContext, listOf(PcmFile(file))) }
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
            inst.runOnMainSync { p.setSpeedAndKey(1f, 0); p.setLoop(SAMPLE_RATE until SAMPLE_RATE * 3 / 2) }
            repeat(20) { Thread.sleep(100); assertTrue("in loop: ${secs()}", secs() in 0.99..1.51) }
            inst.runOnMainSync { p.setLoop(null); p.seek(3 * SAMPLE_RATE) }
            Thread.sleep(2500)
            inst.runOnMainSync { }
            assertTrue("stops at the end", !p.isPlaying)
            assertEquals(0.0, secs(), 0.01)
            // a one-second count-in before the song
            inst.runOnMainSync { p.seek(SAMPLE_RATE); p.play(CountIn(2, 120.0, 4)) }
            Thread.sleep(600)
            assertTrue("counting in", p.countingIn)
            assertEquals(1.0, secs(), 0.01)
            Thread.sleep(1200)
            assertTrue("the song follows the count-in: ${secs()}", !p.countingIn && secs() in 1.2..2.0)
            val heard = p.audibleFrame / 44100.0
            assertTrue("heard $heard, playing ${secs()}", heard in secs() - 0.8..secs() + 0.05)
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
        val src = PcmFile(PcmCache.file(song.id, "original"))
        val l = FloatArray(src.frames)
        src.read(0, src.frames, l, FloatArray(src.frames))
        val crossings = (1 until l.size).count { l[it - 1] < 0 && l[it] >= 0 }
        assertTrue("$crossings", abs(crossings - 440 * 3) <= 3)
        assertTrue(l.max() in 0.45f..0.52f)
        Library.dir(song.id).deleteRecursively()
        assertNull(Library.song(song.id))
    }

    /** Every storage quality has to give back the same audio, in the same place to the sample. */
    @Test fun storedAudioStaysLinedUp() {
        val n = 5 * SAMPLE_RATE + 777
        val rnd = java.util.Random(9)
        val x = FloatArray(n)
        for (hit in 0 until 40) {
            val at = rnd.nextInt(n - 6000)
            val f = 100 + rnd.nextInt(2000)
            for (i in 0 until 6000) x[at + i] += (0.2 * sin(2 * PI * f * i / SAMPLE_RATE) * Math.exp(-i / 1200.0)).toFloat()
        }
        val dir = PcmCache.dir("roundtrip")
        val pcm = File(dir, "a.pcm")
        PcmWriter(pcm).use { it.write(x, x, n) }
        for (q in Quality.entries) {
            val packed = File(dir, "a.yba")
            val back = File(dir, "b.pcm")
            AudioFile.encode(pcm, packed, q)
            AudioFile.decode(packed, back)
            val got = PcmFile(back)
            assertEquals(n, got.frames)
            val y = FloatArray(n)
            got.read(0, n, y, FloatArray(n))
            fun match(lag: Int): Double { var s = 0.0; for (i in 100 until n - 100) s += x[i] * y[i + lag]; return s }
            val best = (-60..60).maxBy(::match)
            android.util.Log.i("YourBeatTest", "$q: ${packed.length() / 1000} KB, off by $best samples")
            assertEquals("$q", 0, best)
            var error = 0.0
            var power = 0.0
            for (i in 0 until n) { error += (x[i] - y[i]) * (x[i] - y[i]); power += x[i] * x[i] }
            assertTrue("$q noise ${error / power}", error / power < if (q == Quality.LOSSLESS) 1e-6 else 0.03)
        }
        dir.deleteRecursively()
    }

    /** The lyrics model, from its download to synced lines, on a song whose vocals are a spoken sentence. Then the full-screen views. */
    @Test fun writesLyrics() {
        val id = "lyrics-test"
        val wav = java.net.URL("https://github.com/thaglen/yourbeat/releases/download/whisper-v1/whisper_test.wav").readBytes()
        val speech = ByteBuffer.wrap(wav, 44, wav.size - 44).slice().order(ByteOrder.LITTLE_ENDIAN).asShortBuffer()
        val lead = 4 * SAMPLE_RATE
        val frames = lead + (speech.remaining().toLong() * SAMPLE_RATE / 16_000).toInt() + 30 * SAMPLE_RATE      // long enough that it doesn't end during a slow test
        Library.dir(id).mkdirs()
        for (name in listOf("original") + List(6) { "stem$it" }) PcmWriter(PcmCache.dir(id).resolve("$name.pcm")).use { w ->
            for (i in 0 until frames) {
                val at = (i - lead).toLong() * 16_000 / SAMPLE_RATE
                val beat = i % (SAMPLE_RATE / 2)
                val v = when (name) {
                    "stem${Stem.VOCALS.ordinal}" -> if (i >= lead && at < speech.limit()) speech.get(at.toInt()) / 32768f else 0f
                    "stem${Stem.DRUMS.ordinal}" -> (0.5 * sin(beat * 0.03) * Math.exp(-beat / 2000.0)).toFloat()
                    else -> 0f
                }
                w.put(v, v)
            }
        }
        val chords = listOf("C", "Am", "F", "G").mapIndexed { k, c -> ChordEvent(k * 2 * SAMPLE_RATE, c) }
        inst.runOnMainSync {
            Library.save(Song(id, "Lyrics test", System.currentTimeMillis(), frames, List(400) { 0.5f }, separated = true, bpm = 120.0, chords = chords,
                tempoSource = TempoSource.YOU, markers = listOf(Marker(0, "Intro"))))
        }
        try {
            ActivityScenario.launch(MainActivity::class.java).use {
                tap(By.text("Lyrics test"))
                scrollTo(By.text("Write from vocals"))
                tap(By.text("Write from vocals"))
                await(By.text("Download the lyrics model?"))
                val start = System.nanoTime()
                val peak = PeakSampler()
                tap(By.text("Download and write"))
                await(By.textContains("Cancel"))
                await(By.text("Karaoke: full screen"), 600)
                peak.stop()
                val song = Library.song(id)!!
                android.util.Log.i("YourBeatTest", "lyrics in ${(System.nanoTime() - start) / 1_000_000_000} s, peak ${peak.mb} MB: ${song.lyrics} ${song.lyricTimes}")
                assertTrue(song.lyrics!!, song.lyrics!!.contains("glad to welcome", ignoreCase = true))
                assertEquals(4.0, song.lyricTimes!!.first() / SAMPLE_RATE.toDouble(), 1.0)
                shot("9-lyrics")
                tap(By.text("Edit"))
                await(By.text("Edit lyrics"))
                shot("10-edit-lyrics")
                tap(By.desc("Back"))
                tap(By.text("Karaoke: full screen"))
                inst.runOnMainSync { NowPlaying.player!!.seek(lead + 2 * SAMPLE_RATE) }
                shot("11-karaoke")
                tap(By.desc("Close karaoke"))
                scrollTo(By.text("Beat mode"), above = true)
                tap(By.text("Beat mode"))
                await(By.text("Drums hits ▾"))
                inst.runOnMainSync { NowPlaying.player!!.play() }
                Thread.sleep(2000)
                shot("12-beat")
                phone.pressBack()
                await(By.text("Karaoke"))
                // a take in game mode; the emulator's mic hears nothing, so only the clocks and the screens are tested
                inst.uiAutomation.grantRuntimePermission(inst.targetContext.packageName, android.Manifest.permission.RECORD_AUDIO)
                inst.runOnMainSync { Prefs.gameStem = Stem.DRUMS.name; NowPlaying.player!!.run { pause(); seek(SAMPLE_RATE) } }
                scrollTo(By.text("Start a take"))
                tap(By.text("Start a take"))
                Thread.sleep(6000)
                shot("13-take")
                tap(By.text("Stop and score"))
                await(By.text("Drums score"), 30)
                shot("14-result")
                val take = Library.song(id)!!.takes.single()
                android.util.Log.i("YourBeatTest", "take $take")
                assertEquals(Stem.DRUMS.label, take.stem)
                tap(By.text("Done"))
                await(By.text("Start a take"))
            }
        } finally { inst.runOnMainSync { Prefs.gameStem = Stem.GUITAR.name; Library.delete(id) } }
    }

    /** A recording from the mic, a stem pack out and back in, and the license pages. */
    @Test fun recordsAndTradesPacks() {
        val before = Library.songs.map { it.id }.toSet()
        fun added() = Library.songs.first { it.id !in before }
        inst.uiAutomation.grantRuntimePermission(inst.targetContext.packageName, android.Manifest.permission.RECORD_AUDIO)
        try {
            ActivityScenario.launch(MainActivity::class.java).use {
                tap(By.text("Add"))
                shot("18-add")
                tap(By.text("Listen and record"))
                tap(By.text("Start recording"))
                Thread.sleep(3000)
                shot("19-record")
                tap(By.text("Stop and save"))
                await(By.desc("Play"), 60)
            }
            val rec = added()
            assertTrue("${rec.seconds}", rec.seconds in 2.0..8.0)
            val file = File(inst.targetContext.cacheDir, "test.yourbeat")
            val mix = PcmCache.open(rec, listOf("original")).single()
            file.outputStream().buffered().use { StemPack.write(rec.copy(name = "Traded", bpm = 90.0), List(6) { mix }, it) }
            val back = Library.importPack(inst.targetContext, Uri.fromFile(file)) {}
            file.delete()
            inst.runOnMainSync { Library.save(back) }
            assertEquals("Traded", back.name)
            assertEquals(rec.frames, back.frames)
            assertTrue(back.separated && PcmCache.ready(back))
            ActivityScenario.launch(MainActivity::class.java).use {
                tap(By.text("Settings"))
                scrollTo(By.text(OpenSource.ONNX.label))
                shot("20-open-source")
                tap(By.text(OpenSource.ONNX.label))
                await(By.textContains("Copyright (c) Microsoft"))
            }
        } finally { inst.runOnMainSync { Library.songs.map { it.id }.filter { it !in before }.forEach(Library::delete) } }
    }

    /** The song list with a few made-up songs, the settings and the light theme. */
    @Test fun looksRight() {
        val ids = List(4) { "demo-$it" }
        inst.runOnMainSync {
            val names = listOf("Morning Drive" to "The Example Band", "Slow Burn" to "Sample Artist", "Garage Practice" to null, "Campfire Song" to "Demo Trio")
            names.forEachIndexed { k, (name, artist) ->
                Library.save(Song(ids[k], name, System.currentTimeMillis() - k * 3_600_000L, 200 * SAMPLE_RATE, List(400) { 0.5f }, separated = k % 2 == 0,
                    artist = artist, favorite = k == 0, folder = if (k == 3) "Setlist" else null, bpm = listOf(120.0, 84.0, 132.0, null)[k]))
            }
        }
        try {
            ActivityScenario.launch(MainActivity::class.java).use {
                await(By.text("Morning Drive"))
                shot("5-songs")
                tap(By.text("Settings"))
                await(By.text("Appearance"))
                shot("6-settings")
                tap(By.text("Light"))
                shot("7-light")
                tap(By.desc("Back"))
                await(By.text("Morning Drive"))
                shot("8-light-songs")
                tap(By.text("Scores"))
                await(By.textContains("No scores yet"))
                tap(By.desc("Back"))
            }
        } finally { inst.runOnMainSync { Prefs.theme = ThemeChoice.DARK.name; ids.forEach(Library::delete) } }
    }
}
