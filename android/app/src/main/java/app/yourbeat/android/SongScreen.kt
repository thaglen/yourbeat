package app.yourbeat.android

import android.app.Activity
import android.view.WindowManager
import androidx.compose.foundation.Canvas
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.gestures.detectTapGestures
import androidx.compose.foundation.gestures.detectVerticalDragGestures
import androidx.compose.foundation.gestures.detectHorizontalDragGestures
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.filled.ArrowBack
import androidx.compose.material.icons.filled.PlayArrow
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.alpha
import androidx.compose.ui.draw.clip
import androidx.compose.ui.geometry.CornerRadius
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Size
import androidx.compose.ui.graphics.Brush
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.semantics.ProgressBarRangeInfo
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.progressBarRangeInfo
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.semantics.setProgress
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import kotlin.math.roundToInt
import kotlinx.coroutines.delay

@Composable
fun SongScreen(song: Song, onBack: () -> Unit, onSplit: (SplitModel) -> Unit) {
    val context = LocalContext.current
    val splitting = SplitJob.running?.takeIf { it.songId == song.id }
    val player = remember(song.id, song.separated) {
        Player(context, if (song.separated) List(6) { Library.stem(song.id, it) } else listOf(Library.original(song.id)))
    }
    DisposableEffect(player) { onDispose { player.release() } }
    val st = song.state
    LaunchedEffect(player, st) {
        player.setGains(st.gains)
        player.setSpeedAndKey(st.tempo, st.semis)
        player.setLoop(st.loopA, st.loopB, st.loopOn)
    }
    // splitting needs the processor, so stop the music
    LaunchedEffect(splitting != null) { if (splitting != null) player.pause() }

    val keepOn = player.isPlaying
    DisposableEffect(keepOn) {
        val w = (context as Activity).window
        if (keepOn) w.addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
        onDispose { w.clearFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON) }
    }
    var frame by remember { mutableIntStateOf(0) }
    LaunchedEffect(player) {
        while (true) {
            if (player.isPlaying) withFrameNanos { } else delay(50)   // paused: only a seek moves it, so save the battery
            frame = player.currentFrame
        }
    }

    fun mix(change: (MixState) -> MixState) = Library.edit(song.id) { it.copy(state = change(it.state)) }
    var message by remember { mutableStateOf<String?>(null) }

    Column(Modifier.fillMaxSize()) {
        Row(verticalAlignment = Alignment.CenterVertically, modifier = Modifier.padding(end = 16.dp)) {
            IconButton(onBack) { Icon(Icons.AutoMirrored.Filled.ArrowBack, "Back", tint = Accent) }
            Text(song.name, fontWeight = FontWeight.Bold, fontSize = 18.sp, maxLines = 1, overflow = TextOverflow.Ellipsis)
        }
        Column(
            Modifier.weight(1f).verticalScroll(rememberScrollState()).padding(horizontal = 14.dp).padding(bottom = 24.dp),
            verticalArrangement = Arrangement.spacedBy(12.dp)) {
            Waveform(song, frame, player::seek)
            Row {
                Text(formatTime(frame / SAMPLE_RATE.toDouble(), true), color = Muted, fontSize = 13.sp, modifier = Modifier.weight(1f))
                st.loopA?.let { a ->
                    Text("A ${formatTime(a / 44100.0)}" + (st.loopB?.let { " – B ${formatTime(it / 44100.0)}" } ?: ""), color = Muted, fontSize = 13.sp)
                }
                Text(formatTime(song.seconds), color = Muted, fontSize = 13.sp, modifier = Modifier.weight(1f).wrapContentWidth(Alignment.End))
            }
            Transport(player, splitting == null, st)

            if (splitting != null) Card("Splitting into stems") {
                val p = splitting.progress
                if (p == null) LinearProgressIndicator(Modifier.fillMaxWidth()) else LinearProgressIndicator({ p }, Modifier.fillMaxWidth())
                Text(splitting.text, fontSize = 14.sp)
                Text("You can switch apps or lock the phone while this runs.", color = Muted, fontSize = 13.sp)
                SmallButton("Cancel") { SplitJob.cancelled = true }
            } else {
                if (song.separated) Mixer(st, ::mix)
                SplitCard(song, onSplit)
            }

            Card("Speed and key") {
                Stepper("Speed", "${(st.tempo * 100).roundToInt()}%", st.tempo, 0.25f..1.5f, 0.05f) { v -> mix { it.copy(tempo = v) } }
                Stepper("Key", (if (st.semis > 0) "+" else "") + st.semis, st.semis.toFloat(), -12f..12f, 1f) { v -> mix { it.copy(semis = v.roundToInt()) } }
                Text("Speed keeps the pitch. Key shifts in semitones, for example −1 for half-step-down tuning.", color = Muted, fontSize = 13.sp)
                SmallButton("Reset speed and key") { mix { it.copy(tempo = 1f, semis = 0) } }
            }
            Card("Loop") {
                Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                    SmallButton("Set A") { val f = player.currentFrame; mix { it.copy(loopA = f, loopB = it.loopB?.takeIf { b -> b > f }) } }
                    SmallButton("Set B") {
                        val f = player.currentFrame
                        val a = st.loopA
                        if (a == null || f <= a) message = "Set A first, then B later in the song."
                        else mix { it.copy(loopB = f, loopOn = true) }
                    }
                    SmallButton(if (st.loopOn) "Loop on" else "Loop off", on = st.loopOn) {
                        if (st.loopA == null || st.loopB == null) message = "Set A and B first." else mix { it.copy(loopOn = !it.loopOn) }
                    }
                    SmallButton("Clear") { mix { it.copy(loopA = null, loopB = null, loopOn = false) } }
                }
            }
        }
    }
    message?.let { AlertDialog({ message = null }, { TextButton({ message = null }) { Text("OK") } }, text = { Text(it) }) }
}

