package app.yourbeat.android

import android.app.Activity
import androidx.activity.compose.BackHandler
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.gestures.detectTapGestures
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.Close
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.core.view.WindowCompat
import androidx.core.view.WindowInsetsCompat
import androidx.core.view.WindowInsetsControllerCompat

/** Screens shown over everything else, newest on top. Drawn by the activity's root. */
object Overlays { val shown = mutableStateListOf<@Composable () -> Unit>() }

/** Shows [content] over the whole screen for as long as this is composed. */
@Composable
fun FullScreen(onClose: () -> Unit, content: @Composable () -> Unit) {
    val close by rememberUpdatedState(onClose)
    val inside by rememberUpdatedState(content)
    DisposableEffect(Unit) {
        val layer: @Composable () -> Unit = {
            BackHandler { close() }
            Box(Modifier.fillMaxSize().background(Stage).pointerInput(Unit) {}) { inside() }    // touches don't fall through
        }
        Overlays.shown.add(layer)
        onDispose { Overlays.shown.remove(layer) }
    }
}

/** A dark stage to read from while playing: no system bars, and the screen stays on. */
@Composable
fun StageScreen(background: Modifier, content: @Composable ColumnScope.() -> Unit) {
    val activity = LocalContext.current as? Activity
    DisposableEffect(activity) {
        val bars = activity?.window?.let { WindowCompat.getInsetsController(it, it.decorView) }
        bars?.systemBarsBehavior = WindowInsetsControllerCompat.BEHAVIOR_SHOW_TRANSIENT_BARS_BY_SWIPE
        bars?.hide(WindowInsetsCompat.Type.systemBars())
        onDispose { bars?.show(WindowInsetsCompat.Type.systemBars()) }
    }
    KeepScreenOn()
    CompositionLocalProvider(LocalContentColor provides Color.White) {
        Box(background.fillMaxSize()) {
            Column(Modifier.fillMaxSize().safeDrawingPadding().padding(horizontal = 18.dp), horizontalAlignment = Alignment.CenterHorizontally, content = content)
        }
    }
}

/** The song position being heard, followed frame by frame while it plays. */
@Composable
fun heardFrame(player: Player): State<Int> {
    val frame = remember(player) { mutableIntStateOf(player.audibleFrame) }
    LaunchedEffect(player) {
        while (true) {
            if (player.isPlaying) withFrameNanos { } else kotlinx.coroutines.delay(50)
            frame.intValue = player.audibleFrame
        }
    }
    return frame
}

@Composable
fun StageButton(icon: ImageVector, label: String, on: Boolean = false, onClick: () -> Unit) = Box(
    Modifier.size(44.dp).clip(CircleShape).background(Color.White.copy(alpha = if (on) 0.28f else 0.12f))
        .clickable(role = Role.Button, onClick = onClick).semantics { contentDescription = label },
    contentAlignment = Alignment.Center) { Icon(icon, null, Modifier.size(20.dp), tint = Color.White) }

@Composable
fun StagePill(text: String, icon: ImageVector, on: Boolean, color: Color, onClick: () -> Unit) = Row(
    Modifier.height(40.dp).clip(CircleShape).background(if (on) color else color.copy(alpha = 0.22f)).clickable(role = Role.Button, onClick = onClick).padding(horizontal = 12.dp),
    verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(6.dp)) {
    val ink = if (on) Color.Black else Color.White
    Icon(icon, null, Modifier.size(18.dp), tint = ink)
    Text(text, color = ink, fontWeight = FontWeight.Bold, fontSize = 14.sp, maxLines = 1)
}

@Composable
fun StageTitle(name: String, detail: String?, closeLabel: String, onClose: () -> Unit, actions: @Composable RowScope.() -> Unit) = Row(
    Modifier.fillMaxWidth().padding(top = 8.dp), verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(10.dp)) {
    StageButton(Icons.Default.Close, closeLabel, onClick = onClose)
    Column(Modifier.weight(1f)) {
        Text(name, fontWeight = FontWeight.Bold, maxLines = 1, overflow = TextOverflow.Ellipsis)
        if (!detail.isNullOrEmpty()) Text(detail, color = Color.White.copy(alpha = 0.6f), fontSize = 12.sp, maxLines = 1, overflow = TextOverflow.Ellipsis)
    }
    actions()
}

@Composable
fun StageTransport(player: Player, color: Color, countIn: () -> CountIn? = { null }, before: @Composable () -> Unit = {}, after: @Composable () -> Unit = {}) = Row(
    Modifier.fillMaxWidth().padding(vertical = 12.dp), verticalAlignment = Alignment.CenterVertically,
    horizontalArrangement = Arrangement.spacedBy(16.dp, Alignment.CenterHorizontally)) {
    before()
    StageText("−5 s", "Back 5 seconds") { player.skip(-5) }
    PlayButton(player, color = color, countIn = countIn)
    StageText("+5 s", "Forward 5 seconds") { player.skip(5) }
    after()
}

@Composable
fun StageText(text: String, label: String, size: Int = 15, onClick: () -> Unit) = Box(
    Modifier.size(48.dp).clip(CircleShape).background(Color.White.copy(alpha = 0.12f)).clickable(role = Role.Button, onClick = onClick).semantics { contentDescription = label },
    contentAlignment = Alignment.Center) { Text(text, fontSize = size.sp, fontWeight = FontWeight.Bold, color = Color.White) }

/** A thin progress bar. Tap it to jump. */
@Composable
fun StageProgress(song: Song, frame: State<Int>, color: Color, onSeek: (Int) -> Unit) = Column(Modifier.fillMaxWidth()) {
    androidx.compose.foundation.Canvas(Modifier.fillMaxWidth().height(24.dp).semantics { contentDescription = "Song position" }
        .pointerInput(song.id) { detectTapGestures { onSeek((it.x / size.width * song.frames).toInt()) } }) {
        val h = 6.dp.toPx()
        val top = androidx.compose.ui.geometry.Offset(0f, (size.height - h) / 2)
        val round = androidx.compose.ui.geometry.CornerRadius(h / 2)
        drawRoundRect(Color.White.copy(alpha = 0.15f), top, androidx.compose.ui.geometry.Size(size.width, h), round)
        drawRoundRect(color, top, androidx.compose.ui.geometry.Size(size.width * frame.value / song.frames.coerceAtLeast(1), h), round)
    }
    Row {
        val at by remember(song.id) { derivedStateOf { formatFrame(frame.value) } }
        Text(at, Modifier.weight(1f), color = Color.White.copy(alpha = 0.6f), fontSize = 12.sp)
        Text(formatTime(song.seconds), color = Color.White.copy(alpha = 0.6f), fontSize = 12.sp)
    }
}
