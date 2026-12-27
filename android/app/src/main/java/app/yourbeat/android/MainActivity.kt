package app.yourbeat.android

import android.Manifest
import android.content.Intent
import android.net.Uri
import android.os.Build
import android.os.Bundle
import androidx.activity.ComponentActivity
import androidx.activity.compose.BackHandler
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.compose.setContent
import androidx.activity.enableEdgeToEdge
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.foundation.Canvas
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.selection.SelectionContainer
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.Add
import androidx.compose.material.icons.filled.Delete
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Brush
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.Path
import androidx.compose.ui.graphics.StrokeCap
import androidx.compose.ui.graphics.StrokeJoin
import androidx.compose.ui.graphics.drawscope.Stroke
import androidx.compose.ui.graphics.drawscope.scale
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.text.SpanStyle
import androidx.compose.ui.text.buildAnnotatedString
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.text.withStyle
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import kotlin.concurrent.thread

// The iPhone app's dark stage theme.
val StageTop = Color(0xFF1C2229)
val Stage = Color(0xFF12151A)
val Panel = Color(0xFF1E252E)
val PanelEdge = Color(0xFF313B48)
val Well = Color(0xFF2A323C)
val IdleBar = Color(0xFF4A5562)
val Muted = Color(0xFF9AA5B3)
val Accent = Color(0xFFFF7A45)

class MainActivity : ComponentActivity() {
    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        enableEdgeToEdge(
            androidx.activity.SystemBarStyle.dark(android.graphics.Color.TRANSPARENT),
            androidx.activity.SystemBarStyle.dark(android.graphics.Color.TRANSPARENT))
        setContent {
            MaterialTheme(darkColorScheme(primary = Accent, onPrimary = Color.Black, background = Stage, surface = Panel,
                surfaceContainerHigh = Panel, onSurface = Color.White, onSurfaceVariant = Muted, secondaryContainer = Well)) {
                Box(Modifier.fillMaxSize().background(Brush.verticalGradient(listOf(StageTop, Stage))).safeDrawingPadding()) {
                    CompositionLocalProvider(LocalContentColor provides Color.White) { Root() }
                }
            }
        }
    }
}

@Composable
private fun Root() {
    val context = LocalContext.current
    var openId by rememberSaveable { mutableStateOf<String?>(null) }
    val askNotify = rememberLauncherForActivityResult(ActivityResultContracts.RequestPermission()) {}
    fun split(song: Song, model: SplitModel) {
        // the notification shows the progress; the split runs either way
        if (Build.VERSION.SDK_INT >= 33) askNotify.launch(Manifest.permission.POST_NOTIFICATIONS)
        SplitJob.start(context, song, model)
    }

    val song = openId?.let(Library::song)
    if (song != null) {
        BackHandler { openId = null }
        SongScreen(song, onBack = { openId = null }, onSplit = { split(song, it) })
    } else {
        LibraryScreen(onOpen = { openId = it }, onTest = { openId = it.id; split(it, SplitModel.FAST) })
    }

    SplitJob.finished?.let { f ->
        AlertDialog(
            onDismissRequest = { SplitJob.finished = null },
            title = { Text(Library.song(f.songId)?.name ?: "YourBeat") },
            text = { Text(f.text) },
            confirmButton = { TextButton({ SplitJob.finished = null }) { Text("OK") } },
            dismissButton = { TextButton({ shareReport(context) }) { Text("Share report") } })
    }
}

fun shareReport(context: android.content.Context) {
    val text = if (SplitLog.exists) SplitLog.text() else Device.summary()
    context.startActivity(Intent.createChooser(Intent(Intent.ACTION_SEND).setType("text/plain")
        .putExtra(Intent.EXTRA_SUBJECT, "YourBeat report").putExtra(Intent.EXTRA_TEXT, text), "Share report"))
}

