package app.yourbeat.android

import androidx.compose.foundation.ExperimentalFoundationApi
import androidx.compose.foundation.background
import androidx.compose.foundation.combinedClickable
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.Edit
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.alpha
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Brush
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.text.SpanStyle
import androidx.compose.ui.text.buildAnnotatedString
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.text.withStyle
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import kotlin.math.ceil
import kotlin.math.max
import kotlin.math.min

/** What the karaoke screen shows at one moment. */
data class KaraokeMoment(
    /** The line being sung, or the first one before it starts. */
    val line: Int,
    /** How many of its words are lit. */
    val lit: Int,
    val started: Boolean,
    /** Dots left in the countdown to the next line, or null when there's no long wait. */
    val dots: Int?) {
    companion object {
        /** [speed] is how fast the song is playing. */
        fun at(frame: Int, times: List<Int>, lines: List<String>, speed: Float): KaraokeMoment {
            fun wait(to: Int) = (to - frame) / SAMPLE_RATE.toDouble() / max(0.25f, speed)
            fun dots(sec: Double) = (0 until 4).count { sec > 3 - it }
            val cur = min(times.indexOfLast { it <= frame }, lines.size - 1)
            if (cur < 0) return KaraokeMoment(0, 0, false, dots(wait(times[0])))
            val words = LyricsWriter.singable(lines[cur]).size
            val next = if (cur + 1 < min(times.size, lines.size)) times[cur + 1] else null
            // a line is usually sung in well under the time to the next one
            val sung = min((next ?: (times[cur] + 6 * SAMPLE_RATE)) - times[cur], ((words * 0.42 + 0.8) * SAMPLE_RATE).toInt())
            val part = min(1.0, (frame - times[cur]) / max(1, sung).toDouble())
            return KaraokeMoment(cur, ceil(part * words).toInt(), true, next?.let(::wait)?.takeIf { part >= 1 && it > 4 }?.let(::dots))
        }
    }
}

/** Big synced lyrics whose words fill in as they're sung, with the vocals on, quiet or off. */
@Composable
fun KaraokeScreen(s: Session, song: Song, onClose: () -> Unit) = StageScreen(
    Modifier.background(Color.Black)
        .background(Brush.verticalGradient(listOf(Color(0xFF1A0F1F), Color.Black, Color(0xFF0D1420))))
        .background(Brush.radialGradient(listOf(Pink.copy(alpha = 0.2f), Color.Transparent)))) {
    val frame = heardFrame(s.player)
    var editLine by remember { mutableStateOf<Int?>(null) }
    val lines = song.lyricLines
    val times = song.lyricTimes?.takeIf { it.isNotEmpty() }
    val size = Prefs.karaokeText

    StageTitle(song.name, song.artist, "Close karaoke", onClose) {
        if (song.separated) {
            val v = Stem.VOCALS.ordinal
            val level = song.state.gains[v]
            var open by remember { mutableStateOf(false) }
            Box {
                StagePill(if (level == 0f) "Vocals off" else if (level < 0.5f) "Guide" else "Vocals on", Glyph.mic, level == 0f, Pink) { open = true }
                DropdownMenu(open, { open = false }, containerColor = Color(0xFF1E252E)) {
                    for ((to, label) in listOf(0f to "Vocals off (karaoke)", 0.2f to "Guide vocals (quiet)", 1f to "Vocals on")) DropdownMenuItem({ Text(label, color = Color.White) }, {
                        open = false
                        s.mix { st -> if (to == 0f) st.copy(mute = st.mute.with(v, true), solo = st.solo.with(v, false)) else st.copy(mute = st.mute.with(v, false), vol = st.vol.with(v, to)) }
                    })
                }
            }
        }
        StageButton(Icons.Default.Edit, "Edit lyrics") { editLine = song.lyricAt(frame.value) ?: 0 }
    }
    Box(Modifier.weight(1f).fillMaxWidth(), contentAlignment = Alignment.Center) {
        when {
            lines.isEmpty() -> Column(horizontalAlignment = Alignment.CenterHorizontally, verticalArrangement = Arrangement.spacedBy(14.dp)) {
                Icon(Glyph.mic, null, Modifier.size(56.dp), tint = Pink)
                Text("No lyrics yet", fontSize = 22.sp, fontWeight = FontWeight.Bold)
                Text(if (song.separated) "Close this and use Write from vocals on the Lyrics card, or paste them in."
                    else "Split the song, then YourBeat can write the lyrics from the vocals. You can also paste them in.",
                    color = Color.White.copy(alpha = 0.7f), textAlign = TextAlign.Center)
                StagePill("Paste or type lyrics", Glyph.quote, true, Pink) { editLine = 0 }
            }
            times != null -> Synced(s.player, lines, times, frame, size) { editLine = it }
            else -> Column(Modifier.verticalScroll(rememberScrollState()).padding(vertical = 20.dp), verticalArrangement = Arrangement.spacedBy((size / 2).dp),
                horizontalAlignment = Alignment.CenterHorizontally) {
                lines.forEachIndexed { i, l -> Line(l, 0, size * 0.75f, onHold = { editLine = i }) }
                Text("These lyrics aren't synced yet. Use Sync on the Lyrics card to follow along line by line.", color = Color.White.copy(alpha = 0.5f),
                    fontSize = 13.sp, textAlign = TextAlign.Center)
            }
        }
    }
    StageProgress(song, frame, Pink, s.player::seek)
    StageTransport(s.player, Pink,
        before = { StageText("A", "Smaller text", 13) { Prefs.karaokeText = max(22, size - 4) } },
        after = { StageText("A", "Bigger text", 22) { Prefs.karaokeText = min(60, size + 4) } })
    editLine?.let { LyricsEditor(s, song, startInText = lines.isEmpty(), focus = it) { editLine = null } }
}

