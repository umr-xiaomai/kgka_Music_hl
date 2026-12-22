package com.hoilai.mm.music

import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.Context
import android.content.Intent
import android.net.Uri
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.support.v4.media.MediaMetadataCompat
import android.support.v4.media.session.MediaControllerCompat
import android.support.v4.media.session.PlaybackStateCompat
import android.util.Log
import android.view.KeyEvent
import android.widget.RemoteViews
import androidx.core.app.NotificationCompat
import com.hoilai.mm.music.widget.BaseMusicWidgetProvider
import com.ryanheise.audioservice.AudioService

/** 分离式控制中心会从通知列表过滤 MediaStyle。沿用原会话，另发静默的普通通知。 */
internal object PlaybackShadeNotification {
    private const val CHANNEL = "kgka_music_hl.playback_controls"
    private const val ID = 9002
    private const val TAG = "PlaybackShade"
    // MediaCoordinator 的过滤结果不对普通应用开放。限定到已复现或有同类反馈的系统，
    // 原生 Android 保留单张卡片。小米系仅在明确启用独立控制中心时补发。
    private val families = setOf("oppo", "realme", "oneplus", "vivo", "iqoo")
    private fun supported(context: Context): Boolean {
        if (Build.VERSION.SDK_INT < 30) return false
        if (Build.BRAND.lowercase() in families || Build.MANUFACTURER.lowercase() in families) {
            return true
        }
        if (!Build.MANUFACTURER.equals("xiaomi", ignoreCase = true)) return false
        return runCatching {
            android.provider.Settings.System.getInt(context.contentResolver, "use_control_panel", 0) == 1
        }.getOrDefault(false)
    }

    private var current: Observer? = null

    fun bind(service: AudioService, refresh: Boolean) {
        if (!supported(service)) return detach()
        runCatching {
            val token = service.sessionToken ?: return
            val existing = current
            if (existing?.controller?.sessionToken == token) {
                if (refresh) existing.refresh()
                return
            }
            detach()
            val observer = Observer(service.applicationContext, MediaControllerCompat(service, token))
            observer.controller.registerCallback(observer, Handler(Looper.getMainLooper()))
            current = observer
            observer.refresh()
        }.onFailure { Log.w(TAG, "Cannot observe playback", it) }
    }

    fun detach() {
        val observer = current ?: return
        current = null
        runCatching { observer.controller.unregisterCallback(observer) }
        observer.cancel()
    }

    private data class Card(val id: String?, val title: String, val artist: String, val playing: Boolean)

    private class Observer(val context: Context, val controller: MediaControllerCompat) :
        MediaControllerCompat.Callback() {
        private val manager = context.getSystemService(NotificationManager::class.java)
        private var last: Card? = null
        private var started = false
        private var permitted = false

        override fun onSessionDestroyed() {
            if (current === this) detach()
        }

        private var playback: PlaybackStateCompat? = null
        private var metadata: MediaMetadataCompat? = null

        override fun onPlaybackStateChanged(state: PlaybackStateCompat?) {
            playback = state
            render()
        }

        override fun onMetadataChanged(metadata: MediaMetadataCompat?) {
            this.metadata = metadata
            render()
        }

        fun refresh() {
            permitted = manager.areNotificationsEnabled() &&
                manager.getNotificationChannel("kgka_music_hl.playback")?.importance != NotificationManager.IMPORTANCE_NONE &&
                manager.getNotificationChannel(CHANNEL)?.importance != NotificationManager.IMPORTANCE_NONE
            if (!permitted) return cancel()
            playback = controller.playbackState
            metadata = controller.metadata
            render()
        }

        fun cancel() {
            started = false
            if (last == null) return
            last = null
            runCatching { manager.cancel(ID) }
        }

        private fun render() {
            if (current !== this || !permitted) return
            runCatching {
                val state = playback?.state
                when (state) {
                    PlaybackStateCompat.STATE_PLAYING -> started = true
                    PlaybackStateCompat.STATE_PAUSED -> if (!started) return
                    PlaybackStateCompat.STATE_BUFFERING, PlaybackStateCompat.STATE_CONNECTING -> return
                    else -> return cancel()
                }
                val meta = metadata ?: return
                val id = meta.getString(MediaMetadataCompat.METADATA_KEY_MEDIA_ID)
                val playing = state == PlaybackStateCompat.STATE_PLAYING
                // 蓝牙歌词会替换同一首歌的标题，通知只跟随歌曲和播放状态。
                val previous = last
                val card = if (previous != null && id != null && previous.id == id) {
                    previous.copy(playing = playing)
                } else {
                    Card(id, meta.getString(MediaMetadataCompat.METADATA_KEY_TITLE) ?: return,
                        meta.getString(MediaMetadataCompat.METADATA_KEY_ARTIST).orEmpty(), playing)
                }
                if (last == card) return
                publish(card)
                last = card
            }.onFailure { Log.w(TAG, "Cannot update playback controls", it) }
        }

        private fun publish(card: Card) {
            val playing = card.playing
            if (manager.getNotificationChannel(CHANNEL) == null) {
                manager.createNotificationChannel(
                    NotificationChannel(CHANNEL, "通知中心播放控制", NotificationManager.IMPORTANCE_LOW)
                        .apply { setShowBadge(false); setSound(null, null) }
                )
            }
            val open = Intent(Intent.ACTION_VIEW, Uri.parse("kgka://player"), context, MainActivity::class.java)
                .addFlags(Intent.FLAG_ACTIVITY_CLEAR_TOP or Intent.FLAG_ACTIVITY_SINGLE_TOP)
            val content = PendingIntent.getActivity(context, ID, open,
                PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT)
            val views = RemoteViews(context.packageName, R.layout.playback_shade)
            views.setTextViewText(R.id.shade_title, card.title)
            views.setTextViewText(R.id.shade_artist, card.artist)
            views.setImageViewResource(R.id.shade_toggle,
                if (playing) R.drawable.audio_service_pause else R.drawable.audio_service_play_arrow)
            views.setContentDescription(R.id.shade_toggle, if (playing) "暂停" else "播放")
            fun button(view: Int, key: Int) {
                views.setOnClickPendingIntent(view, BaseMusicWidgetProvider.mediaIntent(context, key, ID + key))
            }
            button(R.id.shade_previous, KeyEvent.KEYCODE_MEDIA_PREVIOUS)
            // 复用小部件的标准媒体键。ColorOS 17 实测模拟播放用的 MUTE 键未触发恢复。
            button(R.id.shade_toggle, KeyEvent.KEYCODE_MEDIA_PLAY_PAUSE)
            button(R.id.shade_next, KeyEvent.KEYCODE_MEDIA_NEXT)
            val notification = NotificationCompat.Builder(context, CHANNEL)
                .setSmallIcon(R.drawable.ic_launcher_monochrome)
                .setContentIntent(content)
                .setContentTitle(card.title)
                .setContentText(card.artist)
                .setStyle(NotificationCompat.DecoratedCustomViewStyle())
                .setCustomContentView(views)
                .setVisibility(NotificationCompat.VISIBILITY_SECRET)
                .setOngoing(playing)
                .setOnlyAlertOnce(true)
                .setShowWhen(false)
                .setSilent(true)
                .build()
            manager.notify(ID, notification)
        }
    }
}
