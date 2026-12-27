package app.yourbeat.android

import android.net.Uri
import android.provider.DocumentsContract
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.foundation.Canvas
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.gestures.detectHorizontalDragGestures
import androidx.compose.foundation.gestures.detectTapGestures
import androidx.compose.foundation.gestures.detectVerticalDragGestures
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.Add
import androidx.compose.material.icons.filled.Close
import androidx.compose.material.icons.filled.Delete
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
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.semantics.ProgressBarRangeInfo
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.progressBarRangeInfo
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.semantics.setProgress
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import kotlin.math.max
import kotlin.math.roundToInt
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.delay
import kotlinx.coroutines.withContext

/** What the parts of the song screen need: the song as it is now, its player, and a way to change it. */
class Session(val id: String, val player: Player) {
    val song: Song get() = Library.song(id) ?: gone
    private val gone = Library.song(id)!!      // for the moment between deleting a song and leaving its screen

    /** The position to show, updated while playing. Read it as late as possible, so little has to be redrawn. */
    val frame = mutableIntStateOf(0)

    val game = Game(this)

    fun edit(change: (Song) -> Song) = Library.edit(id, change)
    fun mix(change: (MixState) -> MixState) = edit { it.copy(state = change(it.state)) }
    fun countIn() = song.run { if (state.countIn > 0) CountIn(state.countIn, bpm ?: 100.0, beatsPerBar) else null }
    fun close() { game.cancel(); NowPlaying.detach(player); player.release() }
    fun loop(range: IntRange) { mix { it.copy(loopA = range.first, loopB = range.last + 1, loopOn = true) }; player.seek(range.first) }
}

@Composable
fun SongScreen(song: Song, onBack: () -> Unit, onSplit: (SplitModel) -> Unit) {
    val context = LocalContext.current
    val version = SongJobs.versions[song.id] ?: 0
    var session by remember(song.id) { mutableStateOf<Session?>(null) }
    var failed by remember(song.id) { mutableStateOf<String?>(null) }

    LaunchedEffect(song.id) { Library.edit(song.id) { it.copy(lastOpened = System.currentTimeMillis()) } }
    // the recording, or its stems once it's split; loaded again after another split
    LaunchedEffect(song.id, song.separated, version) {
        failed = null
        try {
            val tracks = withContext(Dispatchers.IO) { PcmCache.open(song) }
            session?.close()
            val p = Player(context, tracks).apply { title = song.name }
            NowPlaying.attach(context, p)
            session = Session(song.id, p)
            if (song.bpm == null && song.tempoSource == null) SongJobs.findTempo(song.id)
        } catch (e: kotlinx.coroutines.CancellationException) { throw e
        } catch (e: Exception) { failed = "This song's audio couldn't be opened: ${e.message}" }
    }
    DisposableEffect(song.id) { onDispose { session?.close() } }

    Column(Modifier.fillMaxSize()) {
        TopBar(song.name, onBack)
        val s = session
        if (s == null) Box(Modifier.fillMaxWidth().padding(40.dp), contentAlignment = Alignment.Center) {
            failed?.let { Text(it) } ?: Busy("Opening the song…")
        } else SongBody(s, song, onBack, onSplit)
    }
    SongJobs.problems[song.id]?.let { Message(it) { SongJobs.problems.remove(song.id) } }
}

