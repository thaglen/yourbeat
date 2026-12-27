package app.yourbeat.android

import ai.onnxruntime.OnnxTensor
import ai.onnxruntime.OrtEnvironment
import ai.onnxruntime.OrtSession
import java.io.Closeable
import java.io.File
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.nio.FloatBuffer
import java.nio.LongBuffer
import kotlin.math.PI
import kotlin.math.ceil
import kotlin.math.cos
import kotlin.math.exp
import kotlin.math.ln
import kotlin.math.log10
import kotlin.math.max
import kotlin.math.min
import kotlin.math.sin
import kotlin.math.sqrt
import kotlinx.serialization.Serializable
import kotlinx.serialization.json.Json

/**
 * Lyric writing with OpenAI's Whisper large-v3-turbo, run on the phone with ONNX Runtime. The same model files as the
 * iPhone app (tools/export_whisper.py, release whisper-v1). The vocals are cut at the quiet gaps between phrases into
 * pieces of up to 28 s. Stretches without singing are skipped, which stops Whisper inventing words over instrumentals.
 */
class Whisper(dir: File, threads: Int) : Closeable {
    @Serializable
    @Suppress("PropertyName")
    private class Config(
        val vocab: Int, val layers: Int, val heads: Int, val head_dim: Int, val cache: Int, val mel_bins: Int,
        val sot: Int, val eot: Int, val en: Int, val transcribe: Int, val no_timestamps: Int, val timestamp_begin: Int,
        val suppress: List<Int>, val begin_suppress: List<Int>)

    private val cfg = Json { ignoreUnknownKeys = true }.decodeFromString<Config>(File(dir, "whisper_config.json").readText())
    private val mel = File(dir, "whisper_mel.bin").readBytes().let { b ->     // [mel_bins x 201]
        FloatArray(b.size / 4).also(ByteBuffer.wrap(b).order(ByteOrder.LITTLE_ENDIAN).asFloatBuffer()::get)
    }
    private val vocab = File(dir, "whisper_vocab.bin").readBytes().let { b ->
        val list = ArrayList<ByteArray>(cfg.vocab)
        var i = 0
        while (i + 2 <= b.size) {
            val n = (b[i].toInt() and 255) or ((b[i + 1].toInt() and 255) shl 8)
            list.add(b.copyOfRange(i + 2, min(b.size, i + 2 + n)))
            i += 2 + n
        }
        list
    }
    private val env = OrtEnvironment.getEnvironment()
    private val encoder: OrtSession
    private val decoder: OrtSession
    private val hop get() = cfg.layers * cfg.heads        // attention blocks in each cache

    init {
        encoder = session(File(dir, "whisper_encoder.onnx"), threads)
        decoder = try { session(File(dir, "whisper_decoder.onnx"), threads) } catch (e: Throwable) { encoder.close(); throw e }
    }

    private fun session(f: File, threads: Int) = OrtSession.SessionOptions().use { o ->
        o.setIntraOpNumThreads(threads)
        o.setOptimizationLevel(OrtSession.SessionOptions.OptLevel.ALL_OPT)     // less memory here, unlike the split model
        o.setCPUArenaAllocator(false)
        o.setMemoryPatternOptimization(false)
        env.createSession(f.path, o)
    }

    private val selfK = floats(hop * cfg.cache * cfg.head_dim)
    private val selfV = floats(hop * cfg.cache * cfg.head_dim)
    private val crossK = floats(hop * 1500 * cfg.head_dim)
    private val crossV = floats(hop * 1500 * cfg.head_dim)
    private val logits = floats(cfg.vocab)

    override fun close() { encoder.close(); decoder.close() }

    /** Transcribes 16 kHz mono audio. [onPiece] gets (piece, pieces). */
    fun transcribe(audio: FloatArray, onPiece: (Int, Int) -> Unit = { _, _ -> }, cancelled: () -> Boolean = { false }): List<HeardSegment> {
        val pieces = pieces(audio)
        return pieces.flatMapIndexed { k, p ->
            if (cancelled()) return emptyList()
            onPiece(k + 1, pieces.size)
            val end = (p.last + 1 - p.first) / 16_000.0
            val off = p.first / 16_000.0
            run(audio.copyOfRange(p.first, p.last + 1)).map { s ->
                HeardSegment(off + min(s.start, end), off + min(max(s.end, s.start), end), s.words)
            }
        }
    }

