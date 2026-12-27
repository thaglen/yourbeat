package app.yourbeat.android

import android.content.ClipData
import android.content.ClipboardManager
import androidx.compose.foundation.ExperimentalFoundationApi
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.combinedClickable
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.itemsIndexed
import androidx.compose.foundation.lazy.rememberLazyListState
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.Add
import androidx.compose.material.icons.filled.Check
import androidx.compose.material.icons.filled.Edit
import androidx.compose.material.icons.filled.MoreVert
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.AnnotatedString
import androidx.compose.ui.text.SpanStyle
import androidx.compose.ui.text.buildAnnotatedString
import androidx.compose.ui.text.font.FontStyle
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.withStyle
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import kotlin.math.max
import kotlin.math.min

/** A lyric line with unsure words and unheard stretches in orange. */
private fun marked(line: String): AnnotatedString = buildAnnotatedString {
    line.split(' ').filter { it.isNotEmpty() }.forEachIndexed { k, w ->
        if (k > 0) append(" ")
        when {
            w == LyricsWriter.UNHEARD -> withStyle(SpanStyle(AccentText, fontWeight = FontWeight.Bold)) { append("[ ? ]") }
            w.endsWith(LyricsWriter.UNSURE) -> withStyle(SpanStyle(AccentText, fontStyle = FontStyle.Italic)) { append(w.removeSuffix(LyricsWriter.UNSURE) + "?") }
            else -> append(w)
        }
    }
}

/**
 * Lyrics for singing along: written on the phone from the separated vocals (already synced), or pasted in and synced
 * by tapping along once. YourBeat never downloads lyrics.
 */
@OptIn(ExperimentalLayoutApi::class)
@Composable
fun LyricsCard(s: Session, song: Song, onKaraoke: () -> Unit) = Card("Lyrics") {
    val context = LocalContext.current
    val lines = song.lyricLines
    val writing = LyricsJob.running[song.id]
    var askDownload by remember { mutableStateOf(false) }
    var askRewrite by remember { mutableStateOf(false) }
    var editing by remember { mutableStateOf<Int?>(null) }
    var stamps by remember { mutableStateOf<List<Int>?>(null) }     // while syncing
    var open by remember { mutableStateOf(true) }

    fun write() { if (LyricsJob.ready) LyricsJob.start(context, song.id) else askDownload = true }
    LaunchedEffect(LyricsJob.offer) {
        if (LyricsJob.offer == song.id && SplitJob.finished == null) { LyricsJob.offer = null; if (lines.isEmpty()) askDownload = true }
    }

    LyricsJob.problems[song.id]?.let { Note(it, color = Red) }
    if (writing != null) {
        KeepScreenOn()
        val p = writing.progress
        if (p == null) LinearProgressIndicator(Modifier.fillMaxWidth()) else LinearProgressIndicator({ p }, Modifier.fillMaxWidth())
        Text(writing.text, fontSize = 14.sp)
        Note("You can switch apps or lock the phone while this runs.")
        SmallButton("Cancel") { LyricsJob.cancel(song.id) }
    } else if (lines.isEmpty()) {
        Note(if (song.separated) "YourBeat can write the lyrics by listening to the vocals, on your phone. Or paste them in, and tap along once to sync them."
            else "Split the song first and YourBeat can write the lyrics from the vocals. You can also paste them in.")
        FlowRow(horizontalArrangement = Arrangement.spacedBy(8.dp), verticalArrangement = Arrangement.spacedBy(8.dp)) {
            if (song.separated) SmallButton("Write from vocals", on = true, icon = Glyph.mic) { write() }
            SmallButton("Paste lyrics", icon = Glyph.quote) { editing = 0 }
        }
    } else {
        if (song.lyricsEdited) Note("✓ Edited by you and saved", color = if (Theme.light) Color(0xFF0E8A68) else Teal)
        else if (song.lyricsByAI) Note("Written from the vocals. Words with an orange ? were hard to make out, and [ ? ] marks singing where no words could be heard. Tap Edit to fix them.")
        BigButton("Karaoke: full screen", icon = Glyph.mic, color = Pink, onClick = onKaraoke)
        val taps = stamps
        fun sync(list: List<Int>) {
            stamps = list
            if (list.size >= lines.size) { stamps = null; s.edit { it.withLyrics(it.lyrics, list, LyricsFrom.SYNC) } }
        }
        FlowRow(horizontalArrangement = Arrangement.spacedBy(8.dp), verticalArrangement = Arrangement.spacedBy(8.dp)) {
            if (taps != null) {
                SmallButton("Next line", on = true) { sync(taps + s.player.audibleFrame) }
                SmallButton("Cancel") { stamps = null }
            } else {
                SmallButton("Edit", icon = Icons.Default.Edit) { editing = -1 }
                SmallButton(if (song.lyricTimes == null) "Sync" else "Sync again", icon = Glyph.metronome) {
                    stamps = emptyList()
                    s.player.seek(0)
                    s.player.play()
                }
                if (song.separated) SmallButton("Write again", icon = Glyph.mic) { if (song.lyricsEdited || !song.lyricsByAI) askRewrite = true else write() }
                SmallButton(if (open) "Hide" else "Show") { open = !open }
            }
        }
        if (taps != null) Note("Tap Next line as each line starts. Line ${min(taps.size + 1, lines.size)} of ${lines.size}.", color = AccentText)
        if (open) {
            val current = song.lyricAt(s.frame.intValue)
            LineList(lines, if (taps != null) taps.size - 1 else current ?: -1, { i -> if (taps == null) song.lyricTimes?.getOrNull(i)?.let(s.player::seek) }, { editing = it })
            Note(if (song.lyricTimes != null) "Tap a line to jump there. Touch and hold a line to edit it." else "Touch and hold a line to edit it.")
        }
    }

    editing?.let { LyricsEditor(s, song, startInText = lines.isEmpty(), focus = it) { editing = null } }
    if (askDownload) AlertDialog({ askDownload = false },
        confirmButton = { TextButton({ askDownload = false; Prefs.lyricsOffered = true; LyricsJob.start(context, song.id) }) { Text("Download and write", fontWeight = FontWeight.Bold) } },
        dismissButton = { TextButton({ askDownload = false; Prefs.lyricsOffered = true }) { Text("Not now") } },
        title = { Text("Download the lyrics model?") },
        text = { Text("YourBeat writes lyrics with Whisper, a speech model that runs on your phone, so your music never leaves it. It's a one-time download of about ${LyricsFile.MB} MB, so use Wi-Fi.") })
    if (askRewrite) Confirm("Replace your lyrics?", "Writing the lyrics again from the vocals replaces the lyrics you typed or changed.", "Write again", { askRewrite = false }) { askRewrite = false; write() }
}

