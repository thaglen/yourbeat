package app.yourbeat.android

import android.app.ActivityManager
import android.app.ApplicationExitInfo
import android.content.Context
import android.os.Build
import android.os.PowerManager
import java.io.File
import java.text.SimpleDateFormat
import java.util.Date
import java.util.Locale

/** What this phone is and what it has to offer. */
object Device {
    private lateinit var app: Context
    fun open(context: Context) { app = context.applicationContext }

    val name: String
        get() = if (Build.MODEL.startsWith(Build.MANUFACTURER, true)) Build.MODEL
        else Build.MANUFACTURER.replaceFirstChar { it.uppercase() } + " " + Build.MODEL

    private fun memory() = ActivityManager.MemoryInfo().also { app.getSystemService(ActivityManager::class.java).getMemoryInfo(it) }
    val totalRamMb get() = (memory().totalMem / 1_048_576).toInt()
    val is64Bit get() = android.os.Process.is64Bit()

    /** Why a split can't work here, or null if it's worth trying. */
    val unsupported: String?
        get() = when {
            !is64Bit -> "This phone runs 32-bit apps only, so it can't split songs."
            totalRamMb < 2_600 -> "This phone has $totalRamMb MB of memory. Splitting needs about 3 GB or more."
            else -> null
        }

    private val coreSpeeds: List<Int> by lazy {
        (0 until Runtime.getRuntime().availableProcessors()).map { i ->
            runCatching { File("/sys/devices/system/cpu/cpu$i/cpufreq/cpuinfo_max_freq").readText().trim().toInt() / 1000 }.getOrDefault(0)
        }
    }

    /** One thread per fast core. The slow, power-saving cores would hold the others up. */
    fun splitThreads(): Int {
        val slowest = coreSpeeds.min()
        val fast = coreSpeeds.count { it > slowest }
        return (if (fast > 0) fast else coreSpeeds.size).coerceIn(2, 6)
    }

    /** Memory in use by this app right now. */
    fun rssMb(): Int = runCatching {
        File("/proc/self/status").useLines { l -> l.first { it.startsWith("VmRSS") } }.filter(Char::isDigit).toInt() / 1024
    }.getOrDefault(0)

    fun thermal(): String {
        if (Build.VERSION.SDK_INT < 29) return "heat unknown"
        return when (app.getSystemService(PowerManager::class.java).currentThermalStatus) {
            PowerManager.THERMAL_STATUS_NONE -> "cool"
            PowerManager.THERMAL_STATUS_LIGHT -> "warm"
            PowerManager.THERMAL_STATUS_MODERATE -> "hot"
            else -> "too hot, slowing down"
        }
    }

    fun summary(): String {
        val m = memory()
        val chip = if (Build.VERSION.SDK_INT >= 31) "${Build.SOC_MANUFACTURER} ${Build.SOC_MODEL}" else Build.HARDWARE
        return """
            YourBeat for Android ${BuildConfig.VERSION_NAME} (${BuildConfig.VERSION_CODE})
            Phone: $name (${Build.DEVICE})
            Android ${Build.VERSION.RELEASE}, ${if (is64Bit) "64-bit" else "32-bit"}
            Chip: $chip, cores (MHz): ${coreSpeeds.joinToString(" ")}
            Memory: ${m.totalMem / 1_048_576} MB total, ${m.availMem / 1_048_576} MB free
            Free storage: ${app.filesDir.usableSpace / 1_000_000} MB
        """.trimIndent()
    }

    /** How the app's previous run ended, in Android's words. */
    fun lastExit(): String? {
        if (Build.VERSION.SDK_INT < 30) return null
        val e = app.getSystemService(ActivityManager::class.java).getHistoricalProcessExitReasons(null, 0, 1).firstOrNull() ?: return null
        val why = when (e.reason) {
            ApplicationExitInfo.REASON_LOW_MEMORY -> "Android closed it because the phone ran low on memory"
            ApplicationExitInfo.REASON_CRASH -> "it crashed"
            ApplicationExitInfo.REASON_CRASH_NATIVE -> "it crashed in native code"
            ApplicationExitInfo.REASON_ANR -> "it stopped responding"
            ApplicationExitInfo.REASON_USER_REQUESTED -> "it was closed by the user"
            ApplicationExitInfo.REASON_EXCESSIVE_RESOURCE_USAGE -> "Android closed it for using too many resources"
            else -> "reason code ${e.reason}, signal ${e.status}"
        }
        return "$why (${e.description ?: "no details"}), using ${e.rss / 1024} MB"
    }
}

/** A plain-text report of the last split that the tester can share. */
object SplitLog {
    private lateinit var file: File
    private lateinit var running: File
    private val clock = SimpleDateFormat("HH:mm:ss", Locale.US)

    fun open(context: Context) {
        file = File(context.filesDir, "last-split.txt")
        running = File(context.filesDir, "split-running")
        if (running.exists()) {
            add("The app stopped before the split finished: ${Device.lastExit() ?: "reason unknown"}")
            running.delete()
        }
    }

    val exists get() = file.exists()
    fun text() = if (file.exists()) file.readText() else ""

    @Synchronized fun begin(header: String) {
        file.writeText(Device.summary() + "\n" + header + "\n\n")
        running.createNewFile()
    }

    fun end() { running.delete() }

    @Synchronized fun add(line: String) {
        file.appendText("${clock.format(Date())}  $line\n")
        android.util.Log.i("YourBeat", line)
    }
}
