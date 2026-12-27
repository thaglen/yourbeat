package app.yourbeat.android

import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.text.selection.SelectionContainer
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp

@Composable
fun Page(title: String, onBack: () -> Unit, content: @Composable ColumnScope.() -> Unit) = Column(Modifier.fillMaxSize()) {
    TopBar(title, onBack)
    Column(Modifier.weight(1f).verticalScroll(rememberScrollState()).padding(horizontal = 14.dp).padding(bottom = 24.dp),
        verticalArrangement = Arrangement.spacedBy(12.dp), content = content)
}

@Composable
private fun Option(text: String, on: Boolean, onClick: () -> Unit) = Row(
    Modifier.fillMaxWidth().clickable(role = Role.RadioButton, onClick = onClick).heightIn(min = 44.dp), verticalAlignment = Alignment.CenterVertically) {
    RadioButton(on, null)
    Spacer(Modifier.width(10.dp))
    Text(text)
}

@Composable
fun SwitchRow(text: String, on: Boolean, onChange: (Boolean) -> Unit) = Row(
    Modifier.fillMaxWidth().clickable(role = Role.Switch) { onChange(!on) }.heightIn(min = 48.dp), verticalAlignment = Alignment.CenterVertically) {
    Text(text, Modifier.weight(1f))
    Switch(on, null)
}

@Composable
fun SettingsScreen(onBack: () -> Unit, go: (String) -> Unit, onTest: (Song) -> Unit) = Page("Settings", onBack) {
    Card("Appearance") {
        for (t in ThemeChoice.entries) Option(t.label, Prefs.theme == t.name) { Prefs.theme = t.name }
    }
    Card("While YourBeat plays") {
        PlaybackOptions()
        Note("Music keeps playing when the phone locks, and you can pause or skip from the lock screen. An app can't block calls or notification sounds. Turn on Do Not Disturb for a quiet practice session.")
    }
    Card("Splitting") {
        for (m in SplitModel.entries) Option(m.label, Prefs.splitModel == m.name) { Prefs.splitModel = m.name }
        Note("Best quality uses longer pieces of the song and can sound a little cleaner. It takes longer and needs its own 260 MB download.")
        if (SplitLog.exists) SmallButton("Last split report") { go("log") }
    }
    Card("Storage") {
        Note("See what your songs use, choose the audio quality, and free up space.")
        SmallButton("Open storage", icon = Glyph.disk) { go("storage") }
    }
    var error by remember { mutableStateOf<String?>(null) }
    var busy by remember { mutableStateOf(false) }
    PhoneCard(!busy) {
        val old = Library.songs.firstOrNull { it.name == "Test tune" }
        if (old != null) onTest(old) else {
            busy = true
            Work.run({ Library.testTune() }) { r -> busy = false; r.onSuccess { Library.save(it); onTest(it) }.onFailure { error = "${it.message ?: it}" } }
        }
    }
    Card("Open source") {
        Note("YourBeat is built with these. Tap one to read its license.")
        for (o in OpenSource.entries) Text(o.label, Modifier.fillMaxWidth().clickable(role = Role.Button) { go("license/${o.name}") }.padding(vertical = 10.dp))
    }
    error?.let { Message(it) { error = null } }
    Text(versionText, Modifier.fillMaxWidth().padding(vertical = 8.dp), color = Muted, fontSize = 13.sp, textAlign = TextAlign.Center)
}

@Composable
fun PlaybackOptions() {
    Row(verticalAlignment = Alignment.CenterVertically) {
        Text("Other apps' sound", Modifier.weight(1f))
        val now = choice(Prefs.otherAudio, OtherAudio.SILENCE)
        Picker(now.label, OtherAudio.entries.map { it to it.label }, now) { Prefs.otherAudio = it.name }
    }
    SwitchRow("Keep the screen on while playing", Prefs.keepScreenOn) { Prefs.keepScreenOn = it }
}

@Composable
fun LogScreen(onBack: () -> Unit) = Page("Last split report", onBack) {
    val context = LocalContext.current
    SmallButton("Share report") { shareReport(context) }
    SelectionContainer { Text(remember { SplitLog.text() }, fontFamily = FontFamily.Monospace, fontSize = 11.sp, lineHeight = 15.sp) }
}

fun formatBytes(b: Long): String = when {
    b >= 1_000_000_000 -> "%.1f GB".format(b / 1e9)
    b >= 1_000_000 -> "${b / 1_000_000} MB"
    else -> "${b / 1000} KB"
}

private const val STALE_MS = 60L * 86_400_000

