package app.yourbeat.android

import java.time.LocalDate
import java.time.ZoneId
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test

class ModelsTest {
    private fun song(name: String, artist: String? = null, bpm: Double? = null) = Song(name, name, 0, 44_100, emptyList(), artist = artist, bpm = bpm)

    @Test fun sortsTheWayPeopleDo() {
        val songs = listOf(song("Track 10", "b"), song("track 2"), song("Alpha", "A", 90.0))
        assertEquals(listOf("Alpha", "track 2", "Track 10"), LibrarySort.NAME.sort(songs).map { it.name })
        assertEquals(listOf("Alpha", "Track 10", "track 2"), LibrarySort.ARTIST.sort(songs).map { it.name })
        assertEquals("Alpha", LibrarySort.BPM.sort(songs).first().name)
    }

    @Test fun searchLooksEverywhere() {
        val s = song("Blue", "Some Band").copy(folder = "Setlist")
        assertEquals(listOf(true, true, true, false), listOf("BLUE", " band ", "setl", "red").map(s::matches))
    }

    @Test fun soloBeatsMute() {
        val s = MixState(mute = List(6) { it == 1 }, vol = List(6) { 0.5f })
        assertEquals(listOf(.5f, 0f, .5f, .5f, .5f, .5f), s.gains)
        assertEquals(listOf(0f, .5f, 0f, 0f, 0f, 0f), s.copy(solo = List(6) { it == 1 }).gains)
    }

    @Test fun savedMixesDescribeAndApplyThemselves() {
        val m = SavedMix("Practice", MixState(mute = List(6) { it == Stem.DRUMS.ordinal }, tempo = 0.8f, semis = -1, countIn = 4))
        assertEquals("no drums · 80% speed · -1 semitones · count-in 4", m.summary())
        assertEquals("full mix", SavedMix("x", MixState()).summary())
        val now = MixState(loopA = 5, loopB = 50, loopOn = true, metroVol = 0.2f)
        val then = m.applyTo(now, hasTempo = true)
        assertEquals(5 until 50, then.loop)
        assertEquals(0.8f, then.tempo)
        assertEquals(0.2f, then.metroVol)
    }

    @Test fun tapsMakeATempo() {
        val t = TapTempo()
        assertNull(t.tap(0))
        assertNull(t.tap(500))
        assertEquals(120.0, t.tap(1000)!!, 0.01)
        assertNull(t.tap(9000))      // a new start after a pause
    }

    @Test fun streaksCountDays() {
        val today = LocalDate.of(2026, 3, 10)
        fun take(d: Long) = GameTake(today.minusDays(d).atTime(12, 0).atZone(ZoneId.systemDefault()).toInstant().toEpochMilli(), "Guitar", 50, 50)
        assertEquals(3, Streaks.days(listOf(take(0), take(1), take(2), take(4)), today))
        assertEquals(2, Streaks.days(listOf(take(1), take(2)), today))
        assertEquals(0, Streaks.days(listOf(take(2)), today))
    }
}
