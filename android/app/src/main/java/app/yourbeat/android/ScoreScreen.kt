package app.yourbeat.android

import androidx.compose.foundation.Canvas
import androidx.compose.foundation.background
import androidx.compose.foundation.gestures.detectTapGestures
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.rememberLazyListState
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.MoreVert
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Size
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.Path
import androidx.compose.ui.graphics.StrokeCap
import androidx.compose.ui.graphics.StrokeJoin
import androidx.compose.ui.graphics.drawscope.DrawScope
import androidx.compose.ui.graphics.drawscope.Stroke
import androidx.compose.ui.graphics.drawscope.rotateRad
import androidx.compose.ui.graphics.drawscope.scale
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalFontFamilyResolver
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.TextMeasurer
import androidx.compose.ui.text.TextStyle
import androidx.compose.ui.text.drawText
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.unit.Density
import androidx.compose.ui.unit.LayoutDirection
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import kotlin.math.abs
import kotlin.math.floor
import kotlin.math.max
import kotlin.math.min
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext

enum class ScoreShow(val label: String) { BOTH("Both"), TAB("Tab"), NOTES("Sheet music") }

private val Paper = Color(0xFF101318)

/** A written part as a page of music: standard notation, tab, or both, with a cursor that follows the song. */
@Composable
fun ScoreScreen(s: Session, song: Song, part: ScorePart, onClose: () -> Unit) = StageScreen(Modifier.background(Paper)) {
    val context = LocalContext.current
    val frame = heardFrame(s.player)
    val word = part.stem.label.lowercase()
    val color = Color(part.stem.color)
    val store = remember(song.id) { ScoreStore(Library.dir(song.id)) }
    var found by remember { mutableStateOf<Pair<ScoreGrid, ScoreChart>?>(null) }
    var problem by remember { mutableStateOf<String?>(null) }
    var attempt by remember { mutableIntStateOf(0) }
    val bass = choice(Prefs.bassTuning, BassTuning.AUTO)
    val guitar = choice(Prefs.guitarTuning, GuitarTuning.AUTO)

    LaunchedEffect(attempt) {
        found = null
        problem = null
        if (song.bpm == null) { problem = "This song has no tempo yet. Close this and use Detect tempo or Tap under Metronome and count-in, then come back."; return@LaunchedEffect }
        val r = withContext(Dispatchers.Default) {
            runCatching { ScoreFinder.find(part, song, PcmCache.open(song), store, { context.assets.open("guitar_notes.onnx").use { it.readBytes() } }, Device.splitThreads(), attempt > 0) }
        }
        r.onSuccess { if (it.second.notes.isEmpty()) problem = "YourBeat couldn't find a $word part to write down in this song." else found = it }
            .onFailure { problem = "YourBeat couldn't write down the $word: ${it.message ?: it}" }
    }
    val page = remember(found, song.state.semis, bass, guitar) { found?.let { (g, c) -> ScorePage(part, g, c, song.state.semis, bass, guitar) } }

    /** Bar lines are shared, so this moves them for the bass, guitar and drums alike. */
    fun moveBars(by: Int) {
        val (g, c) = found ?: return
        val moved = g.copy(phase = Math.floorMod(g.phase + by, g.beatsPerBar))
        store.save(moved)
        found = moved to c
    }

    StageTitle(song.name, part.stem.label + (page?.detail?.ifEmpty { null }?.let { " · $it" } ?: ""), "Close $word music", onClose) {
        if (page != null) Box {
            var open by remember { mutableStateOf(false) }
            StageButton(Icons.Default.MoreVert, "${part.stem.label} options") { open = true }
            DropdownMenu(open, { open = false }, containerColor = Color(0xFF1E252E)) {
                @Composable fun item(name: String, on: Boolean = false, act: () -> Unit) = DropdownMenuItem({ Text(name, color = if (on) color else Color.White) }, { open = false; act() })
                if (part == ScorePart.BASS) { for (t in BassTuning.entries) item(t.label, t == bass) { Prefs.bassTuning = t.name }; HorizontalDivider() }
                if (part == ScorePart.GUITAR) { for (t in GuitarTuning.entries) item(t.label, t == guitar) { Prefs.guitarTuning = t.name }; HorizontalDivider() }
                item("Move bar lines one beat later") { moveBars(1) }
                item("Move bar lines one beat earlier") { moveBars(-1) }
                item("Find the notes again") { attempt++ }
            }
        }
    }
    if (page == null) Column(Modifier.weight(1f).padding(20.dp), verticalArrangement = Arrangement.spacedBy(12.dp, Alignment.CenterVertically), horizontalAlignment = Alignment.CenterHorizontally) {
        val p = problem
        if (p == null) {
            CircularProgressIndicator(color = color)
            Text("Listening to the $word…", fontSize = 20.sp, fontWeight = FontWeight.Bold)
            Text("Finding the notes and the beat. " + if (part == ScorePart.GUITAR) "This can take a minute or so." else "This takes a few seconds.", color = Color.White.copy(alpha = 0.7f), textAlign = TextAlign.Center)
        } else {
            Icon(Glyph.note, null, Modifier.size(50.dp), tint = color)
            Text(p, color = Color.White.copy(alpha = 0.8f), textAlign = TextAlign.Center)
            if (song.bpm != null) StagePill("Try again", Glyph.repeat, true, color) { attempt++ }
        }
    } else {
        val show = choice(Prefs.scoreShow, ScoreShow.BOTH)
        Row(Modifier.padding(vertical = 10.dp), horizontalArrangement = Arrangement.spacedBy(8.dp)) {
            for (x in ScoreShow.entries) StagePill(x.label, if (x == ScoreShow.TAB) Glyph.layers else Glyph.note, x == show, color) { Prefs.scoreShow = x.name }
        }
        Sheet(s.player, page, show, frame, color, Modifier.weight(1f))
        StageTransport(s.player, color, s::countIn)
    }
}

