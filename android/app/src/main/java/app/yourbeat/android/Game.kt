package app.yourbeat.android

import kotlin.math.abs
import kotlin.math.max
import kotlin.math.min
import kotlin.math.roundToInt
import kotlin.math.sqrt
import kotlin.random.Random

// Game mode scoring. You pick an instrument, YourBeat mutes that part and listens through the mic while you play it.
// Afterwards it compares what the mic heard with the separated stem for that instrument:
//  - timing: note and hit onsets in your playing against onsets in the stem;
//  - notes (pitched instruments): the pitch classes you played against the stem's.
// Onsets that only match the backing track (the speaker heard by the mic) are ignored. No Android dependencies.

/** How you did in one part of the song: a marker section, or an equal slice when there are no markers. */
data class PartScore(
    val name: String, val from: Int, val to: Int,
    /** From 0 to 1. */
    val timing: Double,
    /** From 0 to 1, or null for drums or when too little was heard. */
    val notes: Double?,
    val hits: Int, val expected: Int,
    /** The longest run of hits inside this part. */
    val streak: Int) {
    val overall get() = blend(timing, notes)

    companion object { fun blend(timing: Double, notes: Double?) = if (notes == null) timing else 0.6 * timing + 0.4 * notes }
}

data class GameResult(
    val stem: Stem,
    val score: Int,
    val timing: Int,
    val notes: Int?,         // null for drums
    val hits: Int,
    val expected: Int,
    val extras: Int = 0,
    /** Average distance from the recording. Positive means late. */
    val offsetMs: Int? = null,
    val streak: Int = 0,     // most notes hit in a row
    val perfect: Int = 0,    // within 50 ms
    val good: Int = 0,       // within 100 ms
    val ok: Int = 0,         // within 150 ms
    val early: Int = 0,      // more than 25 ms early
    val late: Int = 0,       // more than 25 ms late
    val parts: List<PartScore> = emptyList(),
    val records: List<GameRecord> = emptyList(),
    val quip: String = "") {
    val missed get() = max(0, expected - hits)
    val onTime get() = max(0, hits - early - late)
    val grade get() = when {
        score >= 90 -> "Outstanding"
        score >= 75 -> "Great"
        score >= 60 -> "Good"
        score >= 40 -> "Getting there"
        else -> "Keep practicing"
    }
}

/** What the song was doing at one moment of a take: [frame] was heard at [nanos] on the system clock. */
class Heard(val nanos: Long, val frame: Int, val speed: Float)

/** A stretch of the song that played without a jump: song frames [from] until [to] began at mic time [start], in seconds. */
data class Piece(val from: Int, val to: Int, val start: Double, val speed: Double) {
    val end get() = start + (to - from) / SAMPLE_RATE.toDouble() / speed
}

object GameScorer {
    /**
     * Works out which part of the song was heard when, from positions noted during the take. A loop, a seek or a pause
     * starts a new piece. [zero] is when the recording began.
     */
    fun pieces(heard: List<Heard>, zero: Long): List<Piece> {
        val out = ArrayList<Piece>()
        val run = ArrayList<Heard>()
        var mean = 0.0
        /** When the song's first frame would have been heard, given this moment. */
        fun origin(h: Heard) = (h.nanos - zero) / 1e9 - h.frame / (SAMPLE_RATE * h.speed.toDouble())
        fun flush() {
            if (run.size > 1 && run.last().frame - run[0].frame > SAMPLE_RATE / 2) {
                val o = run.map(::origin).sorted()[run.size / 2]
                val v = run[0].speed.toDouble()
                out.add(Piece(run[0].frame, run.last().frame, o + run[0].frame / (SAMPLE_RATE * v), v))
            }
            run.clear()
        }
        for (h in heard) {
            val o = origin(h)
            if (run.isNotEmpty() && (abs(o - mean) > 0.04 || h.speed != run[0].speed)) flush()
            run.add(h)
            mean = if (run.size == 1) o else mean + (o - mean) / min(run.size, 25)
        }
        flush()
        return out
    }

