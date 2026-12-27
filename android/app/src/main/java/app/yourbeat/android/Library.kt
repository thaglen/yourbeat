package app.yourbeat.android

import android.content.Context
import android.media.MediaCodec
import android.media.MediaExtractor
import android.media.MediaFormat
import android.net.Uri
import android.provider.OpenableColumns
import androidx.compose.runtime.mutableStateListOf
import java.io.BufferedOutputStream
import java.io.Closeable
import java.io.File
import java.io.RandomAccessFile
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.nio.ShortBuffer
import java.nio.channels.FileChannel
import java.util.UUID
import kotlin.math.abs
import kotlin.math.max
import kotlin.math.min
import kotlin.math.roundToInt
import kotlinx.serialization.Serializable
import kotlinx.serialization.json.Json

@Serializable
data class MixState(
    val vol: List<Float> = List(6) { 1f },
    val mute: List<Boolean> = List(6) { false },
    val solo: List<Boolean> = List(6) { false },
    val tempo: Float = 1f,
    val semis: Int = 0,
    val loopA: Int? = null,
    val loopB: Int? = null,
    val loopOn: Boolean = false,
) {
    /** Level of each stem after mute and solo. */
    val gains: List<Float>
        get() = if (solo.any { it }) List(6) { if (solo[it]) vol[it] else 0f } else List(6) { if (mute[it]) 0f else vol[it] }
}

@Serializable
data class Song(
    val id: String,
    val name: String,
    val createdAt: Long,
    val frames: Int,
    val peaks: List<Float>,
    val separated: Boolean = false,
    val state: MixState = MixState(),
) {
    val seconds: Double get() = frames / SAMPLE_RATE.toDouble()
}

/** Songs on disk: one folder each, with song.json, original.pcm and stem0..5.pcm (16-bit stereo, 44.1 kHz). */
object Library {
    val songs = mutableStateListOf<Song>()
    private lateinit var root: File
    private val json = Json { ignoreUnknownKeys = true }

    fun open(context: Context) {
        root = File(context.filesDir, "songs").apply { mkdirs() }
        songs.clear()
        songs += root.listFiles().orEmpty().mapNotNull { d ->
            runCatching { json.decodeFromString<Song>(File(d, "song.json").readText()) }.getOrNull()
        }.sortedByDescending { it.createdAt }
    }

    fun dir(id: String) = File(root, id)
    fun original(id: String) = File(dir(id), "original.pcm")
    fun stem(id: String, i: Int) = File(dir(id), "stem$i.pcm")
    fun song(id: String) = songs.firstOrNull { it.id == id }

    /** Main thread only. */
    fun save(song: Song) {
        val tmp = File(dir(song.id), "song.json.tmp")
        tmp.writeText(json.encodeToString(Song.serializer(), song))
        tmp.renameTo(File(dir(song.id), "song.json"))
        val i = songs.indexOfFirst { it.id == song.id }
        if (i >= 0) songs[i] = song else songs.add(0, song)
    }

    fun edit(id: String, change: (Song) -> Song) { song(id)?.let { save(change(it)) } }

    fun delete(id: String) {
        dir(id).deleteRecursively()
        songs.removeAll { it.id == id }
    }

    /** Decodes a music file into a new song. Runs on a background thread. The caller saves the result. */
    fun import(context: Context, uri: Uri, onProgress: (Float) -> Unit): Song {
        val name = context.contentResolver.query(uri, arrayOf(OpenableColumns.DISPLAY_NAME), null, null, null)
            ?.use { if (it.moveToFirst()) it.getString(0) else null } ?: "Song"
        return create(name.substringBeforeLast('.').ifBlank { "Song" }) { out -> decode(context, uri, out, onProgress) }
    }

    fun testTune(): Song = create("Test tune") { out ->
        val (l, r) = TestTune.render()
        out.write(l, r, l.size)
    }

    private fun create(name: String, fill: (PcmWriter) -> Unit): Song {
        val id = UUID.randomUUID().toString()
        dir(id).mkdirs()
        try {
            PcmWriter(original(id)).use(fill)
            val src = PcmFile(original(id))
            require(src.frames > SAMPLE_RATE / 2) { "that file has no usable audio in it" }
            return Song(id, name, System.currentTimeMillis(), src.frames, peaks(src))
        } catch (e: Throwable) {
            dir(id).deleteRecursively()
            throw e
        }
    }

    private fun peaks(src: PcmFile, count: Int = 400): List<Float> {
        val step = max(1, src.frames / count)
        val l = FloatArray(step)
        val r = FloatArray(step)
        return List(min(count, src.frames / step)) { k ->
            src.read(k * step, step, l, r)
            var p = 0f
            for (i in 0 until step) p = max(p, max(abs(l[i]), abs(r[i])))
            (p * 1000).roundToInt() / 1000f
        }
    }