    /** Log-mel features [mel_bins x 3000] for up to 30 s of audio, as Whisper's feature extractor makes them. */
    private fun features(audio: FloatArray, out: FloatBuffer) {
        val n = 480_000
        val x = FloatArray(n + 400)
        audio.copyInto(x, 200, 0, min(audio.size, n))
        for (i in 0 until 200) { x[199 - i] = x[201 + i]; x[200 + n + i] = x[198 + n - i] }     // reflected at both ends
        val steps = 3000
        val bins = cfg.mel_bins
        val logs = FloatArray(steps * bins) { -10f }
        val frame = FloatArray(400)
        val power = FloatArray(201)
        var top = -10f
        for (t in 0 until steps) {
            if (t * 160 > audio.size + 400) break       // silence from here on
            for (i in 0 until 400) frame[i] = x[t * 160 + i] * WINDOW[i]
            for (k in 0..200) {
                var re = 0f
                var im = 0f
                val at = k * 400
                for (i in 0 until 400) { re += frame[i] * COS[at + i]; im += frame[i] * SIN[at + i] }
                power[k] = re * re + im * im
            }
            for (m in 0 until bins) {
                var v = 0f
                for (k in 0..200) v += power[k] * mel[m * 201 + k]
                val l = log10(max(v, 1e-10f))
                logs[t * bins + m] = l
                top = max(top, l)
            }
        }
        for (m in 0 until bins) for (t in 0 until steps) out.put(m * steps + t, (max(logs[t * bins + m], top - 8) + 4) / 4)
    }

    /** Transcribes one piece (up to 30 s) with timestamps. */
    private fun run(audio: FloatArray): List<HeardSegment> {
        val layers = cfg.layers.toLong()
        val heads = cfg.heads.toLong()
        val dim = cfg.head_dim
        val cache = cfg.cache
        val crossShape = longArrayOf(layers, heads, 1500, dim.toLong())
        val cacheShape = longArrayOf(layers, heads, cache.toLong(), dim.toLong())
        for (i in 0 until selfK.capacity()) { selfK.put(i, 0f); selfV.put(i, 0f) }
        val feats = floats(cfg.mel_bins * 3000).also { features(audio, it) }
        Tensors().use { t ->
            val ck = t.of(crossK, crossShape)
            val cv = t.of(crossV, crossShape)
            Tensors().use { e ->
                val input = e.of(feats, longArrayOf(1, cfg.mel_bins.toLong(), 3000))
                encoder.run(mapOf("input_features" to input), mapOf("cross_k" to ck, "cross_v" to cv)).close()
            }
            val sk = t.of(selfK, cacheShape)
            val sv = t.of(selfV, cacheShape)
            val lg = t.of(logits, longArrayOf(1, cfg.vocab.toLong()))
            var input = intArrayOf(cfg.sot, cfg.en, cfg.transcribe)
            var offset = 0
            val tokens = ArrayList<Token>()
            val lastStep = min(ceil(audio.size / 320.0).toInt(), 1500)
            val suppress = cfg.suppress + listOf(cfg.no_timestamps, cfg.sot, cfg.en, cfg.transcribe)
            val scores = FloatArray(cfg.vocab)
            for (step in 0 until 200) {
                val n = input.size
                if (offset + n >= cache) break
                Tensors().use { s ->
                    val newK = floats(hop * n * dim)
                    val newV = floats(hop * n * dim)
                    val newShape = longArrayOf(layers, heads, n.toLong(), dim.toLong())
                    val ids = longs(input.map { it.toLong() })
                    decoder.run(
                        mapOf("tokens" to s.of(ids, longArrayOf(1, n.toLong())), "self_k" to sk, "self_v" to sv,
                            "offset" to s.of(longs(listOf(offset.toLong())), longArrayOf(1)), "cross_k" to ck, "cross_v" to cv),
                        mapOf("logits" to lg, "new_k" to s.of(newK, newShape), "new_v" to s.of(newV, newShape))).close()
                    // copy the new keys and values into the cache
                    for (h in 0 until hop) for ((from, to) in listOf(newK to selfK, newV to selfV)) {
                        val a = from.duplicate().apply { position(h * n * dim).limit((h + 1) * n * dim) }
                        to.duplicate().apply { position((h * cache + offset) * dim) }.put(a)
                    }
                }
                offset += n
                logits.duplicate().get(scores)
                val token = pick(scores, step, tokens, lastStep, suppress)
                if (token.id == cfg.eot) break
                tokens.add(token)
                input = intArrayOf(token.id)
                if (repeating(tokens)) break
            }
            return segments(tokens, audio.size / 16_000.0)
        }
    }

