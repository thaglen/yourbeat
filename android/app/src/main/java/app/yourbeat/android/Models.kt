package app.yourbeat.android

import java.time.LocalDate
import java.util.UUID
import kotlin.math.abs
import kotlin.math.roundToInt
import kotlinx.serialization.Serializable

@Serializable
data class Marker(val frame: Int, val label: String, val id: String = UUID.randomUUID().toString())

/** One scored take in game mode. */
@Serializable
data class GameTake(val date: Long, val stem: String, val score: Int, val timing: Int, val notes: Int? = null, val streak: Int? = null)

@Serializable
data class MixState(
    val vol: List<Float> = List(6) { 1f },
    val mute: List<Boolean> = List(6) { false },
    val solo: List<Boolean> = List(6) { false },
    val tempo: Float = 1f,
    val semis: Int = 0,
    val loopA: Int? = null,
    val loopB: Int? = null,
    val loopOn: Boolean = false,
    val metroOn: Boolean = false,
    val metroVol: Float = 0.6f,
    val countIn: Int = 0,
) {
    /** Level of each stem after mute and solo. */
    val gains: List<Float>
        get() = if (solo.any { it }) List(6) { if (solo[it]) vol[it] else 0f } else List(6) { if (mute[it]) 0f else vol[it] }

    val loop: IntRange? get() = if (loopOn && loopA != null && loopB != null && loopB > loopA) loopA until loopB else null
}

/** A named mix. Its state is a copy of the song's at the moment it was saved. */
@Serializable
data class SavedMix(val name: String, val state: MixState, val id: String = UUID.randomUUID().toString()) {
    fun summary(): String {
        fun names(on: List<Boolean>) = Stem.display.filter { on[it.ordinal] }.joinToString(", ") { it.label.lowercase() }
        val parts = ArrayList<String>()
        if (state.solo.any { it }) parts += "only " + names(state.solo) else if (state.mute.any { it }) parts += "no " + names(state.mute)
        if (abs(state.tempo - 1) > 0.001) parts += "${(state.tempo * 100).roundToInt()}% speed"
        if (state.semis != 0) parts += (if (state.semis > 0) "+" else "") + "${state.semis} semitones"
        state.loop?.let { parts += "loop ${formatFrame(it.first)}–${formatFrame(it.last)}" }
        if (state.countIn > 0) parts += "count-in ${state.countIn}"
        return parts.joinToString(" · ").ifEmpty { "full mix" }
    }

    /** This mix applied over the current state. A mix saved without a loop leaves the current loop alone. */
    fun applyTo(now: MixState, hasTempo: Boolean) = state.copy(
        loopA = state.loopA ?: now.loopA, loopB = if (state.loopA != null) state.loopB else now.loopB,
        loopOn = if (state.loopA != null) state.loopOn else now.loopOn,
        metroOn = if (hasTempo) state.metroOn else now.metroOn, metroVol = now.metroVol)
}

/** Where a song's tempo came from. */
enum class TempoSource { MIX, DRUMS, YOU }

@Serializable
data class Song(
    val id: String,
    val name: String,
    val createdAt: Long,
    val frames: Int,
    val peaks: List<Float>,
    val separated: Boolean = false,
    val state: MixState = MixState(),
    val artist: String? = null,
    val folder: String? = null,
    val favorite: Boolean = false,
    val lastOpened: Long? = null,
    val bpm: Double? = null,
    val beatOffset: Int = 0,
    val beatsPerBar: Int = 4,
    val tempoSource: TempoSource? = null,
    val markers: List<Marker> = emptyList(),
    val mixes: List<SavedMix> = emptyList(),
    val chords: List<ChordEvent>? = null,
    val lyrics: String? = null,
    val lyricTimes: List<Int>? = null,          // start frame of each line, once synced
    val lyricsByAI: Boolean = false,            // written from the vocals, not typed in
    val lyricsEdited: Boolean = false,          // changed by the user since they were written or pasted
    val lyricsWritten: String? = null,          // the version written from the vocals, so edits can be undone
    val lyricsWrittenTimes: List<Int>? = null,
    val takes: List<GameTake> = emptyList(),
    val credit: String? = null,                 // demo songs: the attribution their license asks for
) {
    val seconds: Double get() = frames / SAMPLE_RATE.toDouble()

    /** Non-empty lyric lines, trimmed. */
    val lyricLines: List<String> get() = lyrics.orEmpty().lines().map { it.trim() }.filter { it.isNotEmpty() }

    fun best(stem: Stem) = takes.filter { it.stem == stem.label }.maxOfOrNull { it.score }

    val click: ClickTrack? get() = bpm?.let { ClickTrack(it, beatOffset, beatsPerBar) }
}

