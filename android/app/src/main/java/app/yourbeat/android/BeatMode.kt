package app.yourbeat.android

import androidx.compose.foundation.Canvas
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.draw.drawBehind
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Size
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.drawscope.Stroke
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import kotlin.math.abs
import kotlin.math.ceil
import kotlin.math.floor
import kotlin.math.max
import kotlin.math.min
import kotlin.math.pow
import kotlin.math.roundToInt
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext

/** Where a moment falls in the bars of a song. */
data class Beat(val bar: Int, val inBar: Int, val phase: Double) {
    val down get() = inBar == 0

    companion object {
        /** Bars count from 1. Bar 0 is the pickup before the first downbeat. */
        fun at(frame: Int, bpm: Double, offset: Int, perBar: Int): Beat {
            val pos = (frame - offset) * bpm / 60 / SAMPLE_RATE
            val i = floor(pos).toInt()
            return Beat(if (i >= 0) i / perBar + 1 else 0, Math.floorMod(i, perBar), pos - i)
        }
    }
}

/** Note and hit onsets of a part, found once per song and part while the app runs. */
object Hits {
    private val found = HashMap<String, IntArray>()

    suspend fun of(song: Song, stem: Stem?, version: Int): IntArray {
        val key = "${song.id} ${stem?.ordinal} $version"
        return found[key] ?: withContext(Dispatchers.Default) {
            runCatching {
                val src = PcmCache.open(song, listOf(if (stem == null) "original" else "stem${stem.ordinal}"))
                Onsets.find(Onsets.features(src, 0, song.frames), 0.08f).map { (it * SAMPLE_RATE).toInt() }.toIntArray()
            }.getOrDefault(IntArray(0))
        }.also { found[key] = it }
    }
}

/**
 * A big pulse on every beat (the first beat of each bar stands out), the bar, section and chord, and a lane where the
 * hits of one part scroll towards a line and land on it as they sound.
 */
@Composable
fun BeatScreen(s: Session, song: Song, onClose: () -> Unit) {
    val frame = heardFrame(s.player)
    val bpm = song.bpm
    val perBar = max(1, song.beatsPerBar)
    val player = s.player
    val flash = Prefs.beatFlash
    fun beat() = Beat.at(frame.value, bpm!!, song.beatOffset, perBar)
    val pulse = if (bpm == null || !flash) Modifier else Modifier.drawBehind {
        if (!player.isPlaying) return@drawBehind
        val b = beat()
        drawRect((if (b.down) Accent else Yellow).copy(alpha = ((if (b.down) 0.32 else 0.12) * (1 - b.phase).pow(4)).toFloat()))
    }
    StageScreen(Modifier.background(Color.Black).then(pulse)) {
        val speed = song.state.tempo
        StageTitle(song.name, bpm?.let { "${it.roundToInt()} BPM · $perBar/4" + if (abs(speed - 1) > 0.001) " · ${(speed * 100).roundToInt()}% speed = ${(it * speed).roundToInt()} BPM" else "" },
            "Close beat mode", onClose) {
            if (bpm != null) {
                StageButton(Glyph.bulb, if (flash) "Screen flash on" else "Screen flash off", flash) { Prefs.beatFlash = !flash }
                StagePill(if (song.state.metroOn) "Click on" else "Click off", Glyph.metronome, song.state.metroOn, Yellow) { s.mix { it.copy(metroOn = !it.metroOn) } }
            }
        }
        if (bpm == null) {
            Spacer(Modifier.weight(1f))
            Icon(Glyph.metronome, null, Modifier.size(56.dp), tint = Yellow)
            Text("No tempo yet", fontSize = 22.sp, fontWeight = FontWeight.Bold, modifier = Modifier.padding(12.dp))
            Text("Close this and use Detect tempo or Tap under Metronome and count-in. Then beat mode can follow the song.", color = Color.White.copy(alpha = 0.7f), textAlign = TextAlign.Center)
            Spacer(Modifier.weight(1f))
            return@StageScreen
        }
        val now by remember(bpm, song.beatOffset, perBar) { derivedStateOf { beat().copy(phase = 0.0) } }
        val section by remember(song.markers) { derivedStateOf { song.markers.lastOrNull { it.frame <= frame.value }?.label } }
        val counting by remember(player) { derivedStateOf { frame.value >= 0 && player.isPlaying && player.countingIn } }
        Row(Modifier.fillMaxWidth().padding(top = 12.dp), horizontalArrangement = Arrangement.spacedBy(8.dp)) {
            Text(if (now.bar > 0) "BAR ${now.bar}" else "PICKUP", color = Color.White.copy(alpha = 0.7f), fontWeight = FontWeight.Bold)
            Text(section?.let { "· ${it.uppercase()}" }.orEmpty(), Modifier.weight(1f), color = Yellow, fontWeight = FontWeight.Bold, maxLines = 1, overflow = TextOverflow.Ellipsis)
            if (counting) Text("COUNT-IN", color = Accent, fontWeight = FontWeight.Bold)
        }
        val color = if (now.down) Accent else Yellow
        Box(Modifier.weight(1f).fillMaxWidth().padding(vertical = 8.dp), contentAlignment = Alignment.Center) {
            Canvas(Modifier.sizeIn(maxWidth = 300.dp, maxHeight = 300.dp).fillMaxSize()) {
                val r = min(size.width, size.height) / 2
                val b = beat()
                val c = if (b.down) Accent else Yellow
                val decay = if (player.isPlaying) (1 - b.phase).pow(3).toFloat() else 0f
                drawCircle(c.copy(alpha = 0.25f), r - 2.dp.toPx(), style = Stroke(3.dp.toPx()))
                drawCircle(c.copy(alpha = 0.15f + 0.6f * decay), r * (if (player.isPlaying) 0.78f + 0.2f * decay else 0.85f))
            }
            Text("${now.inBar + 1}", fontSize = 120.sp, fontWeight = FontWeight.Black)
        }
        Row(Modifier.height(36.dp), horizontalArrangement = Arrangement.spacedBy(if (perBar > 7) 6.dp else 12.dp), verticalAlignment = Alignment.CenterVertically) {
            for (k in 0 until perBar) {
                val c = if (k == 0) Accent else Yellow
                Box(Modifier.size(if (k == 0) 24.dp else 18.dp).graphicsLayer {
                    val x = if (k == now.inBar && player.isPlaying) 1 + 0.3f * (1 - beat().phase).pow(3).toFloat() else 1f
                    scaleX = x; scaleY = x
                }.clip(androidx.compose.foundation.shape.CircleShape).background(if (k == now.inBar) color else c.copy(alpha = 0.18f)))
            }
        }
        song.chords?.takeIf { it.isNotEmpty() }?.let { Spacer(Modifier.height(10.dp)); ChordLane(it, frame, song.state.semis, bpm, speed) }
        Lane(s, song, frame, bpm, perBar)
        StageTransport(player, Accent, s::countIn)
    }
}