@Composable
private fun SongBody(s: Session, song: Song, onBack: () -> Unit, onSplit: (SplitModel) -> Unit) {
    val player = s.player
    val st = song.state
    val splitting = SplitJob.running?.takeIf { it.songId == song.id }
    LaunchedEffect(player, st, s.game.muted) {
        player.setGains(s.game.gains(st))
        player.setSpeedAndKey(st.tempo, st.semis)
        player.setLoop(st.loop)
    }
    LaunchedEffect(player, song.click == null, song.bpm, song.beatOffset, song.beatsPerBar, st.metroOn, st.metroVol) {
        player.setClick(song.click, if (st.metroOn) st.metroVol else 0f)
    }
    // a take ends when the song stops
    LaunchedEffect(player.isPlaying) { if (!player.isPlaying) s.game.finish() }
    s.game.result?.let { r -> FullScreen({ s.game.result = null }) { ResultScreen(r, s::loop) { s.game.result = null } } }
    LaunchedEffect(player, song.name) { player.title = song.name }
    // splitting needs the processor, so stop the music
    LaunchedEffect(splitting != null) { if (splitting != null) player.pause() }
    if (player.isPlaying && Prefs.keepScreenOn) KeepScreenOn()
    LaunchedEffect(player) {
        while (true) {
            if (player.isPlaying) withFrameNanos { } else delay(50)   // paused: only a seek moves it, so save the battery
            s.frame.intValue = player.currentFrame
        }
    }
    var message by remember { mutableStateOf<String?>(null) }
    var stage by remember { mutableStateOf<Stages?>(null) }
    val scroll = rememberScrollState()

    when (val now = stage) {
        Stages.KARAOKE -> FullScreen({ stage = null }) { KaraokeScreen(s, s.song) { stage = null } }
        Stages.BEAT -> FullScreen({ stage = null }) { BeatScreen(s, s.song) { stage = null } }
        null -> {}
        else -> FullScreen({ stage = null }) { ScoreScreen(s, s.song, now.part!!) { stage = null } }
    }
    if (stage != null) return       // nothing here is visible, so don't redraw it
    Column(Modifier.fillMaxSize().verticalScroll(scroll).padding(horizontal = 14.dp).padding(bottom = 24.dp),
        verticalArrangement = Arrangement.spacedBy(12.dp)) {
        Waveform(song, s.frame, player::seek)
        song.chords?.takeIf { it.isNotEmpty() }?.let { ChordLane(it, s.frame, st.semis, song.bpm, st.tempo) }
        PositionRow(s, song)
        Transport(s, st, splitting == null)
        Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
            StageLink("Karaoke", Glyph.mic, Pink) { stage = Stages.KARAOKE }
            StageLink("Beat mode", Glyph.metronome, Yellow) { stage = Stages.BEAT }
        }
        if (song.separated && splitting == null) Column(verticalArrangement = Arrangement.spacedBy(6.dp)) {
            Text("Tab and sheet music", color = Muted, fontSize = 13.sp, fontWeight = FontWeight.SemiBold)
            Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                for (x in Stages.entries) if (x.part != null) StageLink(x.part.stem.label, Glyph.note, Color(x.part.stem.color), "${x.part.stem.label} tab and sheet music") { stage = x }
            }
        }
        song.credit?.let { Note(it) }

        if (splitting != null) Card("Split into stems") {
            val p = splitting.progress
            if (p == null) LinearProgressIndicator(Modifier.fillMaxWidth()) else LinearProgressIndicator({ p }, Modifier.fillMaxWidth())
            Text(splitting.text, fontSize = 14.sp)
            Note("You can switch apps or lock the phone while this runs.")
            SmallButton("Cancel") { SplitJob.cancelled = true }
        } else {
            if (song.separated) {
                Mixer(st, s::mix)
                GameCard(s, song)
                ChordsCard(s, song)
            } else SplitCard(song, onSplit)
        }
        LyricsCard(s, song) { stage = Stages.KARAOKE }
        SpeedKeyCard(st, s::mix)
        LoopCard(s, song) { message = it }
        MetronomeCard(s, song) { message = it }
        MixesCard(s, song)
        SongCard(s, song, splitting == null, onSplit, onBack)
    }
    message?.let { Message(it) { message = null } }
}

/** The full-screen views of a song. */
private enum class Stages(val part: ScorePart? = null) { KARAOKE, BEAT, BASS(ScorePart.BASS), GUITAR(ScorePart.GUITAR), DRUMS(ScorePart.DRUMS) }

