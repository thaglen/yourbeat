package app.yourbeat.android

import android.net.Uri
import androidx.activity.compose.BackHandler
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.foundation.ExperimentalFoundationApi
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.combinedClickable
import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.filled.KeyboardArrowRight
import androidx.compose.material.icons.filled.Add
import androidx.compose.material.icons.filled.Info
import androidx.compose.material.icons.filled.MoreVert
import androidx.compose.material.icons.filled.Search
import androidx.compose.material.icons.filled.Settings
import androidx.compose.material.icons.filled.Star
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import kotlin.math.roundToInt

@Composable
fun LibraryScreen(go: (String) -> Unit, onTest: (Song) -> Unit) {
    val context = LocalContext.current
    var busy by remember { mutableStateOf<String?>(null) }
    var error by remember { mutableStateOf<String?>(null) }
    var search by rememberSaveable { mutableStateOf("") }
    var filter by remember { mutableStateOf<LibraryFilter>(LibraryFilter.All) }
    var selected by remember { mutableStateOf<Set<String>?>(null) }      // null when not selecting
    var deleting by remember { mutableStateOf<List<Song>>(emptyList()) }
    var editing by remember { mutableStateOf<Song?>(null) }
    var newFolderFor by remember { mutableStateOf<Song?>(null) }

    val songs = Library.songs
    val folders = Library.folders
    (filter as? LibraryFilter.Folder)?.let { if (it.name !in folders) filter = LibraryFilter.All }
    val sort = choice(Prefs.librarySort, LibrarySort.ADDED)
    val shown = sort.sort(songs.filter { filter.matches(it) && it.matches(search) })

    /** Adds songs one after another, then opens the song if there was only one. */
    fun add(jobs: List<() -> Song>, open: Boolean) {
        val job = jobs.firstOrNull() ?: run { busy = null; return }
        Work.run(job) { r ->
            r.onSuccess { s ->
                Library.save(s.copy(folder = (filter as? LibraryFilter.Folder)?.name))      // new songs go in the folder being viewed
                if (s.separated) SongJobs.findChords(s.id)
                if (open) go("song/${s.id}")
            }.onFailure { error = "Couldn't add that song: ${it.message ?: it}" }
            add(jobs.drop(1), false)
        }
    }
    val pick = rememberLauncherForActivityResult(ActivityResultContracts.OpenMultipleDocuments()) { uris: List<Uri> ->
        if (uris.isNotEmpty() && busy == null) {
            busy = "Adding the song…"
            add(uris.mapIndexed { i, u -> {
                val which = if (uris.size > 1) "song ${i + 1} of ${uris.size}" else "the song"
                Library.import(context, u) { p -> Work.main.post { if (busy != null) busy = "Adding $which… ${(p * 100).toInt()}%" } }
            } }, uris.size == 1)
        }
    }
    val pickPack = rememberLauncherForActivityResult(ActivityResultContracts.OpenDocument()) { u: Uri? ->
        if (u != null && busy == null) {
            busy = "Adding the stem pack…"
            add(listOf { Library.importPack(context, u) { p -> Work.main.post { if (busy != null) busy = "Adding the stem pack… ${(p * 100).toInt()}%" } } }, true)
        }
    }
    fun test() {
        val old = songs.firstOrNull { it.name == "Test tune" }
        if (old != null) onTest(old) else {
            busy = "Making the test tune…"
            Work.run({ Library.testTune() }) { r -> busy = null; r.onSuccess { Library.save(it); onTest(it) }.onFailure { error = "${it.message ?: it}" } }
        }
    }

    BackHandler(selected != null) { selected = null }
    Column(Modifier.fillMaxSize()) {
        LazyColumn(Modifier.weight(1f), contentPadding = PaddingValues(16.dp), verticalArrangement = Arrangement.spacedBy(12.dp)) {
            item {
                Row(verticalAlignment = Alignment.CenterVertically, modifier = Modifier.padding(top = 8.dp)) {
                    Logo(Modifier.size(52.dp))
                    Spacer(Modifier.width(10.dp))
                    Column {
                        Wordmark()
                        val split = songs.count { it.separated }
                        Text(if (songs.isEmpty()) "Split any song into 6 parts and play along."
                            else "${songs.size} song${if (songs.size == 1) "" else "s"} · $split split into stems", color = Muted, fontSize = 14.sp)
                    }
                }
            }
            item {
                Row(horizontalArrangement = Arrangement.spacedBy(10.dp)) {
                    Tile("Scores", Glyph.trophy, Teal, Modifier.weight(1f)) { go("scores") }
                    Tile("Settings", Icons.Default.Settings, Blue, Modifier.weight(1f)) { go("settings") }
                }
            }
            if (!Prefs.phoneTested) item { PhoneCard(busy == null, ::test) }
            item {
                Row(verticalAlignment = Alignment.CenterVertically) {
                    Box(Modifier.weight(1f)) { SectionTitle("Your songs", Glyph.note, Accent) }
                    if (songs.isNotEmpty()) TextButton({ selected = if (selected == null) emptySet() else null }) {
                        Text(if (selected == null) "Select" else "Done", color = AccentText, fontWeight = FontWeight.Bold)
                    }
                    AddMenu(busy == null, listOf(
                        Triple("Music files", Glyph.folder) { pick.launch(arrayOf("audio/*", "application/ogg")) },
                        Triple("Listen and record", Glyph.mic) { go("record") },
                        Triple("Stem pack (.yourbeat)", Glyph.layers) { pickPack.launch(arrayOf("*/*")) }))
                }
            }
            busy?.let { b -> item { Busy(b) } }
            if (songs.isEmpty() && busy == null) item {
                Note("No songs yet. Tap Add to bring in an MP3, M4A, WAV or FLAC file that you own, or to record one playing out loud.")
            }
            if (songs.isNotEmpty()) item {
                Field(search, "Search songs, artists, folders", Modifier.fillMaxWidth(), leading = Icons.Default.Search) { search = it }
            }
            if (songs.isNotEmpty()) item {
                Row(Modifier.horizontalScroll(rememberScrollState()), horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                    Picker(sort.label, LibrarySort.entries.map { it to it.label }, sort, icon = Glyph.sort) { Prefs.librarySort = it.name }
                    for (f in listOf(LibraryFilter.All, LibraryFilter.Favorites, LibraryFilter.Split, LibraryFilter.NotSplit) + folders.map { LibraryFilter.Folder(it) })
                        SmallButton(f.label, on = f == filter,
                            icon = when (f) { LibraryFilter.Favorites -> Icons.Default.Star; is LibraryFilter.Folder -> Glyph.folder; else -> null }) { filter = f }
                }
            }
            items(shown, key = { it.id }) { s ->
                SongRow(s, folders, selected?.contains(s.id),
                    onClick = { selected?.let { sel -> selected = if (s.id in sel) sel - s.id else sel + s.id } ?: go("song/${s.id}") },
                    onEdit = { editing = s }, onNewFolder = { newFolderFor = s }, onDelete = { deleting = listOf(s) })
            }
            if (songs.isNotEmpty() && shown.isEmpty()) item { Note(if (search.isBlank()) "No songs here yet." else "No songs match “${search.trim()}”.") }
            item { SectionTitle("Getting songs in", Glyph.folder, Blue) }
            item {
                Column(Modifier.clip(RoundedCornerShape(16.dp)).background(Panel).border(1.dp, PanelEdge, RoundedCornerShape(16.dp)).padding(14.dp)) {
                    Row {
                        Icon(Icons.Default.Info, null, Modifier.size(18.dp), tint = Muted)
                        Spacer(Modifier.width(8.dp))
                        Note("Songs from streaming apps such as Spotify and YouTube Music are copy-protected and can't be used. Music files that you own or bought work.")
                    }
                    Spacer(Modifier.height(10.dp))
                    Row {
                        Icon(Glyph.mic, null, Modifier.size(18.dp), tint = Muted)
                        Spacer(Modifier.width(8.dp))
                        Note("Listen and record captures a song playing on another device through the mic.")
                    }
                }
            }
            item { Text(versionText, Modifier.fillMaxWidth().padding(vertical = 12.dp), color = Muted, fontSize = 13.sp, textAlign = TextAlign.Center) }
        }
        selected?.let { sel ->
            val busyId = SplitJob.running?.songId
            Row(Modifier.fillMaxWidth().background(Panel).padding(12.dp), verticalAlignment = Alignment.CenterVertically) {
                val all = shown.map { it.id }.toSet()
                SmallButton(if (sel.containsAll(all)) "Select none" else "Select all") { selected = if (sel.containsAll(all)) emptySet() else all }
                Spacer(Modifier.weight(1f))
                SmallButton(if (sel.isEmpty()) "Delete" else "Delete ${sel.size}", on = true, enabled = sel.isNotEmpty(), color = Red) {
                    deleting = songs.filter { it.id in sel && it.id != busyId }
                }
            }
        }
    }

    error?.let { Message(it) { error = null } }
    if (deleting.isNotEmpty()) {
        val one = deleting.singleOrNull()
        Confirm(if (one != null) "Delete “${one.name}”?" else "Delete ${deleting.size} songs?",
            if (one != null) "This removes the song, its stems, lyrics, chords and scores from this phone."
            else "This removes them, with their stems, lyrics, chords and scores, from this phone.",
            "Delete", { deleting = emptyList() }) {
            deleting.forEach { Library.delete(it.id) }
            deleting = emptyList()
            selected = null
        }
    }
    newFolderFor?.let { s ->
        AskText("New folder", "", "Setlist, Learning…", "Create", { newFolderFor = null }) { n -> Library.edit(s.id) { it.copy(folder = n) }; newFolderFor = null }
    }
    editing?.let { s ->
        var name by remember { mutableStateOf(s.name) }
        var artist by remember { mutableStateOf(s.artist.orEmpty()) }
        AlertDialog({ editing = null },
            confirmButton = { TextButton({
                Library.edit(s.id) { it.copy(name = name.trim(), artist = artist.trim().ifEmpty { null }) }
                editing = null
            }, enabled = name.isNotBlank()) { Text("Save", fontWeight = FontWeight.Bold) } },
            dismissButton = { TextButton({ editing = null }) { Text("Cancel") } },
            title = { Text("Edit song") },
            text = { Column(verticalArrangement = Arrangement.spacedBy(10.dp)) { Field(name, "Song name") { name = it }; Field(artist, "Artist") { artist = it } } })
    }
}

