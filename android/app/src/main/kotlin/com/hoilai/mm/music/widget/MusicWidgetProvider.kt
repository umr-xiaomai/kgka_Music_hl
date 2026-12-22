package com.hoilai.mm.music.widget

import android.app.PendingIntent
import android.appwidget.AppWidgetManager
import android.appwidget.AppWidgetProvider
import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.net.Uri
import android.util.LruCache
import android.view.KeyEvent
import android.view.View
import android.widget.RemoteViews
import com.hoilai.mm.music.MainActivity
import com.hoilai.mm.music.R
import com.ryanheise.audioservice.MediaButtonReceiver
import java.io.File
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.Executors
import kotlin.math.max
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

    override fun onEnabled(context: Context) {
        super.onEnabled(context)
        notifyWidgetsPresenceChanged(true)
    }

    override fun onUpdate(
        context: Context,
        appWidgetManager: AppWidgetManager,
        appWidgetIds: IntArray,
    ) {
        if (appWidgetIds.isEmpty()) return
        notifyWidgetsPresenceChanged(true)
        val appContext = context.applicationContext
        val ids = appWidgetIds.copyOf()
        val targetLayout = layoutId
        val targetCoverPx = coverSizePx
        val pending: PendingResult? = goAsync()
        widgetRenderExecutor.execute {
            try {
                val state = WidgetStateStore.read(appContext)
                ids.forEach { id ->
                    render(
                        appContext,
                        appWidgetManager,
                        id,
                        targetLayout,
                        targetCoverPx,
                        state,
                        allowPartial = false,
                    )
                }
            } finally {
                pending?.finish()
            }
        }
    }

    override fun onAppWidgetOptionsChanged(
        context: Context,
        appWidgetManager: AppWidgetManager,
        appWidgetId: Int,
        newOptions: android.os.Bundle,
    ) {
        val appContext = context.applicationContext
        val targetLayout = layoutId
        val targetCoverPx = coverSizePx
        val pending: PendingResult? = goAsync()
        widgetRenderExecutor.execute {
            try {
                val state = WidgetStateStore.read(appContext)
                render(
                    appContext,
                    appWidgetManager,
                    appWidgetId,
                    targetLayout,
                    targetCoverPx,
                    state,
                    allowPartial = false,
                )
            } finally {
                pending?.finish()
            }
        }
    }

    override fun onDeleted(context: Context, appWidgetIds: IntArray) {
        super.onDeleted(context, appWidgetIds)
        synchronized(renderLock) {
            appWidgetIds.forEach { renderedCoverKeyByWidget.remove(it) }
        }
    }

    override fun onDisabled(context: Context) {
        super.onDisabled(context)
        val anyRemaining = synchronized(renderLock) {
            val any = hasAnyWidgets(context)
            if (!any) {
                synchronized(coverCache) { coverCache.evictAll() }
                renderedCoverKeyByWidget.clear()
            }
            any
        }
        if (!anyRemaining) {
            notifyWidgetsPresenceChanged(false)
        }
    }

    protected abstract val layoutId: Int
    protected open val coverSizePx: Int get() = 220

    companion object {
        private val renderLock = Any()
        private val widgetRenderExecutor = Executors.newSingleThreadExecutor()
        private val coverCache = LruCache<String, Bitmap>(6)
        private val renderedCoverKeyByWidget = ConcurrentHashMap<Int, String>()

        @Volatile
        internal var onWidgetsPresenceChanged: ((Boolean) -> Unit)? = null

        private fun notifyWidgetsPresenceChanged(hasWidgets: Boolean) {
            onWidgetsPresenceChanged?.invoke(hasWidgets)
        }

        private val providers = listOf(
            Triple(MusicWidgetSmallProvider::class.java, R.layout.widget_music_small, 128),
            Triple(MusicWidgetMediumProvider::class.java, R.layout.widget_music_medium, 220),
            Triple(MusicWidgetLargeProvider::class.java, R.layout.widget_music_large, 256),
        )

        internal fun hasAnyWidgets(context: Context): Boolean {
            val manager = AppWidgetManager.getInstance(context)
            return providers.any { (clazz, _, _) ->
                manager.getAppWidgetIds(ComponentName(context, clazz)).isNotEmpty()
            }
        }

        /** 刷新所有已添加的音乐小部件（三个尺寸）；无小部件时返回 false。 */
        fun updateAll(context: Context): Boolean {
            val manager = AppWidgetManager.getInstance(context)
            val targets = ArrayList<Triple<IntArray, Int, Int>>(providers.size)
            for ((clazz, layout, cover) in providers) {
                val ids = manager.getAppWidgetIds(ComponentName(context, clazz))
                if (ids.isNotEmpty()) {
                    targets.add(Triple(ids, layout, cover))
                }
            }
            if (targets.isEmpty()) return false
            val state = WidgetStateStore.read(context)
            for ((ids, layout, cover) in targets) {
                for (id in ids) {
                    render(context, manager, id, layout, cover, state, allowPartial = true)
                }
            }
            return true
        }

        private fun render(
            context: Context,
            manager: AppWidgetManager,
            widgetId: Int,
            layoutId: Int,
            coverPx: Int,
            state: WidgetStateStore.State,
            allowPartial: Boolean,
        ) = synchronized(renderLock) {
            // 4x1 小部件布局缺少 album/progress/prev/next 等控件，条件跳过避免 RemoteViews 崩溃。
            val hasExtendedViews = layoutId != R.layout.widget_music_small
            val views = RemoteViews(context.packageName, layoutId)

            views.setTextViewText(
                R.id.widget_title,
                if (state.hasSong) state.title.ifBlank { "未知歌曲" } else "暂无播放",
            )
            views.setTextViewText(
                R.id.widget_artist,
                if (state.hasSong) state.artist else "轻点打开 KaMusic",
            )
            if (hasExtendedViews) {
                views.setTextViewText(R.id.widget_album, state.album)
            }

            views.setImageViewResource(
                R.id.widget_play,
                if (state.playing) R.drawable.audio_service_pause
                else R.drawable.audio_service_play_arrow,
            )
            views.setImageViewResource(
                R.id.widget_favorite,
                if (state.liked) R.drawable.ic_widget_heart_filled
                else R.drawable.ic_widget_heart,
            )

            if (hasExtendedViews && state.durationMs > 0) {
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
            } else if (hasExtendedViews) {
                views.setViewVisibility(R.id.widget_progress, View.INVISIBLE)
                views.setTextViewText(R.id.widget_time_current, "")
                views.setTextViewText(R.id.widget_time_total, "")
            }

            val coverKey = coverKeyFor(state, coverPx)
            if (allowPartial && renderedCoverKeyByWidget[widgetId] == coverKey) {
                // 封面未变时走局部刷新，跳过大位图与 PendingIntent 的重复 Binder 传输；
                // 若宿主重启或局部刷新抛错，清除标记并降级走全量刷新以恢复完整视图与点击意图。
                val partialOk = runCatching {
                    manager.partiallyUpdateAppWidget(widgetId, views)
                }.isSuccess
                if (partialOk) {
                    return@synchronized
                }
                renderedCoverKeyByWidget.remove(widgetId)
            }

            val cover = if (state.hasSong && state.coverPath.isNotEmpty()) {
                coverBitmap(state.coverPath, coverPx, coverKey)
            } else {
                null
            }
            val appliedCoverKey = if (cover != null) coverKey else "placeholder@$coverPx"
            if (cover != null) {
                views.setImageViewBitmap(R.id.widget_cover, cover)
            } else {
                views.setImageViewResource(
                    R.id.widget_cover,
                    R.drawable.ic_widget_cover_placeholder,
                )
            }

            // 点击整块小部件直达播放页（与封面/标题共用同一 PendingIntent）。
            val openPlayerIntent = deepLinkIntent(context, "kgka://player", 1)
            views.setOnClickPendingIntent(R.id.widget_root, openPlayerIntent)
            views.setOnClickPendingIntent(R.id.widget_cover, openPlayerIntent)
            views.setOnClickPendingIntent(R.id.widget_title, openPlayerIntent)
            views.setOnClickPendingIntent(
                R.id.widget_play,
                mediaIntent(context, KeyEvent.KEYCODE_MEDIA_PLAY_PAUSE, 20),
            )
            if (hasExtendedViews) {
                views.setOnClickPendingIntent(
                    R.id.widget_prev,
                    mediaIntent(context, KeyEvent.KEYCODE_MEDIA_PREVIOUS, 21),
                )
                views.setOnClickPendingIntent(
                    R.id.widget_next,
                    mediaIntent(context, KeyEvent.KEYCODE_MEDIA_NEXT, 22),
                )
            }
            views.setOnClickPendingIntent(
                R.id.widget_favorite,
                favoriteIntent(context),
            )

            try {
                manager.updateAppWidget(widgetId, views)
                renderedCoverKeyByWidget[widgetId] = appliedCoverKey
            } catch (_: Throwable) {
                // 若封面位图导致 RemoteViews Binder 事务超限，降级为占位图标重试一次，避免小部件假死。
                views.setImageViewResource(
                    R.id.widget_cover,
                    R.drawable.ic_widget_cover_placeholder,
                )
                runCatching {
                    manager.updateAppWidget(widgetId, views)
                    renderedCoverKeyByWidget[widgetId] = "placeholder@$coverPx"
                }
            }
        }

        private const val FLAGS =
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE

        private fun deepLinkIntent(
            context: Context,
            uri: String,
            requestCode: Int,
        ): PendingIntent {
            val intent = Intent(Intent.ACTION_VIEW, Uri.parse(uri), context, MainActivity::class.java)
                .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_CLEAR_TOP)
            return PendingIntent.getActivity(context, requestCode, intent, FLAGS)
        }

        internal fun mediaIntent(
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

        private fun coverKeyFor(state: WidgetStateStore.State, targetPx: Int): String {
            if (!state.hasSong || state.coverPath.isEmpty()) {
                return "placeholder@$targetPx"
            }
            val stamp = try { File(state.coverPath).lastModified() } catch (_: Throwable) { 0L }
            return "${state.coverPath}@$targetPx@$stamp"
        }

        private fun coverBitmap(path: String, targetPx: Int, cacheKey: String): Bitmap? {
            synchronized(coverCache) {
                coverCache.get(cacheKey)?.let { if (!it.isRecycled) return it }
            }
            return try {
                val file = File(path)
                if (!file.exists()) return null
                val bounds = BitmapFactory.Options().apply { inJustDecodeBounds = true }
                BitmapFactory.decodeFile(path, bounds)
                if (bounds.outWidth <= 0 || bounds.outHeight <= 0) return null
                var sample = 1
                val maxDim = max(bounds.outWidth, bounds.outHeight)
                while (maxDim / sample > targetPx * 2) sample *= 2
                val bitmap = BitmapFactory.decodeFile(
                    path,
                    BitmapFactory.Options().apply {
                        inSampleSize = sample
                        inPreferredConfig = Bitmap.Config.RGB_565
                    },
                ) ?: return null
                val square = if (bitmap.width == bitmap.height) {
                    bitmap
                } else {
                    val side = min(bitmap.width, bitmap.height)
                    val x = (bitmap.width - side) / 2
                    val y = (bitmap.height - side) / 2
                    Bitmap.createBitmap(bitmap, x, y, side, side)
                }
                val scaled = if (square.width == targetPx && square.height == targetPx) {
                    square
                } else {
                    Bitmap.createScaledBitmap(square, targetPx, targetPx, true)
                }
                if (bitmap !== square && bitmap !== scaled && !bitmap.isRecycled) bitmap.recycle()
                if (square !== scaled && !square.isRecycled) square.recycle()
                synchronized(coverCache) {
                    coverCache.put(cacheKey, scaled)
                }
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
    override val coverSizePx: Int get() = 220
}

class MusicWidgetLargeProvider : BaseMusicWidgetProvider() {
    override val layoutId: Int get() = R.layout.widget_music_large
    override val coverSizePx: Int get() = 256
}