@Composable
private fun Sheet(player: Player, page: ScorePage, show: ScoreShow, frame: State<Int>, color: Color, modifier: Modifier) = BoxWithConstraints(modifier.fillMaxWidth()) {
    val layout = remember(page, show, maxWidth) { ScoreLayout(page, maxWidth.value, show) }
    val fonts = LocalFontFamilyResolver.current
    // drawing is in dp and scaled up as a whole, so text is measured at a density of 1
    val measurer = remember(fonts) { TextMeasurer(fonts, Density(1f), LayoutDirection.Ltr, 256) }
    val list = rememberLazyListState()
    val current by remember(layout) { derivedStateOf { layout.line(page.grid.position(frame.value)) } }
    LaunchedEffect(layout, current) { list.animateScrollToItem(current, -list.layoutInfo.viewportSize.height / 5) }
    LazyColumn(Modifier.fillMaxSize(), list, verticalArrangement = Arrangement.spacedBy(18.dp)) {
        items(layout.lines) { i ->
            Box(Modifier.fillMaxWidth().height(layout.height.dp)
                .semantics { contentDescription = "Bars ${layout.firstBar(i)} to ${min(layout.firstBar(i) + layout.perLine - 1, page.firstBar + page.bars.size)}" }
                .pointerInput(layout, i) { detectTapGestures { p -> layout.beat(p.x / density, i)?.let { player.seek(page.grid.frame(it).coerceAtLeast(0)) } } }) {
                Canvas(Modifier.fillMaxSize()) { scale(density, Offset.Zero) { with(layout) { line(i, measurer) } } }
                if (i == current) Canvas(Modifier.fillMaxSize()) {
                    layout.x(page.grid.position(frame.value), i)?.let { x ->
                        drawLine(color.copy(alpha = 0.3f), Offset(x * density, 0f), Offset(x * density, size.height), 9.dp.toPx(), StrokeCap.Round)
                        drawLine(color, Offset(x * density, 0f), Offset(x * density, size.height), 3.dp.toPx(), StrokeCap.Round)
                    }
                }
            }
        }
        item {
            Text(when (page.part) {
                ScorePart.BASS -> "Worked out by ear from the separated bass part, so expect some mistakes. For your own practice."
                ScorePart.GUITAR -> "A draft, worked out by ear from the separated guitar part. Chords may miss a note, and two guitars are written as one. Let chords ring where it sounds right. For your own practice."
                ScorePart.DRUMS -> "A draft, worked out by ear from the separated drums. On the hi-hat line, x is closed and o is open. Ride cymbals are written as hi-hat. For your own practice."
            }, Modifier.fillMaxWidth().padding(vertical = 12.dp), color = Color.White.copy(alpha = 0.5f), fontSize = 12.sp, textAlign = TextAlign.Center)
        }
    }
}

