package app.yourbeat.android

import androidx.compose.foundation.Canvas
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.filled.ArrowBack
import androidx.compose.material.icons.filled.KeyboardArrowDown
import androidx.compose.material.icons.filled.KeyboardArrowUp
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.alpha
import androidx.compose.ui.draw.clip
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.Path
import androidx.compose.ui.graphics.SolidColor
import androidx.compose.ui.graphics.StrokeCap
import androidx.compose.ui.graphics.StrokeJoin
import androidx.compose.ui.graphics.drawscope.Stroke
import androidx.compose.ui.graphics.drawscope.scale
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.graphics.vector.addPathNodes
import androidx.compose.ui.platform.LocalView
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.SpanStyle
import androidx.compose.ui.text.buildAnnotatedString
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.text.withStyle
import androidx.compose.ui.unit.TextUnit
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp

/** The colours of the Split logo, on a dark stage or in the light. */
object Theme { var light by mutableStateOf(false) }

private fun pick(dark: Long, light: Long) = Color(if (Theme.light) light else dark)
val StageTop get() = pick(0xFF1C2229, 0xFFFFFFFF)
val Stage get() = pick(0xFF12151A, 0xFFF3F5F8)
val Panel get() = pick(0xFF1E252E, 0xFFFFFFFF)
val PanelEdge get() = pick(0xFF313B48, 0xFFDDE2E9)
val Well get() = pick(0xFF2A323C, 0xFFE8EBEF)
val IdleBar get() = pick(0xFF4A5562, 0xFFB3BCC7)
val Muted get() = pick(0xFF9AA5B3, 0xFF5B6673)
val Ink get() = pick(0xFFFFFFFF, 0xFF161A20)
val Accent = Color(0xFFFF7A45)
val Yellow = Color(0xFFFECA57)
val Teal = Color(0xFF1DD1A1)
val Pink = Color(0xFFFF6B9A)
val Violet = Color(0xFFA29BFE)
val Blue = Color(0xFF54A0FF)
val Orange = Color(0xFFFF9F43)
val Red = Color(0xFFFF6B6B)

/** Accent text needs to be darker on white to stay readable. */
val AccentText get() = pick(0xFFFF7A45, 0xFFD4531D)