@Composable
private fun SplitCard(song: Song, onSplit: (SplitModel) -> Unit) = Card(if (song.separated) "Split again" else "Split into stems") {
    var best by remember { mutableStateOf(false) }
    val model = if (best) SplitModel.BEST else SplitModel.FAST
    val no = Device.unsupported
    if (no != null) { Text(no, fontSize = 14.sp); return@Card }
    Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
        SmallButton("Faster", on = !best) { best = false }
        SmallButton("Best quality", on = best) { best = true }
    }
    val ready = ModelStore.ready(model)
    Text((if (ready) "" else "The first time, YourBeat downloads a 250 MB file for this setting, so use Wi-Fi. ") +
        "Splitting runs on this phone and can take several minutes.", color = Muted, fontSize = 13.sp)
    BigButton(if (song.separated) "Split again" else "Split into 6 stems", enabled = SplitJob.running == null) { onSplit(model) }
}

@Composable
private fun Transport(player: Player, enabled: Boolean, st: MixState) {
    Row(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.spacedBy(12.dp, Alignment.CenterHorizontally), verticalAlignment = Alignment.CenterVertically) {
        SmallButton("Start") { player.seek(if (st.loopOn) st.loopA ?: 0 else 0) }
        SmallButton("−5 s") { player.seek(player.currentFrame - 5 * SAMPLE_RATE) }
        Box(
            Modifier.size(80.dp, 64.dp).clip(CircleShape).background(if (enabled) Accent else IdleBar)
                .clickable(enabled) { if (player.isPlaying) player.pause() else player.play() }
                .semantics { contentDescription = if (player.isPlaying) "Pause" else "Play" },
            contentAlignment = Alignment.Center) {
            if (player.isPlaying) Row(horizontalArrangement = Arrangement.spacedBy(7.dp)) {
                repeat(2) { Box(Modifier.size(8.dp, 26.dp).background(Color.Black, RoundedCornerShape(2.dp))) }
            } else Icon(Icons.Default.PlayArrow, null, Modifier.size(40.dp), tint = Color.Black)
        }
        SmallButton("+5 s") { player.seek(player.currentFrame + 5 * SAMPLE_RATE) }
    }
}

@Composable
private fun Mixer(st: MixState, mix: ((MixState) -> MixState) -> Unit) = Card("Mixer") {
    Row(horizontalArrangement = Arrangement.spacedBy(6.dp)) {
        for (s in Stem.display) {
            val i = s.ordinal
            val off = st.gains[i] == 0f
            Column(Modifier.weight(1f), horizontalAlignment = Alignment.CenterHorizontally, verticalArrangement = Arrangement.spacedBy(6.dp)) {
                Toggle("S", st.solo[i], Color(0xFFFECA57), "Solo ${s.label}") { mix { it.copy(solo = it.solo.with(i, !it.solo[i])) } }
                Text("${(st.vol[i] * 100).roundToInt()}", color = Muted, fontSize = 12.sp)
                Fader(s.label, st.vol[i], Color(s.color), off) { v -> mix { it.copy(vol = it.vol.with(i, v)) } }
                Text(s.label, fontSize = 12.sp, fontWeight = FontWeight.Bold, maxLines = 1, modifier = Modifier.alpha(if (off) 0.45f else 1f))
                Toggle("M", st.mute[i], Color(0xFFFF6B6B), "Mute ${s.label}") { mix { it.copy(mute = it.mute.with(i, !it.mute[i])) } }
            }
        }
    }
    Text("S plays only the soloed parts. M mutes a part. Double-tap a fader to reset it to 100.", color = Muted, fontSize = 13.sp)
    SmallButton("Reset") { mix { it.copy(vol = List(6) { 1f }, mute = List(6) { false }, solo = List(6) { false }) } }
}

private fun <T> List<T>.with(i: Int, v: T) = toMutableList().also { it[i] = v }

