package app.yourbeat.android

import ai.onnxruntime.OnnxTensor
import ai.onnxruntime.OrtEnvironment
import ai.onnxruntime.OrtSession
import java.io.Closeable
import java.io.File
import java.io.IOException
import java.net.HttpURLConnection
import java.net.URL
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.nio.FloatBuffer
import java.security.MessageDigest
import kotlin.concurrent.thread
import kotlin.math.max

/** A model file that the app downloads once. */
interface Download {
    val file: String
    val url: String
    val size: Long
    val sha256: String
}

/** The same separation models as the iPhone app (tools/export_models.py, release models-v1). */
enum class SplitModel(val label: String, override val file: String, val segment: Int, override val size: Long, override val sha256: String) : Download {
    FAST("Faster", "htdemucs_6s_seg3p9.onnx", 171_990, 251_447_651,
        "c53e70ba951800355169e47c1de2410f0edb3d77cf1c3ca0fd60b480f2337f51"),
    BEST("Best quality", "htdemucs_6s_seg7p8.onnx", 343_980, 258_216_155,
        "e0855ac587a0011e454ab4a01031e6848661af2f535bd1e16bf669b97f81b2b9");

    override val url get() = "https://github.com/thaglen/yourbeat/releases/download/models-v1/$file"
}

/** Whisper for writing lyrics, as in the iPhone app (tools/export_whisper.py, release whisper-v1). */
enum class LyricsFile(override val file: String, override val size: Long, override val sha256: String) : Download {
    ENCODER("whisper_encoder.onnx", 674_204_553, "187c2ccc74c728fd8593afb6d9aa194dae910420262de11333de1f6e061b935a"),
    DECODER("whisper_decoder.onnx", 227_468_917, "ee55e186edbf7b27489306f2d4dd5bb27446540aee08c5eb72c5dcc93ac90094"),
    MEL("whisper_mel.bin", 102_912, "aaac37f621282123f884373225515a47f119d6635d1fecd7fd78700fd961ae1c"),
    VOCAB("whisper_vocab.bin", 410_789, "4423bf632b86aead88c2a521a49bff5d773c1ea63b114d3907eea5e648659f5d"),
    CONFIG("whisper_config.json", 974, "e81b1574213aff77aab8bfd07c088f6cc2c2d88ef8fe712be0eb5f78a1d70a9d");

    override val url get() = "https://github.com/thaglen/yourbeat/releases/download/whisper-v1/$file"

    companion object { val MB = (entries.sumOf { it.size } / 1_000_000).toInt() }
}

object ModelStore {
    lateinit var dir: File

    fun file(m: Download) = File(dir, m.file)
    fun ready(m: Download) = file(m).length() == m.size
    private fun part(m: Download) = File(dir, m.file + ".part")

    /** Space used by these models, including unfinished downloads. */
    fun size(all: List<Download>) = all.sumOf { file(it).length() + part(it).length() }
    fun remove(all: List<Download>) = all.forEach { file(it).delete(); part(it).delete() }

    /** Downloads the model, continuing where an interrupted download stopped. */
    fun ensure(m: Download, onProgress: (Float) -> Unit, cancelled: () -> Boolean) {
        if (ready(m)) return
        dir.mkdirs()
        val part = part(m)
        var attempt = 0
        while (part.length() < m.size) {
            if (cancelled()) return
            val before = part.length()
            try {
                fetch(m, part, onProgress, cancelled)
            } catch (e: IOException) {
                SplitLog.add("Download interrupted at ${part.length() / 1_000_000} MB: ${e.message}")
                if (part.length() > before) attempt = 0
                if (++attempt >= 4) throw IOException("the model download stopped. Check the internet connection and try again.", e)
                Thread.sleep(2_000L * attempt)
            }
        }
        if (cancelled()) return
        val sum = MessageDigest.getInstance("SHA-256").let { d ->
            part.inputStream().use { s ->
                val b = ByteArray(1 shl 16)
                while (true) { val n = s.read(b); if (n < 0) break; d.update(b, 0, n) }
            }
            d.digest().joinToString("") { "%02x".format(it) }
        }
        if (sum != m.sha256 || !part.renameTo(file(m))) {
            part.delete()
            throw IOException("the model download was damaged. Try again.")
        }
    }