@Composable
private fun LibraryScreen(onOpen: (String) -> Unit, onTest: (Song) -> Unit) {
    val context = LocalContext.current
    var busy by remember { mutableStateOf<String?>(null) }
    var error by remember { mutableStateOf<String?>(null) }
    var deleting by remember { mutableStateOf<Song?>(null) }
    var report by remember { mutableStateOf(false) }
    val main = remember { android.os.Handler(android.os.Looper.getMainLooper()) }

    fun make(text: String, then: (Song) -> Unit, work: () -> Song) {
        if (busy != null) return
        busy = text
        thread(name = "import") {
            val r = runCatching(work)
            main.post {
                busy = null
                r.onSuccess { Library.save(it); then(it) }.onFailure { error = "Couldn't add that song: ${it.message ?: it}" }
            }
        }
    }
    val pick = rememberLauncherForActivityResult(ActivityResultContracts.OpenDocument()) { uri: Uri? ->
        if (uri != null) make("Adding the song…", { onOpen(it.id) }) {
            Library.import(context, uri) { p -> main.post { if (busy != null) busy = "Adding the song… ${(p * 100).toInt()}%" } }
        }
    }

    LazyColumn(Modifier.fillMaxSize(), contentPadding = PaddingValues(16.dp), verticalArrangement = Arrangement.spacedBy(14.dp)) {
        item {
            Row(verticalAlignment = Alignment.CenterVertically, modifier = Modifier.padding(top = 8.dp)) {
                Logo(Modifier.size(52.dp))
                Spacer(Modifier.width(10.dp))
                Text(buildAnnotatedString {
                    append("Your")
                    withStyle(SpanStyle(color = Accent)) { append("Beat") }
                }, fontSize = 34.sp, fontWeight = FontWeight.Black)
            }
        }
        item {
            Card("This phone") {
                Text("${Device.name} · Android ${Build.VERSION.RELEASE} · ${"%.0f".format(Device.totalRamMb / 1000f)} GB memory", color = Muted, fontSize = 14.sp)
                val no = Device.unsupported
                if (no != null) Text(no, color = Color(0xFFFF6B6B), fontSize = 14.sp)
                else {
                    Text("See how well this phone splits songs. The test makes a 30-second tune and splits it. The first time, it downloads a 250 MB file, so use Wi-Fi.", fontSize = 14.sp)
                    BigButton("Test my phone", enabled = busy == null && SplitJob.running == null) {
                        val old = Library.songs.firstOrNull { it.name == "Test tune" }
                        if (old != null) onTest(old) else make("Making the test tune…", onTest) { Library.testTune() }
                    }
                }
                Row(horizontalArrangement = Arrangement.spacedBy(10.dp)) {
                    SmallButton("Share report") { shareReport(context) }
                    if (SplitLog.exists) SmallButton("View report") { report = true }
                }
            }
        }
        item {
            Row(verticalAlignment = Alignment.CenterVertically) {
                Text("Your songs", fontWeight = FontWeight.Bold, fontSize = 18.sp, modifier = Modifier.weight(1f))
                Button({ pick.launch(arrayOf("audio/*", "application/ogg")) }, enabled = busy == null) {
                    Icon(Icons.Default.Add, null)
                    Spacer(Modifier.width(6.dp))
                    Text("Add a song", fontWeight = FontWeight.Bold)
                }
            }
        }
        busy?.let { b -> item { Row(verticalAlignment = Alignment.CenterVertically) { CircularProgressIndicator(Modifier.size(20.dp)); Spacer(Modifier.width(10.dp)); Text(b) } } }
        if (Library.songs.isEmpty() && busy == null) item {
            Text("No songs yet. Add an MP3, M4A, WAV or FLAC file that you own. Songs from streaming apps are copy-protected and can't be used.", color = Muted, fontSize = 14.sp)
        }
        items(Library.songs, key = { it.id }) { s ->
            Row(
                Modifier.fillMaxWidth().clip(RoundedCornerShape(16.dp)).background(Panel).border(1.dp, PanelEdge, RoundedCornerShape(16.dp))
                    .clickable { onOpen(s.id) }.padding(start = 14.dp, top = 10.dp, bottom = 10.dp),
                verticalAlignment = Alignment.CenterVertically) {
                Column(Modifier.weight(1f)) {
                    Text(s.name, fontWeight = FontWeight.SemiBold, maxLines = 1, overflow = TextOverflow.Ellipsis)
                    val status = when { SplitJob.running?.songId == s.id -> "splitting now"; s.separated -> "split into 6 stems"; else -> "not split" }
                    Text("${formatTime(s.seconds)} · $status", color = Muted, fontSize = 13.sp)
                }
                IconButton({ deleting = s }, enabled = SplitJob.running?.songId != s.id) { Icon(Icons.Default.Delete, "Delete ${s.name}", tint = Muted) }
            }
        }
        item { Text("YourBeat for Android ${BuildConfig.VERSION_NAME} (${BuildConfig.VERSION_CODE}), test version", color = Muted, fontSize = 12.sp) }
    }

    error?.let { AlertDialog({ error = null }, { TextButton({ error = null }) { Text("OK") } }, text = { Text(it) }) }
    deleting?.let { s ->
        AlertDialog({ deleting = null },
            confirmButton = { TextButton({ Library.delete(s.id); deleting = null }) { Text("Delete") } },
            dismissButton = { TextButton({ deleting = null }) { Text("Cancel") } },
            title = { Text("Delete “${s.name}”?") }, text = { Text("This removes the song and its stems from YourBeat.") })
    }
    if (report) AlertDialog({ report = false }, { TextButton({ report = false }) { Text("Close") } },
        title = { Text("Last split report") },
        text = {
            SelectionContainer(Modifier.verticalScroll(rememberScrollState())) {
                Text(remember { SplitLog.text() }, fontFamily = FontFamily.Monospace, fontSize = 11.sp, lineHeight = 15.sp)
            }
        })
}