/** Icons that aren't in Material's core set, drawn on a 24 x 24 grid. */
object Glyph {
    private fun of(d: String) = ImageVector.Builder(defaultWidth = 24.dp, defaultHeight = 24.dp, viewportWidth = 24f, viewportHeight = 24f)
        .addPath(addPathNodes(d), fill = SolidColor(Color.Black)).build()
    val pause = of("M6 4h4v16h-4zM14 4h4v16h-4z")
    val toStart = of("M4 5h3v14h-3zM20 5v14l-12 -7z")
    val stop = of("M5 5h14v14h-14z")
    val faders = of("M5 3h2v6h-2zM3 9h6v3h-6zM5 13h2v8h-2zM11 3h2v11h-2zM9 14h6v3h-6zM11 18h2v3h-2zM17 3h2v3h-2zM15 6h6v3h-6zM17 10h2v11h-2z")
    val game = of("M7 7h10a5 5 0 0 1 5 6l-0.6 3a3 3 0 0 1 -5.2 1l-1.7 -2h-5l-1.7 2a3 3 0 0 1 -5.2 -1l-0.6 -3a5 5 0 0 1 5 -6zM7 9v2h-2v1.6h2v2h1.6v-2h2v-1.6h-2v-2zM15 12h2v2h-2zM17.5 9.5h2v2h-2z")
    val quote = of("M4 5h16v2h-16zM4 9h11v2h-11zM4 13h16v2h-16zM4 17h9v2h-9z")
    val keys = of("M3 4h18v16h-18zM5 6v12h3.3v-5h-1v-7zM10.3 6v7h-1v5h5.4v-5h-1v-7zM16.7 6v7h-1v5h3.3v-12z")
    val gauge = of("M12 5a10 10 0 0 1 10 10v3h-20v-3a10 10 0 0 1 10 -10zM12 7.5a7.5 7.5 0 0 0 -7.5 7.5v0.5h6l4.5 -6l-1.5 6h6v-0.5a7.5 7.5 0 0 0 -7.5 -7.5z")
    val repeat = of("M7 6h9v-3l5 4.5l-5 4.5v-3h-7v3h-3v-5a1 1 0 0 1 1 -1zM17 18h-9v3l-5 -4.5l5 -4.5v3h7v-3h3v5a1 1 0 0 1 -1 1z")
    val metronome = of("M9 3h6l4 18h-14zM10.6 5l-2.4 11h3l5.2 -8l-0.7 -3zM13.6 16h2.2l-0.7 -2.4z")
    val layers = of("M4 4h16v4h-16zM4 10h16v4h-16zM4 16h16v4h-16z")
    val note = of("M9 4l11 -2v14a3 3 0 1 1 -2 -2.8v-7.6l-7 1.3v10.6a3 3 0 1 1 -2 -2.8z")
    val wand = of("M4 18l10 -10l2 2l-10 10zM17 3l1 2.5l2.5 1l-2.5 1l-1 2.5l-1 -2.5l-2.5 -1l2.5 -1zM8 3l0.7 1.8l1.8 0.7l-1.8 0.7l-0.7 1.8l-0.7 -1.8l-1.8 -0.7l1.8 -0.7zM19 13l0.7 1.8l1.8 0.7l-1.8 0.7l-0.7 1.8l-0.7 -1.8l-1.8 -0.7l1.8 -0.7z")
    val trophy = of("M7 3h10v2h4v3a4 4 0 0 1 -4.3 4a5 5 0 0 1 -3.7 3v3h4v3h-10v-3h4v-3a5 5 0 0 1 -3.7 -3a4 4 0 0 1 -4.3 -4v-3h4zM5 7v1a2 2 0 0 0 2 2v-3zM17 7v3a2 2 0 0 0 2 -2v-1z")
    val mic = of("M12 2a3.5 3.5 0 0 1 3.5 3.5v5a3.5 3.5 0 0 1 -7 0v-5a3.5 3.5 0 0 1 3.5 -3.5zM5 10h2a5 5 0 0 0 10 0h2a7 7 0 0 1 -6 6.9v2.1h3v2h-8v-2h3v-2.1a7 7 0 0 1 -6 -6.9z")
    val folder = of("M3 5h7l2 2h9v12h-18z")
    val disk = of("M4 4h16v7h-16zM4 13h16v7h-16zM6 6.5v2h2v-2zM6 15.5v2h2v-2z")
    val expand = of("M4 4h7v2.2h-3.2l4 4l-1.6 1.6l-4 -4v3.2h-2.2zM20 20h-7v-2.2h3.2l-4 -4l1.6 -1.6l4 4v-3.2h2.2z")
    val phone = of("M7 2h10a1.5 1.5 0 0 1 1.5 1.5v17a1.5 1.5 0 0 1 -1.5 1.5h-10a1.5 1.5 0 0 1 -1.5 -1.5v-17a1.5 1.5 0 0 1 1.5 -1.5zM7.5 5v13h9v-13zM11 19.3v1.4h2v-1.4z")
    val sort = of("M7 4l4 4h-3v12h-2v-12h-3zM17 20l-4 -4h3v-12h2v12h3z")
    val flame = of("M13 2c1 4 6 6 6 12a7 7 0 0 1 -14 0c0 -3 1.5 -5 3 -6c0 2 1 3 2 3c2 -2 1 -6 3 -9z")
    val bulb = of("M12 2a7 7 0 0 1 4 12.7v2.3h-8v-2.3a7 7 0 0 1 4 -12.7zM8.5 19h7v1.5a1.5 1.5 0 0 1 -1.5 1.5h-4a1.5 1.5 0 0 1 -1.5 -1.5z")
    val file = of("M5 2h9l5 5v15h-14zM13 4v4h4z")
}

private val cardStyle = mapOf(
    "Mixer" to (Glyph.faders to Orange), "Game mode" to (Glyph.game to Teal), "Lyrics" to (Glyph.quote to Pink),
    "Chords" to (Glyph.keys to Violet), "Speed and key" to (Glyph.gauge to Blue), "Loop and markers" to (Glyph.repeat to Yellow),
    "Metronome and count-in" to (Glyph.metronome to Yellow), "Saved mixes" to (Glyph.layers to Orange), "Song" to (Glyph.note to Muted),
    "Split into stems" to (Glyph.wand to Accent), "This phone" to (Glyph.phone to Blue))