    /** [stems] are the song's six stems and [mic] the recording, both at [SAMPLE_RATE]. */
    fun score(stem: Stem, stems: List<PcmSource>, mic: PcmSource, pieces: List<Piece>, semitones: Int, markers: List<Marker>): GameResult {
        if (mic.frames < 2 * SAMPLE_RATE) throw GameProblem("The take was too short to score. Play for at least a few seconds.")
        if (pieces.isEmpty()) throw GameProblem("Nothing played during the take.")
        val lo = pieces.minOf { it.from }
        val hi = pieces.maxOf { it.to }
        val target = Onsets.features(listOf(stems[stem.ordinal]), lo, hi - lo)
        val backing = Onsets.features(stems.filterIndexed { i, _ -> i != stem.ordinal }, lo, hi - lo)
        val played = Onsets.features(listOf(mic), 0, mic.frames)

        // the song's onsets in mic time, through each piece
        class At(val mic: Double, val frame: Int)
        fun inMicTime(onsets: List<Double>) = pieces.flatMap { p ->
            onsets.map { lo + (it * SAMPLE_RATE).toInt() }.filter { it >= p.from && it < p.to }.map { At(p.start + (it - p.from) / SAMPLE_RATE.toDouble() / p.speed, it) }
        }.sortedBy { it.mic }
        val expected = inMicTime(Onsets.find(target, 0.08f))
        val bleed = inMicTime(Onsets.find(backing, 0.08f)).map { it.mic }
        if (!audible(played)) throw GameProblem("YourBeat couldn't hear you play. Move the phone closer to your instrument and try again.")
        val heard = Onsets.find(played, 0.12f).filter { getsLouder(played, it) }
        if (expected.isEmpty()) throw GameProblem("The ${stem.label.lowercase()} part is silent in this stretch of the song. Pick another instrument or another part of the song.")

        // timing: match each expected onset with the nearest mic onset that isn't taken yet
        val used = BooleanArray(heard.size)
        val quality = DoubleArray(expected.size)
        val offsets = ArrayList<Double>()
        expected.forEachIndexed { i, e ->
            val near = heard.indices.filter { !used[it] && abs(heard[it] - e.mic) <= 0.15 }.minByOrNull { abs(heard[it] - e.mic) } ?: return@forEachIndexed
            val d = abs(heard[near] - e.mic)
            used[near] = true
            quality[i] = if (d <= 0.05) 1.0 else if (d <= 0.1) 0.7 else 0.4
            offsets.add(heard[near] - e.mic)
        }
        // extra notes match neither your part nor the backing
        val extras = heard.indices.count { j -> !used[j] && bleed.none { abs(it - heard[j]) < 0.08 } }
        val timing = max(0.0, quality.average() - min(0.2, extras * 0.2 / expected.size))

        // notes: compare pitch classes where the stem is playing
        class Match(val frame: Int, val like: Double)
        val matches = ArrayList<Match>()
        if (stem != Stem.DRUMS) {
            val loud = (target.rms.maxOrNull() ?: 0f) * 0.1f
            for (f in played.chroma.indices step 4) {
                val t = f * played.hopSec
                val p = pieces.firstOrNull { t >= it.start && t < it.end } ?: continue
                val frame = p.from + ((t - p.start) * p.speed * SAMPLE_RATE).toInt()
                val k = ((frame - lo) / SAMPLE_RATE.toDouble() / target.hopSec).toInt()
                if (k in target.chroma.indices && target.rms[k] > loud) matches.add(Match(frame, likeness(target.chroma[k], played.chroma[f], semitones)))
            }
        }
        fun mark(m: List<Match>, least: Int) = if (m.size < least) null else ((m.sumOf { it.like } / m.size - 0.35) / 0.5).coerceIn(0.0, 1.0)
        val notes = mark(matches, 10)

        val parts = parts(expected.minOf { it.frame }, expected.maxOf { it.frame } + 1, markers).mapNotNull { (name, from, to) ->
            val mine = expected.indices.filter { expected[it].frame in from until to }
            if (mine.isEmpty()) return@mapNotNull null
            val q = mine.map { quality[it] }
            PartScore(name, from, to, q.average(), if (notes == null) null else mark(matches.filter { it.frame in from until to }, 4),
                q.count { it > 0 }, q.size, longestRun(q))
        }
        return GameResult(stem,
            score = (PartScore.blend(timing, notes) * 100).roundToInt(), timing = (timing * 100).roundToInt(), notes = notes?.let { (it * 100).roundToInt() },
            hits = offsets.size, expected = expected.size, extras = extras, offsetMs = if (offsets.isEmpty()) null else (offsets.average() * 1000).roundToInt(),
            streak = longestRun(quality.asList()),
            perfect = quality.count { it == 1.0 }, good = quality.count { it == 0.7 }, ok = quality.count { it == 0.4 },
            early = offsets.count { it < -0.025 }, late = offsets.count { it > 0.025 }, parts = parts)
    }

