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
        running = Running(song.id, "Getting ready…", null)
        ContextCompat.startForegroundService(context, Intent(context, SplitService::class.java)
            .putExtra("song", song.id).putExtra("model", model.name))
    }
}

/** Runs the split as a foreground service, so it carries on with the screen off or another app open. */
class SplitService : Service() {
    private val main = Handler(Looper.getMainLooper())
    private var working = false

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        getSystemService(NotificationManager::class.java)
            .createNotificationChannel(NotificationChannel("split", "Splitting songs", NotificationManager.IMPORTANCE_LOW))
        ServiceCompat.startForeground(this, 1, note("Getting ready…", null), ServiceInfo.FOREGROUND_SERVICE_TYPE_DATA_SYNC)
        val song = intent?.getStringExtra("song")?.let(Library::song)
        if (song == null) { if (!working) stopSelf(); return START_NOT_STICKY }
        if (working) return START_NOT_STICKY
        working = true
        val model = SplitModel.valueOf(intent.getStringExtra("model")!!)
        val lock = getSystemService(PowerManager::class.java).newWakeLock(PowerManager.PARTIAL_WAKE_LOCK, "yourbeat:split")
        lock.acquire(3 * 60 * 60 * 1000L)
        thread(name = "split") {
            SplitLog.begin("Song: ${formatTime(song.seconds)} long, ${model.label.lowercase()} model")
            val result = runCatching { Separator.split(song, model, ::report) { SplitJob.cancelled } }
            // the drums give a cleaner tempo than the full mix
            val tempo = if (result.getOrNull() == null) null else runCatching {
                BeatTracker.estimate(PcmFile(PcmCache.file(song.id, "stem${Stem.DRUMS.ordinal}")))
            }.getOrNull()
            result.onFailure { SplitLog.add("Failed: $it") }
            SplitLog.end()
            main.post {
                result.getOrNull()?.let { Library.edit(song.id) { s ->
                    // keep a tempo you set yourself
                    val t = tempo?.takeIf { s.tempoSource != TempoSource.YOU }
                    s.copy(separated = true, bpm = t?.bpm ?: s.bpm, beatOffset = t?.offset ?: s.beatOffset,
                        tempoSource = if (t != null) TempoSource.DRUMS else s.tempoSource)
                }
                Prefs.phoneTested = true
                SongJobs.afterSplit(song.id) }
                SplitJob.running = null
                SplitJob.finished = result.fold(
                    onSuccess = { r ->
                        if (r == null) SplitJob.Finished(song.id, false, "Split cancelled.")
                        else SplitJob.Finished(song.id, true, "Split into 6 stems in ${formatEta(r.seconds)}. " +
                            "A 4-minute song would take about ${formatEta(r.fourMinutes)} on this phone.")
                    },
                    onFailure = { SplitJob.Finished(song.id, false, "The split failed: ${it.message ?: it}") })
                working = false
                if (lock.isHeld) lock.release()
                ServiceCompat.stopForeground(this, ServiceCompat.STOP_FOREGROUND_REMOVE)
                stopSelf()
            }
        }
        return START_NOT_STICKY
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
            if (working) getSystemService(NotificationManager::class.java).notify(1, note(text, value))
        }
    }

    private fun note(text: String, value: Float?): Notification =
        NotificationCompat.Builder(this, "split")
            .setSmallIcon(R.drawable.ic_split)
            .setContentTitle("Splitting your song")
            .setContentText(text)
            .setProgress(100, ((value ?: 0f) * 100).toInt(), value == null)
            .setOngoing(true)
            .setOnlyAlertOnce(true)
            .setContentIntent(PendingIntent.getActivity(this, 0, Intent(this, MainActivity::class.java), PendingIntent.FLAG_IMMUTABLE))
            .build()
}