    private fun fetch(m: Download, part: File, onProgress: (Float) -> Unit, cancelled: () -> Boolean) {
        val have = part.length()
        val c = URL(m.url).openConnection() as HttpURLConnection
        c.connectTimeout = 20_000
        c.readTimeout = 30_000
        if (have > 0) c.setRequestProperty("Range", "bytes=$have-")
        try {
            val resumed = c.responseCode == 206
            if (c.responseCode != 200 && !resumed) throw IOException("HTTP ${c.responseCode}")
            java.io.FileOutputStream(part, resumed).use { out ->
                var done = if (resumed) have else 0L
                val b = ByteArray(1 shl 16)
                c.inputStream.use { s ->
                    while (!cancelled()) {
                        val n = s.read(b)
                        if (n < 0) break
                        out.write(b, 0, n)
                        done += n
                        onProgress(done / m.size.toFloat())
                    }
                }
            }
        } finally { c.disconnect() }
    }
}

/** HT-Demucs through ONNX Runtime on the CPU. */
class OrtStemModel(m: SplitModel, threads: Int) : StemModel, Closeable {
    override val segment = m.segment
    val input: FloatBuffer = direct(2 * segment)
    val output: FloatBuffer = direct(12 * segment)
    private val env = OrtEnvironment.getEnvironment()
    private val session: OrtSession
    private val inTensor: OnnxTensor
    private val outTensor: OnnxTensor

    init {
        session = OrtSession.SessionOptions().use { o ->
            o.setIntraOpNumThreads(threads)
            // ONNX Runtime's graph optimizer pre-computes this model's attention indices while it loads. That needs
            // 1.9 GB (3.9 s model) or 6 GB (7.8 s model); without it the peak is under 0.9 GB for both, the output is
            // the same, and a split takes roughly a third to a half longer.
            o.setOptimizationLevel(OrtSession.SessionOptions.OptLevel.NO_OPT)
            o.setCPUArenaAllocator(false)          // give memory back between steps
            o.setMemoryPatternOptimization(false)
            env.createSession(ModelStore.file(m).path, o)
        }
        inTensor = OnnxTensor.createTensor(env, input, longArrayOf(1, 2, segment.toLong()))
        outTensor = OnnxTensor.createTensor(env, output, longArrayOf(1, 6, 2, segment.toLong()))
    }

    override fun run(input: FloatBuffer, output: FloatBuffer) {
        check(input === this.input && output === this.output)
        // the output tensor wraps our buffer, so the model writes straight into it
        session.run(mapOf(session.inputNames.first() to inTensor), mapOf(session.outputNames.first() to outTensor)).close()
    }

    override fun close() {
        inTensor.close()
        outTensor.close()
        session.close()
    }

    private fun direct(n: Int) = ByteBuffer.allocateDirect(n * 4).order(ByteOrder.nativeOrder()).asFloatBuffer()
}

sealed interface SplitPhase {
    data class Download(val part: Float) : SplitPhase
    data object Loading : SplitPhase
    data class Saving(val stems: Int) : SplitPhase
    data class Splitting(val done: Int, val total: Int, val secondsLeft: Double) : SplitPhase
}

/** [fourMinutes] is how long a 4-minute song would take. The first part is slower, so it counts only once. */
data class SplitResult(val seconds: Double, val songSeconds: Double, val peakMb: Int, val fourMinutes: Double)

