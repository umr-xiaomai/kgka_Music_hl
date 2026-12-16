package com.hoilai.mm.music.widget

import android.content.BroadcastReceiver
import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.os.Bundle
import android.support.v4.media.MediaBrowserCompat
import android.support.v4.media.session.MediaControllerCompat
import com.ryanheise.audioservice.AudioService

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

    private var browser: MediaBrowserCompat? = null

    override fun onReceive(context: Context, intent: Intent) {
        val pendingResult = goAsync()
        val callback = object : MediaBrowserCompat.ConnectionCallback() {
            override fun onConnected() {
                try {
                    val b = browser ?: return
                    val controller = MediaControllerCompat(context, b.sessionToken)
                    controller.transportControls.sendCustomAction("toggleFavorite", Bundle.EMPTY)
                } catch (_: Throwable) {
                    // 会话不可用：忽略本次点击。
                } finally {
                    browser?.disconnect()
                    browser = null
                    pendingResult.finish()
                }
            }

            override fun onConnectionSuspended() {
                browser?.disconnect()
                browser = null
                pendingResult.finish()
            }

            override fun onConnectionFailed() {
                browser?.disconnect()
                browser = null
                pendingResult.finish()
            }
        }
        browser = MediaBrowserCompat(
            context,
            ComponentName(context, AudioService::class.java),
            callback,
            null,
        )
        browser?.connect()
    }

    companion object {
        const val ACTION = "com.kane.kamusic.widget.ACTION_FAVORITE"
    }
}