@Composable
fun Card(title: String, content: @Composable ColumnScope.() -> Unit) {
    Column(
        Modifier.fillMaxWidth().clip(RoundedCornerShape(18.dp)).background(Panel).border(1.dp, PanelEdge, RoundedCornerShape(18.dp)).padding(16.dp),
        verticalArrangement = Arrangement.spacedBy(12.dp)) {
        Text(title, fontWeight = FontWeight.Bold)
        content()
    }
}

@Composable
fun BigButton(text: String, enabled: Boolean = true, onClick: () -> Unit) {
    Button(onClick, Modifier.fillMaxWidth().height(50.dp), enabled = enabled, shape = RoundedCornerShape(12.dp)) {
        Text(text, fontWeight = FontWeight.Bold, fontSize = 16.sp)
    }
}

@Composable
fun SmallButton(text: String, on: Boolean = false, modifier: Modifier = Modifier, onClick: () -> Unit) {
    Box(
        modifier.clip(RoundedCornerShape(10.dp)).background(if (on) Accent else Well).clickable(onClick = onClick)
            .defaultMinSize(44.dp, 44.dp).padding(horizontal = 12.dp),
        contentAlignment = Alignment.Center) {
        Text(text, color = if (on) Color.Black else Color.White, fontWeight = FontWeight.SemiBold, fontSize = 14.sp, maxLines = 1)
    }
}

/** The speaker logo (design/logo/icon-speaker.svg) without its background. */
@Composable
fun Logo(modifier: Modifier) = Canvas(modifier) {
    scale(size.width / 720f, size.width / 720f, androidx.compose.ui.geometry.Offset.Zero) {
        fun line(color: Long, width: Float, close: Boolean, vararg p: Float) {
            val path = Path()
            for (i in p.indices step 2) {
                val x = p[i] - 152f
                val y = p[i + 1] - 152f
                if (i == 0) path.moveTo(x, y) else path.lineTo(x, y)
            }
            if (close) path.close()
            drawPath(path, Color(color), style = Stroke(width, cap = StrokeCap.Round, join = StrokeJoin.Round))
        }
        line(0xFFFF7A45, 30f, true, 800f, 172f, 370f, 372f, 196f, 372f, 196f, 652f, 370f, 652f, 800f, 852f)
        val stems = listOf(Stem.VOCALS, Stem.BASS, Stem.DRUMS, Stem.PIANO, Stem.GUITAR, Stem.OTHER)
        stems.forEachIndexed { i, s -> val y = 417f + 38 * i; line(s.color, 28f, false, 258f, y, 370f, y, 738f, 272f + 96 * i) }
    }
}
