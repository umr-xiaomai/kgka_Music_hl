package com.kane.kamusic.widget

import android.app.PendingIntent
import android.appwidget.AppWidgetManager
import android.appwidget.AppWidgetProvider
import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.net.Uri
import android.view.KeyEvent
import android.view.View
import android.widget.RemoteViews
import com.kane.kamusic.MainActivity
import com.kane.kamusic.R
import com.ryanheise.audioservice.MediaButtonReceiver
import java.io.File
import kotlin.math.min

/**
 * 音乐小部件基类：三个尺寸共用同一套渲染与交互。
 *
 * 交互：
 * - 点击整块 → 打开 App；
 * - 点击封面/标题 → 打开播放页（kgka://player）；
 * - 上一首/播放暂停/下一首 → 发系统媒体按键，交给 audio_service 处理，
 *   自动继承 PlaybackGuard 的路由/焦点拦截规则；
 * - 收藏 → 后台 MediaSession 自定义动作 toggleFavorite（与系统媒体
 *   通知的收藏按钮同通路），不切换前台；AudioService 未运行时忽略。
 */
abstract class BaseMusicWidgetProvider : AppWidgetProvider() {

    override fun onUpdate(
        context: Context,
        appWidgetManager: AppWidgetManager,
        appWidgetIds: IntArray,
    ) {
        appWidgetIds.forEach { id ->
            render(context, appWidgetManager, id, layoutId, coverSizePx)
        }
    }

    override fun onAppWidgetOptionsChanged(
        context: Context,
        appWidgetManager: AppWidgetManager,
        appWidgetId: Int,
        newOptions: android.os.Bundle,
    ) {
        render(context, appWidgetManager, appWidgetId, layoutId, coverSizePx)
    }

    protected abstract val layoutId: Int
    protected open val coverSizePx: Int get() = 220

    companion object {
        private val coverCache = HashMap<String, Bitmap>()

        /** 刷新所有已添加的音乐小部件（三个尺寸）。 */
        fun updateAll(context: Context) {
            val manager = AppWidgetManager.getInstance(context)
            registerAll().forEach { (clazz, layout, cover) ->
                manager.getAppWidgetIds(ComponentName(context, clazz)).forEach { id ->
                    render(context, manager, id, layout, cover)
                }
            }
        }

        private fun registerAll(): List<Triple<Class<*>, Int, Int>> = listOf(
            Triple(MusicWidgetSmallProvider::class.java, R.layout.widget_music_small, 128),
            Triple(MusicWidgetMediumProvider::class.java, R.layout.widget_music_medium, 240),
            Triple(MusicWidgetLargeProvider::class.java, R.layout.widget_music_large, 400),
        )

        private fun render(
            context: Context,
            manager: AppWidgetManager,
            widgetId: Int,
            layoutId: Int,
            coverPx: Int,
        ) {
            val state = WidgetStateStore.read(context)
            val views = RemoteViews(context.packageName, layoutId)

            views.setTextViewText(
                R.id.widget_title,
                if (state.hasSong) state.title.ifBlank { "未知歌曲" } else "暂无播放",
            )
            views.setTextViewText(
                R.id.widget_artist,
                if (state.hasSong) state.artist else "轻点打开 KaMusic",
            )
            views.setTextViewText(R.id.widget_album, state.album)

            val cover = if (state.hasSong && state.coverPath.isNotEmpty()) {
                coverBitmap(state.coverPath, coverPx)
            } else {
                null
            }
            if (cover != null) {
                views.setImageViewBitmap(R.id.widget_cover, cover)
            } else {
                views.setImageViewResource(
                    R.id.widget_cover,
                    R.drawable.ic_widget_cover_placeholder,
                )
            }

            views.setImageViewResource(
                R.id.widget_play,
                if (state.playing) R.drawable.ic_widget_pause else R.drawable.ic_widget_play,
            )
            views.setImageViewResource(
                R.id.widget_favorite,
                if (state.liked) R.drawable.ic_widget_heart_filled
                else R.drawable.ic_widget_heart,
            )

            if (state.durationMs > 0) {
                views.setViewVisibility(R.id.widget_progress, View.VISIBLE)
                val progress = ((state.positionMs * 1000) / state.durationMs)
                    .toInt().coerceIn(0, 1000)
                views.setProgressBar(R.id.widget_progress, 1000, progress, false)
                views.setTextViewText(
                    R.id.widget_time_current,
                    formatTime(state.positionMs),
                )
                views.setTextViewText(
                    R.id.widget_time_total,
                    formatTime(state.durationMs),
                )
            } else {
                views.setViewVisibility(R.id.widget_progress, View.INVISIBLE)
                views.setTextViewText(R.id.widget_time_current, "")
                views.setTextViewText(R.id.widget_time_total, "")
            }

            views.setOnClickPendingIntent(R.id.widget_root, openAppIntent(context))
            views.setOnClickPendingIntent(
                R.id.widget_cover,
                deepLinkIntent(context, "kgka://player", 10),
            )
            views.setOnClickPendingIntent(
                R.id.widget_title,
                deepLinkIntent(context, "kgka://player", 11),
            )
            views.setOnClickPendingIntent(
                R.id.widget_play,
                mediaIntent(context, KeyEvent.KEYCODE_MEDIA_PLAY_PAUSE, 20),
            )
            views.setOnClickPendingIntent(
                R.id.widget_prev,
                mediaIntent(context, KeyEvent.KEYCODE_MEDIA_PREVIOUS, 21),
            )
            views.setOnClickPendingIntent(
                R.id.widget_next,
                mediaIntent(context, KeyEvent.KEYCODE_MEDIA_NEXT, 22),
            )
            views.setOnClickPendingIntent(
                R.id.widget_favorite,
                favoriteIntent(context),
            )

            manager.updateAppWidget(widgetId, views)
        }

        private const val FLAGS =
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE

        private fun openAppIntent(context: Context): PendingIntent {
            val launch = context.packageManager.getLaunchIntentForPackage(context.packageName)
                ?: Intent(context, MainActivity::class.java)
            launch.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_CLEAR_TOP)
            return PendingIntent.getActivity(context, 1, launch, FLAGS)
        }

