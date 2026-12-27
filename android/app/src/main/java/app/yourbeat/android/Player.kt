package app.yourbeat.android

import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.media.AudioAttributes
import android.media.AudioFocusRequest
import android.media.AudioFormat
import android.media.AudioManager
import android.media.AudioTrack
import android.media.PlaybackParams
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import java.io.File
import kotlin.concurrent.thread
import kotlin.math.max
import kotlin.math.min
import kotlin.math.pow

/**
 * Plays the original, or the 6 stems mixed together in sync, with a level per stem, speed, key and an A-B loop.
 * One thread mixes and writes; the public methods are called on the main thread.
 */
class Player(context: Context, files: List<File>) {
    private val tracks = files.map { PcmFile(it) }
    val frames = tracks.maxOf { it.frames }

    var isPlaying by mutableStateOf(false)
        private set

    private val attributes = AudioAttributes.Builder()
        .setUsage(AudioAttributes.USAGE_MEDIA).setContentType(AudioAttributes.CONTENT_TYPE_MUSIC).build()
    private val out: AudioTrack
    private val bufferFrames: Int

    private val lock = Object()
    @Volatile private var run = false    // written under lock, like everything down to `released`
    private var seekTo = 0               // -1 when there's nothing to do
    private var loop: IntRange? = null
    private var gains = FloatArray(tracks.size) { 1f }
    private var released = false

    /** Which part of the song each stretch of written audio came from. Guarded by lock. */
    private class Piece(val written: Long, val song: Int)
    private val pieces = ArrayDeque<Piece>()
    private var lastFrame = 0

    private val app = context.applicationContext
    private val main = android.os.Handler(android.os.Looper.getMainLooper())
    private val audio = app.getSystemService(AudioManager::class.java)
    private val focus = AudioFocusRequest.Builder(AudioManager.AUDIOFOCUS_GAIN).setAudioAttributes(attributes)
        .setOnAudioFocusChangeListener({ if (it < 0) pause() }, main).build()
    private val unplugged = object : BroadcastReceiver() {
        override fun onReceive(c: Context, i: Intent) = pause()
    }

    init {
        val minBytes = AudioTrack.getMinBufferSize(SAMPLE_RATE, AudioFormat.CHANNEL_OUT_STEREO, AudioFormat.ENCODING_PCM_FLOAT)
        bufferFrames = max(minBytes / 8 * 2, 8192)
        out = AudioTrack.Builder().setAudioAttributes(attributes)
            .setAudioFormat(AudioFormat.Builder().setSampleRate(SAMPLE_RATE).setEncoding(AudioFormat.ENCODING_PCM_FLOAT)
                .setChannelMask(AudioFormat.CHANNEL_OUT_STEREO).build())
            .setBufferSizeInBytes(bufferFrames * 8).setTransferMode(AudioTrack.MODE_STREAM).build()
        app.registerReceiver(unplugged, IntentFilter(AudioManager.ACTION_AUDIO_BECOMING_NOISY))
        thread(name = "player", priority = Thread.MAX_PRIORITY) { work() }
    }

    fun setGains(g: List<Float>) = synchronized(lock) { gains = if (tracks.size == 6) g.toFloatArray() else FloatArray(tracks.size) { 1f } }

    fun setSpeedAndKey(speed: Float, semitones: Int) {
        out.playbackParams = PlaybackParams().setSpeed(speed).setPitch(2f.pow(semitones / 12f))
            .setAudioFallbackMode(PlaybackParams.AUDIO_FALLBACK_MODE_DEFAULT)
    }

    fun setLoop(a: Int?, b: Int?, on: Boolean) {
        val now = currentFrame
        synchronized(lock) {
            val l = if (on && a != null && b != null && b > a) a until min(b, frames) else null
            if (l == loop) return
            loop = l
            if (l != null && now !in l) seekTo = l.first else if (seekTo < 0) seekTo = now   // drop audio queued under the old loop
            lock.notifyAll()
        }
    }

    fun play() {
        if (isPlaying || audio.requestAudioFocus(focus) != AudioManager.AUDIOFOCUS_REQUEST_GRANTED) return
        val at = currentFrame
        isPlaying = true
        synchronized(lock) {
            val l = loop
            if (at >= frames - 1) seekTo = l?.first ?: 0
            else if (l != null && at !in l) seekTo = l.first
            run = true
            out.play()
            lock.notifyAll()
        }
    }

    fun pause() {
        if (!isPlaying) return
        isPlaying = false
        synchronized(lock) { run = false; out.pause() }
        audio.abandonAudioFocusRequest(focus)
    }

    fun seek(frame: Int) = synchronized(lock) { seekTo = frame.coerceIn(0, frames); lock.notifyAll() }

    /** The song position being heard now. */
    val currentFrame: Int
        get() = synchronized(lock) {
            if (seekTo >= 0) return seekTo
            if (released) return lastFrame
            val head = out.playbackHeadPosition.toLong() and 0xffffffffL
            while (pieces.size > 1 && pieces[1].written <= head) pieces.removeFirst()
            val p = pieces.firstOrNull() ?: return lastFrame
            (p.song + (head - p.written)).coerceIn(0L, frames.toLong()).toInt()
        }

    fun release() {
        pause()
        synchronized(lock) { released = true; lock.notifyAll() }
        app.unregisterReceiver(unplugged)
    }

    private fun work() {
        val block = 1024
        val mix = FloatArray(block * 2)
        var level = FloatArray(tracks.size)
        var pos = 0
        var written = 0L
        var tail = 0            // silence still to write after the end, so the last notes are heard
        while (true) {
            var count = 0
            var target: FloatArray
            var ending = false
            synchronized(lock) {
                while (!released && !run && seekTo < 0) lock.wait()
                if (released) { out.release(); return }
                if (seekTo >= 0) {
                    out.pause()
                    out.flush()
                    pos = seekTo
                    lastFrame = pos
                    seekTo = -1
                    written = 0
                    tail = bufferFrames
                    pieces.clear()
                    pieces.add(Piece(0, pos))
                    level.fill(0f)
                    if (run) out.play()
                }
                target = gains
                val l = loop
                if (l != null && pos > l.last) { pos = l.first; pieces.add(Piece(written, pos)) }
                val end = if (l != null) l.last + 1 else frames
                count = min(block, end - pos)
                if (count <= 0) { ending = true; count = min(block, tail) }
            }
            if (!run) continue
            if (ending && count <= 0) {
                if (out.playbackHeadPosition.toLong() and 0xffffffffL < written - bufferFrames) { Thread.sleep(5); continue }
                val stop = synchronized(lock) {
                    (seekTo < 0).also { if (it) { run = false; out.pause(); seekTo = 0 } }
                }
                if (stop) main.post { if (!run && isPlaying) { isPlaying = false; audio.abandonAudioFocusRequest(focus) } }
                continue
            }
            mix.fill(0f)
            if (!ending) tracks.forEachIndexed { i, t -> if (pos < t.frames) t.mixInto(mix, pos, count, level[i], target[i]) }
            for (i in 0 until count * 2) mix[i] = mix[i].coerceIn(-1f, 1f)
            val n = out.write(mix, 0, count * 2, AudioTrack.WRITE_BLOCKING) / 2
            if (n <= 0) { Thread.sleep(5); continue }
            level = target.copyOf()
            synchronized(lock) {
                written += n
                if (ending) tail -= n else pos += n
            }
        }
    }
}
