package com.hoilai.mm.music

import android.os.Handler
import android.os.Looper
import android.util.Log
import com.ryanheise.audioservice.AudioService
import com.ryanheise.audioservice.AudioServicePlugin
import io.flutter.embedding.engine.FlutterEngineCache
import java.lang.reflect.Field

/**
 * 修复 audio_service 0.18.19 在 Android 上丢失 MediaSession 回调监听的缺陷。
 *
 * 根因：
 * `AudioService.onDestroy()` 会调用 `listener.onDestroy()`（触发
 * `AudioServicePlugin.disposeFlutterEngine()`），随后**无条件执行 `listener = null`**。
 * 当仍有存活或正在重建的 `Activity` 附着在共享 `FlutterEngine` 上时，`disposeFlutterEngine()`
 * 会提前返回并保留 `FlutterEngine` 与静态 `audioHandlerInterface`；随后重建的 `AudioService`
 * 复用该引擎，`AudioServicePlugin.onAttachedToEngine()` 与 `configure` 均不再调用
 * `AudioService.init(audioHandlerInterface)`。
 * 结果：Dart → Native（`setState`/`setMetadata`）仍正常更新流体云、控制中心与锁屏卡片，
 * 但 Native → Dart 的全部播控回调（`onPlay`/`onPause`/`onSkipToNext`/`onSkipToPrevious`/
 * `onSeekTo`/`onCustomAction`/`onMediaButtonEvent`）全部因 `listener == null` 被静默丢弃。
 *
 * 常见触发路径（已在 ColorOS 17 真机实测复现）：
 * 1. 首次起播前、调用 `stop()` 后、或系统后台管控（如 ColorOS 后台暂停超时降级）
 *    清除前台服务状态后，`AudioService` 退回仅绑定状态；此时 Activity 关闭并重开即可触发
 *    `AudioService.onDestroy()` 且 `FlutterEngine` 存活；
 * 2. 外部 `MediaBrowserService` 客户端延迟解绑，导致 `onDestroy()` 落在新 Activity 附着之后。
 *
 * 修复策略：
 * 1. 使用 [SelfHealingServiceListener] 包装当前存活引擎对应的 `audioHandlerInterface` 并通过
 *    公开接口 `AudioService.init(...)` 注入：当 `AudioService.onDestroy()` 返回并清空静态
 *    `listener` 后，在主线程下一轮消息中检测共享 `FlutterEngine` 与 `audioHandlerInterface`
 *    是否仍存活；若仍存活则立刻重新绑定 `AudioService.listener`，并在新 `AudioService`
 *    就绪后通知 Flutter 侧补推当前媒体状态；若引擎已真正销毁则保持 `null`，不泄漏任何对象。
 * 2. 在引擎附着、Activity 附着/恢复及播放状态跃迁时自检，兜底覆盖包装前已发生的启动竞态。
 */
internal object AudioServiceListenerGuard {
    private const val TAG = "AudioServiceGuard"
    private const val RESYNC_RETRY_DELAY_MS = 180L
    private const val MAX_RESYNC_ATTEMPTS = 4

    private val mainHandler = Handler(Looper.getMainLooper())

    @Volatile
    private var onServiceRecovered: (() -> Unit)? = null

    @Volatile
    private var pendingResync = false

    private var resyncAttempts = 0

    // proguard-rules.pro 已完整保留 com.ryanheise.audioservice.** 的全部字段与方法名。
    private val serviceListenerField: Field? by lazy {
        runCatching {
            AudioService::class.java.getDeclaredField("listener").apply { isAccessible = true }
        }.onFailure {
            Log.w(TAG, "Unable to access AudioService.listener field: ${it.message}")
        }.getOrNull()
    }

    private val serviceInstanceField: Field? by lazy {
        runCatching {
            AudioService::class.java.getDeclaredField("instance").apply { isAccessible = true }
        }.onFailure {
            Log.w(TAG, "Unable to access AudioService.instance field: ${it.message}")
        }.getOrNull()
    }

    private val pluginHandlerField: Field? by lazy {
        runCatching {
            AudioServicePlugin::class.java.getDeclaredField("audioHandlerInterface").apply {
                isAccessible = true
            }
        }.onFailure {
            Log.w(TAG, "Unable to access AudioServicePlugin.audioHandlerInterface field: ${it.message}")
        }.getOrNull()
    }