    private class Token(val id: Int, val prob: Float)

    /** Whisper's rules for picking the next token, with timestamps. */
    private fun pick(lg: FloatArray, step: Int, history: List<Token>, lastStep: Int, suppress: List<Int>): Token {
        val stamps = cfg.timestamp_begin
        val none = Float.NEGATIVE_INFINITY
        fun block(from: Int, to: Int) { if (from < to) lg.fill(none, max(0, from), min(lg.size, to)) }
        for (s in suppress) if (s < lg.size) lg[s] = none
        if (step == 0) {
            for (s in cfg.begin_suppress) if (s < lg.size) lg[s] = none
            // the first token is a timestamp of at most 1 s
            block(0, stamps)
            block(stamps + 51, lg.size)
        } else {
            val last = history.last().id >= stamps
            val before = history.size < 2 || history[history.size - 2].id >= stamps
            if (last) {
                if (before) block(stamps, lg.size)      // after a pair of timestamps: text
                else block(0, cfg.eot)                  // after text and one timestamp: another timestamp or the end
            }
            // timestamps never go backwards, nor past the end of the audio
            history.lastOrNull { it.id >= stamps }?.let { block(stamps, if (last && !before) it.id else it.id + 1) }
            block(stamps + lastStep + 1, lg.size)
        }
        val top = lg.max()
        val total = top + ln(lg.sumOf { if (it > none) exp((it - top).toDouble()) else 0.0 }).toFloat()
        // if timestamps together are more likely than any single word, take a timestamp
        var text = 0
        var stamp = stamps
        var stampSum = 0.0
        for (i in lg.indices) {
            if (i < stamps) { if (lg[i] > lg[text]) text = i }
            else if (lg[i] > none) { stampSum += exp((lg[i] - total).toDouble()); if (lg[i] > lg[stamp]) stamp = i }
        }
        val best = if (stampSum > 0 && ln(stampSum) > lg[text] - total) stamp else text
        return Token(best, exp(lg[best] - total))
    }

    /** The same few tokens over and over: Whisper is stuck in a loop. */
    private fun repeating(tokens: List<Token>): Boolean {
        val text = tokens.map { it.id }.filter { it < cfg.eot }
        return text.size >= 24 && (1..6).any { k -> text.takeLast(k * 4).chunked(k).distinct().size == 1 }
    }

    private fun segments(tokens: List<Token>, seconds: Double): List<HeardSegment> {
        val out = ArrayList<HeardSegment>()
        var start: Double? = null
        val cur = ArrayList<Token>()
        fun flush(end: Double) {
            val w = words(cur)
            if (w.isNotEmpty()) out.add(HeardSegment(start ?: 0.0, end, w))
            cur.clear()
        }
        for (t in tokens) {
            if (t.id >= cfg.timestamp_begin) {
                val s = (t.id - cfg.timestamp_begin) * 0.02
                if (cur.isEmpty()) start = s else { flush(s); start = null }
            } else if (t.id < cfg.eot) {
                if (start == null) start = out.lastOrNull()?.end ?: 0.0
                cur.add(t)
            }
        }
        flush(seconds)
        return out
    }

