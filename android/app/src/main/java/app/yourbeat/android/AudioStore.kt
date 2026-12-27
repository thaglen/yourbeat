package app.yourbeat.android

import android.media.MediaCodec
import android.media.MediaCodecInfo
import android.media.MediaCodecList
import android.media.MediaFormat
import java.io.BufferedInputStream
import java.io.BufferedOutputStream
import java.io.DataInputStream
import java.io.DataOutputStream
import java.io.File
import java.io.IOException
import java.io.OutputStream
import java.nio.ByteBuffer
import java.util.concurrent.Callable
import java.util.concurrent.Executors
import kotlin.math.min
import kotlin.math.sqrt

/** How songs are stored. AAC sounds the same for practice and takes about a seventh of the space. */
enum class Quality(val label: String, val mime: String, val bitRate: Int, val mbPerMinute: Double) {
    STANDARD("Standard (AAC 192 kbps)", MediaFormat.MIMETYPE_AUDIO_AAC, 192_000, 10.5),
    HIGH("High (AAC 256 kbps)", MediaFormat.MIMETYPE_AUDIO_AAC, 256_000, 13.5),
    LOSSLESS("Lossless (FLAC)", MediaFormat.MIMETYPE_AUDIO_FLAC, 0, 45.0);

    companion object { val current get() = entries.firstOrNull { it.name == Prefs.quality } ?: STANDARD }
}

/**
 * Compressed audio on disk: a small header, then the encoder's packets. Unlike an .m4a file it records exactly how many
 * samples of delay the phone's encoder adds, so all stems, the lyrics and the beat stay lined up to the sample.
 */
object AudioFile {
    private const val MAGIC = "YBA1"
    private const val TIMEOUT = 10_000L

    /** Compresses 16-bit stereo audio. [dest] appears only once it's complete. */
    fun encode(pcm: File, dest: File, q: Quality, cancelled: () -> Boolean = { false }) {
        val delay = delay(q)
        val tmp = File(dest.path + ".tmp")
        try {
            tmp.outputStream().use { encode(pcm, it, q, delay, cancelled) }
            if (cancelled()) return
            if (!tmp.renameTo(dest)) throw IOException("couldn't save the audio")
        } finally { tmp.delete() }
    }

    private fun encode(pcm: File, dest: OutputStream, q: Quality, delay: Int, cancelled: () -> Boolean) {
        val out = DataOutputStream(BufferedOutputStream(dest, 1 shl 16))
        val frames = (pcm.length() / 4).toInt()
        // the encoder needs a little extra at the end to push out the last samples
        val fed = frames + if (delay > 0) delay + 2048 else 0
        val format = MediaFormat.createAudioFormat(q.mime, SAMPLE_RATE, 2).apply {
            if (q.bitRate > 0) {
                setInteger(MediaFormat.KEY_BIT_RATE, q.bitRate)
                setInteger(MediaFormat.KEY_AAC_PROFILE, MediaCodecInfo.CodecProfileLevel.AACObjectLC)
            } else setInteger(MediaFormat.KEY_FLAC_COMPRESSION_LEVEL, 5)
            setInteger(MediaFormat.KEY_MAX_INPUT_SIZE, 16_384)
        }
        var config: ByteArray? = null
        var started = false
        BufferedInputStream(pcm.inputStream(), 1 shl 16).use { src ->
            run(format, encoder = true,
                feed = { b, at ->
                    if (cancelled()) return@run -1
                    val n = min(b.capacity() / 4, fed - at)
                    if (n <= 0) return@run -1
                    val block = ByteArray(n * 4)      // stays silent past the end of the song
                    var got = 0
                    while (got < block.size) { val k = src.read(block, got, block.size - got); if (k < 0) break; got += k }
                    b.put(block)
                    n
                },
                bytesPerUnit = 4,
                onFormat = { it.getByteBuffer("csd-0")?.let { b -> config = ByteArray(b.remaining()).also(b.duplicate()::get) } },
                drain = { b, isConfig ->
                    val bytes = ByteArray(b.remaining()).also(b::get)
                    if (isConfig) { if (config == null) config = bytes; return@run }
                    if (!started) {
                        started = true
                        out.writeBytes(MAGIC)
                        out.writeUTF(q.mime)
                        out.writeInt(frames)
                        out.writeInt(delay)
                        out.writeInt(config?.size ?: 0)
                        config?.let(out::write)
                    }
                    out.writeInt(bytes.size)
                    out.write(bytes)
                })
        }
        out.flush()
        if (!started && !cancelled()) throw IOException("the phone's audio encoder gave no output")
    }

    fun frames(src: File): Int = DataInputStream(src.inputStream()).use { header(it).frames }

    private class Header(val mime: String, val frames: Int, val delay: Int, val config: ByteArray)

    private fun header(s: DataInputStream): Header {
        val magic = ByteArray(4).also(s::readFully)
        if (String(magic, Charsets.US_ASCII) != MAGIC) throw IOException("this isn't a YourBeat audio file")
        return Header(s.readUTF(), s.readInt(), s.readInt(), ByteArray(s.readInt()).also(s::readFully))
    }