/** Sizes and drawing for the lines of a page, in dp. */
class ScoreLayout(private val page: ScorePage, private val width: Float, private val show: ScoreShow) {
    private val gap = 9f            // between staff lines
    private val tabGap = 13f        // between strings
    private val ink = Color.White
    private val perBar = page.grid.beatsPerBar * 4
    private val gutter = if (show == ScoreShow.TAB) 28f else 34f + abs(page.key) * 8
    val perLine = ((width - gutter) / (page.grid.beatsPerBar * if (page.busy) 72f else 38f)).toInt().coerceIn(1, 8)
    val lines = (page.bars.size + perLine - 1) / perLine
    private val barWidth = (width - gutter) / perLine
    /** High notes push the staff down. */
    private val staffTop = if (page.part == ScorePart.DRUMS) 50f else 38 + max(0, page.highest - 13) * 4.5f
    private val staffBottom = staffTop + 4 * gap
    /** Room under the staff, more when notes go far below it. */
    private val below = 36 + max(0, -7 - page.lowest) * 4.5f
    private val tabTop = if (show == ScoreShow.TAB) 26f else staffBottom + below + 10
    private val tabBottom = tabTop + (page.lineNames.size - 1) * tabGap
    val height = if (show == ScoreShow.NOTES) staffBottom + below else tabBottom + 14

    /** The number of a line's first bar, as printed. */
    fun firstBar(line: Int) = page.firstBar + line * perLine + 1

    // beats and places

    private fun bars(beat: Double) = (beat - page.grid.phase) / page.grid.beatsPerBar - page.firstBar

    /** The line that a beat is on. */
    fun line(beat: Double) = floor(bars(beat) / perLine).toInt().coerceIn(0, max(0, lines - 1))

    private fun x(bar: Int, sixteenth: Double) = gutter + bar * barWidth + 13 + (sixteenth / perBar).toFloat() * (barWidth - 16)

    /** Where the cursor goes on a line, or null when the song is somewhere else. */
    fun x(beat: Double, line: Int): Float? {
        val p = bars(beat) - line * perLine
        return if (p >= 0 && p < perLine) x(p.toInt(), (p - floor(p)) * perBar) else null
    }

    /** The beat to jump to for a tap. */
    fun beat(x: Float, line: Int): Double? {
        val b = ((x - gutter) / barWidth).toInt().coerceIn(0, perLine - 1)
        if (line * perLine + b >= page.bars.size) return null
        val beats = page.grid.beatsPerBar
        val inBar = floor((x - x(b, 0.0)) / (barWidth - 16) * beats).toInt().coerceIn(0, beats - 1)
        return ((page.firstBar + line * perLine + b) * beats + page.grid.phase + inBar).toDouble()
    }

    // drawing

    private fun DrawScope.text(m: TextMeasurer, t: String, size: Float, x: Float, y: Float, color: Color = ink, weight: FontWeight = FontWeight.Normal, centred: Boolean = true) {
        val r = m.measure(t, TextStyle(fontSize = size.sp, fontWeight = weight), density = Density(1f), softWrap = false)
        drawText(r, color, Offset(if (centred) x - r.size.width / 2f else x, y - r.size.height / 2f))
    }

    private fun DrawScope.rule(a: Float, b: Float, y: Float, c: Color) = drawRect(c, Offset(a, y - 0.4f), Size(b - a, 0.8f))
    private fun DrawScope.stroke(ax: Float, ay: Float, bx: Float, by: Float, w: Float) = drawLine(ink, Offset(ax, ay), Offset(bx, by), w)
    private fun DrawScope.curve(w: Float, color: Color = ink, build: Path.() -> Unit) = drawPath(Path().apply(build), color, style = Stroke(w, cap = StrokeCap.Round, join = StrokeJoin.Round))
    private fun DrawScope.dot(x: Float, y: Float, size: Float, color: Color = ink) = drawOval(color, Offset(x, y), Size(size, size))