/** A titled panel. Give [open] to make it fold away when its title is tapped. */
@Composable
fun Card(title: String, open: Boolean? = null, onToggle: () -> Unit = {}, content: @Composable ColumnScope.() -> Unit) {
    val shape = RoundedCornerShape(18.dp)
    Column(
        Modifier.fillMaxWidth().clip(shape).background(Panel).border(1.dp, PanelEdge, shape).padding(16.dp),
        verticalArrangement = Arrangement.spacedBy(12.dp)) {
        Row(
            (if (open != null) Modifier.clickable(onClickLabel = if (open) "Fold" else "Open", onClick = onToggle) else Modifier).fillMaxWidth().semantics { heading() },
            verticalAlignment = Alignment.CenterVertically) {
            cardStyle[title]?.let { (icon, color) ->
                Box(Modifier.size(26.dp).clip(RoundedCornerShape(7.dp)).background(color.copy(alpha = 0.18f)), contentAlignment = Alignment.Center) {
                    Icon(icon, null, Modifier.size(16.dp), tint = color)
                }
                Spacer(Modifier.width(8.dp))
            }
            Text(title, Modifier.weight(1f), fontWeight = FontWeight.Bold)
            if (open != null) Icon(if (open) Icons.Default.KeyboardArrowUp else Icons.Default.KeyboardArrowDown, null, tint = Muted)
        }
        if (open != false) content()
    }
}

@Composable
fun BigButton(text: String, enabled: Boolean = true, icon: ImageVector? = null, color: Color = Accent, onClick: () -> Unit) {
    Button(onClick, Modifier.fillMaxWidth().heightIn(min = 50.dp), enabled = enabled, shape = RoundedCornerShape(12.dp),
        colors = ButtonDefaults.buttonColors(containerColor = color, contentColor = Color.Black)) {
        if (icon != null) { Icon(icon, null, Modifier.size(20.dp)); Spacer(Modifier.width(8.dp)) }
        Text(text, fontWeight = FontWeight.Bold, fontSize = 16.sp)
    }
}

@Composable
fun SmallButton(text: String, on: Boolean = false, modifier: Modifier = Modifier, enabled: Boolean = true, icon: ImageVector? = null,
                color: Color = Accent, label: String = text, onClick: () -> Unit) {
    val ink = if (on) Color.Black else Ink
    Row(
        modifier.clip(RoundedCornerShape(10.dp)).background(if (on) color else Well)
            .clickable(enabled, role = Role.Button, onClick = onClick).alpha(if (enabled) 1f else 0.4f)
            .semantics { if (label != text) contentDescription = label }
            .defaultMinSize(44.dp, 44.dp).padding(horizontal = 12.dp),
        horizontalArrangement = Arrangement.Center, verticalAlignment = Alignment.CenterVertically) {
        if (icon != null) { Icon(icon, null, Modifier.size(18.dp), tint = ink); if (text.isNotEmpty()) Spacer(Modifier.width(6.dp)) }
        if (text.isNotEmpty()) Text(text, color = ink, fontWeight = FontWeight.SemiBold, fontSize = 14.sp, maxLines = 1)
    }
}

@Composable
fun Note(text: String, modifier: Modifier = Modifier, color: Color = Muted) = Text(text, modifier, color = color, fontSize = 13.sp, lineHeight = 18.sp)

@Composable
fun Busy(text: String) = Row(verticalAlignment = Alignment.CenterVertically) {
    CircularProgressIndicator(Modifier.size(20.dp), strokeWidth = 2.dp)
    Spacer(Modifier.width(10.dp))
    Text(text, fontSize = 14.sp)
}

/** A button that opens a menu of choices, with the chosen one ticked. */
@Composable
fun <T> Picker(shown: String, options: List<Pair<T, String>>, chosen: T?, modifier: Modifier = Modifier, icon: ImageVector? = null, onPick: (T) -> Unit) {
    var open by remember { mutableStateOf(false) }
    Box(modifier) {
        SmallButton("$shown ▾", icon = icon) { open = true }
        DropdownMenu(open, { open = false }, containerColor = Panel) {
            for ((v, label) in options) DropdownMenuItem(
                { Text(label, color = if (v == chosen) AccentText else Ink, fontWeight = if (v == chosen) FontWeight.Bold else FontWeight.Normal) },
                { open = false; onPick(v) })
        }
    }
}

