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
import kotlin.concurrent.thread
import kotlin.math.max
import kotlin.math.min
import kotlin.math.pow

data class CountIn(val beats: Int, val bpm: Double, val beatsPerBar: Int)

/**
 * Plays the original, or the 6 stems mixed together in sync, with a level per stem, speed, key, an A-B loop, a
 * metronome and a count-in. One thread mixes and writes; the public methods are called on the main thread.
 */
class Player(context: Context, private val tracks: List<PcmFile>) {
    val frames = tracks.maxOf { it.frames }
    var title = "YourBeat"

    /** Called when playback starts, stops or jumps. */
    var onChange: () -> Unit = {}

    var isPlaying by mutableStateOf(false)
        private set
    var speed = 1f
        private set
    var semitones = 0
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
    private var click: ClickTrack? = null
    private var clickLevel = 0f
    private var lead: CountIn? = null    // waiting to be played before the song
    private var released = false

    /** Which part of the song each stretch of written audio came from. Guarded by lock. */
    private class Piece(val written: Long, val song: Int, val countIn: Boolean = false)
    private val pieces = ArrayDeque<Piece>()
    private var lastFrame = 0

    private val app = context.applicationContext
    private val main = android.os.Handler(android.os.Looper.getMainLooper())
    private val audio = app.getSystemService(AudioManager::class.java)
    private var focus: AudioFocusRequest? = null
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

    fun setClick(track: ClickTrack?, level: Float) = synchronized(lock) { click = track; clickLevel = level }

    fun setSpeedAndKey(speed: Float, semitones: Int) {
        if (speed == this.speed && semitones == this.semitones) return
        this.speed = speed
        this.semitones = semitones
        out.playbackParams = PlaybackParams().setSpeed(speed).setPitch(2f.pow(semitones / 12f))
            .setAudioFallbackMode(PlaybackParams.AUDIO_FALLBACK_MODE_DEFAULT)
        onChange()
    }

    fun setLoop(range: IntRange?) {
        val now = currentFrame
        synchronized(lock) {
            val l = range?.let { it.first..min(it.last, frames - 1) }
            if (l == loop) return
            loop = l
            if (l != null && now !in l) seekTo = l.first else if (seekTo < 0) seekTo = now   // drop audio queued under the old loop
            lock.notifyAll()
        }
    }

    /** Follows the "Other apps' sound" setting. Returns false if another app, such as a phone call, has the sound. */
    private fun takeFocus(): Boolean {
        val gain = when (choice(Prefs.otherAudio, OtherAudio.SILENCE)) {
            OtherAudio.SILENCE -> AudioManager.AUDIOFOCUS_GAIN
            OtherAudio.DUCK -> AudioManager.AUDIOFOCUS_GAIN_TRANSIENT_MAY_DUCK
            OtherAudio.MIX -> return true
        }
        val f = AudioFocusRequest.Builder(gain).setAudioAttributes(attributes).setOnAudioFocusChangeListener({ if (it < 0) pause() }, main).build()
        focus = f
        return audio.requestAudioFocus(f) == AudioManager.AUDIOFOCUS_REQUEST_GRANTED
    }

    private fun dropFocus() { focus?.let(audio::abandonAudioFocusRequest); focus = null }

    fun play(countIn: CountIn? = null) {
        if (isPlaying || !takeFocus()) return
        val at = currentFrame
        isPlaying = true
        synchronized(lock) {
            val l = loop
            if (at >= frames - 1) seekTo = l?.first ?: 0
            else if (l != null && at !in l) seekTo = l.first
            if (countIn != null) { lead = countIn; if (seekTo < 0) seekTo = at }
            run = true
            out.play()
            lock.notifyAll()
        }
        onChange()
    }

    fun toggle(countIn: CountIn? = null) { if (isPlaying) pause() else play(countIn) }

    fun pause() {
        if (!isPlaying) return
        isPlaying = false
        synchronized(lock) { run = false; lead = null; out.pause() }
        dropFocus()
        onChange()
    }

    fun seek(frame: Int) {
        synchronized(lock) { seekTo = frame.coerceIn(0, frames); lead = null; lock.notifyAll() }
        onChange()
    }

    fun skip(seconds: Int) = seek(currentFrame + seconds * SAMPLE_RATE)

    /** Back to the start if the song has all but finished, so the next play begins at the top. */
    fun rewindIfNearEnd() { if (!isPlaying && loop == null && currentFrame >= frames - 3 * SAMPLE_RATE) seek(0) }