@Composable
private fun Tile(text: String, icon: ImageVector, color: Color, modifier: Modifier, onClick: () -> Unit) = Row(
    modifier.clip(RoundedCornerShape(14.dp)).background(Panel).border(1.dp, PanelEdge, RoundedCornerShape(14.dp)).clickable(onClick = onClick).padding(14.dp),
    verticalAlignment = Alignment.CenterVertically) {
    Icon(icon, null, Modifier.size(20.dp), tint = color)
    Spacer(Modifier.width(8.dp))
    Text(text, Modifier.weight(1f), fontWeight = FontWeight.SemiBold)
    Icon(Icons.AutoMirrored.Filled.KeyboardArrowRight, null, tint = Muted)
}

@Composable
private fun AddMenu(enabled: Boolean, ways: List<Triple<String, ImageVector, () -> Unit>>) = Box {
    var open by remember { mutableStateOf(false) }
    Button({ open = true }, enabled = enabled, colors = ButtonDefaults.buttonColors(containerColor = Accent, contentColor = Color.Black)) {
        Icon(Icons.Default.Add, null)
        Spacer(Modifier.width(6.dp))
        Text("Add", fontWeight = FontWeight.Bold)
    }
    DropdownMenu(open, { open = false }) {
        for ((text, icon, act) in ways) DropdownMenuItem({ Text(text) }, { open = false; act() }, leadingIcon = { Icon(icon, null, Modifier.size(20.dp), tint = Accent) })
    }
}

