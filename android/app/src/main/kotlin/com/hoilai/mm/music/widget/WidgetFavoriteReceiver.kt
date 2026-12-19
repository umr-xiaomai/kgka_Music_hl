package com.hoilai.mm.music.widget

import android.content.BroadcastReceiver
import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.support.v4.media.MediaBrowserCompat
import android.support.v4.media.session.MediaControllerCompat
import com.ryanheise.audioservice.AudioService
import java.util.concurrent.atomic.AtomicBoolean

/**
 * 小部件收藏按钮：经 MediaSession 自定义动作转发给 Flutter。
 *
 * 与系统媒体通知的收藏按钮同一条通路（customAction "toggleFavorite" →
 * MusicAudioHandler.customAction），在 AudioService 后台服务内执行，
 * 不打开任何 Activity、不切换前台。
 *
 * AudioService 进程未运行或会话未就绪时：数据面在 Flutter 侧，
 * 原生拿不到歌曲/登录信息，静默忽略本次点击。
 */
class WidgetFavoriteReceiver : BroadcastReceiver() {

    override fun onReceive(context: Context, intent: Intent) {
        val appContext = context.applicationContext
        val pendingResult = goAsync()
        val finished = AtomicBoolean(false)
        val mainHandler = Handler(Looper.getMainLooper())
        var browser: MediaBrowserCompat? = null

        lateinit var timeoutRunnable: Runnable
        fun finishOnce() {
            if (!finished.compareAndSet(false, true)) return
            mainHandler.removeCallbacks(timeoutRunnable)
            runCatching { browser?.disconnect() }
            browser = null
            runCatching { pendingResult.finish() }
        }

        timeoutRunnable = Runnable { finishOnce() }

        val callback = object : MediaBrowserCompat.ConnectionCallback() {
            override fun onConnected() {
                try {
                    val b = browser ?: return
                    val controller = MediaControllerCompat(appContext, b.sessionToken)
                    controller.transportControls.sendCustomAction("toggleFavorite", Bundle.EMPTY)
                } catch (_: Throwable) {
                    // 会话不可用：忽略本次点击。
                } finally {
                    finishOnce()
                }
            }

            override fun onConnectionSuspended() {
                finishOnce()
            }

            override fun onConnectionFailed() {
                finishOnce()
            }
        }

        mainHandler.postDelayed(timeoutRunnable, CONNECT_TIMEOUT_MS)
        try {
            browser = MediaBrowserCompat(
                appContext,
                ComponentName(appContext, AudioService::class.java),
                callback,
                null,
            )
            browser?.connect()
        } catch (_: Throwable) {
            finishOnce()
        }
    }

    companion object {
        const val ACTION = "com.kane.kamusic.widget.ACTION_FAVORITE"
        private const val CONNECT_TIMEOUT_MS = 5_000L
    }
}