@Composable
private fun Synced(player: Player, lines: List<String>, times: List<Int>, frame: State<Int>, size: Int, onEdit: (Int) -> Unit) {
    val now by remember(lines, times) { derivedStateOf { KaraokeMoment.at(frame.value, times, lines, player.speed) } }
    fun jump(i: Int) { times.getOrNull(i)?.let(player::seek) }
    val cur = now.line
    Column(Modifier.fillMaxWidth(), horizontalAlignment = Alignment.CenterHorizontally, verticalArrangement = Arrangement.spacedBy((size * 0.45f).dp)) {
        if (cur > 0) Line(lines[cur - 1], Int.MAX_VALUE, size * 0.6f, Modifier.alpha(0.35f), { jump(cur - 1) }, { onEdit(cur - 1) })
        if (!now.started) now.dots?.let { Dots("GET READY", it) }
        Line(lines[cur], now.lit, size.toFloat(), Modifier.alpha(if (now.started) 1f else 0.6f), { jump(cur) }, { onEdit(cur) })
        if (now.started) now.dots?.let { Dots("INSTRUMENTAL", it) }
        for (i in cur + 1..min(cur + 2, lines.size - 1))
            Line(lines[i], 0, size * 0.62f, Modifier.alpha(if (i == cur + 1) 0.6f else 0.3f), { jump(i) }, { onEdit(i) })
        Text("Tap a line to jump to it. Touch and hold a line to fix it.", color = Color.White.copy(alpha = 0.4f), fontSize = 12.sp)
    }
}

@Composable
private fun Dots(label: String, on: Int) = Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(10.dp)) {
    Text(label, color = Color.White.copy(alpha = 0.6f), fontWeight = FontWeight.Bold, fontSize = 12.sp)
    for (k in 0 until 4) Box(Modifier.size(10.dp).clip(CircleShape).background(if (k >= 4 - on) Pink else Color.White.copy(alpha = 0.18f)))
}

@OptIn(ExperimentalFoundationApi::class)
@Composable
private fun Line(text: String, lit: Int, size: Float, modifier: Modifier = Modifier, onTap: () -> Unit = {}, onHold: () -> Unit) = Text(
    buildAnnotatedString {
        LyricsWriter.singable(text).forEachIndexed { k, w ->
            if (k > 0) append(" ")
            withStyle(SpanStyle(color = if (k < lit) Pink else Color.White)) { append(w) }
        }
    },
    modifier.combinedClickable(onLongClickLabel = "Edit this line", onLongClick = onHold, onClick = onTap),
    fontSize = size.sp, lineHeight = (size * 1.15f).sp, fontWeight = FontWeight.Black, textAlign = TextAlign.Center, maxLines = 4, overflow = TextOverflow.Ellipsis)
