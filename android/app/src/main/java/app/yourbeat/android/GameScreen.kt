package app.yourbeat.android

import android.Manifest
import android.content.pm.PackageManager
import android.view.HapticFeedbackConstants
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.foundation.Canvas
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.Check
import androidx.compose.material.icons.filled.DateRange
import androidx.compose.material.icons.filled.Star
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.geometry.CornerRadius
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Size
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.drawscope.rotateRad
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalView
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontStyle
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.core.content.ContextCompat
import kotlin.math.abs
import kotlin.math.max
import kotlin.math.min
import kotlin.math.roundToInt
import kotlin.random.Random

/** Colours that stay readable on a white panel. */
private val Good get() = if (Theme.light) Color(0xFF0E8A68) else Teal
private val Fair get() = if (Theme.light) Color(0xFF9A6B00) else Yellow

@OptIn(ExperimentalLayoutApi::class)
@Composable
fun GameCard(s: Session, song: Song) = Card("Game mode") {
    val context = LocalContext.current
    val game = s.game
    val stem = gameStems.firstOrNull { it.name == Prefs.gameStem } ?: Stem.GUITAR
    var refused by remember { mutableStateOf(false) }
    val ask = rememberLauncherForActivityResult(ActivityResultContracts.RequestPermission()) { ok -> refused = !ok; if (ok) game.start(context, stem) }

    Note("Play your part along with the song. YourBeat mutes it, listens through the mic and scores your timing${if (stem == Stem.DRUMS) "" else " and notes"}.")
    FlowRow(horizontalArrangement = Arrangement.spacedBy(8.dp), verticalArrangement = Arrangement.spacedBy(8.dp)) {
        for (x in gameStems) SmallButton(x.label, on = x == stem, enabled = game.state == Game.State.IDLE, color = Teal) { Prefs.gameStem = x.name }
    }
    song.best(stem)?.let { best ->
        val mine = song.takes.filter { it.stem == stem.label }
        val run = mine.mapNotNull { it.streak }.maxOrNull() ?: 0
        val days = Streaks.days(mine)
        Text("Your best on ${stem.label.lowercase()}: $best" + (if (run > 0) " · $run in a row" else "") + (if (days > 1) " · $days-day streak 🔥" else ""),
            fontWeight = FontWeight.Bold, fontSize = 14.sp)
    }
    when (game.state) {
        Game.State.IDLE -> {
            BigButton("Start a take", icon = Glyph.game, color = Teal, enabled = SplitJob.running?.songId != song.id) {
                if (ContextCompat.checkSelfPermission(context, Manifest.permission.RECORD_AUDIO) == PackageManager.PERMISSION_GRANTED) game.start(context, stem)
                else ask.launch(Manifest.permission.RECORD_AUDIO)
            }
            Note("Starts from the current position, with the A-B loop if it's on. Pause or reach the end to get your score. For the fairest score, use wired headphones so the mic mostly hears you.")
        }
        Game.State.LISTENING -> {
            KeepScreenOn()
            Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(10.dp)) {
                Icon(Glyph.mic, null, Modifier.size(22.dp), tint = Red)
                Canvas(Modifier.weight(1f).height(10.dp).semantics { contentDescription = "Mic level" }) {
                    s.frame.intValue        // redraws as the song plays
                    val r = CornerRadius(size.height / 2)
                    drawRoundRect(Well, cornerRadius = r)
                    drawRoundRect(Teal, size = Size(size.width * min(1f, game.level * 1.5f), size.height), cornerRadius = r)
                }
            }
            BigButton("Stop and score", icon = Glyph.stop, color = Red) { game.finish() }
        }
        Game.State.SCORING -> Busy("Scoring your take…")
    }
    if (refused) Note("Game mode needs the microphone. Allow it in the phone's Settings, under Apps, YourBeat, Permissions.", color = Red)
    game.problem?.let { Note(it, color = Red) }
}