@Composable
fun Confirm(title: String, text: String, action: String, onCancel: () -> Unit, onOk: () -> Unit) = AlertDialog(onCancel,
    confirmButton = { TextButton(onOk) { Text(action, color = Red, fontWeight = FontWeight.Bold) } },
    dismissButton = { TextButton(onCancel) { Text("Cancel") } },
    title = { Text(title) }, text = { Text(text) })

@Composable
fun Message(text: String, onClose: () -> Unit) = AlertDialog(onClose, { TextButton(onClose) { Text("OK") } }, text = { Text(text) })

/** Asks for one line of text. */
@Composable
fun AskText(title: String, start: String, hint: String, action: String, onCancel: () -> Unit, onOk: (String) -> Unit) {
    var text by remember { mutableStateOf(start) }
    AlertDialog(onCancel,
        confirmButton = { TextButton({ onOk(text.trim()) }, enabled = text.isNotBlank()) { Text(action, fontWeight = FontWeight.Bold) } },
        dismissButton = { TextButton(onCancel) { Text("Cancel") } },
        title = { Text(title) }, text = { Field(text, hint, Modifier.fillMaxWidth()) { text = it } })
}

@Composable
fun Field(value: String, hint: String, modifier: Modifier = Modifier, singleLine: Boolean = true,
          keyboard: androidx.compose.foundation.text.KeyboardOptions = androidx.compose.foundation.text.KeyboardOptions.Default,
          leading: ImageVector? = null, onChange: (String) -> Unit) {
    OutlinedTextField(value, onChange, modifier, placeholder = { Text(hint, color = Muted, maxLines = 1, overflow = TextOverflow.Ellipsis) }, singleLine = singleLine,
        keyboardOptions = keyboard, shape = RoundedCornerShape(12.dp),
        leadingIcon = leading?.let { i -> { Icon(i, null, tint = Muted) } },
        colors = OutlinedTextFieldDefaults.colors(unfocusedBorderColor = PanelEdge, focusedBorderColor = Accent,
            unfocusedContainerColor = Panel, focusedContainerColor = Panel))
}

/** The bar at the top of a screen, with a way back. */
@Composable
fun TopBar(title: String, onBack: () -> Unit, actions: @Composable RowScope.() -> Unit = {}) =
    Row(Modifier.fillMaxWidth().padding(end = 8.dp), verticalAlignment = Alignment.CenterVertically) {
        IconButton(onBack) { Icon(Icons.AutoMirrored.Filled.ArrowBack, "Back", tint = AccentText) }
        Text(title, Modifier.weight(1f), fontWeight = FontWeight.Bold, fontSize = 18.sp, maxLines = 1, overflow = TextOverflow.Ellipsis)
        actions()
    }

@Composable
fun SectionTitle(text: String, icon: ImageVector, color: Color) = Row(verticalAlignment = Alignment.CenterVertically, modifier = Modifier.padding(top = 6.dp)) {
    Icon(icon, null, Modifier.size(20.dp), tint = color)
    Spacer(Modifier.width(8.dp))
    Text(text, Modifier.semantics { heading() }, fontWeight = FontWeight.Bold, fontSize = 18.sp)
}

/** Keeps the screen on while this is shown. */
@Composable
fun KeepScreenOn() {
    val view = LocalView.current
    DisposableEffect(view) {
        ScreenOn.wanted++
        view.keepScreenOn = true
        onDispose { if (--ScreenOn.wanted == 0) view.keepScreenOn = false }
    }
}

private object ScreenOn { var wanted = 0 }

/** The speaker logo (design/logo/icon-speaker.svg) without its background. */
@Composable
fun Logo(modifier: Modifier) = Canvas(modifier) {
    scale(size.width / 720f, size.width / 720f, Offset.Zero) {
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

@Composable
fun Wordmark(size: TextUnit = 34.sp) = Text(buildAnnotatedString {
    append("Your")
    withStyle(SpanStyle(color = Accent)) { append("Beat") }
}, fontSize = size, fontWeight = FontWeight.Black)

val versionText get() = "YourBeat for Android ${BuildConfig.VERSION_NAME} (build ${BuildConfig.VERSION_CODE})"
