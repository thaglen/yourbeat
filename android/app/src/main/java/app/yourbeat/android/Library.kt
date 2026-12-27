package app.yourbeat.android

import android.content.Context
import android.media.MediaCodec
import android.media.MediaExtractor
import android.media.MediaFormat
import android.media.MediaMetadataRetriever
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
import kotlinx.serialization.json.Json

/** Songs on disk: one folder each, with song.json and the compressed audio (original.yba, stem0..5.yba). */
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
    fun song(id: String) = songs.firstOrNull { it.id == id }

    /** Folder names in use. */
    val folders get() = songs.mapNotNull { it.folder }.distinct().sortedWith(LibrarySort.natural)

    /** Main thread only. */
    fun save(song: Song) {
        dir(song.id).mkdirs()
        val tmp = File(dir(song.id), "song.json.tmp")
        tmp.writeText(json.encodeToString(Song.serializer(), song))
        tmp.renameTo(File(dir(song.id), "song.json"))
        val i = songs.indexOfFirst { it.id == song.id }
        if (i >= 0) songs[i] = song else songs.add(0, song)
    }

    fun edit(id: String, change: (Song) -> Song) { song(id)?.let { save(change(it)) } }

    fun delete(id: String) {
        dir(id).deleteRecursively()
        PcmCache.forget(id)
        songs.removeAll { it.id == id }
    }

    /** Removes the stems but keeps the song and everything you added to it. */
    fun removeStems(id: String) {
        dir(id).listFiles().orEmpty().filter { it.name.startsWith("stem") }.forEach { it.delete() }
        PcmCache.forget(id)
        edit(id) { it.copy(separated = false) }
    }

    /** Songs from version 0.1 are stored uncompressed. */
    fun isRaw(id: String) = dir(id).listFiles().orEmpty().any { it.extension == "pcm" }

    fun compress(id: String) {
        val names = dir(id).listFiles().orEmpty().filter { it.extension == "pcm" }.map { it.nameWithoutExtension }
        PcmCache.store(id, names)
        for (n in names) File(dir(id), "$n.pcm").renameTo(File(PcmCache.dir(id), "$n.pcm"))
    }

    /** Decodes a music file into a new song. Runs on a background thread. The caller saves the result. */
    fun import(context: Context, uri: Uri, onProgress: (Float) -> Unit): Song {
        val file = context.contentResolver.query(uri, arrayOf(OpenableColumns.DISPLAY_NAME), null, null, null)
            ?.use { if (it.moveToFirst()) it.getString(0) else null }?.substringBeforeLast('.')
        fun tag(key: Int) = runCatching {
            val m = MediaMetadataRetriever()
            try { m.setDataSource(context, uri); m.extractMetadata(key)?.trim()?.ifEmpty { null } } finally { m.release() }
        }.getOrNull()
        val name = tag(MediaMetadataRetriever.METADATA_KEY_TITLE) ?: file?.ifBlank { null } ?: "Song"
        return create(name, tag(MediaMetadataRetriever.METADATA_KEY_ARTIST)) { out -> decode(context, uri, out, onProgress) }
    }

    fun testTune(): Song = create("Test tune", null) { out ->
        val (l, r) = TestTune.render()
        out.write(l, r, l.size)
    }

    fun create(name: String, artist: String?, fill: (PcmWriter) -> Unit): Song {
        val id = UUID.randomUUID().toString()
        dir(id).mkdirs()
        try {
            val pcm = File(PcmCache.dir(id), "original.pcm")
            PcmWriter(pcm).use(fill)
            val src = PcmFile(pcm)
            require(src.frames > SAMPLE_RATE / 2) { "that file has no usable audio in it" }
            PcmCache.store(id, listOf("original"))
            val tempo = BeatTracker.estimate(src)
            return Song(id, name, System.currentTimeMillis(), src.frames, peaks(src), artist = artist,
                bpm = tempo?.bpm, beatOffset = tempo?.offset ?: 0, tempoSource = tempo?.let { TempoSource.MIX })
        } catch (e: Throwable) {
            dir(id).deleteRecursively()
            PcmCache.forget(id)
            throw e
        }
    }

    /** Adds a stem pack as a new song that is already split. Runs on a background thread. The caller saves the result. */
    fun importPack(context: Context, uri: Uri, onProgress: (Float) -> Unit): Song {
        val id = UUID.randomUUID().toString()
        dir(id).mkdirs()
        try {
            val h = (context.contentResolver.openInputStream(uri) ?: error("the file couldn't be opened")).buffered().use { s ->
                StemPack.read(s, { File(PcmCache.dir(id), "$it.pcm") }) { onProgress(it * 0.6f) }
            }
            PcmCache.store(id, listOf("original") + List(6) { "stem$it" }, { onProgress(0.6f + 0.4f * it / 7) })
            val bpm = h.bpm?.takeIf { it in 20.0..400.0 }
            return Song(id, h.name.trim().ifEmpty { "Stem pack" }, System.currentTimeMillis(), h.length.toInt(), peaks(PcmFile(File(PcmCache.dir(id), "original.pcm"))),
                separated = true, bpm = bpm, beatOffset = (h.beatOffset ?: 0).coerceIn(0, h.length).toInt(), beatsPerBar = (h.beatsPerBar ?: 4).coerceIn(1, 12),
                tempoSource = bpm?.let { TempoSource.YOU })
        } catch (e: Throwable) {
            dir(id).deleteRecursively()
            PcmCache.forget(id)
            throw e
        }
    }

    fun peaks(src: PcmSource, count: Int = 400): List<Float> {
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