/** A button that opens one of the full-screen views. */
@Composable
private fun RowScope.StageLink(text: String, icon: ImageVector, color: Color, label: String = text, onClick: () -> Unit) {
    val shape = RoundedCornerShape(12.dp)
    Row(Modifier.weight(1f).height(44.dp).clip(shape).background(color.copy(alpha = 0.16f)).border(1.dp, color.copy(alpha = 0.6f), shape)
        .clickable(role = Role.Button, onClick = onClick).semantics { if (label != text) contentDescription = label },
        verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(6.dp, Alignment.CenterHorizontally)) {
        Icon(icon, null, Modifier.size(18.dp), tint = if (Theme.light) Ink else color)
        Text(text, color = if (Theme.light) Ink else color, fontWeight = FontWeight.Bold, fontSize = 14.sp, maxLines = 1)
    }
}

@Composable
private fun PositionRow(s: Session, song: Song) = Row {
    val st = song.state
    val counting = s.player.isPlaying && s.frame.intValue >= 0 && s.player.countingIn
    Text(if (counting) "Count-in…" else formatFrame(s.frame.intValue, true), color = if (counting) AccentText else Muted, fontSize = 13.sp, modifier = Modifier.weight(1f))
    st.loopA?.let { a -> Text("A ${formatFrame(a)}" + (st.loopB?.let { " – B ${formatFrame(it)}" } ?: ""), color = Muted, fontSize = 13.sp) }
    Text(formatTime(song.seconds), color = Muted, fontSize = 13.sp, modifier = Modifier.weight(1f).wrapContentWidth(Alignment.End))
}

@Composable
private fun SplitCard(song: Song, onSplit: (SplitModel) -> Unit) = Card("Split into stems") {
    val model = choice(Prefs.splitModel, SplitModel.FAST)
    val no = Device.unsupported
    if (no != null) { Text(no, fontSize = 14.sp); return@Card }
    Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
        for (m in SplitModel.entries) SmallButton(m.label, on = model == m) { Prefs.splitModel = m.name }
    }
    Note((if (ModelStore.ready(model)) "" else "The first time, YourBeat downloads a 250 MB file for this setting, so use Wi-Fi. ") +
        "Splitting runs on this phone and can take several minutes.")
    BigButton("Split into 6 stems", enabled = SplitJob.running == null, icon = Glyph.wand) { onSplit(model) }
}

@Composable
private fun RoundButton(icon: ImageVector, label: String, onClick: () -> Unit) = SmallButton("", icon = icon, label = label, modifier = Modifier.width(48.dp), onClick = onClick)

/** The big play and pause button. */
@Composable
fun PlayButton(player: Player, enabled: Boolean = true, color: Color = Accent, countIn: () -> CountIn? = { null }) = Box(
    Modifier.size(80.dp, 64.dp).clip(CircleShape).background(if (enabled) color else IdleBar)
        .clickable(enabled) { player.toggle(countIn()) }
        .semantics { contentDescription = if (player.isPlaying) "Pause" else "Play" },
    contentAlignment = Alignment.Center) {
    Icon(if (player.isPlaying) Glyph.pause else Icons.Default.PlayArrow, null, Modifier.size(38.dp), tint = Color.Black)
}

@Composable
private fun Transport(s: Session, st: MixState, enabled: Boolean) {
    Row(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.spacedBy(10.dp, Alignment.CenterHorizontally), verticalAlignment = Alignment.CenterVertically) {
        RoundButton(Glyph.toStart, "Back to the start") { s.player.seek(if (st.loopOn) st.loopA ?: 0 else 0) }
        SmallButton("−5 s", label = "Back 5 seconds") { s.player.skip(-5) }
        PlayButton(s.player, enabled, countIn = s::countIn)
        SmallButton("+5 s", label = "Forward 5 seconds") { s.player.skip(5) }
        SmallButton(if (st.countIn > 0) "${st.countIn} ♩" else "Count", on = st.countIn > 0, label = if (st.countIn > 0) "Count-in on" else "Count-in off") {
            s.mix { it.copy(countIn = if (it.countIn > 0) 0 else 4) }
        }
    }
}