    fun DrawScope.line(line: Int, m: TextMeasurer) {
        val from = line * perLine
        val count = min(page.bars.size - from, perLine)
        val end = gutter + count * barWidth
        val faint = ink.copy(alpha = 0.35f)
        if (show != ScoreShow.TAB) {
            for (k in 0 until 5) rule(0f, end, staffTop + k * gap, faint)
            when (page.clef) { Clef.BASS -> bassClef(); Clef.TREBLE -> trebleClef(m); Clef.DRUMS -> for (x in listOf(9f, 15f)) drawRect(ink, Offset(x, staffTop + gap), Size(3.4f, 2 * gap)) }
            signature(m)
        }
        if (show != ScoreShow.NOTES) page.lineNames.forEachIndexed { k, name ->
            val y = tabTop + k * tabGap
            rule(18f, end, y, faint)
            text(m, name, if (name.length > 1) 8.5f else 9.5f, if (name.length > 1) 9f else 8f, y, ink.copy(alpha = 0.6f), FontWeight.SemiBold)
        }
        val top = if (show == ScoreShow.TAB) tabTop else staffTop
        val bottom = if (show == ScoreShow.NOTES) staffBottom else tabBottom
        for (b in 0..count) {
            drawRect(ink.copy(alpha = 0.6f), Offset((if (b == 0 && show != ScoreShow.TAB) 0f else gutter + b * barWidth) - 0.5f, top), Size(1.2f, bottom - top))
            if (b == count) break
            text(m, "${page.firstBar + from + b + 1}", 10f, gutter + b * barWidth + 4, 6f, ink.copy(alpha = 0.45f), centred = false)
            if (show != ScoreShow.TAB) staffBar(page.bars[from + b], b, m)
            if (show != ScoreShow.NOTES) tabBar(page.bars[from + b], b, m)
        }
    }

    private fun DrawScope.tabBar(items: List<ScoreItem>, bar: Int, m: TextMeasurer) {
        for (it in items) {
            if (it.note == null || it.tiedFromPrevious) continue
            for (mark in page.events[it.note].marks) {
                val px = x(bar, it.at.toDouble())
                val y = tabTop + mark.line * tabGap
                val wide = if (mark.text.length > 1) 17f else 11f
                drawRect(Paper, Offset(px - wide / 2, y - 6), Size(wide, 12f))       // a gap in the string behind the number
                text(m, mark.text, 14f, px, if (page.part == ScorePart.DRUMS && mark.text != "X") y - 1.5f else y, weight = FontWeight.Bold)    // small letters sit low
            }
        }
    }

    private fun y(step: Int) = staffBottom - step * gap / 2

    /** One symbol with its heads, and which way its stem goes. */
    private class Drawn(val item: ScoreItem, val x: Float, val heads: List<ScoreHead>) {
        var up = true
        val low = heads.firstOrNull()?.step ?: 4
        val high = heads.lastOrNull()?.step ?: 4
    }

    private fun DrawScope.staffBar(items: List<ScoreItem>, bar: Int, m: TextMeasurer) {
        val drawn = ArrayList<Drawn>()
        for (it in items) {
            val px = x(bar, it.at.toDouble())
            if (it.note != null) drawn.add(Drawn(it, px, page.events[it.note].heads)) else rest(it, bar, px)
        }
        // short notes that share a beat are beamed together, and their stems go the same way
        val groups = ArrayList<ArrayList<Drawn>>()
        for (d in drawn) {
            val last = groups.lastOrNull()?.last()?.item
            if (last != null && last.length < 4 && d.item.length < 4 && d.item.at / 4 == last.at / 4 && d.item.at == last.at + last.length) groups.last().add(d) else groups.add(arrayListOf(d))
        }
        for (g in groups) {
            val up = page.part == ScorePart.DRUMS || 4 - g.minOf { it.low } > g.maxOf { it.high } - 4      // the note furthest from the middle line decides
            g.forEach { it.up = up }
        }
        val altered = HashMap<Int, Int>()       // accidentals already shown in this bar, by staff step
        for (d in drawn) heads(d, bar, altered, m)

        for (all in groups) {
            val group = all.filter { it.item.length < 16 }
            if (group.isEmpty()) continue
            val up = group[0].up
            val side = if (up) 5f else -5f
            val peak = if (up) group.minOf { y(it.high) } else group.maxOf { y(it.low) }
            fun stem(d: Drawn, tip: Float) = stroke(d.x + side, if (up) y(d.low) else y(d.high), d.x + side, tip, 1.2f)
            if (group.size == 1) {
                val d = group[0]
                val tip = if (up) min(peak - 27, y(4)) else max(peak + 27, y(4))
                stem(d, tip)
                for (f in 0 until if (d.item.length < 2) 2 else if (d.item.length < 4) 1 else 0) flag(d.x + side, tip + f * if (up) 6 else -6, up)
                continue
            }
            val tip = if (up) peak - 24 else peak + 24
            for (d in group) stem(d, tip)
            fun beam(a: Float, b: Float, y: Float) = drawRect(ink, Offset(a - 0.6f, if (up) y else y - 3.4f), Size(b - a + 1.2f, 3.4f))
            beam(group.first().x + side, group.last().x + side, tip)
            // sixteenths get a second beam, joined to a neighbour or as a stub
            val second = tip + if (up) 5 else -5
            group.forEachIndexed { k, d ->
                if (d.item.length != 1) return@forEachIndexed
                val a = d.x + side
                if (group.getOrNull(k + 1)?.item?.length == 1) beam(a, group[k + 1].x + side, second)
                else if (k == 0) beam(a, a + 6, second)
                else if (group[k - 1].item.length != 1) beam(a - 6, a, second)
            }
        }
    }