    private val resyncRunnable = object : Runnable {
        override fun run() {
            if (!pendingResync) return
            if (!isSharedEngineAlive()) {
                pendingResync = false
                resyncAttempts = 0
                return
            }
            if (readServiceInstance() != null) {
                pendingResync = false
                resyncAttempts = 0
                onServiceRecovered?.invoke()
                return
            }
            if (resyncAttempts < MAX_RESYNC_ATTEMPTS) {
                resyncAttempts++
                mainHandler.postDelayed(this, RESYNC_RETRY_DELAY_MS)
            } else {
                // 保留 pendingResync=true，待后续 Activity 恢复或播放状态跃迁且服务实例
                // 重建后单次补推，不再常驻轮询。
                resyncAttempts = 0
            }
        }
    }

    fun setRecoveryCallback(callback: (() -> Unit)?) {
        onServiceRecovered = callback
    }

    fun onEngineDetached() {
        PlaybackShadeNotification.detach()
        onServiceRecovered = null
        pendingResync = false
        resyncAttempts = 0
        mainHandler.removeCallbacks(resyncRunnable)
    }

    /**
     * 确保当前存活的共享 `FlutterEngine` 对应的 `audioHandlerInterface` 已挂载到
     * `AudioService.listener` 并包裹在自愈代理中。
     *
     * @return 若本次实际修复了丢失的 `null` 或陈旧 listener，返回 `true`。
     */
    fun ensureListenerBound(reason: String): Boolean {
        if (Looper.myLooper() != Looper.getMainLooper()) {
            mainHandler.post { ensureListenerBoundOnMain(reason) }
            return false
        }
        return ensureListenerBoundOnMain(reason)
    }

    private fun ensureListenerBoundOnMain(reason: String): Boolean {
        if (!isSharedEngineAlive()) {
            return false
        }
        val handler = readAudioHandlerInterface() ?: return false
        readServiceInstance()?.let {
            PlaybackShadeNotification.bind(it, refresh = reason == "activity_resumed")
        }
        val current = readServiceListener()

        if (current is SelfHealingServiceListener && current.delegate === handler) {
            flushPendingResyncIfReady()
            return false
        }

        val wasMissing = current == null
        val wrapper = SelfHealingServiceListener(handler)
        AudioService.init(wrapper)
        if (wasMissing) {
            Log.w(TAG, "Repaired null AudioService.listener (reason=$reason)")
            scheduleMetadataResync()
            return true
        }
        if (current !== handler) {
            Log.w(TAG, "Replaced stale AudioService.listener (reason=$reason)")
            scheduleMetadataResync()
            return true
        }
        Log.d(TAG, "Installed self-healing AudioService.listener wrapper (reason=$reason)")
        flushPendingResyncIfReady()
        return false
    }

    private fun scheduleMetadataResync() {
        pendingResync = true
        resyncAttempts = 0
        mainHandler.removeCallbacks(resyncRunnable)
        mainHandler.post(resyncRunnable)
    }

    private fun flushPendingResyncIfReady() {
        if (!pendingResync) return
        if (readServiceInstance() != null) {
            pendingResync = false
            resyncAttempts = 0
            mainHandler.removeCallbacks(resyncRunnable)
            onServiceRecovered?.invoke()
        }
    }

    private fun isSharedEngineAlive(): Boolean {
        val engineId = runCatching { AudioServicePlugin.getFlutterEngineId() }.getOrNull()
            ?: return false
        return FlutterEngineCache.getInstance().get(engineId) != null
    }

    private fun readServiceListener(): AudioService.ServiceListener? =
        runCatching { serviceListenerField?.get(null) as? AudioService.ServiceListener }.getOrNull()

    private fun readServiceInstance(): AudioService? =
        runCatching { serviceInstanceField?.get(null) as? AudioService }.getOrNull()

    private fun readAudioHandlerInterface(): AudioService.ServiceListener? =
        runCatching { pluginHandlerField?.get(null) as? AudioService.ServiceListener }.getOrNull()

    private class SelfHealingServiceListener(
        val delegate: AudioService.ServiceListener,
    ) : AudioService.ServiceListener by delegate {
        override fun onDestroy() {
            PlaybackShadeNotification.detach()
            delegate.onDestroy()
            // AudioService.onDestroy() 紧接着会在返回后执行 `listener = null;`。
            // 推迟到主线程下一条消息检查：若共享 FlutterEngine 仍存活，立即恢复 listener
            // 并在新 AudioService 就绪后补推媒体状态；若引擎已销毁则直接跳过。
            mainHandler.post {
                ensureListenerBoundOnMain("post_service_destroy")
            }
        }
    }
}
