package app.yourbeat.android

import android.Manifest
import android.content.Context
import androidx.activity.compose.BackHandler
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.Text
import androidx.compose.runtime.*
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import java.io.File
import java.text.DateFormat
import java.util.Date
import kotlinx.coroutines.delay

/** A song being recorded through the mic. It lives outside the screen, so that leaving the app keeps what was recorded. */
object Recording {
    var mic by mutableStateOf<MicRecorder?>(null)
        private set
    /** A finished recording that hasn't been saved yet. */
    var done by mutableStateOf<File?>(null)
        private set

    fun start(context: Context) {
        drop()
        mic = MicRecorder(context, File(context.cacheDir, "recording.pcm"))
    }

    /** Ends the recording and keeps it. Android silences the mic when the app isn't on screen, so leaving does this too. */
    fun stop() {
        val m = mic ?: return
        m.stop()
        mic = null
        done = m.file
    }

    /** Throws the recording away. */
    fun drop() {
        stop()
        done?.delete()
        done = null
    }
}

@Composable
fun RecordScreen(onBack: () -> Unit, onSaved: (Song) -> Unit) {
    val context = LocalContext.current
    var name by remember { mutableStateOf("Recording " + DateFormat.getDateTimeInstance(DateFormat.MEDIUM, DateFormat.SHORT).format(Date())) }
    var problem by remember { mutableStateOf<String?>(null) }
    var leaving by remember { mutableStateOf(false) }
    var saving by remember { mutableStateOf(false) }
    val mic = Recording.mic
    var level by remember { mutableFloatStateOf(0f) }
    var seconds by remember { mutableDoubleStateOf(0.0) }
    LaunchedEffect(mic) {
        while (mic != null) {
            level = mic.level
            seconds = mic.frames / SAMPLE_RATE.toDouble()
            if (mic.failed) { Recording.stop(); problem = "The recording stopped because the phone is out of space. You can save what was recorded." }
            delay(50)
        }
        level = 0f
    }

    fun start() {
        problem = null
        try { Recording.start(context) } catch (e: Exception) { problem = if (e is GameProblem) e.message else "Couldn't start the microphone: ${e.message}" }
    }
    fun save() {
        Recording.stop()
        val file = Recording.done ?: return
        saving = true
        Work.run({
            Library.create(name.trim().ifEmpty { "Recording" }, null) { out ->
                val src = PcmFile(file)
                val l = FloatArray(65_536)
                val r = FloatArray(65_536)
                for (at in 0 until src.frames step l.size) { val n = minOf(l.size, src.frames - at); src.read(at, n, l, r); out.write(l, r, n) }
            }
        }) { r ->
            saving = false
            r.onSuccess { Recording.drop(); Library.save(it); onSaved(it) }.onFailure { problem = "Couldn't save the recording: ${it.message ?: it}" }
        }
    }
    fun leave() { if (saving) return; if (mic != null || Recording.done != null) leaving = true else onBack() }

    BackHandler { leave() }
    if (mic != null) KeepScreenOn()
    val ask = rememberLauncherForActivityResult(ActivityResultContracts.RequestPermission()) { ok ->
        if (ok) start() else problem = "YourBeat needs the microphone for this. Allow it in the phone's Settings under Apps, YourBeat, Permissions."
    }
    Page("Listen and record", ::leave) {
        Card("Recording") {
            Text("Play the song out loud on another device, such as a speaker or your computer, and hold this phone near it. The quality is lower than an imported file, but it's fine for learning parts.")
            Field(name, "Name this recording", Modifier.fillMaxWidth()) { name = it }
            Box(Modifier.fillMaxWidth().height(16.dp).clip(RoundedCornerShape(6.dp)).background(Well)) {
                Box(Modifier.fillMaxHeight().fillMaxWidth(level.coerceIn(0f, 1f)).background(if (level > 0.95f) Red else Color(0xFF1DD1A1)))
            }
            Text(formatTime(seconds, tenths = true), fontSize = 34.sp, fontWeight = FontWeight.Bold)
            problem?.let { Text(it, color = Red) }
            if (saving) Busy("Saving the recording…")
            else if (mic != null) BigButton("Stop and save", icon = Glyph.stop) { save() }
            else {
                if (Recording.done != null) {
                    if (problem == null) Text("The recording stopped when you left YourBeat, because Android turns the mic off then.")
                    BigButton("Save the recording") { save() }
                }
                if (Recording.done == null) BigButton("Start recording", icon = Glyph.mic) { ask.launch(Manifest.permission.RECORD_AUDIO) }
            }
        }
        Note("Keep YourBeat on the screen while it records.")
    }
    if (leaving) Confirm("Throw away this recording?", "It hasn't been saved.", "Throw away", { leaving = false }) { leaving = false; Recording.drop(); onBack() }
}