fun formatFrame(frame: Int, tenths: Boolean = false) = formatTime(frame / SAMPLE_RATE.toDouble(), tenths)

enum class LibrarySort(val label: String) {
    ADDED("Recently added"), OPENED("Recently opened"), NAME("Name"), ARTIST("Artist"), BPM("Tempo (BPM)");

    fun sort(songs: List<Song>): List<Song> = when (this) {
        ADDED -> songs.sortedByDescending { it.createdAt }
        OPENED -> songs.sortedByDescending { it.lastOpened ?: it.createdAt }
        NAME -> songs.sortedWith(byName)
        ARTIST -> songs.sortedWith(compareBy<Song> { it.artist == null }.thenBy(natural) { it.artist.orEmpty() }.then(byName))
        BPM -> songs.sortedBy { it.bpm ?: 999.0 }
    }

    companion object {
        /** Case doesn't matter, and "Track 2" comes before "Track 10". */
        val natural = Comparator<String> { a, b ->
            val x = split(a)
            val y = split(b)
            for (i in 0 until minOf(x.size, y.size)) {
                val p = x[i].toBigIntegerOrNull()
                val q = y[i].toBigIntegerOrNull()
                val c = if (p != null && q != null) p.compareTo(q) else x[i].compareTo(y[i])
                if (c != 0) return@Comparator c
            }
            x.size - y.size
        }
        private val pieces = Regex("\\d+|\\D+")
        private fun split(s: String) = pieces.findAll(s.lowercase()).map { it.value }.toList()
        private val byName = compareBy<Song, String>(natural) { it.name }
    }
}

/** What the song list shows: everything, a quick filter, or a folder. */
sealed interface LibraryFilter {
    data object All : LibraryFilter
    data object Favorites : LibraryFilter
    data object Split : LibraryFilter
    data object NotSplit : LibraryFilter
    data class Folder(val name: String) : LibraryFilter

    val label: String
        get() = when (this) { All -> "All"; Favorites -> "Favorites"; Split -> "Split"; NotSplit -> "Not split"; is Folder -> name }

    fun matches(s: Song) = when (this) {
        All -> true
        Favorites -> s.favorite
        Split -> s.separated
        NotSplit -> !s.separated
        is Folder -> s.folder == name
    }
}

fun Song.matches(search: String): Boolean {
    val q = search.trim()
    return q.isEmpty() || listOf(name, artist, folder).any { it?.contains(q, ignoreCase = true) == true }
}

/** Taps on the Tap button turned into a tempo. */
class TapTempo {
    private val taps = ArrayDeque<Long>()

    /** Returns the BPM once there are three taps less than 3 seconds old. */
    fun tap(nowMs: Long): Double? {
        while (taps.isNotEmpty() && nowMs - taps.first() >= 3000) taps.removeFirst()
        taps.addLast(nowMs)
        return if (taps.size < 3) null else 60_000.0 * (taps.size - 1) / (nowMs - taps.first())
    }
}

object Streaks {
    /** Days in a row, ending today or yesterday, with at least one take. */
    fun days(takes: List<GameTake>, today: LocalDate = LocalDate.now()): Int {
        val played = takes.mapTo(HashSet()) { day(it.date) }
        var d = if (today in played) today else today.minusDays(1)
        var n = 0
        while (d in played) { n++; d = d.minusDays(1) }
        return n
    }

    fun day(ms: Long): LocalDate = java.time.Instant.ofEpochMilli(ms).atZone(java.time.ZoneId.systemDefault()).toLocalDate()
}
