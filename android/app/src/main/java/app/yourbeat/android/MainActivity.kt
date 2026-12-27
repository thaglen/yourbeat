package app.yourbeat.android

import android.Manifest
import android.content.Context
import android.content.Intent
import android.graphics.Color as AndroidColor
import android.os.Build
import android.os.Bundle
import androidx.activity.ComponentActivity
import androidx.activity.SystemBarStyle
import androidx.activity.compose.BackHandler
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.compose.setContent
import androidx.activity.enableEdgeToEdge
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.foundation.background
import androidx.compose.foundation.isSystemInDarkTheme
import androidx.compose.foundation.layout.*
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.saveable.rememberSaveableStateHolder
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Brush
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.unit.dp

class MainActivity : ComponentActivity() {
    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        setContent {
            val light = when (choice(Prefs.theme, ThemeChoice.DARK)) {
                ThemeChoice.DARK -> false
                ThemeChoice.LIGHT -> true
                ThemeChoice.SYSTEM -> !isSystemInDarkTheme()
            }
            Theme.light = light
            LaunchedEffect(light) {
                val bars = if (light) SystemBarStyle.light(AndroidColor.TRANSPARENT, AndroidColor.TRANSPARENT) else SystemBarStyle.dark(AndroidColor.TRANSPARENT)
                enableEdgeToEdge(bars, bars)
            }
            val base = if (light) lightColorScheme() else darkColorScheme()
            MaterialTheme(base.copy(primary = AccentText, onPrimary = Color.Black, background = Stage, surface = Panel, surfaceContainerHigh = Panel,
                surfaceContainer = Panel, onSurface = Ink, onSurfaceVariant = Muted, secondaryContainer = Well, surfaceVariant = Well,
                surfaceContainerHighest = Well, outline = PanelEdge)) {
                Box(Modifier.fillMaxSize().background(Brush.verticalGradient(listOf(StageTop, Stage)))) {
                    CompositionLocalProvider(LocalContentColor provides Ink) {
                        Root()
                        for (layer in Overlays.shown) key(layer) { layer() }
                    }
                }
            }
        }
    }

    override fun onStop() {
        super.onStop()
        Game.active?.finish()
        Recording.stop()
    }
}

/** The screens, as a stack of routes such as "library" and "song/<id>". */
@Composable
private fun Root() {
    val context = LocalContext.current
    var stack by rememberSaveable { mutableStateOf("library") }
    val routes = stack.split('\n')
    val keep = rememberSaveableStateHolder()
    fun go(route: String) { if (routes.last() != route) stack = stack + "\n" + route }
    fun back() { stack = routes.dropLast(1).joinToString("\n").ifEmpty { "library" } }

    val askNotify = rememberLauncherForActivityResult(ActivityResultContracts.RequestPermission()) {}
    fun split(song: Song, model: SplitModel) {
        // the notification shows the progress; the split runs either way
        if (Build.VERSION.SDK_INT >= 33) askNotify.launch(Manifest.permission.POST_NOTIFICATIONS)
        SplitJob.start(context, song, model)
    }
    fun test(song: Song) { stack = "library\nsong/${song.id}"; split(song, SplitModel.FAST) }

    BackHandler(routes.size > 1) { back() }
    val route = routes.last()
    Box(Modifier.fillMaxSize().safeDrawingPadding(), contentAlignment = Alignment.TopCenter) {
        Box(Modifier.widthIn(max = 900.dp).fillMaxSize()) {
            keep.SaveableStateProvider(route) {
                val song = if (route.startsWith("song/")) Library.song(route.removePrefix("song/")) else null
                when {
                    song != null -> SongScreen(song, ::back) { split(song, it) }
                    route == "settings" -> SettingsScreen(::back, ::go, ::test)
                    route == "storage" -> StorageScreen(::back)
                    route == "log" -> LogScreen(::back)
                    route == "record" -> RecordScreen(::back) { stack = "library\nsong/${it.id}" }
                    route.startsWith("license/") -> LicenseScreen(OpenSource.valueOf(route.removePrefix("license/")), ::back)
                    route == "scores" -> ScoresScreen(::back)
                    else -> LibraryScreen(::go, ::test)
                }
            }
        }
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

fun shareReport(context: Context) {
    val text = if (SplitLog.exists) SplitLog.text() else Device.summary()
    context.startActivity(Intent.createChooser(Intent(Intent.ACTION_SEND).setType("text/plain")
        .putExtra(Intent.EXTRA_SUBJECT, "YourBeat report").putExtra(Intent.EXTRA_TEXT, text), "Share report"))
}