    /** Whether a recording has playing in it, not only the steady noise of a quiet room. */
    private fun audible(f: Features): Boolean {
        val s = f.body.sorted()
        return f.rms.sorted()[s.size * 95 / 100] > 0.001f && s[s.size * 95 / 100] > 1.4f * s[s.size / 10]
    }

    /** A played note makes the sound louder, which the ripples in background noise don't. */
    private fun getsLouder(f: Features, at: Double): Boolean {
        val i = (at / f.hopSec).toInt()
        var before = Float.MAX_VALUE
        var after = 0f
        for (k in max(0, i - 8)..min(f.rms.size - 1, i - 1)) before = min(before, f.body[k])
        for (k in i..min(f.rms.size - 1, i + 6)) after = max(after, f.body[k])
        return after > 1.15f * before
    }

    private fun longestRun(quality: List<Double>): Int {
        var best = 0
        var run = 0
        for (q in quality) { run = if (q > 0) run + 1 else 0; best = max(best, run) }
        return best
    }

    /** How alike two sets of pitch classes are, with the song's moved by [semitones]. */
    private fun likeness(song: FloatArray, mic: FloatArray, semitones: Int): Double {
        var dot = 0.0
        var a = 0.0
        var b = 0.0
        for (i in 0 until 12) {
            val s = song[Math.floorMod(i - semitones, 12)]
            dot += s * mic[i]
            a += s * s
            b += mic[i] * mic[i]
        }
        return if (a * b > 0) dot / sqrt(a * b) else 0.0
    }

    /**
     * The parts of the song to score separately: your markers if the take covers two or more sections, otherwise
     * equal slices of about 15 seconds (2 to 8 of them).
     */
    fun parts(lo: Int, hi: Int, markers: List<Marker>): List<Triple<String, Int, Int>> {
        val sorted = markers.sortedBy { it.frame }
        val inside = sorted.filter { it.frame > lo && it.frame < hi }
        if (sorted.any { it.frame < hi }) {
            val out = ArrayList<Triple<String, Int, Int>>()
            val first = inside.firstOrNull()?.frame ?: hi
            if (inside.isEmpty() || first - lo > SAMPLE_RATE) out.add(Triple(sorted.lastOrNull { it.frame <= lo }?.label ?: "Intro", lo, first))
            inside.forEachIndexed { k, m -> out.add(Triple(m.label, m.frame, inside.getOrNull(k + 1)?.frame ?: hi)) }
            if (out.size >= 2) {
                // the same section name twice (Chorus, Chorus) gets a number
                val seen = HashMap<String, Int>()
                return out.map { p -> if (out.count { it.first == p.first } == 1) p else p.copy(first = "${p.first} ${seen.merge(p.first, 1, Int::plus)}") }
            }
        }
        val n = ((hi - lo) / (15.0 * SAMPLE_RATE)).roundToInt().coerceIn(2, 8)
        fun at(k: Int) = lo + ((hi - lo).toLong() * k / n).toInt()
        return List(n) { Triple("${formatFrame(at(it))}–${formatFrame(at(it + 1))}", at(it), at(it + 1)) }
    }
}