    /** Restores the 16-bit stereo audio, exactly as many frames as went in. */
    fun decode(src: File, dest: File, cancelled: () -> Boolean = { false }) {
        val tmp = File(dest.path + ".tmp")
        try {
            tmp.outputStream().use { decode(src, it, cancelled) }
            if (cancelled()) return
            if (!tmp.renameTo(dest)) throw IOException("couldn't open the audio")
        } finally { tmp.delete() }
    }

    private fun decode(src: File, dest: OutputStream, cancelled: () -> Boolean) {
        val out = BufferedOutputStream(dest, 1 shl 17)
        DataInputStream(BufferedInputStream(src.inputStream(), 1 shl 16)).use { s ->
            val h = header(s)
            val format = MediaFormat.createAudioFormat(h.mime, SAMPLE_RATE, 2)
            if (h.config.isNotEmpty()) format.setByteBuffer("csd-0", ByteBuffer.wrap(h.config))
            format.setInteger(MediaFormat.KEY_MAX_INPUT_SIZE, 65_536)
            var skip = h.delay.toLong() * 4
            var left = h.frames.toLong() * 4
            run(format, encoder = false,
                feed = { b, _ ->
                    if (cancelled() || left <= 0) return@run -1
                    val n = runCatching { s.readInt() }.getOrDefault(-1)
                    if (n < 0) return@run -1
                    val packet = ByteArray(n).also(s::readFully)
                    b.put(packet)
                    n
                },
                bytesPerUnit = 1,
                onFormat = {},
                drain = { b, _ ->
                    val drop = min(skip, b.remaining().toLong()).toInt()
                    skip -= drop
                    b.position(b.position() + drop)
                    val n = min(left, b.remaining().toLong()).toInt()
                    val bytes = ByteArray(n).also(b::get)
                    out.write(bytes)
                    left -= n
                })
            val quiet = ByteArray(8192)
            while (left > 0 && !cancelled()) { val n = min(left, quiet.size.toLong()).toInt(); out.write(quiet, 0, n); left -= n }
        }
        out.flush()
    }

    /** Runs a codec to the end. [feed] fills an input buffer and returns how many units it added, or -1 when done. */
    private fun run(format: MediaFormat, encoder: Boolean, feed: (ByteBuffer, Int) -> Int, bytesPerUnit: Int,
                    onFormat: (MediaFormat) -> Unit, drain: (ByteBuffer, Boolean) -> Unit) {
        val mime = format.getString(MediaFormat.KEY_MIME)!!
        val codec = if (encoder) MediaCodec.createEncoderByType(mime) else MediaCodec.createDecoderByType(mime)
        try {
            codec.configure(format, null, null, if (encoder) MediaCodec.CONFIGURE_FLAG_ENCODE else 0)
            codec.start()
            val info = MediaCodec.BufferInfo()
            var units = 0
            var done = false
            while (true) {
                while (!done) {
                    val i = codec.dequeueInputBuffer(0)
                    if (i < 0) break
                    val b = codec.getInputBuffer(i)!!.apply { clear() }
                    val n = feed(b, units)
                    if (n < 0) {
                        codec.queueInputBuffer(i, 0, 0, 0, MediaCodec.BUFFER_FLAG_END_OF_STREAM)
                        done = true
                    } else {
                        codec.queueInputBuffer(i, 0, n * bytesPerUnit, if (encoder) units * 1_000_000L / SAMPLE_RATE else 0, 0)
                        units += n
                    }
                }
                val o = codec.dequeueOutputBuffer(info, TIMEOUT)
                if (o == MediaCodec.INFO_OUTPUT_FORMAT_CHANGED) onFormat(codec.outputFormat)
                else if (o >= 0) {
                    if (info.size > 0) {
                        val b = codec.getOutputBuffer(o)!!
                        b.position(info.offset).limit(info.offset + info.size)
                        drain(b, info.flags and MediaCodec.BUFFER_FLAG_CODEC_CONFIG != 0)
                    }
                    codec.releaseOutputBuffer(o, false)
                    if (info.flags and MediaCodec.BUFFER_FLAG_END_OF_STREAM != 0) return
                }
            }
        } finally { codec.release() }
    }

    private val delays = HashMap<Quality, Int>()

