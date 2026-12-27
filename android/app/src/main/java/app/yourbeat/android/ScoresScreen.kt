package app.yourbeat.android

import androidx.compose.foundation.Canvas
import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.Text
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp

/** The instruments you can play in game mode. */
val gameStems = listOf(Stem.GUITAR, Stem.DRUMS, Stem.BASS, Stem.VOCALS, Stem.PIANO)

/** Game mode history, streaks and best scores. They stay on this phone. */
@Composable
fun ScoresScreen(onBack: () -> Unit) = Column(Modifier.fillMaxSize()) {
    var stem by remember { mutableStateOf<Stem?>(null) }
    TopBar("Scores", onBack)
    Column(Modifier.weight(1f).verticalScroll(rememberScrollState()).padding(horizontal = 14.dp).padding(bottom = 24.dp),
        verticalArrangement = Arrangement.spacedBy(12.dp)) {
        Row(Modifier.horizontalScroll(rememberScrollState()), horizontalArrangement = Arrangement.spacedBy(8.dp)) {
            SmallButton("All", on = stem == null) { stem = null }
            for (s in gameStems) SmallButton(s.label, on = stem == s) { stem = s }
        }
        val songs = Library.songs.toList()
        val takes = songs.flatMap { it.takes }.filter { stem == null || it.stem == stem!!.label }.sortedBy { it.date }
        val name = Prefs.playerName.trim()
        Card(if (name.isEmpty()) "Your progress" else "$name's progress") {
            Row {
                Stat("${takes.size}", "takes")
                Stat("${Streaks.days(takes)}", "day streak")
                Stat(if (takes.isEmpty()) "–" else "${takes.sumOf { it.score } / takes.size}", "average")
            }
            if (takes.size >= 2) ProgressChart(takes.takeLast(60).map { it.score })
        }
        Card("Leaderboard: best scores") {
            val rows = songs.flatMap { s -> s.takes.groupBy { it.stem }.map { Triple(s, it.key, it.value) } }
                .filter { stem == null || it.second == stem!!.label }.sortedByDescending { r -> r.third.maxOf { it.score } }
            if (rows.isEmpty()) Note("No scores yet. Open a split song and start a take in Game mode.")
            rows.forEachIndexed { i, (s, part, list) ->
                Row(verticalAlignment = Alignment.CenterVertically) {
                    Text("${i + 1}", Modifier.width(30.dp), fontWeight = FontWeight.Bold,
                        color = when (i) { 0 -> Yellow; 1 -> IdleBar; 2 -> Orange; else -> Muted })
                    Column(Modifier.weight(1f)) {
                        Text(s.name, fontWeight = FontWeight.Bold, maxLines = 1, overflow = TextOverflow.Ellipsis)
                        val run = list.mapNotNull { it.streak }.maxOrNull() ?: 0
                        val days = Streaks.days(list)
                        Note("$part · ${list.size} take${if (list.size == 1) "" else "s"}" + (if (run > 0) " · $run in a row" else "") +
                            if (days > 1) " · $days-day streak" else "")
                    }
                    Text("${list.maxOf { it.score }}", color = AccentText, fontWeight = FontWeight.Bold, fontSize = 20.sp)
                }
            }
            Note("Scores stay on this phone and aren't shared.")
        }
        Card("Player name") {
            Field(Prefs.playerName, "Your name", Modifier.fillMaxWidth()) { Prefs.playerName = it }
        }
    }
}

@Composable
fun RowScope.Stat(value: String, label: String, color: Color = Ink) = Column(Modifier.weight(1f), horizontalAlignment = Alignment.CenterHorizontally) {
    Text(value, color = color, fontWeight = FontWeight.Bold, fontSize = 20.sp, maxLines = 1)
    Text(label, color = Muted, fontSize = 12.sp, maxLines = 1)
}

/** Scores from 0 to 100, oldest first. */
@Composable
private fun ProgressChart(scores: List<Int>) = Row {
    Canvas(Modifier.weight(1f).height(150.dp).semantics { contentDescription = "Scores over time, latest ${scores.last()}" }) {
        val pad = 6.dp.toPx()
        fun at(i: Int) = Offset(pad + (size.width - 2 * pad) * i / (scores.size - 1), pad + (size.height - 2 * pad) * (1 - scores[i] / 100f))
        for (k in 0..4) { val y = pad + (size.height - 2 * pad) * k / 4; drawLine(PanelEdge, Offset(0f, y), Offset(size.width, y), 1.dp.toPx()) }
        for (i in 1 until scores.size) drawLine(Accent, at(i - 1), at(i), 2.dp.toPx())
        for (i in scores.indices) drawCircle(Accent, 3.5.dp.toPx(), at(i))
    }
    Column(Modifier.height(150.dp).padding(start = 6.dp), verticalArrangement = Arrangement.SpaceBetween) { for (v in listOf("100", "50", "0")) Text(v, color = Muted, fontSize = 11.sp) }
}