@Composable
private fun Mixer(st: MixState, mix: ((MixState) -> MixState) -> Unit) = Card("Mixer") {
    val none = List(6) { false }
    Row(horizontalArrangement = Arrangement.spacedBy(6.dp)) {
        for (s in Stem.display) {
            val i = s.ordinal
            val off = st.gains[i] == 0f
            Column(Modifier.weight(1f), horizontalAlignment = Alignment.CenterHorizontally, verticalArrangement = Arrangement.spacedBy(6.dp)) {
                Toggle("S", st.solo[i], Yellow, "Solo ${s.label}") { mix { it.copy(solo = it.solo.with(i, !it.solo[i])) } }
                Text("${(st.vol[i] * 100).roundToInt()}", color = Muted, fontSize = 12.sp)
                Fader(s.label, st.vol[i], Color(s.color), off) { v -> mix { it.copy(vol = it.vol.with(i, v)) } }
                Text(s.label, fontSize = 12.sp, fontWeight = FontWeight.Bold, maxLines = 1, modifier = Modifier.alpha(if (off) 0.45f else 1f))
                Toggle("M", st.mute[i], Red, "Mute ${s.label}") { mix { it.copy(mute = it.mute.with(i, !it.mute[i])) } }
            }
        }
    }
    Note("S plays only the soloed parts. M mutes a part. Double-tap a fader to reset it to 100.")
    Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
        Picker("Play along", Stem.display.map { it to "Mute ${it.label.lowercase()}" }, null) { s -> mix { it.copy(solo = none, mute = none.with(s.ordinal, true)) } }
        Picker("Isolate", Stem.display.map { it to "Only ${it.label.lowercase()}" }, null) { s -> mix { it.copy(mute = none, solo = none.with(s.ordinal, true)) } }
        SmallButton("Reset") { mix { it.copy(vol = List(6) { 1f }, mute = none, solo = none) } }
    }
}

@Composable
private fun SpeedKeyCard(st: MixState, mix: ((MixState) -> MixState) -> Unit) = Card("Speed and key") {
    Stepper("Speed", "${(st.tempo * 100).roundToInt()}%", st.tempo, 0.25f..1.5f, 0.05f) { v -> mix { it.copy(tempo = v) } }
    Stepper("Key", (if (st.semis > 0) "+" else "") + st.semis, st.semis.toFloat(), -12f..12f, 1f) { v -> mix { it.copy(semis = v.roundToInt()) } }
    Note("Speed keeps the pitch. Key shifts in semitones, for example −1 for half-step-down tuning.")
    SmallButton("Reset speed and key") { mix { it.copy(tempo = 1f, semis = 0) } }
}

