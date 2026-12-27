package app.yourbeat.android

import android.app.Application
import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.os.Handler
import android.os.IBinder
import android.os.Looper
import android.os.PowerManager
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import androidx.core.app.NotificationCompat
import androidx.core.app.ServiceCompat
import androidx.core.content.ContextCompat
import java.io.File
import kotlin.concurrent.thread

class App : Application() {
    override fun onCreate() {
        super.onCreate()
        Device.open(this)
        SplitLog.open(this)
        Prefs.open(this)
        ModelStore.dir = File(filesDir, "models")
        PcmCache.root = File(cacheDir, "pcm").apply { mkdirs() }
        Library.open(this)
    }
}

/** The running split, shown by the screens. Changed on the main thread only. */
object SplitJob {
    data class Running(val songId: String, val text: String, val progress: Float?)
    data class Finished(val songId: String, val ok: Boolean, val text: String)

    var running by mutableStateOf<Running?>(null)
    var finished by mutableStateOf<Finished?>(null)
    @Volatile var cancelled = false

    fun start(context: Context, song: Song, model: SplitModel) {
        if (running != null) return
        cancelled = false
        finished = null
        running = Running(song.id, if (LyricsJob.running.isEmpty()) "Getting ready…" else "Waiting for the lyrics to be written…", null)
        ContextCompat.startForegroundService(context, Intent(context, SplitService::class.java)
            .putExtra("split", song.id).putExtra("model", model.name))
    }
}

/**
 * Splits songs and writes lyrics, one after the other, as a foreground service, so the work carries on with the
 * screen off or another app open.
 */
class SplitService : Service() {
    private class Task(val title: String, val work: () -> Unit)

