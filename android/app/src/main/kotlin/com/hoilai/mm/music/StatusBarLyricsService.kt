package com.hoilai.mm.music

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.Service
import android.content.Intent
import android.graphics.Color
import android.graphics.PixelFormat
import android.os.Build
import android.os.IBinder
import android.view.Gravity
import android.view.WindowManager
import kotlin.math.roundToInt

/** A transparent, single-line lyric label placed over the Android status-bar area. */
class StatusBarLyricsService : Service() {
    companion object {
        const val CHANNEL_ID = "kgka_music_hl.status_bar_lyrics"
        const val NOTIFICATION_ID = 9003
        const val ACTION_SHOW = "com.hoilai.mm.music.SHOW_STATUS_BAR_LYRICS"
        const val ACTION_UPDATE = "com.hoilai.mm.music.UPDATE_STATUS_BAR_LYRICS"
        const val ACTION_UPDATE_PROGRESS = "com.hoilai.mm.music.UPDATE_STATUS_BAR_LYRICS_PROGRESS"
        const val ACTION_HIDE = "com.hoilai.mm.music.HIDE_STATUS_BAR_LYRICS"
        const val EXTRA_CURRENT = "current"
        const val EXTRA_FONT_SIZE = "font_size"
        const val EXTRA_TEXT_COLOR = "text_color"
        const val EXTRA_PLAYED_COLOR = "played_color"
        const val EXTRA_UNPLAYED_COLOR = "unplayed_color"
        const val EXTRA_WIDTH = "width"
        const val EXTRA_OFFSET_X = "offset_x"
        const val EXTRA_OFFSET_Y = "offset_y"
        const val EXTRA_PROGRESS = "progress"

        @Volatile
        var isServiceRunning = false
            private set
    }

    private var windowManager: WindowManager? = null
    private var label: StatusBarLyricView? = null
    private var params: WindowManager.LayoutParams? = null
    private var fontSize = 16f
    private var playedColor = Color.WHITE
    private var unplayedColor = 0x99FFFFFF.toInt()
    private var widthDp = 320f
    private var offsetXDp = 0f
    private var offsetYDp = 0f
    private var progress = 0f

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onCreate() {
        super.onCreate()
        isServiceRunning = true
        createNotificationChannel()
        startForeground(NOTIFICATION_ID, buildNotification())
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        when (intent?.action) {
            ACTION_SHOW, ACTION_UPDATE -> {
                fontSize = intent.getFloatExtra(EXTRA_FONT_SIZE, fontSize)
                playedColor = intent.getIntExtra(EXTRA_PLAYED_COLOR, playedColor)
                unplayedColor = intent.getIntExtra(EXTRA_UNPLAYED_COLOR, unplayedColor)
                widthDp = intent.getFloatExtra(EXTRA_WIDTH, widthDp)
                offsetXDp = intent.getFloatExtra(EXTRA_OFFSET_X, offsetXDp)
                offsetYDp = intent.getFloatExtra(EXTRA_OFFSET_Y, offsetYDp)
                progress = intent.getFloatExtra(EXTRA_PROGRESS, progress)
                val current = intent.getStringExtra(EXTRA_CURRENT).orEmpty()
                ensureLabel()
                applyLabel(current)
            }
            ACTION_UPDATE_PROGRESS -> {
                progress = intent.getFloatExtra(EXTRA_PROGRESS, progress)
                label?.progress = progress
            }
            ACTION_HIDE -> {
                removeLabel()
                stopSelf()
            }
        }
        return START_NOT_STICKY
    }

    private fun ensureLabel() {
        if (label != null) return
        windowManager = getSystemService(WINDOW_SERVICE) as WindowManager
        label = StatusBarLyricView(this).apply {
            setBackgroundColor(Color.TRANSPARENT)
            isClickable = false
            isFocusable = false
        }
        params = WindowManager.LayoutParams(
            dp(widthDp),
            WindowManager.LayoutParams.WRAP_CONTENT,
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                WindowManager.LayoutParams.TYPE_APPLICATION_OVERLAY
            } else {
                @Suppress("DEPRECATION")
                WindowManager.LayoutParams.TYPE_PHONE
            },
            WindowManager.LayoutParams.FLAG_NOT_FOCUSABLE or
                WindowManager.LayoutParams.FLAG_NOT_TOUCHABLE or
                WindowManager.LayoutParams.FLAG_LAYOUT_IN_SCREEN or
                WindowManager.LayoutParams.FLAG_LAYOUT_NO_LIMITS,
            PixelFormat.TRANSLUCENT,
        ).apply {
            gravity = Gravity.TOP or Gravity.CENTER_HORIZONTAL
            x = dp(offsetXDp)
            y = dp(offsetYDp)
        }
        try {
            windowManager?.addView(label, params)
        } catch (_: Exception) {
            label = null
            params = null
        }
    }

    private fun applyLabel(current: String) {
        val view = label ?: return
        val lp = params ?: return
        view.applyStyle(current, fontSize, playedColor, unplayedColor, progress)
        lp.width = dp(widthDp.coerceIn(160f, 600f))
        lp.x = dp(offsetXDp.coerceIn(-500f, 500f))
        lp.y = dp(offsetYDp.coerceIn(-100f, 200f))
        try {
            windowManager?.updateViewLayout(view, lp)
        } catch (_: Exception) {}
    }

    private fun removeLabel() {
        try {
            windowManager?.removeView(label)
        } catch (_: Exception) {}
        label = null
        params = null
    }

    private fun dp(value: Float): Int =
        (value * resources.displayMetrics.density).roundToInt()

    private fun createNotificationChannel() {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            getSystemService(NotificationManager::class.java).createNotificationChannel(
                NotificationChannel(
                    CHANNEL_ID,
                    "状态栏歌词",
                    NotificationManager.IMPORTANCE_LOW,
                ).apply {
                    description = "状态栏歌词后台服务"
                    setShowBadge(false)
                },
            )
        }
    }

    private fun buildNotification(): Notification {
        val builder = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            Notification.Builder(this, CHANNEL_ID)
        } else {
            @Suppress("DEPRECATION")
            Notification.Builder(this)
        }
        return builder
            .setContentTitle("KA Music 状态栏歌词")
            .setContentText("状态栏歌词显示中")
            .setSmallIcon(android.R.drawable.ic_dialog_info)
            .setOngoing(true)
            .build()
    }

    override fun onDestroy() {
        removeLabel()
        isServiceRunning = false
        super.onDestroy()
    }
}