    /** The heads of one symbol, with ledger lines, accidentals, dots and ties. */
    private fun DrawScope.heads(d: Drawn, bar: Int, altered: MutableMap<Int, Int>, m: TextMeasurer) {
        val it = d.item
        val px = d.x
        val ledger = ink.copy(alpha = 0.7f)
        for (k in -2 downTo d.low step 2) rule(px - 8, px + 8, y(k), ledger)
        for (k in 10..d.high step 2) rule(px - 8, px + 8, y(k), ledger)
        // neighbours a step apart don't fit on one side of the stem: the upper one goes right of an up stem, the lower one left of a down stem
        val shifted = BooleanArray(d.heads.size)
        val order = if (d.up) d.heads.indices.toList() else d.heads.indices.reversed().toList()
        for ((a, b) in order.zipWithNext()) if (abs(d.heads[a].step - d.heads[b].step) == 1 && !shifted[a]) shifted[b] = true
        val crowded = shifted.any { x -> x }
        val inKey = ScoreNotation.signatureLetters(page.key)
        var signs = 0
        d.heads.forEachIndexed { k, h ->
            val hx = px + if (shifted[k]) (if (d.up) 10 else -10) else 0
            val py = y(h.step)
            val a = h.accidental
            if (a != null && !it.tiedFromPrevious && a != (altered[h.step] ?: if (h.letter in inKey) (if (page.key >= 0) 1 else -1) else 0)) {
                val left = 10 + signs % 2 * 8 + if (crowded && !d.up) 10 else 0
                text(m, if (a == 1) "♯" else if (a == -1) "♭" else "♮", 15f, px - left, py - if (a == -1) 2 else 0)
                altered[h.step] = a
                signs++
            }
            if (h.shape == ScoreHead.Shape.OVAL) rotateRad(-0.35f, Offset(hx, py)) {
                if (it.length >= 8) drawOval(ink, Offset(hx - 4.6f, py - 3.2f), Size(9.2f, 6.4f), style = Stroke(1.6f)) else drawOval(ink, Offset(hx - 5.4f, py - 3.9f), Size(10.8f, 7.8f))
            } else {
                stroke(hx - 4, py - 4, hx + 4, py + 4, 1.7f)
                stroke(hx - 4, py + 4, hx + 4, py - 4, 1.7f)
                if (h.shape == ScoreHead.Shape.OPEN_CROSS) drawOval(ink, Offset(hx - 5, py - 13), Size(6f, 6f), style = Stroke(1.2f))
            }
            // dots sit in spaces
            if (it.length == 3 || it.length == 6 || it.length == 12) dot(px + if (crowded && d.up) 18 else 8, py - (if (h.step % 2 == 0) gap / 2 else 0f) - 1.5f, 3f)
            if (it.tiedToNext) {
                val to = if (it.at + it.length >= perBar) gutter + (bar + 1) * barWidth + 8 else x(bar, (it.at + it.length).toDouble()) - 5
                // in a chord the upper ties curve up and the lower ones down
                val way = if (if (d.heads.size == 1) h.step < 4 else k * 2 < d.heads.size) 1 else -1
                val ty = py + 6 * way
                curve(1.2f) { moveTo(hx + 5, ty); quadraticTo((hx + 5 + to) / 2, ty + 7 * way, to, ty) }
            }
        }
    }

    private fun DrawScope.flag(x: Float, y: Float, up: Boolean) {
        val d = if (up) 1 else -1
        curve(1.8f) { moveTo(x, y); cubicTo(x + 1, y + 6 * d, x + 9, y + 7 * d, x + 6, y + 14 * d) }
    }