    private val main = Handler(Looper.getMainLooper())
    private val waiting = ArrayDeque<Task>()        // main thread only
    @Volatile private var now: Task? = null

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        getSystemService(NotificationManager::class.java)
            .createNotificationChannel(NotificationChannel("split", "Splitting songs and writing lyrics", NotificationManager.IMPORTANCE_LOW))
        ServiceCompat.startForeground(this, 1, note("Getting ready…", null), ServiceInfo.FOREGROUND_SERVICE_TYPE_DATA_SYNC)
        intent?.getStringExtra("split")?.let(Library::song)?.let { song ->
            val model = SplitModel.valueOf(intent.getStringExtra("model")!!)
            waiting += Task("Splitting your song") { split(song, model) }
        }
        intent?.getStringExtra("lyrics")?.let { id -> waiting += lyricsTask(id) }
        if (now == null) next()
        return START_NOT_STICKY
    }

    private fun lyricsTask(id: String) = Task("Writing the lyrics") { lyrics(id) }

    private fun next() {
        val task = waiting.removeFirstOrNull()
        now = task
        if (task == null) {
            ServiceCompat.stopForeground(this, ServiceCompat.STOP_FOREGROUND_REMOVE)
            stopSelf()
            return
        }
        val lock = getSystemService(PowerManager::class.java).newWakeLock(PowerManager.PARTIAL_WAKE_LOCK, "yourbeat:work")
        lock.acquire(3 * 60 * 60 * 1000L)
        thread(name = "split") {
            task.work()
            main.post {
                if (lock.isHeld) lock.release()
                next()
            }
        }
    }

    private fun lyrics(id: String) {
        val result = runCatching {
            Library.song(id)?.let { song ->
                LyricsJob.write(song) { text, value ->
                    main.post {
                        if (id in LyricsJob.running && !LyricsJob.isCancelled(id)) LyricsJob.running[id] = LyricsJob.Running(text, value)
                        show(text, value)
                    }
                }
            }
        }
        result.exceptionOrNull()?.let { android.util.Log.w("YourBeat", "writing lyrics failed", it) }
        main.post {
            LyricsJob.running.remove(id)
            result.onSuccess { lines ->
                if (lines != null) Library.edit(id) {
                    it.withLyrics(lines.joinToString("\n") { l -> l.text }, lines.map { l -> (l.start * SAMPLE_RATE).toInt() }, LyricsFrom.VOCALS)
                }
            }.onFailure {
                LyricsJob.problems[id] = if (it is LyricsProblem) it.message!! else "The lyrics couldn't be written: ${it.message ?: it}"
            }
        }
    }

    private fun split(song: Song, model: SplitModel) {
        SplitLog.begin("Song: ${formatTime(song.seconds)} long, ${model.label.lowercase()} model")
        val result = runCatching { Separator.split(song, model, ::report) { SplitJob.cancelled } }
        // the drums give a cleaner tempo than the full mix
        val tempo = if (result.getOrNull() == null) null else runCatching {
            BeatTracker.estimate(PcmFile(PcmCache.file(song.id, "stem${Stem.DRUMS.ordinal}")))
        }.getOrNull()
        result.onFailure { SplitLog.add("Failed: $it") }
        SplitLog.end()
        main.post {
            if (result.getOrNull() != null) {
                Library.edit(song.id) { s ->
                    // keep a tempo you set yourself
                    val t = tempo?.takeIf { s.tempoSource != TempoSource.YOU }
                    s.copy(separated = true, bpm = t?.bpm ?: s.bpm, beatOffset = t?.offset ?: s.beatOffset,
                        tempoSource = if (t != null) TempoSource.DRUMS else s.tempoSource)
                }
                Prefs.phoneTested = true
                SongJobs.afterSplit(song.id)
                // then the lyrics, if the song has none yet
                if (Library.song(song.id)?.lyrics == null && song.id !in LyricsJob.running) {
                    if (LyricsJob.ready) { LyricsJob.queued(song.id); waiting += lyricsTask(song.id) }
                    else if (!Prefs.lyricsOffered) LyricsJob.offer = song.id
                }
            }
            SplitJob.running = null
            SplitJob.finished = result.fold(
                onSuccess = { r ->
                    if (r == null) SplitJob.Finished(song.id, false, "Split cancelled.")
                    else SplitJob.Finished(song.id, true, "Split into 6 stems in ${formatEta(r.seconds)}. " +
                        "A 4-minute song would take about ${formatEta(r.fourMinutes)} on this phone.")
                },
                onFailure = { SplitJob.Finished(song.id, false, "The split failed: ${it.message ?: it}") })
        }
    }

    private var lastPost = 0L

    private fun report(p: SplitPhase) {
        val (text, value) = when (p) {
            is SplitPhase.Download -> {
                val now = System.currentTimeMillis()
                if (now - lastPost < 300 && p.part < 1f) return
                lastPost = now
                "Downloading the separation model (one time only): ${(p.part * 250).toInt()} of 250 MB" to p.part
            }
            SplitPhase.Loading -> "Starting the separation model…" to null
            is SplitPhase.Saving -> "Saving the stems: ${p.stems} of 6" to p.stems / 6f
            is SplitPhase.Splitting -> "Part ${p.done} of ${p.total}, about ${formatEta(p.secondsLeft)} left" to p.done / p.total.toFloat()
        }
        main.post {
            SplitJob.running = SplitJob.running?.copy(text = text, progress = value)
            show(text, value)
        }
    }

    private fun show(text: String, value: Float?) { if (now != null) getSystemService(NotificationManager::class.java).notify(1, note(text, value)) }

    private fun note(text: String, value: Float?): Notification =
        NotificationCompat.Builder(this, "split")
            .setSmallIcon(R.drawable.ic_split)
            .setContentTitle(now?.title ?: "YourBeat")
            .setContentText(text)
            .setProgress(100, ((value ?: 0f) * 100).toInt(), value == null)
            .setOngoing(true)
            .setOnlyAlertOnce(true)
            .setContentIntent(PendingIntent.getActivity(this, 0, Intent(this, MainActivity::class.java), PendingIntent.FLAG_IMMUTABLE))
            .build()
}