    /** Samples of delay that this phone's encoder and decoder add together, measured once by sending a burst of noise through. */
    private fun delay(q: Quality): Int = synchronized(delays) {
        delays.getOrPut(q) {
            val at = 8000
            val rnd = java.util.Random(3)
            val burst = FloatArray(6000) { (rnd.nextGaussian() * 0.15).toFloat() }
            // soften the noise, because encoders drop the highest frequencies
            for (i in 1 until burst.size) burst[i] = burst[i - 1] * 0.8f + burst[i] * 0.5f
            val pcm = File.createTempFile("delay", ".pcm", PcmCache.root)
            val packed = File(pcm.path + ".yba")
            val back = File(pcm.path + ".out")
            try {
                PcmWriter(pcm).use { w -> for (i in 0 until SAMPLE_RATE) { val v = burst.getOrElse(i - at) { 0f }; w.put(v, v) } }
                packed.outputStream().use { encode(pcm, it, q, 0) { false } }
                decode(packed, back)
                val got = PcmFile(back)
                val l = FloatArray(got.frames)
                got.read(0, got.frames, l, FloatArray(got.frames))
                var best = 0.0
                var lag = 0
                for (d in 0..9000) {
                    var c = 0.0
                    for (i in burst.indices step 2) c += burst[i] * l[at + d + i]
                    if (c > best) { best = c; lag = d }
                }
                var a = 0.0
                var b = 0.0
                for (i in burst.indices step 2) { a += burst[i] * burst[i]; b += l[at + lag + i] * l[at + lag + i] }
                val match = best / sqrt(a * b + 1e-12)
                android.util.Log.i("YourBeat", "$q delay is $lag samples, match %.3f".format(match))
                if (match < 0.9) throw IOException("this phone's audio encoder doesn't work as expected")
                lag
            } finally { pcm.delete(); packed.delete(); back.delete() }
        }
    }

    fun canStoreLossless() = MediaCodecList(MediaCodecList.REGULAR_CODECS).codecInfos.any { it.isEncoder && MediaFormat.MIMETYPE_AUDIO_FLAC in it.supportedTypes }
}

/**
 * Uncompressed copies of the songs opened most recently. The player and the analysis read these, so a song opens at
 * once if it was used lately and in a few seconds otherwise. Android may clear them at any time.
 */
object PcmCache {
    lateinit var root: File
    private val pool = Executors.newFixedThreadPool(4) { r -> Thread(r, "decode").apply { isDaemon = true } }
    private const val LIMIT = 1_500_000_000L

    fun dir(id: String) = File(root, id).apply { mkdirs() }

    /** Where the uncompressed audio is, or will be after [prepare]. Songs from version 0.1 kept it next to the song. */
    fun file(id: String, name: String): File = File(Library.dir(id), "$name.pcm").takeIf { it.exists() } ?: File(dir(id), "$name.pcm")

    fun ready(song: Song, names: List<String> = names(song)) = names.all { file(song.id, it).length() == song.frames * 4L }

    fun names(song: Song) = if (song.separated) List(6) { "stem$it" } else listOf("original")

    /** Makes the uncompressed files that are missing. Blocks, so call it on a background thread. */
    fun prepare(song: Song, names: List<String> = names(song)) {
        val d = dir(song.id)
        d.setLastModified(System.currentTimeMillis())
        synchronized(lock(song.id)) {
            val missing = names.filter { file(song.id, it).length() != song.frames * 4L }
            if (missing.isNotEmpty()) {
                trim(song.id, missing.size * song.frames * 4L)
                pool.invokeAll(missing.map { n -> Callable { AudioFile.decode(File(Library.dir(song.id), "$n.yba"), File(d, "$n.pcm")) } })
                    .forEach { f -> try { f.get() } catch (e: java.util.concurrent.ExecutionException) { throw e.cause ?: e } }
            }
        }
    }

    fun open(song: Song, names: List<String> = names(song)): List<PcmFile> { prepare(song, names); return names.map { PcmFile(file(song.id, it)) } }

    /** Compresses files from the cache into the song's folder. */
    fun store(id: String, names: List<String>, onDone: (Int) -> Unit = {}, cancelled: () -> Boolean = { false }) {
        val q = Quality.current
        val done = java.util.concurrent.atomic.AtomicInteger()
        pool.invokeAll(names.map { n -> Callable {
            AudioFile.encode(file(id, n), File(Library.dir(id), "$n.yba"), q, cancelled)
            onDone(done.incrementAndGet())
        } }).forEach { f -> try { f.get() } catch (e: java.util.concurrent.ExecutionException) { throw e.cause ?: e } }
    }

    private val locks = HashMap<String, Any>()
    private fun lock(id: String) = synchronized(locks) { locks.getOrPut(id) { Any() } }

    /** Drops the songs opened longest ago to make room. */
    private fun trim(keep: String, extra: Long) {
        val dirs = root.listFiles().orEmpty().filter { it.isDirectory }.sortedByDescending { it.lastModified() }
        val limit = min(LIMIT, (root.usableSpace + dirs.sumOf(::sizeOf)) / 3)
        var used = extra
        for (d in dirs) {
            val size = sizeOf(d)
            if (used + size > limit && d.name != keep && d.name != SplitJob.running?.songId) d.deleteRecursively() else used += size
        }
    }

    fun forget(id: String) { File(root, id).deleteRecursively() }
}

fun sizeOf(f: File): Long = if (f.isDirectory) f.listFiles().orEmpty().sumOf(::sizeOf) else f.length()