@OptIn(ExperimentalLayoutApi::class)
@Composable
private fun LoopCard(s: Session, song: Song, say: (String) -> Unit) = Card("Loop and markers") {
    val st = song.state
    var naming by remember { mutableStateOf<Int?>(null) }
    FlowRow(horizontalArrangement = Arrangement.spacedBy(8.dp), verticalArrangement = Arrangement.spacedBy(8.dp)) {
        SmallButton("Set A") { val f = s.player.currentFrame; s.mix { it.copy(loopA = f, loopB = it.loopB?.takeIf { b -> b > f }) } }
        SmallButton("Set B") {
            val f = s.player.currentFrame
            val a = st.loopA
            if (a == null || f <= a) say("Set A first, then B later in the song.") else s.mix { it.copy(loopB = f, loopOn = true) }
        }
        SmallButton(if (st.loopOn) "Loop on" else "Loop off", on = st.loopOn) {
            if (st.loopA == null || st.loopB == null) say("Set A and B first.") else s.mix { it.copy(loopOn = !it.loopOn) }
        }
        SmallButton("Clear") { s.mix { it.copy(loopA = null, loopB = null, loopOn = false) } }
        SmallButton("Marker here", icon = Icons.Default.Add) { naming = s.player.currentFrame }
    }
    song.markers.forEachIndexed { k, m ->
        HorizontalDivider(color = PanelEdge)
        Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(6.dp)) {
            Text(formatFrame(m.frame), color = Muted, fontSize = 13.sp, modifier = Modifier.width(38.dp))
            Text(m.label, Modifier.weight(1f), maxLines = 1, overflow = TextOverflow.Ellipsis)
            SmallButton("Go") { s.player.seek(m.frame) }
            SmallButton("Loop") { s.loop(m.frame until (song.markers.getOrNull(k + 1)?.frame ?: song.frames)) }
            RoundButton(Icons.Default.Close, "Remove marker ${m.label}") { s.edit { it.copy(markers = it.markers - m) } }
        }
    }
    naming?.let { f ->
        AskText("Add marker", "", "Verse, Chorus, Solo…", "Add", { naming = null }) { n ->
            s.edit { it.copy(markers = (it.markers + Marker(f, n)).sortedBy(Marker::frame)) }
            naming = null
        }
    }
}

@OptIn(ExperimentalLayoutApi::class)
@Composable
private fun MetronomeCard(s: Session, song: Song, say: (String) -> Unit) = Card("Metronome and count-in") {
    val st = song.state
    val taps = remember { TapTempo() }
    fun setTempo(bpm: Double?) = s.edit { it.copy(bpm = bpm, tempoSource = TempoSource.YOU) }
    val bpm = song.bpm
    fun shown(v: Double?) = v?.let { "%.1f".format(it).removeSuffix(".0") }.orEmpty()
    var typed by remember(bpm) { mutableStateOf(shown(bpm)) }
    FlowRow(horizontalArrangement = Arrangement.spacedBy(8.dp), verticalArrangement = Arrangement.spacedBy(8.dp), itemVerticalAlignment = Alignment.CenterVertically) {
        SmallButton(if (st.metroOn) "Click on" else "Click off", on = st.metroOn, icon = Glyph.metronome) {
            if (bpm == null) say("Set the tempo first: type it or tap along.") else s.mix { it.copy(metroOn = !it.metroOn) }
        }
        Field(typed, "BPM", Modifier.width(96.dp), keyboard = KeyboardOptions(keyboardType = KeyboardType.Decimal)) { t ->
            typed = t
            t.replace(',', '.').toDoubleOrNull()?.takeIf { it in 30.0..300.0 }?.let { v -> if (shown(v) != shown(bpm)) setTempo(v) }
        }
        Text("BPM", color = Muted)
        SmallButton("Tap") { taps.tap(System.currentTimeMillis())?.let { v -> setTempo((v / (if (s.player.isPlaying) st.tempo else 1f) * 10).roundToInt() / 10.0) } }
    }
    FlowRow(horizontalArrangement = Arrangement.spacedBy(8.dp), verticalArrangement = Arrangement.spacedBy(8.dp)) {
        SmallButton("Beat 1 is now") {
            if (bpm == null) say("Set the tempo first.") else { val f = s.player.audibleFrame; s.edit { it.copy(beatOffset = f) } }
        }
        Picker("${song.beatsPerBar} / bar", listOf(2, 3, 4, 5, 6, 7, 12).map { it to "$it beats per bar" }, song.beatsPerBar) { v -> s.edit { it.copy(beatsPerBar = v) } }
        Picker(if (st.countIn == 0) "No count-in" else "Count-in ${st.countIn}", listOf(0 to "No count-in", 2 to "Count-in 2", 4 to "Count-in 4", 8 to "Count-in 8"), st.countIn) { v -> s.mix { it.copy(countIn = v) } }
    }
    Row(verticalAlignment = Alignment.CenterVertically) {
        Text("Click volume", fontSize = 14.sp)
        Spacer(Modifier.width(10.dp))
        Slider(st.metroVol, { v -> s.mix { it.copy(metroVol = v) } }, Modifier.weight(1f).semantics { contentDescription = "Click volume" })
    }
    if (song.id in SongJobs.tempo) Busy("Finding the tempo…")
    else FlowRow(horizontalArrangement = Arrangement.spacedBy(8.dp), verticalArrangement = Arrangement.spacedBy(8.dp)) {
        SmallButton("Detect tempo") { SongJobs.findTempo(song.id) }
        if (bpm != null) {
            // detection can land on double or half the felt tempo; one tap fixes it
            SmallButton("½×", enabled = bpm / 2 >= 30, label = "Half the tempo") { setTempo(bpm / 2) }
            SmallButton("2×", enabled = bpm * 2 <= 300, label = "Double the tempo") { setTempo(bpm * 2) }
        }
    }
    val from = if (bpm == null) "" else when (song.tempoSource) {
        TempoSource.DRUMS -> "Tempo detected from the drums. "
        TempoSource.MIX -> "Tempo detected from the song. Splitting refines it using the drums. "
        TempoSource.YOU -> "Tempo set by you. "
        null -> ""
    }
    Note(from + "If the click feels twice as fast or slow as the song, tap ½× or 2×. Tap along to set the tempo, and press “Beat 1 is now” on a downbeat while playing to line up the click.")
}