class GameProblem(message: String) : Exception(message)

/** A personal best set by a take. */
data class GameRecord(val kind: Kind, val title: String, val detail: String) {
    enum class Kind { FIRST_TAKE, BEST_SCORE, BEST_EVER, BEST_STREAK, BEST_TIMING, BEST_NOTES, FLAWLESS, DAY_STREAK }

    /** Worth confetti. A first take is just the bar to beat. */
    val celebrates get() = kind != Kind.FIRST_TAKE
}

/** New records and funny lines for the result of a take. */
object GameFeedback {
    /** Compares a take with the earlier takes on this song and on every song with the same instrument. */
    fun records(r: GameResult, songTakes: List<GameTake>, allTakes: List<GameTake>, now: Long = System.currentTimeMillis()): List<GameRecord> {
        val part = r.stem.label.lowercase()
        val mine = songTakes.filter { it.stem == r.stem.label }
        val all = allTakes.filter { it.stem == r.stem.label }
        val out = ArrayList<GameRecord>()
        fun add(kind: GameRecord.Kind, title: String, detail: String) { out.add(GameRecord(kind, title, detail)) }
        if (mine.isEmpty()) add(GameRecord.Kind.FIRST_TAKE, "First $part take on this song", "${r.score} is the score to beat next time.")
        else {
            val best = mine.maxOf { it.score }
            if (r.score > best) add(GameRecord.Kind.BEST_SCORE, "New high score!", "${r.score}, up from $best. +${r.score - best}")
            val run = mine.mapNotNull { it.streak }.maxOrNull()
            if (run != null && r.streak > run && r.streak >= 5) add(GameRecord.Kind.BEST_STREAK, "Longest streak yet!", "${r.streak} notes in a row (was $run)")
            val timing = mine.maxOf { it.timing }
            if (r.timing > timing && r.score <= best) add(GameRecord.Kind.BEST_TIMING, "Best timing yet", "${r.timing}, up from $timing")
            val notes = mine.mapNotNull { it.notes }.maxOrNull()
            if (r.notes != null && notes != null && r.notes > notes && r.score <= best) add(GameRecord.Kind.BEST_NOTES, "Best notes yet", "${r.notes}, up from $notes")
        }
        // best on any song, once there's another song to compare with
        val ever = all.maxOfOrNull { it.score }
        if (ever != null && all.size > mine.size && r.score > ever) add(GameRecord.Kind.BEST_EVER, "Your best $part score ever", "Higher than any take on any song (was $ever)")
        if (r.expected >= 8 && r.missed == 0) add(GameRecord.Kind.FLAWLESS, "Flawless!", "You hit every single note: ${r.hits} of ${r.expected}")
        // the first take today that extends a run of days
        val today = Streaks.day(now)
        if (all.none { Streaks.day(it.date) == today }) {
            val days = Streaks.days(all + GameTake(now, r.stem.label, r.score, r.timing), today)
            if (days >= 2) add(GameRecord.Kind.DAY_STREAK, "$days days in a row", "You've played $part every day for $days days. Keep it going!")
        }
        return out
    }

    /** One line about the take: a cheer for a new record, otherwise a (hopefully) funny one. */
    fun quip(r: GameResult, random: Random = Random): String {
        if (r.records.any { it.celebrates }) return celebrate.random(random)
        val special = ArrayList<String>()
        val off = r.offsetMs ?: 0
        if (off > 45) special += dragging
        if (off < -45) special += rushing
        if (r.extras > max(4, r.expected / 3)) special += extras
        if (r.streak >= 25) special += "${r.streak} in a row? Your fingers have unionized and they're demanding encores."
        if (r.expected > 0 && r.hits * 10 < r.expected) special += silent
        val well = r.score >= 75
        when (r.stem) {
            Stem.DRUMS -> special += if (well) drumsGood else drumsBad
            Stem.VOCALS -> special += if (well) vocalsGood else vocalsBad
            Stem.BASS -> special += if (well) bassGood else bassBad
            else -> {}
        }
        val tier = when { r.score >= 90 -> legendary; well -> great; r.score >= 60 -> good; r.score >= 40 -> meh; else -> rough }
        return (if (special.isNotEmpty() && random.nextBoolean()) special else tier).random(random)
    }