@OptIn(ExperimentalFoundationApi::class)
@Composable
private fun LineList(lines: List<String>, current: Int, onTap: (Int) -> Unit, onHold: (Int) -> Unit) {
    val list = rememberLazyListState()
    LaunchedEffect(current) { if (current >= 0) list.animateScrollToItem(current, -list.layoutInfo.viewportSize.height / 3) }
    LazyColumn(Modifier.fillMaxWidth().height(260.dp).clip(RoundedCornerShape(12.dp)).background(Well.copy(alpha = 0.5f)), list, PaddingValues(12.dp)) {
        itemsIndexed(lines) { i, line ->
            Text(marked(line), Modifier.fillMaxWidth().combinedClickable(onLongClickLabel = "Edit this line", onLongClick = { onHold(i) }, onClick = { onTap(i) }).padding(vertical = 6.dp),
                color = if (i == current) AccentText else if (i < current) Muted else Ink,
                fontSize = if (i == current) 20.sp else 16.sp, fontWeight = if (i == current) FontWeight.Bold else FontWeight.Normal)
        }
    }
}

/**
 * Edits lyrics line by line without losing their timing: each line keeps its start time, which you can set to the
 * playing position or nudge. A plain text mode is there for pasting or bigger rewrites.
 */
@Composable
fun LyricsEditor(s: Session, song: Song, startInText: Boolean, focus: Int, onClose: () -> Unit) {
    val rows = remember { LyricRow.of(song.lyrics.orEmpty(), song.lyricTimes).toMutableStateList() }
    val before = remember { rows.map { it.text to it.time } }
    var text by remember { mutableStateOf(rows.joinToString("\n") { it.text }) }
    var plain by remember { mutableStateOf(startInText) }
    var askDiscard by remember { mutableStateOf(false) }
    var askRestore by remember { mutableStateOf(false) }

    fun put(new: List<LyricRow>) { rows.clear(); rows.addAll(new); text = new.joinToString("\n") { it.text } }
    fun result() = (if (plain) LyricRow.merge(LyricRow.split(text), rows) else rows.toList()).map { it.copy(text = it.text.trim()) }.filter { it.text.isNotEmpty() }
    fun close() { if (result().map { it.text to it.time } != before) askDiscard = true else onClose() }
    fun save() {
        val kept = result()
        val from = if (before.isEmpty()) LyricsFrom.PASTE else LyricsFrom.EDIT
        if (kept.map { it.text to it.time } != before) s.edit { it.withLyrics(kept.joinToString("\n") { r -> r.text }, LyricRow.fillTimes(kept.map { r -> r.time }, song.frames), from) }
        onClose()
    }

    FullScreen(::close) {
        Column(Modifier.fillMaxSize().safeDrawingPadding().imePadding()) {
            TopBar("Edit lyrics", ::close) {
                EditorMenu(plain, rows, text, song, { put(it) }, { askRestore = true })
                SmallButton("Save", on = true) { save() }
            }
            Row(Modifier.padding(horizontal = 14.dp, vertical = 6.dp), horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                SmallButton("Lines", on = !plain) { if (plain) { put(LyricRow.merge(LyricRow.split(text), rows)); plain = false } }
                SmallButton("Plain text", on = plain) { if (!plain) { text = rows.joinToString("\n") { it.text }; plain = true } }
            }
            Box(Modifier.weight(1f)) {
                if (plain) Column(Modifier.padding(horizontal = 14.dp), verticalArrangement = Arrangement.spacedBy(8.dp)) {
                    Note("One line per sung line. Blank lines are ignored. Lines you leave unchanged keep their timing.")
                    Field(text, "Paste or type the lyrics here", Modifier.fillMaxSize(), singleLine = false) { text = it }
                } else Rows(s, song, rows, focus)
            }
            EditorTransport(s, if (plain) 0 else rows.count { it.marked })
        }
        if (askDiscard) Confirm("Discard your changes?", "The lyrics go back to how they were before you opened this screen.", "Discard", { askDiscard = false }, onClose)
        if (askRestore) Confirm("Go back to the lyrics as written from the vocals?", "Your edits are replaced when you save.", "Restore", { askRestore = false }) {
            askRestore = false
            put(LyricRow.of(song.lyricsWritten.orEmpty(), song.lyricsWrittenTimes))
        }
    }
}