@Composable
private fun MixesCard(s: Session, song: Song) = Card("Saved mixes") {
    var name by remember { mutableStateOf("") }
    Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(8.dp)) {
        Field(name, "Name, e.g. Drums out, 80%", Modifier.weight(1f)) { name = it }
        SmallButton("Save") {
            s.edit { it.copy(mixes = it.mixes + SavedMix(name.trim().ifEmpty { "Mix ${it.mixes.size + 1}" }, it.state)) }
            name = ""
        }
    }
    Note("Your faders, speed, key and loop are kept automatically, so the song opens as you left it. Save a mix to switch back to it with one tap. It also remembers the A-B loop, click and count-in.")
    for (m in song.mixes) {
        HorizontalDivider(color = PanelEdge)
        Row(verticalAlignment = Alignment.CenterVertically) {
            Column(Modifier.weight(1f).clickable(onClickLabel = "Use this mix") { s.mix { m.applyTo(it, song.bpm != null) } }.padding(vertical = 4.dp)) {
                Text(m.name, fontWeight = FontWeight.Bold, maxLines = 1, overflow = TextOverflow.Ellipsis)
                Text(m.summary(), color = Muted, fontSize = 13.sp, maxLines = 1, overflow = TextOverflow.Ellipsis)
            }
            RoundButton(Icons.Default.Close, "Remove mix ${m.name}") { s.edit { it.copy(mixes = it.mixes - m) } }
        }
    }
}

