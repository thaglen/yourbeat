package app.yourbeat.android

import android.annotation.SuppressLint
import android.content.Context
import android.media.AudioFormat
import android.media.AudioManager
import android.media.AudioRecord
import android.media.AudioTimestamp
import android.media.MediaRecorder
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import java.io.File
import kotlin.concurrent.thread
import kotlin.math.abs
import kotlin.math.max

/**
 * Records the mic to a file at the song's sample rate, and notes when the first sample was heard. [onBlock] runs on the
 * recording thread about 40 times a second. The app must have been allowed to use the mic.
 */
class MicRecorder(context: Context, val file: File, private val onBlock: () -> Unit = {}) {
    private val source: AudioRecord
    private val worker: Thread
    @Volatile private var running = true
    @Volatile private var rough = 0L
    private val zeros = ArrayList<Long>()       // estimates of when the recording began

    /** True when it ended early because the file couldn't be written. */
    @Volatile var failed = false
        private set
    @Volatile var level = 0f
        private set
    @Volatile var frames = 0
        private set

    /** When the first sample was heard, on the System.nanoTime clock. Known once it has stopped. */
    val zero: Long get() = zeros.sorted().getOrElse(zeros.size / 2) { rough }

    init {
        // without the phone's voice processing where possible, because it treats music as noise
        val raw = context.getSystemService(AudioManager::class.java).getProperty(AudioManager.PROPERTY_SUPPORT_AUDIO_SOURCE_UNPROCESSED) == "true"
        source = open(if (raw) MediaRecorder.AudioSource.UNPROCESSED else MediaRecorder.AudioSource.VOICE_RECOGNITION)
        source.startRecording()
        if (source.recordingState != AudioRecord.RECORDSTATE_RECORDING) { source.release(); throw GameProblem("The microphone is in use by another app.") }
        worker = thread(name = "mic", priority = Thread.MAX_PRIORITY) { try { work() } catch (e: java.io.IOException) { failed = true } }
    }

    @SuppressLint("MissingPermission")
    private fun open(from: Int): AudioRecord {
        val format = AudioFormat.Builder().setSampleRate(SAMPLE_RATE).setEncoding(AudioFormat.ENCODING_PCM_16BIT).setChannelMask(AudioFormat.CHANNEL_IN_MONO).build()
        val least = AudioRecord.getMinBufferSize(SAMPLE_RATE, AudioFormat.CHANNEL_IN_MONO, AudioFormat.ENCODING_PCM_16BIT)
        val r = AudioRecord.Builder().setAudioSource(from).setAudioFormat(format).setBufferSizeInBytes(max(least, SAMPLE_RATE)).build()
        if (r.state != AudioRecord.STATE_INITIALIZED) { r.release(); throw GameProblem("The microphone couldn't be started.") }
        return r
    }

    private fun work() {
        val block = ShortArray(1024)
        val stamp = AudioTimestamp()
        fun at(frame: Long, nanos: Long) = nanos - frame * 1_000_000_000L / SAMPLE_RATE
        PcmWriter(file).use { out ->
            while (running) {
                val n = source.read(block, 0, block.size)
                if (n <= 0) break
                if (rough == 0L) rough = at(n.toLong(), System.nanoTime())
                var peak = 0f
                for (i in 0 until n) { val v = block[i] / 32768f; peak = max(peak, abs(v)); out.put(v, v) }
                frames += n
                level = max(peak, level * 0.85f)
                if (source.getTimestamp(stamp, AudioTimestamp.TIMEBASE_MONOTONIC) == AudioRecord.SUCCESS) zeros.add(at(stamp.framePosition, stamp.nanoTime))
                onBlock()
            }
        }
    }

    fun stop() {
        running = false
        worker.join()
        source.stop()
        source.release()
    }
}

/** One go at game mode on the open song. Used on the main thread. */
class Game(private val s: Session) {
    enum class State { IDLE, LISTENING, SCORING }

    var state by mutableStateOf(State.IDLE)
        private set
    var result by mutableStateOf<GameResult?>(null)
    var problem by mutableStateOf<String?>(null)
        private set
    /** The part being played by you, which is silent in the mix. */
    var muted by mutableStateOf<Stem?>(null)
        private set
    val level get() = mic?.level ?: 0f

    private var mic: MicRecorder? = null
    private val heard = ArrayList<Heard>()      // the mic's thread adds to it until the mic stops

    fun start(context: Context, stem: Stem) {
        if (state != State.IDLE) return
        problem = null
        val player = s.player
        player.pause()
        heard.clear()
        try {
            mic = MicRecorder(context, file(context)) {
                if (player.isPlaying && !player.countingIn) player.audibleFrame.let { heard.add(Heard(System.nanoTime(), it, player.speed)) }
            }
        } catch (e: Exception) {
            problem = if (e is GameProblem) e.message else "Couldn't start the microphone: ${e.message}"
            return
        }
        muted = stem
        active = this
        state = State.LISTENING
        player.setGains(gains(s.song.state))
        player.play(s.countIn())
        if (!player.isPlaying) { cancel(); problem = "Another app is using the sound. Close it and try again." }
    }

    /** The mix as it should sound now, with your part silent during a take. */
    fun gains(st: MixState) = muted?.let { st.gains.with(it.ordinal, 0f) } ?: st.gains

    /** Stops the take and scores it. Called by the button, and when the song stops. */
    fun finish() {
        if (state != State.LISTENING) return
        val m = mic!!
        val stem = muted!!
        s.player.pause()
        s.player.rewindIfNearEnd()
        m.stop()
        stopped()
        state = State.SCORING
        val song = s.song
        val before = Library.songs.flatMap { it.takes }
        val late = Prefs.gameOffset / 1000.0
        Work.run({
            val pieces = GameScorer.pieces(heard, m.zero).map { it.copy(start = it.start + late) }
            GameScorer.score(stem, PcmCache.open(song), PcmFile(takeFile!!), pieces, song.state.semis, song.markers)
        }) { r ->
            state = State.IDLE
            takeFile?.delete()
            r.onFailure { problem = if (it is GameProblem) it.message else "The take couldn't be scored: ${it.message ?: it}" }
            r.onSuccess {
                val full = it.copy(records = GameFeedback.records(it, song.takes, before))
                result = full.copy(quip = GameFeedback.quip(full))
                s.edit { x -> x.copy(takes = x.takes + GameTake(System.currentTimeMillis(), stem.label, it.score, it.timing, it.notes, it.streak)) }
            }
        }
    }

    /** Drops the take without a score. */
    fun cancel() {
        if (state != State.LISTENING) return
        s.player.pause()
        mic?.stop()
        stopped()
        takeFile?.delete()
        state = State.IDLE
    }

    private fun stopped() {
        mic = null
        muted = null
        active = null
        s.player.setGains(s.song.state.gains)
    }

    companion object {
        /** The take that's recording. Android silences the mic of an app that isn't on screen, so leaving the app ends it. */
        var active: Game? = null
            private set
    }

    private var takeFile: File? = null
    private fun file(context: Context) = File(context.cacheDir, "take.pcm").also { takeFile = it }
}