        private fun deepLinkIntent(
            context: Context,
            uri: String,
            requestCode: Int,
        ): PendingIntent {
            val intent = Intent(Intent.ACTION_VIEW, Uri.parse(uri), context, MainActivity::class.java)
                .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_CLEAR_TOP)
            return PendingIntent.getActivity(context, requestCode, intent, FLAGS)
        }

        private fun mediaIntent(
            context: Context,
            keyCode: Int,
            requestCode: Int,
        ): PendingIntent {
            val intent = Intent(Intent.ACTION_MEDIA_BUTTON).apply {
                setComponent(ComponentName(context, MediaButtonReceiver::class.java))
                putExtra(Intent.EXTRA_KEY_EVENT, KeyEvent(KeyEvent.ACTION_DOWN, keyCode))
            }
            return PendingIntent.getBroadcast(context, requestCode, intent, FLAGS)
        }

        // 收藏：后台 MediaSession 自定义动作，不打开 Activity。
        private fun favoriteIntent(context: Context): PendingIntent {
            val intent = Intent(WidgetFavoriteReceiver.ACTION).apply {
                setClass(context, WidgetFavoriteReceiver::class.java)
            }
            return PendingIntent.getBroadcast(context, 30, intent, FLAGS)
        }

        private fun formatTime(ms: Long): String {
            val totalSeconds = (ms / 1000).coerceAtLeast(0)
            val minutes = totalSeconds / 60
            val seconds = totalSeconds % 60
            return "%d:%02d".format(minutes, seconds)
        }

        private fun coverBitmap(path: String, targetPx: Int): Bitmap? {
            val cacheKey = "$path@$targetPx"
            coverCache[cacheKey]?.let { if (!it.isRecycled) return it }
            return try {
                val file = File(path)
                if (!file.exists()) return null
                val bounds = BitmapFactory.Options().apply { inJustDecodeBounds = true }
                BitmapFactory.decodeFile(path, bounds)
                var sample = 1
                while (bounds.outWidth / sample > targetPx * 2) sample *= 2
                val bitmap = BitmapFactory.decodeFile(
                    path,
                    BitmapFactory.Options().apply { inSampleSize = sample },
                ) ?: return null
                val side = min(bitmap.width, bitmap.height)
                val x = (bitmap.width - side) / 2
                val y = (bitmap.height - side) / 2
                val cropped = Bitmap.createBitmap(bitmap, x, y, side, side)
                val scaled = Bitmap.createScaledBitmap(cropped, targetPx, targetPx, true)
                if (bitmap !== scaled && !bitmap.isRecycled) bitmap.recycle()
                if (cropped !== scaled && !cropped.isRecycled) cropped.recycle()
                if (coverCache.size > 4) coverCache.clear()
                coverCache[cacheKey] = scaled
                scaled
            } catch (_: Throwable) {
                null
            }
        }
    }
}

class MusicWidgetSmallProvider : BaseMusicWidgetProvider() {
    override val layoutId: Int get() = R.layout.widget_music_small
    override val coverSizePx: Int get() = 128
}

class MusicWidgetMediumProvider : BaseMusicWidgetProvider() {
    override val layoutId: Int get() = R.layout.widget_music_medium
    override val coverSizePx: Int get() = 240
}

class MusicWidgetLargeProvider : BaseMusicWidgetProvider() {
    override val layoutId: Int get() = R.layout.widget_music_large
    override val coverSizePx: Int get() = 400
}
