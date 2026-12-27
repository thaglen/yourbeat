package app.yourbeat.android

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.graphics.drawable.Icon
import android.media.MediaMetadata
import android.media.session.MediaSession
import android.media.session.PlaybackState
import android.os.Bundle
import android.os.IBinder
import androidx.core.app.ServiceCompat
import androidx.core.content.ContextCompat

/** The song that is open, shown on the lock screen and to headphone buttons. Main thread only. */
object NowPlaying {
    var player: Player? = null
        private set
    var session: MediaSession? = null
        private set
    private lateinit var app: Context

    fun attach(context: Context, p: Player) {
        app = context.applicationContext
        player = p
        session = MediaSession(app, "YourBeat").apply {
            setCallback(object : MediaSession.Callback() {
                override fun onPlay() { player?.play() }
                override fun onPause() { player?.pause() }
                override fun onStop() { player?.pause() }
                override fun onSkipToNext() { player?.skip(5) }
                override fun onSkipToPrevious() { player?.skip(-5) }
                override fun onFastForward() { player?.skip(5) }
                override fun onRewind() { player?.skip(-5) }
                override fun onSeekTo(pos: Long) { player?.seek((pos * SAMPLE_RATE / 1000).toInt()) }
                override fun onCustomAction(action: String, extras: Bundle?) {
                    if (action == "back") player?.skip(-5) else if (action == "forward") player?.skip(5)
                }
            })
            setSessionActivity(PendingIntent.getActivity(app, 0, Intent(app, MainActivity::class.java), PendingIntent.FLAG_IMMUTABLE))
        }
        p.onChange = ::changed
    }

    fun detach(p: Player) {
        if (player !== p) return
        p.onChange = {}
        player = null
        session?.release()
        session = null
        app.stopService(Intent(app, PlaybackService::class.java))
    }

    private fun changed() {
        val p = player ?: return
        val s = session ?: return
        s.setMetadata(MediaMetadata.Builder().putString(MediaMetadata.METADATA_KEY_TITLE, p.title)
            .putString(MediaMetadata.METADATA_KEY_ARTIST, "YourBeat")
            .putLong(MediaMetadata.METADATA_KEY_DURATION, p.frames * 1000L / SAMPLE_RATE).build())
        s.setPlaybackState(PlaybackState.Builder()
            .setActions(PlaybackState.ACTION_PLAY or PlaybackState.ACTION_PAUSE or PlaybackState.ACTION_PLAY_PAUSE or
                PlaybackState.ACTION_SEEK_TO or PlaybackState.ACTION_REWIND or PlaybackState.ACTION_FAST_FORWARD)
            .addCustomAction("back", "Back 5 seconds", R.drawable.ic_back5)
            .addCustomAction("forward", "Forward 5 seconds", R.drawable.ic_forward5)
            .setState(if (p.isPlaying) PlaybackState.STATE_PLAYING else PlaybackState.STATE_PAUSED,
                p.currentFrame * 1000L / SAMPLE_RATE, if (p.isPlaying) p.speed else 0f).build())
        s.isActive = true
        val live = PlaybackService.live
        if (live != null) live.refresh()
        else if (p.isPlaying) runCatching { ContextCompat.startForegroundService(app, Intent(app, PlaybackService::class.java)) }
    }
}

/** Keeps the music playing with the screen locked, with controls on the lock screen. Runs while a song that was played is open. */
class PlaybackService : Service() {
    companion object { var live: PlaybackService? = null; private set }

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        getSystemService(NotificationManager::class.java)
            .createNotificationChannel(NotificationChannel("play", "Playing music", NotificationManager.IMPORTANCE_LOW))
        ServiceCompat.startForeground(this, 2, note(), ServiceInfo.FOREGROUND_SERVICE_TYPE_MEDIA_PLAYBACK)
        when (intent?.action) {
            "toggle" -> NowPlaying.player?.toggle()
            "back" -> NowPlaying.player?.skip(-5)
            "forward" -> NowPlaying.player?.skip(5)
        }
        if (NowPlaying.player == null) stopSelf() else { live = this; refresh() }
        return START_NOT_STICKY
    }

    override fun onDestroy() { live = null; super.onDestroy() }

    fun refresh() = getSystemService(NotificationManager::class.java).notify(2, note())

    private fun action(icon: Int, title: String, action: String): Notification.Action = Notification.Action.Builder(
        Icon.createWithResource(this, icon), title,
        PendingIntent.getService(this, action.hashCode(), Intent(this, PlaybackService::class.java).setAction(action), PendingIntent.FLAG_IMMUTABLE)).build()

    private fun note(): Notification {
        val p = NowPlaying.player
        val style = Notification.MediaStyle().setShowActionsInCompactView(0, 1, 2)
        NowPlaying.session?.let { style.setMediaSession(it.sessionToken) }
        return Notification.Builder(this, "play")
            .setSmallIcon(R.drawable.ic_split)
            .setContentTitle(p?.title ?: "YourBeat")
            .setStyle(style)
            .setVisibility(Notification.VISIBILITY_PUBLIC)
            .setOngoing(p?.isPlaying == true)
            .setContentIntent(PendingIntent.getActivity(this, 0, Intent(this, MainActivity::class.java), PendingIntent.FLAG_IMMUTABLE))
            .addAction(action(R.drawable.ic_back5, "Back 5 seconds", "back"))
            .addAction(if (p?.isPlaying == true) action(R.drawable.ic_pause, "Pause", "toggle") else action(R.drawable.ic_play, "Play", "toggle"))
            .addAction(action(R.drawable.ic_forward5, "Forward 5 seconds", "forward"))
            .build()
    }
}
