package app.yourbeat.android

import java.io.DataInputStream
import java.io.EOFException
import java.io.File
import java.io.InputStream
import java.io.OutputStream
import java.nio.ByteBuffer
import java.nio.ByteOrder
import kotlin.math.min
import kotlin.math.roundToInt
import kotlinx.serialization.SerializationException
import kotlinx.serialization.Serializable
import kotlinx.serialization.json.Json

/**
 * `.yourbeat` stem packs, shared with YourBeat for iPhone and the web: "YBEAT1\0\0", the header's length (32 bits, little
 * endian), a JSON header, a byte of padding if that ends on an odd position, then the 6 stems in [Stem] order, each
 * `length` frames of 16-bit stereo.
 */
object StemPack {
    @Serializable
    data class Header(val name: String, val length: Long, val v: Int = 1, val sr: Double? = null, val bpm: Double? = null,
        val beatOffset: Long? = null, val beatsPerBar: Int? = null, val peaks: List<Float>? = null)

    class BadPack(why: String) : Exception("That isn't a YourBeat stem pack that can be used: $why.")

    private val json = Json { ignoreUnknownKeys = true; encodeDefaults = true; explicitNulls = false }
    private val magic = "YBEAT1\u0000\u0000".toByteArray()
    private const val CHUNK = 65_536
    private const val LONGEST = 3L * 3600 * SAMPLE_RATE

    fun fileName(song: Song) = song.name.replace(Regex("[\\\\/:*?\"<>|\\p{Cntrl}]"), "_") + ".yourbeat"

    fun write(song: Song, stems: List<PcmSource>, out: OutputStream, onProgress: (Float) -> Unit = {}) {
        val head = json.encodeToString(Header.serializer(), Header(song.name, song.frames.toLong(), 1, SAMPLE_RATE.toDouble(), song.bpm,
            song.beatOffset.toLong(), song.beatsPerBar, song.peaks)).toByteArray()
        out.write(magic)
        out.write(ByteBuffer.allocate(4).order(ByteOrder.LITTLE_ENDIAN).putInt(head.size).array())
        out.write(head)
        if (head.size % 2 == 1) out.write(0)
        val l = FloatArray(CHUNK)
        val r = FloatArray(CHUNK)
        val bytes = ByteBuffer.allocate(CHUNK * 4).order(ByteOrder.LITTLE_ENDIAN)
        stems.forEachIndexed { k, stem ->
            for (at in 0 until song.frames step CHUNK) {
                val n = min(CHUNK, song.frames - at)
                stem.read(at, n, l, r)
                bytes.clear()
                for (i in 0 until n) { bytes.putShort(short(l[i])); bytes.putShort(short(r[i])) }
                out.write(bytes.array(), 0, n * 4)
                onProgress((k + (at + n) / song.frames.toFloat()) / 6)
            }
        }
    }

    private fun short(v: Float) = (v * 32768f).roundToInt().coerceIn(-32768, 32767).toShort()

    /** Reads a pack into the uncompressed files that [file] names: stem0 to stem5, and the original as their sum. */
    fun read(input: InputStream, file: (String) -> File, onProgress: (Float) -> Unit = {}): Header {
        val src = DataInputStream(input)
        try {
            val start = ByteArray(12).also(src::readFully)
            if (String(start, 0, 6, Charsets.US_ASCII) != "YBEAT1") throw BadPack("it's a different type of file")
            val size = ByteBuffer.wrap(start, 8, 4).order(ByteOrder.LITTLE_ENDIAN).getInt()
            if (size !in 2..10_000_000) throw BadPack("its header is damaged")
            val h = json.decodeFromString(Header.serializer(), String(ByteArray(size).also(src::readFully)))
            if (h.length !in SAMPLE_RATE / 2..LONGEST) throw BadPack("its length is wrong")
            if (h.sr != null && h.sr.roundToInt() != SAMPLE_RATE) throw BadPack("it has an unusual sample rate")
            if (size % 2 == 1) src.readFully(ByteArray(1))
            val total = h.length * 4
            val block = ByteArray(CHUNK * 4)
            val stems = List(6) { file("stem$it") }
            stems.forEachIndexed { k, f ->
                f.outputStream().use { out ->
                    var at = 0L
                    while (at < total) {
                        val n = min(block.size.toLong(), total - at).toInt()
                        src.readFully(block, 0, n)
                        out.write(block, 0, n)
                        at += n
                        onProgress((k + at / total.toFloat()) / 6)
                    }
                }
            }
            mix(stems.map(::PcmFile), file("original"))
            return h
        } catch (e: EOFException) {
            throw BadPack("the file is cut short")
        } catch (e: SerializationException) {
            throw BadPack("its header is damaged")
        }
    }

    private fun mix(stems: List<PcmFile>, to: File) = PcmWriter(to).use { out ->
        val sum = FloatArray(CHUNK * 2)
        val frames = stems[0].frames
        for (at in 0 until frames step CHUNK) {
            val n = min(CHUNK, frames - at)
            sum.fill(0f)
            for (s in stems) s.mixInto(sum, at, n, 1f, 1f)
            for (i in 0 until n) out.put(sum[2 * i], sum[2 * i + 1])
        }
    }
}