    private fun DrawScope.rest(it: ScoreItem, bar: Int, px: Float) {
        val grey = ink.copy(alpha = 0.75f)
        if (it.length == perBar || it.length >= 8) {
            // a whole-bar rest hangs from the fourth line in the middle; a half rest sits on the third
            val whole = it.length == perBar || it.length == 16
            val cx = if (whole) gutter + (bar + 0.5f) * barWidth else px
            drawRect(grey, Offset(cx - 5, if (whole) staffTop + gap else staffTop + 2 * gap - 4), Size(10f, 4f))
        } else if (it.length >= 4) {
            val c = staffTop + 2 * gap
            curve(2f, grey) { moveTo(px - 2.5f, c - 12); lineTo(px + 3, c - 5); lineTo(px - 2, c); lineTo(px + 3.5f, c + 6); quadraticTo(px - 6, c + 4, px + 1, c + 12) }
        } else {
            val c = staffTop + 1.5f * gap
            for (f in 0 until if (it.length == 1) 2 else 1) {
                val h = c + f * gap
                dot(px - 5, h - 2, 4f, grey)
                curve(1.2f, grey) { moveTo(px - 4, h + 1.5f); quadraticTo(px + 1, h + 3, px + 4, h - 2) }
            }
            drawLine(grey, Offset(px + 4, c - 2), Offset(px, c + if (it.length == 1) 22 else 14), 1.2f)
            if (it.length == 3) dot(px + 7, c - 1.5f, 3f, grey)
        }
    }

    private fun DrawScope.bassClef() {
        val f = staffTop + gap      // the F line, second from the top
        dot(6f, f - 2.8f, 5.6f)
        curve(2.4f) { moveTo(7f, f - 1); cubicTo(7f, f - 12, 20f, f - 12, 20f, f); cubicTo(20f, f + gap, 13f, f + 2 * gap, 5f, f + 2.4f * gap) }
        for (d in listOf(-0.5f, 0.5f)) dot(23.5f, f + d * gap - 1.5f, 3f)
    }

    /** A treble clef with a small 8 below it: a guitar sounds an octave lower than written. */
    private fun DrawScope.trebleClef(m: TextMeasurer) {
        val ox = 14f
        val oy = staffTop + 3 * gap     // the G line
        curve(1.9f) {
            fun to(vararg p: Float) = cubicTo(ox + p[0] * gap, oy + p[1] * gap, ox + p[2] * gap, oy + p[3] * gap, ox + p[4] * gap, oy + p[5] * gap)
            moveTo(ox + 0.1f * gap, oy + 0.5f * gap)
            to(-0.35f, 0.5f, -0.6f, 0.2f, -0.55f, -0.15f)
            to(-0.5f, -0.6f, -0.1f, -0.85f, 0.25f, -0.82f)
            to(0.75f, -0.8f, 1.1f, -0.4f, 1.08f, 0.08f)
            to(1.05f, 0.65f, 0.6f, 1.02f, 0.05f, 1.02f)
            to(-0.75f, 1.02f, -1.35f, 0.4f, -1.3f, -0.45f)
            to(-1.25f, -1.5f, 0.1f, -2.1f, 0.55f, -3.1f)
            to(0.85f, -3.8f, 0.75f, -4.75f, 0.4f, -4.75f)
            to(0f, -4.75f, -0.25f, -3.9f, -0.15f, -3.2f)
            lineTo(ox + 0.5f * gap, oy + 1.9f * gap)
            to(0.6f, 2.6f, 0.2f, 2.9f, -0.2f, 2.85f)
            to(-0.5f, 2.8f, -0.65f, 2.6f, -0.62f, 2.35f)
        }
        dot(ox - 0.64f * gap, oy + 2.06f * gap, 0.52f * gap)
        text(m, "8", 9f, ox + 1, oy + 3.6f * gap, weight = FontWeight.Bold)
    }

    private fun DrawScope.signature(m: TextMeasurer) {
        // staff steps where each clef's key signature puts its marks
        val treble = page.clef == Clef.TREBLE
        val sharps = if (treble) listOf(8, 5, 9, 6, 3, 7, 4) else listOf(6, 3, 7, 4, 1, 5, 2)
        val flats = if (treble) listOf(4, 7, 3, 6, 2, 5, 1) else listOf(2, 5, 1, 4, 0, 3, -1)
        val up = page.key >= 0
        (if (up) sharps else flats).take(abs(page.key)).forEachIndexed { k, s -> text(m, if (up) "♯" else "♭", 15f, 33f + k * 8, y(s) - if (up) 0 else 2) }
    }
}