@Composable
private fun Lane(s: Session, song: Song, frame: State<Int>, bpm: Double, perBar: Int) {
    val stem = if (song.separated) Stem.entries.getOrElse(Prefs.beatLane) { Stem.DRUMS } else null
    val color = stem?.let { Color(it.color) } ?: Accent
    val version = SongJobs.versions[song.id] ?: 0
    val hits by produceState<IntArray?>(null, song.id, stem, version) { value = null; value = Hits.of(song, stem, version) }
    Row(Modifier.fillMaxWidth().padding(top = 10.dp, bottom = 6.dp), verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(8.dp)) {
        var open by remember { mutableStateOf(false) }
        Box {
            StagePill((stem?.let { "${it.label} hits" } ?: "Song hits") + if (stem != null) " ▾" else "", Glyph.note, false, color) { if (stem != null) open = true }
            DropdownMenu(open, { open = false }, containerColor = Color(0xFF1E252E)) {
                for (x in Stem.display) DropdownMenuItem({ Text(x.label, color = if (x == stem) Yellow else Color.White) }, { open = false; Prefs.beatLane = x.ordinal })
            }
        }
        if (hits == null) CircularProgressIndicator(Modifier.size(18.dp), color = color, strokeWidth = 2.dp)
    }
    Canvas(Modifier.fillMaxWidth().height(96.dp).clip(RoundedCornerShape(12.dp)).background(Color.White.copy(alpha = 0.06f))) {
        val at = frame.value
        val second = SAMPLE_RATE * max(0.25f, s.player.speed)
        val ahead = 3 * second
        val behind = 0.6f * second
        val hitX = size.width * 0.16f
        fun x(f: Double) = hitX + ((f - at) * (size.width - hitX) / ahead).toFloat()
        val beatLen = 60 / bpm * SAMPLE_RATE
        for (b in ceil((at - behind - song.beatOffset) / beatLen).toInt()..floor((at + ahead - song.beatOffset) / beatLen).toInt()) {
            val down = Math.floorMod(b, perBar) == 0
            val bx = x(song.beatOffset + b * beatLen)
            drawLine(if (down) Accent.copy(alpha = 0.7f) else Color.White.copy(alpha = 0.2f), Offset(bx, 6.dp.toPx()), Offset(bx, size.height - 6.dp.toPx()), (if (down) 3 else 1).dp.toPx())
        }
        hits?.let { h ->
            var i = h.binarySearch((at - behind).toInt()).let { if (it < 0) -it - 1 else it }
            while (i < h.size && h[i] <= at + ahead) {
                val now = abs(h[i] - at) < 0.08f * second
                val center = Offset(x(h[i].toDouble()), size.height / 2)
                drawCircle(color.copy(alpha = if (h[i] < at && !now) 0.25f else 1f), (if (now) 15 else 10).dp.toPx(), center)
                if (now) drawCircle(Color.White.copy(alpha = 0.8f), 20.dp.toPx(), center, style = Stroke(2.dp.toPx()))
                i++
            }
        }
        drawRect(Color.White, Offset(hitX - 2.dp.toPx(), 0f), Size(4.dp.toPx(), size.height))
    }
}