/** The result of a take, over the whole screen. */
@Composable
fun ResultScreen(r: GameResult, onLoop: (IntRange) -> Unit, onClose: () -> Unit) = Box(Modifier.fillMaxSize().safeDrawingPadding()) {
    Column {
        TopBar("${r.stem.label} score", onClose) { SmallButton("Done", on = true, onClick = onClose) }
        Column(Modifier.weight(1f).verticalScroll(rememberScrollState()).padding(horizontal = 14.dp).padding(bottom = 24.dp), verticalArrangement = Arrangement.spacedBy(14.dp)) {
            Column(Modifier.fillMaxWidth(), horizontalAlignment = Alignment.CenterHorizontally) {
                Text("${r.score}", color = AccentText, fontSize = 76.sp, fontWeight = FontWeight.Black)
                Text(r.grade, fontSize = 22.sp, fontWeight = FontWeight.Bold)
                Text(r.quip, Modifier.padding(top = 6.dp), color = Muted, fontStyle = FontStyle.Italic, textAlign = TextAlign.Center)
            }
            r.records.forEach { RecordRow(it) }
            Row(Modifier.clip(RoundedCornerShape(14.dp)).background(Panel).padding(vertical = 12.dp)) {
                Stat("${r.timing}", "Timing")
                r.notes?.let { Stat("$it", "Notes") }
                Stat("${r.hits}/${r.expected}", "Hits")
                Stat("${r.streak}", "In a row", AccentText)
            }
            Card("How accurate each note was") { Accuracy(r) }
            Card("Your timing feel") { Feel(r) }
            if (r.parts.isNotEmpty()) Card("How each part of the song went") { Parts(r.parts) { onLoop(it); onClose() } }
            Card("Timing correction") {
                Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                    Text("${Prefs.gameOffset} ms", Modifier.weight(1f), fontWeight = FontWeight.Bold)
                    SmallButton("−", label = "10 ms less") { Prefs.gameOffset = max(-300, Prefs.gameOffset - 10) }
                    SmallButton("+", label = "10 ms more") { Prefs.gameOffset = min(300, Prefs.gameOffset + 10) }
                }
                Note("If you always land late or early by the same amount, for example with Bluetooth headphones, adjust this so it reads close to 0 ms next time.")
            }
        }
    }
    if (r.records.any { it.celebrates }) Confetti()
}

@Composable
private fun RecordRow(r: GameRecord) {
    val shape = RoundedCornerShape(14.dp)
    val icon = when (r.kind) {
        GameRecord.Kind.BEST_SCORE, GameRecord.Kind.FIRST_TAKE -> Glyph.trophy
        GameRecord.Kind.BEST_EVER -> Icons.Default.Star
        GameRecord.Kind.BEST_STREAK -> Glyph.flame
        GameRecord.Kind.BEST_TIMING -> Glyph.metronome
        GameRecord.Kind.BEST_NOTES -> Glyph.note
        GameRecord.Kind.FLAWLESS -> Icons.Default.Check
        GameRecord.Kind.DAY_STREAK -> Icons.Default.DateRange
    }
    Row(Modifier.fillMaxWidth().clip(shape).background(if (r.celebrates) Yellow.copy(alpha = 0.16f) else Panel)
        .border(1.dp, if (r.celebrates) Yellow.copy(alpha = 0.6f) else PanelEdge, shape).padding(12.dp),
        verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(12.dp)) {
        Icon(icon, null, Modifier.size(28.dp), tint = if (r.celebrates) Fair else Muted)
        Column { Text(r.title, fontWeight = FontWeight.Bold); Note(r.detail) }
    }
}

@Composable
private fun Accuracy(r: GameResult) {
    val rows = listOf(Triple("Perfect", r.perfect, Good), Triple("Good", r.good, Blue), Triple("OK", r.ok, Fair), Triple("Missed", r.missed, Red))
    val total = max(1, rows.sumOf { it.second })
    Row(Modifier.fillMaxWidth().height(16.dp).clip(RoundedCornerShape(6.dp)), horizontalArrangement = Arrangement.spacedBy(2.dp)) {
        for ((_, n, c) in rows) if (n > 0) Box(Modifier.weight(n.toFloat()).fillMaxHeight().background(c))
    }
    Row {
        for ((name, n, c) in rows) Column(Modifier.weight(1f), horizontalAlignment = Alignment.CenterHorizontally) {
            Text("$n", color = c, fontWeight = FontWeight.Bold, fontSize = 18.sp)
            Text(name, color = Muted, fontSize = 12.sp)
            Text("${n * 100 / total}%", color = Muted, fontSize = 12.sp)
        }
    }
    Note("Perfect is within 50 ms of the recording, Good within 100 ms, OK within 150 ms." +
        if (r.extras > 0) " Plus ${r.extras} extra note${if (r.extras == 1) "" else "s"} that weren't in the part." else "")
}

@Composable
private fun Feel(r: GameResult) {
    val total = max(1, r.early + r.onTime + r.late)
    Row(horizontalArrangement = Arrangement.spacedBy(6.dp)) {
        for ((name, n, c) in listOf(Triple("Early", r.early, Blue), Triple("On the beat", r.onTime, Good), Triple("Late", r.late, Orange)))
            Column(Modifier.weight(1f).clip(RoundedCornerShape(10.dp)).background(c.copy(alpha = 0.12f)).padding(vertical = 8.dp), horizontalAlignment = Alignment.CenterHorizontally) {
                Text("${n * 100 / total}%", color = c, fontWeight = FontWeight.Bold, fontSize = 18.sp)
                Text(name, color = Muted, fontSize = 12.sp)
            }
    }
    r.offsetMs?.let {
        Text(if (abs(it) < 15) "Your timing is right in the pocket." else if (it > 0) "On average you're $it ms behind the beat." else "On average you're ${-it} ms ahead of the beat.", fontSize = 14.sp)
    }
}