    /** Joins tokens into words (a token starting with a space starts a word). A word is as sure as its least sure token. */
    private fun words(tokens: List<Token>): List<HeardSegment.Word> {
        val out = ArrayList<Pair<ByteArray, Float>>()
        for (t in tokens) {
            val b = vocab.getOrNull(t.id)?.takeIf { it.isNotEmpty() } ?: continue
            if (b[0] == 32.toByte() || out.isEmpty()) out.add(b to t.prob)
            else out[out.size - 1] = out.last().let { it.first + b to min(it.second, t.prob) }
        }
        return out.mapNotNull { (b, p) -> String(b, Charsets.UTF_8).trim().ifEmpty { null }?.let { HeardSegment.Word(it, p) } }
    }

    /** Tensors that are closed together. */
    private inner class Tensors : Closeable {
        private val all = ArrayList<OnnxTensor>()
        fun of(b: FloatBuffer, shape: LongArray): OnnxTensor = OnnxTensor.createTensor(env, b.duplicate().apply { clear() }, shape).also(all::add)
        fun of(b: LongBuffer, shape: LongArray): OnnxTensor = OnnxTensor.createTensor(env, b, shape).also(all::add)
        override fun close() = all.forEach { it.close() }
    }

    companion object {
        private val WINDOW = FloatArray(400) { (0.5 - 0.5 * cos(2 * PI * it / 400)).toFloat() }
        private val COS = FloatArray(201 * 400) { cos(2 * PI * ((it / 400).toLong() * (it % 400) % 400) / 400).toFloat() }
        private val SIN = FloatArray(201 * 400) { sin(2 * PI * ((it / 400).toLong() * (it % 400) % 400) / 400).toFloat() }

        private fun floats(n: Int): FloatBuffer = ByteBuffer.allocateDirect(n * 4).order(ByteOrder.nativeOrder()).asFloatBuffer()
        private fun longs(v: List<Long>): LongBuffer = ByteBuffer.allocateDirect(v.size * 8).order(ByteOrder.nativeOrder()).asLongBuffer().apply { v.forEach(::put); rewind() }

        /** Pieces of up to 28 s that start just before singing and end in a quiet gap. Silent stretches are left out. */
        fun pieces(x: FloatArray): List<IntRange> {
            val hop = 800   // 50 ms
            val frames = x.size / hop
            if (frames == 0) return emptyList()
            val rms = FloatArray(frames) { f -> var e = 0f; for (i in f * hop until (f + 1) * hop) e += x[i] * x[i]; sqrt(e / hop) }
            val threshold = max(0.01f, rms.sorted()[(frames * 0.95).toInt()] * 0.12f)
            // sung regions, with short gaps bridged
            val regions = ArrayList<IntArray>()
            var f = 0
            while (f < frames) {
                if (rms[f] <= threshold) { f++; continue }
                var e = f
                while (e < frames && rms[e] > threshold) e++
                val last = regions.lastOrNull()
                if (last != null && f - last[1] < 6) last[1] = e else regions.add(intArrayOf(f, e))
                f = e
            }
            val longest = 28 * 20 - 12
            val out = ArrayList<IntRange>()
            var cur: IntArray? = null
            fun close() { cur?.let { out.add(max(0, it[0] - 3) * hop until min(frames, it[1] + 3) * hop) }; cur = null }
            for (r in regions) {
                if (r[1] - r[0] < 4) continue       // less than 0.2 s of sound
                val c = cur
                if (c != null && r[1] - c[0] <= longest) { c[1] = r[1]; continue }
                close()
                // a region longer than a piece: cut it at its quietest moments
                while (r[1] - r[0] > longest) {
                    val cut = (r[0] + longest * 2 / 3 until r[0] + longest).minBy { rms[it] }
                    out.add(max(0, r[0] - 3) * hop until cut * hop)
                    r[0] = cut
                }
                cur = r
            }
            close()
            return out
        }
    }
}