/** The test for new phones: what it is, and whether it can split. */
@Composable
fun PhoneCard(enabled: Boolean, onTest: () -> Unit) = Card("This phone") {
    val context = LocalContext.current
    Text("${Device.name} · Android ${android.os.Build.VERSION.RELEASE} · ${"%.0f".format(Device.totalRamMb / 1000f)} GB memory", color = Muted, fontSize = 14.sp)
    val no = Device.unsupported
    if (no != null) Text(no, color = Red, fontSize = 14.sp)
    else {
        Text("See how well this phone splits songs. The test makes a 30-second tune and splits it. The first time, it downloads a 250 MB file, so use Wi-Fi.", fontSize = 14.sp)
        BigButton("Test my phone", enabled = enabled && SplitJob.running == null, onClick = onTest)
    }
    SmallButton("Share report") { shareReport(context) }
}

@OptIn(ExperimentalFoundationApi::class)
@Composable
private fun SongRow(s: Song, folders: List<String>, selected: Boolean?, onClick: () -> Unit, onEdit: () -> Unit, onNewFolder: () -> Unit, onDelete: () -> Unit) {
    var menu by remember { mutableStateOf(false) }
    val shape = RoundedCornerShape(16.dp)
    Row(
        Modifier.fillMaxWidth().clip(shape).background(Panel).border(1.dp, if (selected == true) Accent else PanelEdge, shape)
            .combinedClickable(onClick = onClick, onLongClick = { menu = true }, onLongClickLabel = "More for ${s.name}").padding(start = 12.dp, top = 10.dp, bottom = 10.dp, end = 4.dp),
        verticalAlignment = Alignment.CenterVertically) {
        if (selected != null) { Checkbox(selected, null, Modifier.padding(end = 10.dp)) }
        val tint = Color(Stem.display[Math.floorMod(s.id.sumOf { it.code }, 6)].color)
        Box(Modifier.size(44.dp).clip(RoundedCornerShape(11.dp)).background(tint.copy(alpha = 0.18f)), contentAlignment = Alignment.Center) {
            Text(s.name.trim().take(1).uppercase(), color = tint, fontWeight = FontWeight.Black, fontSize = 20.sp)
        }
        Spacer(Modifier.width(12.dp))
        Column(Modifier.weight(1f)) {
            Row(verticalAlignment = Alignment.CenterVertically) {
                if (s.favorite) { Icon(Icons.Default.Star, "Favorite", Modifier.size(16.dp), tint = Yellow); Spacer(Modifier.width(4.dp)) }
                Text(s.name, fontWeight = FontWeight.SemiBold, maxLines = 1, overflow = TextOverflow.Ellipsis)
            }
            val splitting = if (SplitJob.running?.songId == s.id) "splitting now" else null
            Text(listOfNotNull(s.artist, formatTime(s.seconds), s.bpm?.let { "${it.roundToInt()} BPM" }, s.folder, splitting).joinToString(" · "),
                color = Muted, fontSize = 13.sp, maxLines = 1, overflow = TextOverflow.Ellipsis)
        }
        Spacer(Modifier.width(8.dp))
        if (s.separated) StemStrip() else Text("not split", Modifier.clip(CircleShape).background(Well).padding(horizontal = 8.dp, vertical = 3.dp), color = Muted, fontSize = 11.sp)
        Box {
            IconButton({ menu = true }) { Icon(Icons.Default.MoreVert, "More for ${s.name}", tint = Muted) }
            DropdownMenu(menu, { menu = false }, containerColor = Panel) {
                @Composable fun choice(text: String, color: Color = Ink, act: () -> Unit) = DropdownMenuItem({ Text(text, color = color) }, { menu = false; act() })
                choice(if (s.favorite) "Remove from favorites" else "Add to favorites") { Library.edit(s.id) { it.copy(favorite = !it.favorite) } }
                choice("Edit name and artist", act = onEdit)
                for (f in folders) if (f != s.folder) choice("Move to “$f”") { Library.edit(s.id) { it.copy(folder = f) } }
                choice("Move to a new folder", act = onNewFolder)
                if (s.folder != null) choice("Remove from “${s.folder}”") { Library.edit(s.id) { it.copy(folder = null) } }
                if (SplitJob.running?.songId != s.id) choice("Delete", Red, onDelete)
            }
        }
    }
}

/** Six small bars in the stem colours: a split song at a glance. */
@Composable
fun StemStrip() = Row(Modifier.height(18.dp).semantics { contentDescription = "Split into 6 stems" }, horizontalArrangement = Arrangement.spacedBy(2.dp), verticalAlignment = Alignment.Bottom) {
    Stem.display.forEachIndexed { i, s -> Box(Modifier.width(4.dp).height((8 + i * 5 % 11).dp).clip(CircleShape).background(Color(s.color))) }
}