/** A meter for each part of the song, with the weakest one called out and a button to loop it. */
@Composable
private fun Parts(parts: List<PartScore>, onLoop: (IntRange) -> Unit) {
    val weakest = if (parts.size > 1) parts.minBy { it.overall }.takeIf { it.overall < 0.85 } else null
    parts.forEachIndexed { k, p ->
        if (k > 0) HorizontalDivider(color = PanelEdge)
        Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(8.dp)) {
            Text(p.name, fontWeight = FontWeight.Bold, maxLines = 1, overflow = TextOverflow.Ellipsis, modifier = Modifier.weight(1f, fill = false))
            if (p == weakest) Text("WORK ON THIS", Modifier.clip(CircleShape).background(Accent).padding(horizontal = 8.dp, vertical = 2.dp), color = Color.Black, fontWeight = FontWeight.Bold, fontSize = 11.sp)
            Spacer(Modifier.weight(0.01f))
            Text("${(p.overall * 100).roundToInt()}%", color = meterColor(p.overall), fontWeight = FontWeight.Bold, fontSize = 18.sp)
        }
        Meter("Timing", p.timing)
        p.notes?.let { Meter("Notes", it) }
        Row(verticalAlignment = Alignment.CenterVertically) {
            Note("${p.hits}/${p.expected} hits · ${p.streak} in a row · ${formatFrame(p.from)}–${formatFrame(p.to)}", Modifier.weight(1f))
            SmallButton("Loop it", icon = Glyph.repeat) { onLoop(p.from until p.to) }
        }
    }
    Note(if (parts.none { '–' in it.name }) "Parts come from your markers." else "Add markers (Verse, Chorus…) under Loop and markers to score each section by name.")
}

private fun meterColor(v: Double) = if (v >= 0.6) Good else if (v >= 0.4) Fair else Red

@Composable
private fun Meter(label: String, v: Double) = Row(verticalAlignment = Alignment.CenterVertically) {
    Text(label, Modifier.width(52.dp), color = Muted, fontSize = 12.sp)
    val color = meterColor(v)
    Canvas(Modifier.weight(1f).height(9.dp)) {
        val r = CornerRadius(size.height / 2)
        drawRoundRect(Well, cornerRadius = r)
        drawRoundRect(color, size = Size(max(size.height, size.width * v.toFloat()), size.height), cornerRadius = r)
        for (k in 1..3) drawRect(Color.Black.copy(alpha = 0.25f), Offset(size.width * k / 4, 0f), Size(1.dp.toPx(), size.height))
    }
    Text("${(v * 100).roundToInt()}", Modifier.width(32.dp), color = Muted, fontSize = 12.sp, textAlign = TextAlign.End)
}

/** A burst of confetti that falls once and fades. */
@Composable
private fun Confetti() {
    class Bit(val x: Float, val vx: Float, val vy: Float, val spin: Float, val size: Float, val color: Color, val delay: Float)
    fun within(a: Double, b: Double) = Random.nextDouble(a, b).toFloat()
    val bits = remember { List(120) {
        Bit(within(0.1, 0.9), within(-0.25, 0.25), within(-1.1, -0.5), within(-8.0, 8.0), within(6.0, 11.0), listOf(Pink, Orange, Blue, Yellow, Violet, Teal, Accent).random(), within(0.0, 0.35))
    } }
    var t by remember { mutableFloatStateOf(0f) }
    val view = LocalView.current
    LaunchedEffect(Unit) {
        view.performHapticFeedback(HapticFeedbackConstants.LONG_PRESS)
        val start = withFrameNanos { it }
        while (t < 4) withFrameNanos { t = (it - start) / 1e9f }
    }
    if (t < 4) Canvas(Modifier.fillMaxSize()) {
        for (b in bits) {
            val u = t - b.delay
            if (u <= 0) continue
            val at = Offset((b.x + b.vx * u) * size.width, size.height * (0.35f + (b.vy * u + 0.9f * u * u) * 0.5f))
            val w = b.size.dp.toPx()
            rotateRad(b.spin * u, at) { drawRect(b.color, at - Offset(w / 2, w / 4), Size(w, w / 2), alpha = (3.6f - u).coerceIn(0f, 1f)) }
        }
    }
}
