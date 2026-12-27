package app.yourbeat.android

import android.content.Context
import android.content.Intent
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateMapOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import androidx.core.content.ContextCompat
import java.util.concurrent.ConcurrentHashMap

/** Writing lyrics from the vocals, in the same background service as splitting. The state changes on the main thread only. */
object LyricsJob {
    data class Running(val text: String, val progress: Float?)

    /** Songs whose lyrics are being written or waiting their turn. */
    val running = mutableStateMapOf<String, Running>()

    /** Why a song's lyrics couldn't be written, for its screen to show. */
    val problems = mutableStateMapOf<String, String>()

    /** A song that was just split, whose lyrics could be written if the user agrees to download the model. */
    var offer by mutableStateOf<String?>(null)

    private val cancelled: MutableSet<String> = ConcurrentHashMap.newKeySet()

    val ready get() = LyricsFile.entries.all(ModelStore::ready)

    fun start(context: Context, id: String) {
        if (id in running) return
        queued(id)
        ContextCompat.startForegroundService(context, Intent(context, SplitService::class.java).putExtra("lyrics", id))
    }

    fun queued(id: String) {
        cancelled -= id
        problems.remove(id)
        running[id] = Running("Getting ready…", null)
    }

    fun cancel(id: String) { cancelled += id; running[id]?.let { running[id] = it.copy(text = "Stopping…") } }
    fun isCancelled(id: String) = id in cancelled

    /** Writes the lyrics. Runs on the service's thread, and returns null if it was cancelled. */
    fun write(song: Song, report: (String, Float?) -> Unit): List<LyricLine>? {
        val stop = { song.id in cancelled }
        report("Preparing the vocals…", null)
        val audio = LyricsWriter.prepare(PcmCache.open(song, listOf("stem${Stem.VOCALS.ordinal}")).single())
            ?: throw LyricsProblem("This song has almost no vocals, so there are no lyrics to write.")
        val missing = LyricsFile.entries.filterNot(ModelStore::ready)
        val need = missing.sumOf { it.size } + 50_000_000
        val space = PcmCache.root.usableSpace
        if (missing.isNotEmpty() && space < need) throw LyricsProblem("Not enough free storage. The lyrics model needs ${need / 1_000_000} MB and ${space / 1_000_000} MB is free.")
        var last = 0L
        for (m in missing) {
            val before = LyricsFile.entries.filter(ModelStore::ready).sumOf { it.size }
            val total = LyricsFile.entries.sumOf { it.size }
            ModelStore.ensure(m, { p ->
                val now = System.currentTimeMillis()
                if (now - last > 300) {
                    last = now
                    val done = before + (p * m.size).toLong()
                    report("Downloading the lyrics model (one time only): ${done / 1_000_000} of ${LyricsFile.MB} MB", done / total.toFloat())
                }
            }, stop)
            if (stop()) return null
        }
        report("Starting the lyrics model…", null)
        val heard = Whisper(ModelStore.dir, Device.splitThreads()).use { w ->
            w.transcribe(audio, { k, n -> report("Listening to the vocals: phrase group $k of $n", (k - 1f) / n) }, stop)
        }
        if (stop()) return null
        return LyricsWriter.lines(heard, audio).ifEmpty { throw LyricsProblem("No words could be made out in the vocals. You can paste the lyrics instead.") }
    }
}
