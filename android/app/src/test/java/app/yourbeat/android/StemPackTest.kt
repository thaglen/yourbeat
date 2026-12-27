package app.yourbeat.android

import java.io.ByteArrayInputStream
import java.io.ByteArrayOutputStream
import java.io.File
import java.nio.file.Files
import kotlin.random.Random
import org.junit.After
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertThrows
import org.junit.Assert.assertTrue
import org.junit.Test

class StemPackTest {
    private val dir = Files.createTempDirectory("pack").toFile()
    private val frames = 70_001
    @After fun clean() { dir.deleteRecursively() }

    private fun pack(name: String): ByteArray {
        val random = Random(1)
        val stems = List(6) { k -> File(dir, "in$k").also { f -> PcmWriter(f).use { w -> repeat(frames) { w.put(random.nextFloat() - 0.5f, random.nextFloat() - 0.5f) } } } }
        val out = ByteArrayOutputStream()
        StemPack.write(Song("x", name, 0, frames, listOf(0.5f), separated = true, bpm = 93.5, beatOffset = 1234, beatsPerBar = 3), stems.map(::PcmFile), out)
        return out.toByteArray()
    }
    private fun read(b: ByteArray) = StemPack.read(ByteArrayInputStream(b), { File(dir, it) })

    /** Names of odd and even length, so that the padding byte is tested too. */
    @Test fun packsComeBackTheSame() {
        for (name in listOf("Song", "Songs", "Été 🎸")) {
            val b = pack(name)
            assertEquals(0, (b.size - frames * 24) % 2)
            val h = read(b)
            assertEquals(StemPack.Header(name, frames.toLong(), 1, 44100.0, 93.5, 1234, 3, listOf(0.5f)), h)
            for (k in 0 until 6) assertArrayEquals(File(dir, "in$k").readBytes(), File(dir, "stem$k").readBytes())
            assertEquals(frames, PcmFile(File(dir, "original")).frames)
        }
    }

    @Test fun badFilesAreRefused() {
        val good = pack("Song")
        fun why(b: ByteArray) = assertThrows(StemPack.BadPack::class.java) { read(b) }.message!!
        assertTrue(why("ID3 this is an mp3 file".toByteArray()).contains("different type"))
        assertTrue(why(good.copyOf(good.size - 2)).contains("cut short"))
        assertTrue(why(good.copyOf(5)).contains("cut short"))
        assertTrue(why(good.clone().also { it[11] = 0x7f }).contains("damaged"))
        assertTrue(why(good.clone().also { it[12] = 'x'.code.toByte() }).contains("damaged"))
    }

    @Test fun fileNamesAreSafe() = assertEquals("AC_DC_ live_.yourbeat", StemPack.fileName(Song("x", "AC/DC: live?", 0, 1, emptyList())))
}