    private fun decode(context: Context, uri: Uri, out: PcmWriter, onProgress: (Float) -> Unit) {
        val ex = MediaExtractor()
        var codec: MediaCodec? = null
        try {
            ex.setDataSource(context, uri, null)
            val track = (0 until ex.trackCount).firstOrNull {
                ex.getTrackFormat(it).getString(MediaFormat.KEY_MIME).orEmpty().startsWith("audio/")
            } ?: error("that file has no audio in it")
            ex.selectTrack(track)
            val format = ex.getTrackFormat(track)
            val duration = if (format.containsKey(MediaFormat.KEY_DURATION)) format.getLong(MediaFormat.KEY_DURATION) else 0L
            val c = MediaCodec.createDecoderByType(format.getString(MediaFormat.KEY_MIME)!!).also { codec = it }
            c.configure(format, null, null, 0)
            c.start()
            var rate = format.getInteger(MediaFormat.KEY_SAMPLE_RATE)
            var channels = format.getInteger(MediaFormat.KEY_CHANNEL_COUNT)
            var float = false
            var resampler: Resampler? = null
            val info = MediaCodec.BufferInfo()
            var inputDone = false
            while (true) {
                if (!inputDone) {
                    val i = c.dequeueInputBuffer(5_000)
                    if (i >= 0) {
                        val n = ex.readSampleData(c.getInputBuffer(i)!!, 0)
                        if (n < 0) {
                            c.queueInputBuffer(i, 0, 0, 0, MediaCodec.BUFFER_FLAG_END_OF_STREAM)
                            inputDone = true
                        } else {
                            c.queueInputBuffer(i, 0, n, ex.sampleTime, 0)
                            if (duration > 0) onProgress((ex.sampleTime / duration.toFloat()).coerceIn(0f, 1f))
                            ex.advance()
                        }
                    }
                }
                val o = c.dequeueOutputBuffer(info, 5_000)
                if (o == MediaCodec.INFO_OUTPUT_FORMAT_CHANGED) {
                    val f = c.outputFormat
                    rate = f.getInteger(MediaFormat.KEY_SAMPLE_RATE)
                    channels = f.getInteger(MediaFormat.KEY_CHANNEL_COUNT)
                    float = f.containsKey(MediaFormat.KEY_PCM_ENCODING) &&
                        f.getInteger(MediaFormat.KEY_PCM_ENCODING) == android.media.AudioFormat.ENCODING_PCM_FLOAT
                    if (resampler == null) resampler = Resampler(rate, SAMPLE_RATE, out::put)
                } else if (o >= 0) {
                    val rs = resampler ?: Resampler(rate, SAMPLE_RATE, out::put).also { resampler = it }
                    val buf = c.getOutputBuffer(o)!!
                    buf.position(info.offset).limit(info.offset + info.size)
                    feed(buf.slice().order(ByteOrder.nativeOrder()), channels, float, rs)
                    c.releaseOutputBuffer(o, false)
                    if (info.flags and MediaCodec.BUFFER_FLAG_END_OF_STREAM != 0) break
                }
            }
            resampler?.finish()
        } finally {
            codec?.release()
            ex.release()
        }
    }

    private fun feed(b: ByteBuffer, channels: Int, float: Boolean, to: Resampler) {
        val second = if (channels > 1) 1 else 0
        if (float) {
            val x = b.asFloatBuffer()
            for (i in 0 until x.remaining() / channels) to.feed(x[i * channels], x[i * channels + second])
        } else {
            val x = b.asShortBuffer()
            for (i in 0 until x.remaining() / channels) to.feed(x[i * channels] / 32768f, x[i * channels + second] / 32768f)
        }
    }
}

/** Writes 16-bit stereo audio. */
class PcmWriter(file: File) : Closeable {
    private val out = BufferedOutputStream(file.outputStream(), 1 shl 17)

    fun put(l: Float, r: Float) { sample(l); sample(r) }

    fun write(l: FloatArray, r: FloatArray, n: Int) { for (i in 0 until n) put(l[i], r[i]) }

    private fun sample(v: Float) {
        val s = (v * 32767f).roundToInt().coerceIn(-32768, 32767)
        out.write(s)
        out.write(s shr 8)
    }

    override fun close() = out.close()
}

/** Reads 16-bit stereo audio through a memory-mapped file, so songs don't have to fit in the app's heap. */
class PcmFile(file: File) : PcmSource {
    private val data: ShortBuffer = RandomAccessFile(file, "r").use {
        it.channel.map(FileChannel.MapMode.READ_ONLY, 0, it.length()).order(ByteOrder.LITTLE_ENDIAN).asShortBuffer()
    }
    override val frames = data.capacity() / 2

    override fun read(from: Int, count: Int, left: FloatArray, right: FloatArray) {
        val block = ShortArray(min(count, 8192) * 2)
        val view = data.duplicate()     // its own position, so several threads can read
        view.position(2 * from)
        var at = 0
        while (at < count) {
            val n = min(count - at, block.size / 2)
            view.get(block, 0, 2 * n)
            for (i in 0 until n) {
                left[at + i] = block[2 * i] / 32768f
                right[at + i] = block[2 * i + 1] / 32768f
            }
            at += n
        }
    }

    /** Adds this audio to an interleaved stereo mix, moving smoothly from one level to another. */
    fun mixInto(mix: FloatArray, from: Int, count: Int, gainFrom: Float, gainTo: Float) {
        if (gainFrom == 0f && gainTo == 0f) return
        val n = min(count, frames - from)
        val step = (gainTo - gainFrom) / count
        var g = gainFrom / 32768f
        for (i in 0 until n) {
            mix[2 * i] += data[2 * (from + i)] * g
            mix[2 * i + 1] += data[2 * (from + i) + 1] * g
            g += step / 32768f
        }
    }
}