    /** The song position being played now. */
    val currentFrame: Int get() = synchronized(lock) { if (seekTo >= 0) seekTo else if (released) lastFrame else songAt(head()) }

    /** The song position reaching your ears now: later than [currentFrame] by the output delay, which is large on Bluetooth. */
    val audibleFrame: Int
        get() = synchronized(lock) {
            if (seekTo >= 0 || released || !run) return currentFrame
            val head = head()
            val late = (0.05 * SAMPLE_RATE * speed).toLong()
            val heard = if (out.getTimestamp(stamp)) {
                stamp.framePosition + ((System.nanoTime() - stamp.nanoTime) * 1e-9 * SAMPLE_RATE * speed).toLong()
            } else head - late
            // a timestamp left over from before a jump would be far off
            songAt(if (heard in head - (SAMPLE_RATE * speed).toLong()..head + late) heard else head - late)
        }

    val countingIn: Boolean
        get() = synchronized(lock) {
            if (!run) return false
            if (seekTo >= 0) return lead != null
            val head = head()
            pieces.lastOrNull { it.written <= head }?.countIn == true
        }

    private val stamp = android.media.AudioTimestamp()
    private fun head() = out.playbackHeadPosition.toLong() and 0xffffffffL

    private fun songAt(position: Long): Int {
        // keep a second or so of history for audibleFrame
        while (pieces.size > 1 && pieces[1].written <= position - 2 * SAMPLE_RATE) pieces.removeFirst()
        val p = pieces.lastOrNull { it.written <= position } ?: pieces.firstOrNull() ?: return lastFrame
        if (p.countIn) return p.song
        return (p.song + max(0, position - p.written)).coerceIn(0L, frames.toLong()).toInt()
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
        var leading: CountIn? = null
        var leadAt = 0          // frames of the count-in already written
        while (true) {
            var count = 0
            var target: FloatArray
            var ending = false
            var clicks: ClickTrack?
            var clickGain: Float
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
                    leading = lead
                    leadAt = 0
                    lead = null
                    pieces.clear()
                    pieces.add(Piece(0, pos, leading != null))
                    level.fill(0f)
                    if (run) out.play()
                }
                target = gains
                clicks = click
                clickGain = clickLevel
                val l = loop
                val c = leading
                if (c != null) {
                    val total = (c.beats * 60 / c.bpm * SAMPLE_RATE).toInt()
                    count = min(block, total - leadAt)
                    if (count <= 0) { leading = null; pieces.add(Piece(written, pos)) }
                }
                if (leading == null) {
                    if (l != null && pos > l.last) { pos = l.first; pieces.add(Piece(written, pos)) }
                    val end = if (l != null) l.last + 1 else frames
                    count = min(block, end - pos)
                    if (count <= 0) { ending = true; count = min(block, tail) }
                }
            }
            if (!run) continue
            if (ending && count <= 0) {
                if (synchronized(lock) { head() } < written - bufferFrames) { Thread.sleep(5); continue }
                val stop = synchronized(lock) {
                    (seekTo < 0).also { if (it) { run = false; out.pause(); seekTo = 0 } }
                }
                if (stop) main.post { if (!run && isPlaying) { isPlaying = false; dropFocus(); onChange() } }
                continue
            }
            mix.fill(0f)
            val c = leading
            if (c != null) {
                val beat = 60 / c.bpm * SAMPLE_RATE
                for (b in 0 until c.beats) {
                    val start = (b * beat).toInt() - leadAt
                    if (start < count && start > -ClickTrack.LENGTH) ClickTrack.add(mix, start, count, b % c.beatsPerBar == 0, 1f)
                }
            } else if (!ending) {
                tracks.forEachIndexed { i, t -> if (pos < t.frames) t.mixInto(mix, pos, count, level[i], target[i]) }
                clicks?.mixInto(mix, pos, count, clickGain)
            }
            for (i in 0 until count * 2) mix[i] = mix[i].coerceIn(-1f, 1f)
            val n = out.write(mix, 0, count * 2, AudioTrack.WRITE_BLOCKING) / 2
            if (n <= 0) { Thread.sleep(5); continue }
            if (c == null) level = target.copyOf()
            synchronized(lock) {
                written += n
                if (c != null) leadAt += n else if (ending) tail -= n else pos += n
            }
        }
    }
}