object Separator {
    /** Splits a song into its stem files. Returns null if it was cancelled. */
    fun split(song: Song, m: SplitModel, onPhase: (SplitPhase) -> Unit, cancelled: () -> Boolean): SplitResult? {
        val src = PcmCache.open(song, listOf("original")).single()
        val space = PcmCache.root.usableSpace
        val need = 6L * src.frames * 4 + (if (ModelStore.ready(m)) 0 else m.size) + 50_000_000
        if (space < need) throw IOException("not enough free storage. This needs ${need / 1_000_000} MB and ${space / 1_000_000} MB is free.")

        if (!ModelStore.ready(m)) {
            SplitLog.add("Downloading the model")
            ModelStore.ensure(m, { onPhase(SplitPhase.Download(it)) }, cancelled)
            if (cancelled()) return null
            SplitLog.add("Model downloaded and checked")
        }

        onPhase(SplitPhase.Loading)
        val peak = PeakSampler()
        val temp = List(6) { File(PcmCache.dir(song.id), "stem$it.part") }
        val writers = mutableListOf<PcmWriter>()
        try {
            val threads = Device.splitThreads()
            SplitLog.add("Starting the model with $threads threads, app is using ${Device.rssMb()} MB")
            val start = System.nanoTime()
            fun since(t: Long) = (System.nanoTime() - t) / 1e9
            var firstPart = 0.0      // until the first part is done, including starting the model
            var later = 0.0
            var perPart = 0.0
            var fourMinuteParts = 1
            val done = OrtStemModel(m, threads).use { model ->
                SplitLog.add("Model started in %.1f s, peak %d MB".format(since(start), peak.mb))
                temp.mapTo(writers) { PcmWriter(it) }
                var modelTime = 0.0
                val timed = object : StemModel by model {
                    override fun run(input: FloatBuffer, output: FloatBuffer) {
                        val t = System.nanoTime()
                        model.run(input, output)
                        modelTime = since(t)
                    }
                }
                var partStart = System.nanoTime()
                val loop = SplitLoop(timed, model.input, model.output)
                fourMinuteParts = loop.parts(240 * SAMPLE_RATE)
                loop.run(src,
                    write = { s, l, r, n -> writers[s].write(l, r, n) },
                    onPart = { k, total ->
                        val took = since(partStart)
                        partStart = System.nanoTime()
                        SplitLog.add("Part %d of %d: %.1f s (model %.1f s), peak %d MB, %s"
                            .format(k, total, took, modelTime, peak.mb, Device.thermal()))
                        if (k == 1) { firstPart = since(start); perPart = modelTime }
                        else { later += took; perPart = later / (k - 1) }
                        onPhase(SplitPhase.Splitting(k, total, perPart * (total - k)))
                    },
                    cancelled = cancelled)
            }
            writers.forEach { it.close() }
            writers.clear()
            if (!done) { SplitLog.add("Cancelled"); return null }
            temp.forEachIndexed { i, f -> if (!f.renameTo(File(PcmCache.dir(song.id), "stem$i.pcm"))) throw IOException("couldn't save the stems") }
            // compress them for keeps
            onPhase(SplitPhase.Saving(0))
            Library.dir(song.id).listFiles().orEmpty().filter { it.name.matches(Regex("stem\\d\\.pcm")) }.forEach { it.delete() }
            val saving = System.nanoTime()
            PcmCache.store(song.id, List(6) { "stem$it" }, { onPhase(SplitPhase.Saving(it)) }, cancelled)
            if (cancelled()) { SplitLog.add("Cancelled"); return null }
            SplitLog.add("Stems compressed in %.1f s".format(since(saving)))
            val r = SplitResult(since(start), src.frames / SAMPLE_RATE.toDouble(), peak.mb,
                firstPart + perPart * (fourMinuteParts - 1))
            SplitLog.add("Finished: %.0f s of music took %.0f s, so a 4-minute song would take about %s. Peak memory %d MB."
                .format(r.songSeconds, r.seconds, formatEta(r.fourMinutes), r.peakMb))
            return r
        } finally {
            peak.stop()
            writers.forEach { runCatching { it.close() } }
            temp.forEach { it.delete() }
        }
    }
}

/** Watches how much memory the app uses while a split runs. */
class PeakSampler {
    @Volatile private var running = true
    @Volatile var mb = 0
        private set

    init {
        thread(name = "peak", isDaemon = true) {
            while (running) { mb = max(mb, Device.rssMb()); Thread.sleep(50) }
        }
    }

    fun stop() { running = false }
}
