package app.yourbeat.android

import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.remember
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp

/** The open source work that YourBeat is built with. The license texts are in assets/licenses. */
enum class OpenSource(val label: String, val file: String) {
    DEMUCS("Splitting: Demucs by Meta", "demucs"),
    WHISPER("Lyrics: Whisper by OpenAI", "whisper"),
    BASIC_PITCH("Guitar notes: Basic Pitch by Spotify", "basic-pitch"),
    ONNX("Running the models: ONNX Runtime by Microsoft", "onnx-runtime"),
    ANDROID("Screens: Jetpack Compose and Kotlin", "apache-2.0")
}

@Composable
fun LicenseScreen(of: OpenSource, onBack: () -> Unit) = Column(Modifier.fillMaxSize()) {
    val context = LocalContext.current
    val lines = remember(of) { context.assets.open("licenses/${of.file}.txt").bufferedReader().use { it.readLines() } }
    TopBar(of.label.substringAfter(": "), onBack)
    LazyColumn(contentPadding = PaddingValues(16.dp)) { items(lines) { Text(it, fontFamily = FontFamily.Monospace, fontSize = 11.sp, lineHeight = 15.sp) } }
}