@OptIn(ExperimentalLayoutApi::class)
@Composable
private fun SongCard(s: Session, song: Song, free: Boolean, onSplit: (SplitModel) -> Unit, onBack: () -> Unit) = Card("Song") {
    var renaming by remember { mutableStateOf(false) }
    var deleting by remember { mutableStateOf(false) }
    var again by remember { mutableStateOf(false) }
    PlaybackOptions()
    val context = LocalContext.current
    var export by remember { mutableStateOf<String?>(null) }
    var told by remember { mutableStateOf<String?>(null) }
    val saveTo = rememberLauncherForActivityResult(ActivityResultContracts.CreateDocument("application/octet-stream")) { to: Uri? ->
        if (to != null) {
            export = "Saving the stem pack…"
            Work.run({
                try {
                    val stems = PcmCache.open(song)
                    (context.contentResolver.openOutputStream(to, "wt") ?: error("the file couldn't be opened")).buffered().use { out ->
                        var shown = -1
                        StemPack.write(song, stems, out) { p -> val n = (p * 100).toInt(); if (n != shown) { shown = n; Work.main.post { if (export != null) export = "Saving the stem pack… $n%" } } }
                    }
                } catch (e: Exception) {
                    runCatching { DocumentsContract.deleteDocument(context.contentResolver, to) }     // half a pack is no use
                    throw e
                }
            }) { r -> export = null; told = r.fold({ "The stem pack is saved. You can open it in YourBeat on another phone or on the web." }, { "Couldn't save the stem pack: ${it.message ?: it}" }) }
        }
    }
    told?.let { Message(it) { told = null } }
    export?.let { Busy(it) }
    FlowRow(horizontalArrangement = Arrangement.spacedBy(8.dp), verticalArrangement = Arrangement.spacedBy(8.dp)) {
        SmallButton("Rename") { renaming = true }
        if (song.separated && free) SmallButton("Export stem pack", enabled = export == null) { saveTo.launch(StemPack.fileName(song)) }
        if (song.separated && free) SmallButton("Split again", enabled = SplitJob.running == null) { again = true }
        if (free) SmallButton("Delete song", icon = Icons.Default.Delete) { deleting = true }
    }
    if (renaming) AskText("Rename song", song.name, "Name", "Save", { renaming = false }) { n -> s.edit { it.copy(name = n) }; renaming = false }
    if (deleting) Confirm("Delete “${song.name}”?", "This removes the song, its stems, lyrics, chords and scores from this phone.", "Delete", { deleting = false }) {
        s.player.pause()
        onBack()
        Library.delete(song.id)
    }
    if (again) AlertDialog({ again = false },
        confirmButton = { TextButton({ again = false; onSplit(choice(Prefs.splitModel, SplitModel.FAST)) }) { Text("Split again", fontWeight = FontWeight.Bold) } },
        dismissButton = { TextButton({ again = false }) { Text("Cancel") } },
        title = { Text("Split this song again?") },
        text = {
            Column(verticalArrangement = Arrangement.spacedBy(12.dp)) {
                Text("This replaces the stems and works out the chords again. It can take several minutes.")
                Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                    for (m in SplitModel.entries) SmallButton(m.label, on = Prefs.splitModel == m.name) { Prefs.splitModel = m.name }
                }
            }
        })
}

/** Under the waveform: the chord playing now, large, and the next ones coming up. */
@Composable
fun ChordLane(chords: List<ChordEvent>, frame: State<Int>, semis: Int, bpm: Double?, speed: Float) {
    val now by remember(chords) { derivedStateOf { max(0, chords.indexOfLast { it.frame <= frame.value }) } }
    fun label(name: String) = if (name == "N") "–" else ChordDetector.transpose(name, semis)
    Row(Modifier.fillMaxWidth().clip(RoundedCornerShape(12.dp)).background(Violet.copy(alpha = 0.12f)).padding(horizontal = 12.dp, vertical = 6.dp),
        verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(16.dp)) {
        Text(label(chords[now].name), Modifier.widthIn(min = 70.dp), color = if (Theme.light) Color(0xFF6C5CE7) else Violet, fontWeight = FontWeight.Black, fontSize = 30.sp)
        chords.drop(now + 1).take(3).forEachIndexed { k, c ->
            Column {
                Text(label(c.name), Modifier.alpha(if (k == 0) 0.9f else 0.5f), fontWeight = FontWeight.Bold)
                if (k == 0) Countdown(c.frame, frame, bpm, speed)
            }
        }
    }
}