@Composable
private fun EditorMenu(plain: Boolean, rows: MutableList<LyricRow>, text: String, song: Song, put: (List<LyricRow>) -> Unit, onRestore: () -> Unit) = Box {
    val context = LocalContext.current
    val clips = context.getSystemService(ClipboardManager::class.java)
    var open by remember { mutableStateOf(false) }
    @Composable fun item(name: String, act: () -> Unit) = DropdownMenuItem({ Text(name) }, { open = false; act() })
    fun now() = if (plain) LyricRow.merge(LyricRow.split(text), rows) else rows.toList()
    IconButton({ open = true }) { Icon(Icons.Default.MoreVert, "More", tint = AccentText) }
    DropdownMenu(open, { open = false }, containerColor = Panel) {
        item("Replace with pasted text") {
            clips.primaryClip?.getItemAt(0)?.coerceToText(context)?.toString()?.let { put(LyricRow.merge(LyricRow.split(it), now())) }
        }
        if (now().any { it.marked }) item("Accept all unsure words") { put(now().map { it.accepted() }) }
        item("Copy lyrics") { clips.setPrimaryClip(ClipData.newPlainText("Lyrics", if (plain) text else rows.joinToString("\n") { it.text })) }
        if (song.lyricsWritten != null && song.lyricsEdited) item("Restore the written version", onRestore)
        if (rows.any { it.time != null }) item("Clear all times") { put(now().map { it.copy(time = null) }) }
    }
}

