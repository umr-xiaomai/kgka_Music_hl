package com.hoilai.mm.music

import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.Context
import android.content.Intent
import android.content.res.Configuration
import android.graphics.Bitmap
import android.graphics.Canvas
import android.graphics.Color
import android.graphics.Paint
import android.graphics.Path
import android.graphics.Rect
import android.net.Uri
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.support.v4.media.MediaMetadataCompat
import android.support.v4.media.session.MediaControllerCompat
import android.support.v4.media.session.PlaybackStateCompat
import android.util.Log
import android.view.KeyEvent
import android.view.View
import android.widget.RemoteViews
import androidx.core.app.NotificationCompat
import androidx.core.graphics.ColorUtils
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

    private data class Card(
        val id: String?, val title: String, val artist: String, val playing: Boolean,
        val artUri: String?, val artwork: Artwork?, val night: Boolean,
        val compactCover: Boolean, val compactArtist: Boolean
    )

    private data class Artwork(val cover: Bitmap, val accent: Int)

    // MediaSession 已由 audio_service 加载封面。只保留一张小图，两种布局共享，
    // 避免给 RemoteViews 传原位图或因蓝牙标题刷新反复缩放。
    private fun thumbnail(source: Bitmap): Artwork? {
        if (source.isRecycled || source.config == Bitmap.Config.HARDWARE) return null
        val size = 160
        val scaled = Bitmap.createBitmap(size, size, Bitmap.Config.ARGB_8888)
        val side = minOf(source.width, source.height)
        val x = (source.width - side) / 2
        val y = (source.height - side) / 2
        val canvas = Canvas(scaled)
        canvas.clipPath(Path().apply {
            addRoundRect(0f, 0f, size.toFloat(), size.toFloat(), 26f, 26f, Path.Direction.CW)
        })
        canvas.drawBitmap(source, Rect(x, y, x + side, y + side), Rect(0, 0, size, size),
            Paint(Paint.FILTER_BITMAP_FLAG))
        var red = 0
        var green = 0
        var blue = 0
        for (row in 20..140 step 40) for (column in 20..140 step 40) {
            val pixel = scaled.getPixel(column, row)
            red += Color.red(pixel)
            green += Color.green(pixel)
            blue += Color.blue(pixel)
        }
        return Artwork(scaled, Color.rgb(red / 16, green / 16, blue / 16))
    }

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
                val uri = meta.getString(MediaMetadataCompat.METADATA_KEY_DISPLAY_ICON_URI)
                val previous = last?.takeIf { id != null && it.id == id }
                val lyric = meta.getString("currentLyric")?.trim().orEmpty()
                val showLyric = meta.getString("kaStatusBarLyrics") == "1"
                val title = if (showLyric && lyric.isNotEmpty()) {
                    lyric
                } else {
                    meta.getString("kaTrackTitle") ?: previous?.title
                        ?: meta.getString(MediaMetadataCompat.METADATA_KEY_TITLE) ?: return
                }
                val art = previous?.takeIf { it.artUri == uri }?.artwork ?: runCatching {
                    (meta.getBitmap(MediaMetadataCompat.METADATA_KEY_ALBUM_ART)
                        ?: meta.getBitmap(MediaMetadataCompat.METADATA_KEY_DISPLAY_ICON))?.let(::thumbnail)
                }.getOrNull()
                val config = context.resources.configuration
                val night = (config.uiMode and Configuration.UI_MODE_NIGHT_MASK) ==
                    Configuration.UI_MODE_NIGHT_YES
                // Android 17 收起模板的系统边距、应用图标和展开键约占 154dp。
                // 预留 124dp 播控和至少三个汉字的宽度，放不下 36dp 封面及间距时只在展开页展示。
                val compactCover = config.smallestScreenWidthDp >= 154 + 124 + 43 + 3 * 13 * config.fontScale
                val card = Card(id, title, meta.getString(MediaMetadataCompat.METADATA_KEY_ARTIST).orEmpty(),
                    playing, uri, art, night, compactCover, config.fontScale <= 1.3f)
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
            val notification = NotificationCompat.Builder(context, CHANNEL)
                .setSmallIcon(R.drawable.ic_launcher_monochrome)
                .setContentIntent(content)
                .setContentTitle(card.title)
                .setContentText(card.artist)
                .setStyle(NotificationCompat.DecoratedCustomViewStyle())
                .setCustomContentView(bindViews(card, R.layout.playback_shade))
                .setCustomBigContentView(bindViews(card, R.layout.playback_shade_expanded))
                .setVisibility(NotificationCompat.VISIBILITY_SECRET)
                .setOngoing(playing)
                .setOnlyAlertOnce(true)
                .setShowWhen(false)
                .setSilent(true)
                .build()
            manager.notify(ID, notification)
        }

        private fun bindViews(card: Card, layout: Int): RemoteViews {
            val playing = card.playing
            val views = RemoteViews(context.packageName, layout)
            views.setTextViewText(R.id.shade_title, card.title)
            views.setTextViewText(R.id.shade_artist, card.artist)
            val compact = layout == R.layout.playback_shade
            val hideArtist = card.artist.isBlank() || (compact && !card.compactArtist)
            views.setViewVisibility(R.id.shade_artist, if (hideArtist) View.GONE else View.VISIBLE)
            val hideCover = compact && !card.compactCover
            views.setViewVisibility(R.id.shade_cover, if (hideCover) View.GONE else View.VISIBLE)
            if (!hideCover && card.artwork != null) {
                views.setImageViewBitmap(R.id.shade_cover, card.artwork.cover)
            } else if (!hideCover) {
                views.setImageViewResource(R.id.shade_cover, R.drawable.shade_placeholder)
            }
            val accent = card.artwork?.accent ?: Color.rgb(49, 102, 162)
            val fill = if (card.night) ColorUtils.blendARGB(accent, Color.WHITE, .68f)
                else ColorUtils.blendARGB(accent, Color.BLACK, .60f)
            views.setInt(R.id.shade_disc, "setColorFilter", fill)
            views.setInt(R.id.shade_toggle, "setColorFilter", if (card.night) Color.BLACK else Color.WHITE)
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
            return views
        }
    }
}