@Composable
private fun Toggle(text: String, on: Boolean, color: Color, label: String, onClick: () -> Unit) {
    Box(
        Modifier.fillMaxWidth().height(40.dp).clip(RoundedCornerShape(8.dp)).background(if (on) color else Well)
            .clickable(onClick = onClick).semantics { contentDescription = label },
        contentAlignment = Alignment.Center) { Text(text, fontWeight = FontWeight.Bold, color = if (on) Color.Black else Color.White) }
}

@Composable
private fun Fader(label: String, value: Float, color: Color, off: Boolean, onChange: (Float) -> Unit) {
    val change by rememberUpdatedState(onChange)
    Canvas(
        Modifier.fillMaxWidth().height(180.dp).alpha(if (off) 0.4f else 1f)
            .semantics {
                contentDescription = "$label volume"
                progressBarRangeInfo = ProgressBarRangeInfo(value, 0f..1f)
                setProgress { change(it.coerceIn(0f, 1f)); true }
            }
            .pointerInput(Unit) { detectTapGestures(onDoubleTap = { change(1f) }) }
            .pointerInput(Unit) {
                val knob = 26.dp.toPx()
                detectVerticalDragGestures { p, _ -> p.consume(); change((1 - (p.position.y - knob / 2) / (size.height - knob)).coerceIn(0f, 1f)) }
            }) {
        val knob = 26.dp.toPx()
        val travel = size.height - knob
        val w = 8.dp.toPx()
        val x = size.width / 2
        for (k in 0..4) {
            val y = knob / 2 + travel * k / 4
            drawLine(PanelEdge, Offset(x - 12.dp.toPx(), y), Offset(x + 12.dp.toPx(), y), 1.dp.toPx())
        }
        drawRoundRect(Well, Offset(x - w / 2, knob / 2), Size(w, travel), CornerRadius(w))
        val y = knob / 2 + travel * (1 - value)
        drawRoundRect(color, Offset(x - w / 2, y), Size(w, size.height - knob / 2 - y), CornerRadius(w))
        val kw = 34.dp.toPx()
        drawRoundRect(Brush.verticalGradient(listOf(Color(0xFFD9D9D9), Color(0xFF8C8C8C)), y - knob / 2, y + knob / 2),
            Offset(x - kw / 2, y - knob / 2), Size(kw, knob), CornerRadius(5.dp.toPx()))
        drawLine(Color(0xFF333333), Offset(x - kw / 2, y), Offset(x + kw / 2, y), 2.dp.toPx())
    }
}

@Composable
private fun Stepper(label: String, shown: String, value: Float, range: ClosedFloatingPointRange<Float>, step: Float, onChange: (Float) -> Unit) {
    fun snap(v: Float) = ((v / step).roundToInt() * step).coerceIn(range)
    Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(8.dp)) {
        Text(label, Modifier.width(48.dp), fontSize = 14.sp)
        SmallButton("−") { onChange(snap(value - step)) }
        Slider(value, { val v = snap(it); if (v != value) onChange(v) }, Modifier.weight(1f).semantics { contentDescription = label }, valueRange = range)
        SmallButton("+") { onChange(snap(value + step)) }
        Text(shown, Modifier.width(44.dp).wrapContentWidth(Alignment.End), fontSize = 14.sp)
    }
}

@Composable
private fun Waveform(song: Song, frame: Int, onSeek: (Int) -> Unit) {
    val seek by rememberUpdatedState(onSeek)
    Canvas(
        Modifier.fillMaxWidth().height(110.dp).clip(RoundedCornerShape(12.dp)).background(Well)
            .semantics { contentDescription = "Song position" }
            .pointerInput(song.id) { detectTapGestures { seek((it.x / size.width * song.frames).toInt()) } }
            .pointerInput(song.id) { detectHorizontalDragGestures { p, _ -> p.consume(); seek((p.position.x / size.width * song.frames).toInt()) } }) {
        val n = song.peaks.size
        val at = frame / song.frames.toFloat() * size.width
        val bar = size.width / n
        song.peaks.forEachIndexed { i, p ->
            val h = (p * size.height * 0.92f).coerceAtLeast(2f)
            drawRect(if (i * bar < at) Accent else IdleBar, Offset(i * bar, (size.height - h) / 2), Size(bar * 0.8f, h))
        }
        val a = song.state.loopA
        val b = song.state.loopB
        if (a != null) {
            val xa = a / song.frames.toFloat() * size.width
            val xb = (b ?: a) / song.frames.toFloat() * size.width
            drawRect(Color(0xFFFECA57).copy(alpha = if (song.state.loopOn) 0.25f else 0.1f), Offset(xa, 0f), Size((xb - xa).coerceAtLeast(3f), size.height))
        }
        drawRect(Color.White, Offset(at, 0f), Size(2.dp.toPx(), size.height))
    }
}