@Composable
fun StorageScreen(onBack: () -> Unit) = Page("Storage", onBack) {
    var stamp by remember { mutableIntStateOf(0) }
    val songs = Library.songs.toList()
    val sizes by produceState(emptyMap<String, Long>(), songs, stamp) {
        value = kotlinx.coroutines.withContext(kotlinx.coroutines.Dispatchers.IO) { songs.associate { it.id to sizeOf(Library.dir(it.id)) } }
    }
    val models = remember(stamp) { ModelStore.size(SplitModel.entries) }
    val lyricsModel = remember(stamp) { ModelStore.size(LyricsFile.entries) }
    val cache = remember(stamp, sizes) { sizeOf(PcmCache.root) }
    var working by remember { mutableStateOf<String?>(null) }
    var ask by remember { mutableStateOf<Ask?>(null) }

    @Composable fun line(name: String, size: Long) = Row { Text(name, Modifier.weight(1f)); Text(formatBytes(size), color = Muted) }
    Card("Used on this phone") {
        line("Songs", sizes.values.sum())
        line("Splitting files", models)
        line("Lyrics model", lyricsModel)
        line("Ready-to-play copies of recent songs", cache)
        Note("The ready-to-play copies let recent songs open at once. YourBeat and Android clear them by themselves when space is needed.")
    }
    Card("Audio quality for new songs") {
        for (q in Quality.entries) Option(q.label, Quality.current == q) { Prefs.quality = q.name }
        Note("About ${(Quality.current.mbPerMinute * 4).toInt()} MB for a 4-minute split song. Standard sounds the same as the original for practice.")
    }
    Card("Free up space") {
        val w = working
        if (w != null) { Busy(w); return@Card }
        val raw = songs.filter { Library.isRaw(it.id) }
        if (raw.isNotEmpty()) SmallButton("Compress ${raw.size} older song${if (raw.size == 1) "" else "s"}") {
            fun next(k: Int) {
                val s = raw.getOrNull(k) ?: run { working = null; stamp++; return }
                working = "Compressing ${k + 1} of ${raw.size}: ${s.name}…"
                Work.run({ Library.compress(s.id) }) { next(k + 1) }
            }
            next(0)
        }
        val cutoff = System.currentTimeMillis() - STALE_MS
        val stale = songs.filter { it.separated && (it.lastOpened ?: it.createdAt) < cutoff && SplitJob.running?.songId != it.id }
        if (stale.isNotEmpty()) SmallButton("Remove stems from ${stale.size} song${if (stale.size == 1) "" else "s"} not opened in 60 days") {
            ask = Ask("Remove stems from ${stale.size} song${if (stale.size == 1) "" else "s"}?",
                "The songs stay, with their lyrics, chords, markers and mixes. You can split them again any time.", "Remove") {
                stale.forEach { Library.removeStems(it.id) }
            }
        }
        if (cache > 0) SmallButton("Clear the ready-to-play copies") {
            PcmCache.root.listFiles().orEmpty().filter { it.name != SplitJob.running?.songId }.forEach { it.deleteRecursively() }
            stamp++
        }
        if (models > 0 && SplitJob.running == null) SmallButton("Remove the splitting files") {
            ask = Ask("Remove the splitting files?", "They download again the next time you split a song.", "Remove") { ModelStore.remove(SplitModel.entries) }
        }
        if (lyricsModel > 0 && LyricsJob.running.isEmpty()) SmallButton("Remove the lyrics model") {
            ask = Ask("Remove the lyrics model?", "It downloads again the next time YourBeat writes lyrics. Your lyrics stay.", "Remove") { ModelStore.remove(LyricsFile.entries) }
        }
        Note("Removing stems keeps the song, its lyrics, chords, markers and mixes. Split it again any time.")
    }
    if (songs.isNotEmpty()) Card("Songs by size") {
        for (s in songs.sortedByDescending { sizes[it.id] ?: 0 }) Row(verticalAlignment = Alignment.CenterVertically) {
            Column(Modifier.weight(1f)) {
                Text(s.name, maxLines = 1, overflow = TextOverflow.Ellipsis, fontWeight = FontWeight.SemiBold)
                Text(formatBytes(sizes[s.id] ?: 0) + if (Library.isRaw(s.id)) " · not compressed yet" else "", color = Muted, fontSize = 13.sp)
            }
            if (SplitJob.running?.songId != s.id) {
                val options = listOfNotNull(if (s.separated) false to "Remove stems" else null, true to "Delete song")
                Picker("Free up", options, null) { all ->
                    ask = if (all) Ask("Delete “${s.name}”?", "This removes the song, its stems, lyrics, chords and scores from this phone.", "Delete") { Library.delete(s.id) }
                    else Ask("Remove the stems of “${s.name}”?", "The song stays, with its lyrics, chords, markers and mixes. You can split it again any time.", "Remove") { Library.removeStems(s.id) }
                }
            }
        }
    }
    ask?.let { a -> Confirm(a.title, a.text, a.action, { ask = null }) { a.act(); ask = null; stamp++ } }
}

private class Ask(val title: String, val text: String, val action: String, val act: () -> Unit)
