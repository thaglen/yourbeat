package app.yourbeat.android

import android.content.Context
import android.content.SharedPreferences
import android.os.Handler
import android.os.Looper
import androidx.compose.runtime.mutableStateOf
import java.util.concurrent.Executors
import kotlin.properties.ReadWriteProperty
import kotlin.reflect.KProperty

enum class ThemeChoice(val label: String) { DARK("Dark stage"), LIGHT("Light"), SYSTEM("Match phone") }

/** How YourBeat treats sound from other apps while it plays. */
enum class OtherAudio(val label: String) { SILENCE("Silence other apps"), DUCK("Lower other apps"), MIX("Play along with other apps") }

/** Settings. Screens that read one update when it changes. */
object Prefs {
    private lateinit var store: SharedPreferences
    fun open(context: Context) { store = context.getSharedPreferences("settings", Context.MODE_PRIVATE) }

    private class Setting<T : Any>(private val default: T) : ReadWriteProperty<Prefs, T> {
        private val state = mutableStateOf<T?>(null)

        @Suppress("UNCHECKED_CAST")
        override fun getValue(thisRef: Prefs, property: KProperty<*>): T =
            state.value ?: (runCatching { store.all[property.name] as T? }.getOrNull() ?: default)

        override fun setValue(thisRef: Prefs, property: KProperty<*>, value: T) {
            state.value = value
            store.edit().apply {
                when (value) {
                    is Boolean -> putBoolean(property.name, value)
                    is Int -> putInt(property.name, value)
                    is String -> putString(property.name, value)
                    else -> error("unsupported setting type")
                }
            }.apply()
        }
    }

    var theme by Setting(ThemeChoice.DARK.name)
    var otherAudio by Setting(OtherAudio.SILENCE.name)
    var keepScreenOn by Setting(true)
    var quality by Setting(Quality.STANDARD.name)
    var splitModel by Setting(SplitModel.FAST.name)
    var librarySort by Setting(LibrarySort.ADDED.name)
    var phoneTested by Setting(false)
    var chordsOpen by Setting(false)
    var playerName by Setting("")
    var lyricsOffered by Setting(false)
    var karaokeText by Setting(34)
    var beatLane by Setting(Stem.DRUMS.ordinal)
    var scoreShow by Setting(ScoreShow.BOTH.name)
    var bassTuning by Setting(BassTuning.AUTO.name)
    var guitarTuning by Setting(GuitarTuning.AUTO.name)
    var gameStem by Setting(Stem.GUITAR.name)
    var gameOffset by Setting(0)       // timing correction in ms
    var beatFlash by Setting(true)
}

inline fun <reified T : Enum<T>> choice(name: String, default: T): T = enumValues<T>().firstOrNull { it.name == name } ?: default

/** Background work with the result handed back on the main thread. */
object Work {
    val main = Handler(Looper.getMainLooper())
    private val pool = Executors.newCachedThreadPool { r -> Thread(r, "work").apply { isDaemon = true } }

    fun <T> run(work: () -> T, done: (Result<T>) -> Unit) {
        pool.execute {
            val r = runCatching(work)
            r.exceptionOrNull()?.let { android.util.Log.w("YourBeat", "background work failed", it) }
            main.post { done(r) }
        }
    }
}