@Composable
private fun Rows(s: Session, song: Song, rows: MutableList<LyricRow>, focus: Int) {
    val list = rememberLazyListState()
    LaunchedEffect(Unit) { if (focus > 0 && focus < rows.size) list.scrollToItem(max(0, focus - 1)) }
    LazyColumn(Modifier.fillMaxSize(), list, PaddingValues(horizontal = 14.dp, vertical = 6.dp), verticalArrangement = Arrangement.spacedBy(8.dp)) {
        itemsIndexed(rows, key = { _, r -> r.id }) { _, r ->
            fun change(to: LyricRow) { val i = rows.indexOfFirst { it.id == r.id }; if (i >= 0) rows[i] = to }
            Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(6.dp)) {
                TimeChip(s, song, r, ::change)
                Field(r.text, "Lyric line", Modifier.weight(1f), singleLine = false) { change(r.copy(text = it.replace("\n", " "))) }
                if (r.marked) IconButton({ change(r.accepted()) }, Modifier.size(40.dp)) { Icon(Icons.Default.Check, "Accept this line as it is", tint = Teal) }
                Box {
                    var open by remember { mutableStateOf(false) }
                    IconButton({ open = true }, Modifier.size(36.dp)) { Icon(Icons.Default.MoreVert, "Line options", tint = Muted) }
                    DropdownMenu(open, { open = false }, containerColor = Panel) {
                        DropdownMenuItem({ Text("Add a line below") }, { open = false; rows.add(rows.indexOfFirst { it.id == r.id } + 1, LyricRow("", null)) })
                        DropdownMenuItem({ Text("Delete this line", color = Red) }, { open = false; rows.removeAll { it.id == r.id } })
                    }
                }
            }
        }
        item {
            Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
                SmallButton("Add a line", icon = Icons.Default.Add) { rows.add(LyricRow("", null)) }
                Note("Tap a line's time to set it to where the song is playing, nudge it, or play from there." +
                    if (rows.any { it.marked }) " Lines with ${LyricsWriter.UNSURE} or ${LyricsWriter.UNHEARD} were hard to hear: tap ✓ to accept a line as it is." else "")
            }
        }
    }
}

@Composable
private fun TimeChip(s: Session, song: Song, r: LyricRow, change: (LyricRow) -> Unit) = Box {
    var open by remember { mutableStateOf(false) }
    val t = r.time
    Text(t?.let { formatFrame(it, true) } ?: "set time", Modifier.width(66.dp).clip(RoundedCornerShape(10.dp)).background(Well).clickable { open = true }
        .semantics { contentDescription = if (t == null) "Set the time of this line" else "Line starts at ${formatFrame(t, true)}" }.padding(vertical = 12.dp),
        color = if (t == null) Muted else AccentText, fontSize = 12.sp, textAlign = androidx.compose.ui.text.style.TextAlign.Center)
    DropdownMenu(open, { open = false }, containerColor = Panel) {
        val quarter = SAMPLE_RATE / 4
        @Composable fun item(name: String, act: () -> Unit) = DropdownMenuItem({ Text(name) }, { open = false; act() })
        item("Starts now (${formatFrame(s.frame.intValue, true)})") { change(r.copy(time = s.player.audibleFrame)) }
        if (t != null) {
            item("A bit earlier (−0.25 s)") { change(r.copy(time = max(0, t - quarter))) }
            item("A bit later (+0.25 s)") { change(r.copy(time = min(song.frames, t + quarter))) }
            item("Play from just before") { s.player.seek(max(0, t - SAMPLE_RATE)); s.player.play() }
            item("Clear the time") { change(r.copy(time = null)) }
        }
    }
}

@Composable
private fun EditorTransport(s: Session, unsure: Int) = Row(
    Modifier.fillMaxWidth().background(Panel).padding(horizontal = 14.dp, vertical = 8.dp), verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(10.dp)) {
    SmallButton("−5 s", label = "Back 5 seconds") { s.player.skip(-5) }
    SmallButton(if (s.player.isPlaying) "Pause" else "Play", on = true) { s.player.toggle() }
    SmallButton("+5 s", label = "Forward 5 seconds") { s.player.skip(5) }
    Text(formatFrame(s.frame.intValue, true), Modifier.weight(1f), fontSize = 14.sp)
    if (unsure > 0) Text("$unsure unsure", color = AccentText, fontWeight = FontWeight.Bold, fontSize = 13.sp)
}