/** Beats (or seconds) until the next chord, at the current speed. */
@Composable
private fun Countdown(to: Int, frame: State<Int>, bpm: Double?, speed: Float) {
    val text by remember(to, bpm, speed) { derivedStateOf {
        val sec = max(0.0, (to - frame.value) / SAMPLE_RATE.toDouble())
        if (bpm != null) max(1, (sec * bpm / 60).roundToInt()).let { "in $it beat" + if (it == 1) "" else "s" } else "in %.1f s".format(sec / speed)
    } }
    Text(text, color = Muted, fontSize = 11.sp)
}

/** The whole chord chart, folded away until you open it. Tap a chord to jump there. */
@OptIn(ExperimentalLayoutApi::class)
@Composable
private fun ChordsCard(s: Session, song: Song) {
    val finding = song.id in SongJobs.chords
    val chords = song.chords.orEmpty().filter { it.name != "N" }
    val chart = !finding && chords.isNotEmpty()
    Card("Chords", if (chart) Prefs.chordsOpen else null, { Prefs.chordsOpen = !Prefs.chordsOpen }) {
        if (finding) Busy("Listening to the guitar, piano and bass for chords…")
        else if (chart) {
            FlowRow(horizontalArrangement = Arrangement.spacedBy(6.dp), verticalArrangement = Arrangement.spacedBy(6.dp)) {
                for (c in chords) Column(
                    Modifier.width(58.dp).clip(RoundedCornerShape(8.dp)).background(Well).clickable { s.player.seek(c.frame) }.padding(vertical = 6.dp),
                    horizontalAlignment = Alignment.CenterHorizontally) {
                    Text(ChordDetector.transpose(c.name, song.state.semis), fontWeight = FontWeight.Bold, fontSize = 15.sp)
                    Text(formatFrame(c.frame), color = Muted, fontSize = 11.sp)
                }
            }
            Note("Found from the stems. Chords follow the Key setting. Tap one to jump there.")
            SmallButton("Find again") { SongJobs.findChords(song.id) }
        } else {
            Note("YourBeat can work out the chords from the guitar, piano and bass parts.")
            SmallButton("Find chords", on = true, icon = Glyph.keys) { SongJobs.findChords(song.id) }
        }
    }
}

internal fun <T> List<T>.with(i: Int, v: T) = toMutableList().also { it[i] = v }

@Composable
private fun Toggle(text: String, on: Boolean, color: Color, label: String, onClick: () -> Unit) {
    Box(
        Modifier.fillMaxWidth().height(40.dp).clip(RoundedCornerShape(8.dp)).background(if (on) color else Well)
            .clickable(onClick = onClick).semantics { contentDescription = label },
        contentAlignment = Alignment.Center) { Text(text, fontWeight = FontWeight.Bold, color = if (on) Color.Black else Ink) }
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
private fun Waveform(song: Song, frame: State<Int>, onSeek: (Int) -> Unit) {
    val seek by rememberUpdatedState(onSeek)
    Canvas(
        Modifier.fillMaxWidth().height(110.dp).clip(RoundedCornerShape(12.dp)).background(Well)
            .semantics { contentDescription = "Song position" }
            .pointerInput(song.id) { detectTapGestures { seek((it.x / size.width * song.frames).toInt()) } }
            .pointerInput(song.id) { detectHorizontalDragGestures { p, _ -> p.consume(); seek((p.position.x / size.width * song.frames).toInt()) } }) {
        val n = song.peaks.size
        val at = frame.value / song.frames.toFloat() * size.width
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
            drawRect(Yellow.copy(alpha = if (song.state.loopOn) 0.25f else 0.1f), Offset(xa, 0f), Size((xb - xa).coerceAtLeast(3f), size.height))
        }
        for (m in song.markers) drawRect(Color(0xFFFFD27A), Offset(m.frame / song.frames.toFloat() * size.width, 0f), Size(2.dp.toPx(), 12.dp.toPx()))
        drawRect(Ink, Offset(at, 0f), Size(2.dp.toPx(), size.height))
    }
}
