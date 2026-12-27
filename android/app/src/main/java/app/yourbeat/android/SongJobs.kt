package app.yourbeat.android

import androidx.compose.runtime.mutableStateMapOf

/** Work on a song that carries on if you leave its screen. Everything here is called on the main thread. */
object SongJobs {
    /** Songs whose chords are being worked out. */
    val chords = mutableStateMapOf<String, Unit>()
    val tempo = mutableStateMapOf<String, Unit>()

    /** What went wrong last, for the song's screen to show. */
    val problems = mutableStateMapOf<String, String>()

    fun findChords(id: String) {
        val song = Library.song(id) ?: return
        if (!song.separated || chords.put(id, Unit) != null) return
        Work.run({ ChordDetector.detect(PcmCache.open(song), song.frames, song.bpm, song.beatOffset) }) { r ->
            chords.remove(id)
            r.onSuccess { c -> Library.edit(id) { it.copy(chords = c) } }
                .onFailure { problems[id] = "Couldn't find the chords in this song." }
        }
    }

    fun findTempo(id: String) {
        val song = Library.song(id) ?: return
        if (tempo.put(id, Unit) != null) return
        val name = if (song.separated) "stem${Stem.DRUMS.ordinal}" else "original"
        Work.run({ BeatTracker.estimate(PcmCache.open(song, listOf(name)).single()) }) { r ->
            tempo.remove(id)
            val t = r.getOrNull()
            if (t == null) problems[id] = "Couldn't find a steady beat in this song. Tap along to set the tempo."
            else Library.edit(id) {
                it.copy(bpm = t.bpm, beatOffset = t.offset, tempoSource = if (song.separated) TempoSource.DRUMS else TempoSource.MIX)
            }
        }
    }

    /** Counts the splits of each song, so its screen knows to load the new stems. */
    val versions = mutableStateMapOf<String, Int>()

    fun afterSplit(id: String) {
        versions[id] = (versions[id] ?: 0) + 1
        ScoreStore(Library.dir(id)).clear()      // new stems, new written parts
        findChords(id)
    }
}