    val celebrate = listOf(
        "New record! Somewhere, a crowd of thousands just went wild. (It was us. We're the crowd.)",
        "Personal best! Frame this one.",
        "You just beat the toughest opponent there is: yesterday's you.",
        "That's a new high. Call your mom, she'll want to know.",
        "Level up! Your practice amp is visibly proud.",
        "New personal best. The neighbors have stopped complaining and started requesting.",
        "Whoa. Somebody's been practicing. 🎉")
    private val legendary = listOf(
        "Are you sure you're not the original recording?",
        "That was so tight it squeaked.",
        "Somebody check the stage. It might be on fire.",
        "Okay, show-off. 🔥",
        "The band wants to know if you're free on Friday.",
        "Flawless enough to make the metronome jealous.")
    private val great = listOf(
        "Very nice! A couple of notes went for a walk, but they came back.",
        "Solid! The groove is strong with this one.",
        "That's gig-ready. Well, bar-gig-ready.",
        "You and the band were basically holding hands.",
        "Great take. Your future fans are warming up.")
    private val good = listOf(
        "Not bad at all! The song recognized you, mostly.",
        "Good stuff. A few notes were fashionably late.",
        "Respectable! Like a cover band that has rehearsed at least twice.",
        "Decent take. The tune survived, and so did you.",
        "You were in the same song as the band for most of it. That's the main thing.")
    private val meh = listOf(
        "Hey, the song and you are on speaking terms. That's a start.",
        "Some notes were great. Others were... jazz.",
        "That was a bold interpretation.",
        "Halfway there! The other half is just practice. And more practice.",
        "The vibe was right. The notes were on their way.")
    private val rough = listOf(
        "Were we playing the same song? Asking for a friend.",
        "Let's call that a warm-up. Nobody heard. Probably.",
        "Did you check that your instrument is plugged in?",
        "Every legend started somewhere. Usually right about here.",
        "Bold of you to play a different song at the same time.",
        "The good news: there's lots of room to improve! 😅")
    private val dragging = listOf(
        "You were a little behind the beat. Relaxed groove, or still finding your keys?",
        "Laid back... maybe a bit too laid back. The band left without you.",
        "Behind the beat on average. The drummer is tapping their watch.")
    private val rushing = listOf(
        "Somebody's in a hurry! The song will still be here, promise.",
        "Ahead of the beat. Did you have a bus to catch?",
        "Rushing! The band is trying to catch up with you.")
    private val extras = listOf(
        "Lots of bonus notes in there. Very generous of you.",
        "Some extra notes that weren't in the song. Improvising, were we?",
        "You added a few notes. The songwriter will be in touch.")
    private val silent = listOf(
        "Hello? Is this thing on? The mic barely heard you.",
        "Very quiet take. Stealth mode is impressive, but turn it up!")
    private val drumsGood = listOf("Your kick drum just applied for a job at a metronome factory.", "Those drums hit harder than a Monday morning.")
    private val drumsBad = listOf("The drums were... enthusiastic.", "Hit the drums, not the snooze button! 🥁")
    private val vocalsGood = listOf("Karaoke night is officially yours. 🎤", "Was that you or the record? Hard to tell!")
    private val vocalsBad = listOf("The shower acoustics will help, trust us.", "Brave singing. The neighbors' dog agreed, loudly.")
    private val bassGood = listOf("That bass was so deep it had its own zip code.", "Locked in with the drums. The rhythm section salutes you.")
    private val bassBad = listOf("Bass is the heartbeat of the band. This one needs a doctor.", "Nobody notices the bass. Except just now.")
}
