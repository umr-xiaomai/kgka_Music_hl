package com.hoilai.mm.music

import android.Manifest
import android.app.Activity
import android.content.BroadcastReceiver
import android.content.ContentResolver
import android.content.ContentUris
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.content.pm.PackageManager
import android.database.Cursor
import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.media.AudioManager
import android.media.audiofx.BassBoost
import android.media.audiofx.DynamicsProcessing
import android.media.audiofx.Equalizer
import android.net.Uri
import android.os.Build
import android.os.Bundle
import android.os.Environment
import android.os.Handler
import android.os.Looper
import android.provider.DocumentsContract
import android.provider.MediaStore
import android.provider.Settings
import android.util.Log
import android.util.Size
import android.view.WindowManager
import androidx.core.app.ActivityCompat
import androidx.core.content.ContextCompat
import com.hchen.superlyricapi.SuperLyricData
import com.hchen.superlyricapi.SuperLyricHelper
import com.hchen.superlyricapi.SuperLyricLine
import com.hchen.superlyricapi.SuperLyricWord
import com.hoilai.mm.music.widget.BaseMusicWidgetProvider
import com.hoilai.mm.music.widget.WidgetStateStore
import io.flutter.embedding.engine.plugins.FlutterPlugin
import io.flutter.embedding.engine.plugins.activity.ActivityAware
import io.flutter.embedding.engine.plugins.activity.ActivityPluginBinding
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodChannel
import io.flutter.plugin.common.PluginRegistry
import io.flutter.plugin.common.StandardMethodCodec
import java.io.ByteArrayOutputStream
import java.io.File
import java.io.FileInputStream
import java.nio.ByteBuffer
import java.security.MessageDigest
import java.util.Collections
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.CountDownLatch
import java.util.concurrent.Executors
import java.util.concurrent.RejectedExecutionException
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicLong
import java.util.concurrent.atomic.AtomicReference
import kotlin.math.max

/**
 * 绑定到 [io.flutter.embedding.engine.FlutterEngine] 生命周期的原生通道插件。
 *
 * `AudioServiceActivity` 会复用同一个缓存的 `FlutterEngine`，关闭或重建
 * `MainActivity` 时后台音频播放仍继续运行。因此所有后台能力（音效、桌面歌词、
 * 超级歌词、车载蓝牙广播、桌面小部件、本地音乐查询与摘要计算）必须随引擎生命周期
 * 存活并仅使用 `applicationContext`，避免 `MainActivity.onDestroy()` 注销通道
 * 或在重建竞争中覆盖新 Activity 的处理器；仅 `screen`、`deep_link` 与权限申请
 * 等窗口级交互通过 [ActivityAware] 动态挂载到当前 Activity。
 */
internal class KaMusicEnginePlugin :
    FlutterPlugin,
    ActivityAware,
    PluginRegistry.RequestPermissionsResultListener,
    PluginRegistry.NewIntentListener {

    private lateinit var appContext: Context
    private val mainHandler = Handler(Looper.getMainLooper())

    @Volatile
    private var isDetached = false

    private var activityBinding: ActivityPluginBinding? = null
    private var currentActivity: Activity? = null
    private var keepScreenOn = false

    private var lyricsStateReceiverRegistered = false
    private var downloadDigestChannel: MethodChannel? = null
    private var desktopLyricsChannel: MethodChannel? = null
    private var superLyricChannel: MethodChannel? = null
    private var screenChannel: MethodChannel? = null
    private var deviceChannel: MethodChannel? = null
    private var audioEffectsChannel: MethodChannel? = null
    private var localMusicChannel: MethodChannel? = null
    private var bluetoothLyricsChannel: MethodChannel? = null
    private var deepLinkChannel: MethodChannel? = null
    private var widgetChannel: MethodChannel? = null
    private var mediaSessionChannel: MethodChannel? = null
    private var songRecognitionChannel: MethodChannel? = null
    private var songRecognitionStreamChannel: EventChannel? = null
    private var songRecognitionRecorder: SongRecognitionRecorder? = null

    @Volatile
    private var songRecognitionEventSink: EventChannel.EventSink? = null

    @Volatile
    private var songRecognitionSessionId: String? = null

    private val songRecognitionPermissionLock = Any()
    private val pendingSongRecognitionPermissionResults = mutableListOf<MethodChannel.Result>()

    @Volatile
    private var songRecognitionPermissionRequestInFlight = false

    @Volatile
    private var songRecognitionPermissionRequested = false

    @Volatile
    private var superLyricRegistered = false
    private val superLyricLock = Any()
    private val audioEffectsLock = Any()
    private var bassBoost: BassBoost? = null
    private var bassBoostSessionId: Int? = null
    private var lastBassEnabled: Boolean? = null
    private var lastBassStrength: Int? = null
    private var equalizer: Equalizer? = null
    private var equalizerSessionId: Int? = null
    private var lastEqEnabled: Boolean? = null
    private var lastEqLevels: List<Int>? = null
    private var dynamicsProcessing: DynamicsProcessing? = null
    private var dynamicsProcessingSessionId: Int? = null
    private var lastNormEnabled: Boolean? = null

    private var pendingPermissionResult: MethodChannel.Result? = null
    private var initialDeepLink: String? = null
    private var initialLinkConsumed = false

    private val localMusicExecutor = Executors.newSingleThreadExecutor()
    private val albumArtExecutor = Executors.newFixedThreadPool(3)
    // 将后台下载落盘摘要（无超时）与点歌播放校验（带空闲超时）隔离到独立并发线程池：
    // 避免共用串行 BackgroundTaskQueue 时大文件下载摘要阻塞 400ms 点歌校验。
    private val digestBackgroundExecutor = Executors.newFixedThreadPool(2)
    private val digestInteractiveExecutor = Executors.newCachedThreadPool()
    private val digestTimeoutExecutor = Executors.newCachedThreadPool()
    private val missingAlbumArtIds: MutableSet<Long> =
        Collections.newSetFromMap(ConcurrentHashMap<Long, Boolean>())

    companion object {
        private const val REQUEST_READ_AUDIO = 1001
        private const val REQUEST_SONG_RECOGNITION_AUDIO = 1002
        private const val TAG_SUPER_LYRIC = "SuperLyricPublisher"
        private const val TAG_BLUETOOTH_LYRICS = "BluetoothLyrics"
    }

    private val lyricsStateReceiver = object : BroadcastReceiver() {
        override fun onReceive(context: Context, intent: Intent) {
            if (isDetached) return
            when (intent.action) {
                LyricsOverlayService.ACTION_VISIBILITY_CHANGED -> {
                    desktopLyricsChannel?.invokeMethod(
                        "onVisibilityChanged",
                        mapOf(
                            "visible" to intent.getBooleanExtra(
                                LyricsOverlayService.EXTRA_VISIBLE,
                                false
                            ),
                            "userClosed" to intent.getBooleanExtra(
                                LyricsOverlayService.EXTRA_USER_CLOSED,
                                false
                            )
                        )
                    )
                }
                LyricsOverlayService.ACTION_SETTINGS_CHANGED -> {
                    desktopLyricsChannel?.invokeMethod(
                        "onSettingsChanged",
                        mapOf(
                            "locked" to intent.getBooleanExtra(
                                LyricsOverlayService.EXTRA_LOCKED,
                                false
                            ),
                            "passthrough" to intent.getBooleanExtra(
                                LyricsOverlayService.EXTRA_PASSTHROUGH,
                                false
                            )
                        )
                    )
                }
            }
        }
    }

    override fun onAttachedToEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        appContext = binding.applicationContext
        isDetached = false
        val messenger = binding.binaryMessenger

        songRecognitionRecorder = SongRecognitionRecorder(
            onChunk = { sessionId, pcm, rms ->
                mainHandler.post {
                    if (!isDetached &&
                        (sessionId == null || songRecognitionSessionId == sessionId)
                    ) {
                        val event = mutableMapOf<String, Any>(
                            "type" to "chunk",
                            "pcm" to pcm,
                            "rms" to rms
                        )
                        if (sessionId != null) event["sessionId"] = sessionId
                        songRecognitionEventSink?.success(
                            event
                        )
                    }
                }
            },
            onReadError = { sessionId, message ->
                mainHandler.post {
                    if (!isDetached &&
                        (sessionId == null || songRecognitionSessionId == sessionId)
                    ) {
                        val event = mutableMapOf<String, Any>(
                            "type" to "error",
                            "code" to "READ_FAILED",
                            "message" to message
                        )
                        if (sessionId != null) event["sessionId"] = sessionId
                        songRecognitionEventSink?.success(
                            event
                        )
                    }
                }
            }
        )

        songRecognitionChannel = MethodChannel(
            messenger,
            "com.hoilai.mm.music/song_recognition"
        ).apply {
            setMethodCallHandler { call, result ->
                when (call.method) {
                    "isSupported" -> result.success(true)
                    "checkPermission" -> result.success(songRecognitionPermissionStatus())
                    "requestPermission" -> requestSongRecognitionPermission(result)
                    "start" -> {
                        if (!hasSongRecognitionPermission()) {
                            result.error(
                                "PERMISSION_DENIED",
                                "RECORD_AUDIO permission not granted",
                                null
                            )
                            return@setMethodCallHandler
                        }
                        val recorder = songRecognitionRecorder
                        if (recorder == null) {
                            result.error("INIT_FAILED", "Recorder is unavailable", null)
                            return@setMethodCallHandler
                        }
                        val sampleRate =
                            call.argument<Number>("sampleRate")?.toInt() ?: SongRecognitionRecorder.SAMPLE_RATE
                        val channels =
                            call.argument<Number>("channels")?.toInt() ?: SongRecognitionRecorder.CHANNELS
                        val sessionId = call.argument<String>("sessionId")
                        songRecognitionSessionId = sessionId
                        try {
                            recorder.start(sampleRate, channels, sessionId)
                            result.success(true)
                        } catch (error: SongRecognitionRecorder.StartFailure) {
                            if (songRecognitionSessionId == sessionId) {
                                songRecognitionSessionId = null
                            }
                            result.error(error.code, error.message, null)
                        } catch (error: SecurityException) {
                            if (songRecognitionSessionId == sessionId) {
                                songRecognitionSessionId = null
                            }
                            result.error("PERMISSION_DENIED", error.message, null)
                        } catch (error: Throwable) {
                            if (songRecognitionSessionId == sessionId) {
                                songRecognitionSessionId = null
                            }
                            result.error("INIT_FAILED", error.message, null)
                        }
                    }
                    "stop" -> {
                        val sessionId = call.argument<String>("sessionId")
                        songRecognitionRecorder?.stop(sessionId)
                        if (sessionId == null || songRecognitionSessionId == sessionId) {
                            songRecognitionSessionId = null
                        }
                        result.success(true)
                    }
                    else -> result.notImplemented()
                }
            }
        }

        songRecognitionStreamChannel = EventChannel(
            messenger,
            "com.hoilai.mm.music/song_recognition_stream"
        ).apply {
            setStreamHandler(object : EventChannel.StreamHandler {
                override fun onListen(arguments: Any?, events: EventChannel.EventSink?) {
                    songRecognitionEventSink = events
                }

                override fun onCancel(arguments: Any?) {
                    songRecognitionEventSink = null
                    val sessionId = (arguments as? Map<*, *>)?.get("sessionId") as? String
                    songRecognitionRecorder?.stop(sessionId)
                    if (sessionId == null || songRecognitionSessionId == sessionId) {
                        songRecognitionSessionId = null
                    }
                }
            })
        }

        // 摘要计算按是否带 idleTimeout 分流到独立并发线程池：主线程仅做参数校验并立即派发，
        // 避免串行队列下后台下载摘要阻塞点歌 400ms 校验且空闲超时覆盖不到排队时间。
        downloadDigestChannel = MethodChannel(
            messenger,
            "kgka_music_hl/download_digest"
        ).apply {
            setMethodCallHandler { call, result ->
                if (call.method != "sha256") {
                    result.notImplemented()
                    return@setMethodCallHandler
                }
                val path: String?
                val idleTimeoutMs: Long?
                when (val raw = call.arguments) {
                    is String -> {
                        path = raw
                        idleTimeoutMs = null
                    }
                    is Map<*, *> -> {
                        path = raw["path"] as? String
                        idleTimeoutMs = (raw["idleTimeoutMs"] as? Number)?.toLong()
                    }
                    else -> {
                        path = null
                        idleTimeoutMs = null
                    }
                }
                if (path.isNullOrBlank()) {
                    result.error("invalid_path", "Missing audio path", null)
                    return@setMethodCallHandler
                }
                val executor = if (idleTimeoutMs != null && idleTimeoutMs > 0L) {
                    digestInteractiveExecutor
                } else {
                    digestBackgroundExecutor
                }
                if (isDetached || executor.isShutdown) {
                    result.error("digest_failed", "EngineDetached", null)
                    return@setMethodCallHandler
                }
                try {
                    executor.execute {
                        val outcome = runCatching { computeFileSha256(path, idleTimeoutMs) }
                        mainHandler.post {
                            if (isDetached) return@post
                            outcome.onSuccess { digest ->
                                result.success(digest)
                            }.onFailure { error ->
                                when (error) {
                                    is DigestIdleTimeoutException -> {
                                        result.error("digest_timeout", error.message, null)
                                    }
                                    else -> {
                                        result.error("digest_failed", error.javaClass.simpleName, null)
                                    }
                                }
                            }
                        }
                    }
                } catch (_: RejectedExecutionException) {
                    result.error("digest_failed", "EngineDetached", null)
                }
            }
        }

        deepLinkChannel = MethodChannel(
            messenger,
            "kgka_music_hl/deep_link"
        ).apply {
            setMethodCallHandler { call, result ->
                when (call.method) {
                    "getInitialLink" -> {
                        initialLinkConsumed = true
                        result.success(initialDeepLink)
                        initialDeepLink = null
                    }
                    else -> result.notImplemented()
                }
            }
        }

        // 桌面小部件状态同步：放后台队列执行磁盘读图与 Binder 推送，避免卡住 UI 线程。
        // 无小部件时跳过落盘与推送，并通过 onWidgetsChanged 双向感知添加/移除。
        widgetChannel = MethodChannel(
            messenger,
            "kgka_music_hl/widget",
            StandardMethodCodec.INSTANCE,
            messenger.makeBackgroundTaskQueue()
        ).apply {
            setMethodCallHandler { call, result ->
                when (call.method) {
                    "hasWidgets" -> {
                        val hasWidgets = !isDetached && BaseMusicWidgetProvider.hasAnyWidgets(appContext)
                        result.success(hasWidgets)
                    }
                    "update" -> {
                        val args = call.arguments as? Map<*, *>
                        if (args != null && !isDetached) {
                            if (!BaseMusicWidgetProvider.hasAnyWidgets(appContext)) {
                                result.success(false)
                                return@setMethodCallHandler
                            }
                            WidgetStateStore.save(appContext, args)
                            BaseMusicWidgetProvider.updateAll(appContext)
                            result.success(true)
                        } else {
                            result.success(false)
                        }
                    }
                    else -> result.notImplemented()
                }
            }
        }
        BaseMusicWidgetProvider.onWidgetsPresenceChanged = { hasWidgets ->
            if (!isDetached) {
                mainHandler.post {
                    if (!isDetached) {
                        widgetChannel?.invokeMethod("onWidgetsChanged", hasWidgets)
                    }
                }
            }
        }

        screenChannel = MethodChannel(messenger, "kgka_music_hl/screen").apply {
            setMethodCallHandler { call, result ->
                when (call.method) {
                    "setKeepScreenOn" -> {
                        val enabled = call.arguments as? Boolean ?: false
                        keepScreenOn = enabled
                        applyKeepScreenOn(currentActivity)
                        result.success(null)
                    }
                    else -> result.notImplemented()
                }
            }
        }

        // 设备信息：isAutomotive 判别车机，sdkInt 供存储权限按 Android API 分流，
        // getAudioOutputDeviceTypes 补齐 audio_session 未覆盖的 Android 12/13+ LE Audio 类型。
        deviceChannel = MethodChannel(messenger, "kgka_music_hl/device").apply {
            setMethodCallHandler { call, result ->
                when (call.method) {
                    "isAutomotive" -> result.success(isAutomotiveDevice())
                    "sdkInt" -> result.success(Build.VERSION.SDK_INT)
                    "getAudioOutputDeviceTypes" -> result.success(getAudioOutputDeviceTypes())
                    else -> result.notImplemented()
                }
            }
        }

        // 系统媒体会话自愈通道：修复 audio_service 在 AudioService.onDestroy 后保留引擎
        // 却永久清空静态 listener 的缺陷，并在服务重建后通知 Flutter 补推元数据与播控状态。
        mediaSessionChannel = MethodChannel(messenger, "kgka_music_hl/media_session").apply {
            setMethodCallHandler { call, result ->
                when (call.method) {
                    "ensureListenerBound" -> {
                        val repaired = if (!isDetached) {
                            AudioServiceListenerGuard.ensureListenerBound("dart_sync")
                        } else {
                            false
                        }
                        result.success(repaired)
                    }
                    else -> result.notImplemented()
                }
            }
        }
        AudioServiceListenerGuard.setRecoveryCallback {
            mainHandler.post {
                if (!isDetached) {
                    mediaSessionChannel?.invokeMethod("onServiceRecovered", null)
                }
            }
        }
        AudioServiceListenerGuard.ensureListenerBound("engine_attached")

        // 音效参数设置涉及多次 AudioFlinger Binder IPC，放后台队列避免切歌/拖滑块掉帧。
        audioEffectsChannel = MethodChannel(
            messenger,
            "kgka_music_hl/audio_effects",
            StandardMethodCodec.INSTANCE,
            messenger.makeBackgroundTaskQueue()
        ).apply {
            setMethodCallHandler { call, result ->
                when (call.method) {
                    "getEqualizerConfig" -> {
                        val audioSessionId = call.argument<Int>("audioSessionId")
                        runCatching {
                            synchronized(audioEffectsLock) {
                                if (isDetached) return@synchronized null
                                equalizerConfig(audioSessionId)
                            }
                        }.onSuccess { config ->
                            result.success(config)
                        }.onFailure { error ->
                            result.error("equalizer_config_failed", error.message, null)
                        }
                    }
                    "configureEqualizer" -> {
                        val audioSessionId = call.argument<Int>("audioSessionId")
                        val enabled = call.argument<Boolean>("enabled") ?: false
                        val levels = call.argument<List<Int>>("levels") ?: emptyList()

                        runCatching {
                            synchronized(audioEffectsLock) {
                                if (isDetached) return@synchronized false
                                configureEqualizer(audioSessionId, enabled, levels)
                            }
                        }.onSuccess { supported ->
                            result.success(supported)
                        }.onFailure { error ->
                            synchronized(audioEffectsLock) { releaseEqualizer() }
                            result.error("equalizer_failed", error.message, null)
                        }
                    }
                    "configureBassBoost" -> {
                        val audioSessionId = call.argument<Int>("audioSessionId")
                        val enabled = call.argument<Boolean>("enabled") ?: false
                        val strength = call.argument<Int>("strength") ?: 0

                        runCatching {
                            synchronized(audioEffectsLock) {
                                if (isDetached) return@synchronized false
                                configureBassBoost(audioSessionId, enabled, strength)
                            }
                        }.onSuccess { supported ->
                            result.success(supported)
                        }.onFailure { error ->
                            synchronized(audioEffectsLock) { releaseBassBoost() }
                            result.error("bass_boost_failed", error.message, null)
                        }
                    }
                    "configureVolumeNormalization" -> {
                        val audioSessionId = call.argument<Int>("audioSessionId")
                        val enabled = call.argument<Boolean>("enabled") ?: false

                        runCatching {
                            synchronized(audioEffectsLock) {
                                if (isDetached) return@synchronized false
                                configureVolumeNormalization(audioSessionId, enabled)
                            }
                        }.onSuccess { supported ->
                            result.success(supported)
                        }.onFailure { error ->
                            synchronized(audioEffectsLock) { releaseDynamicsProcessing() }
                            result.error("volume_normalization_failed", error.message, null)
                        }
                    }
                    else -> result.notImplemented()
                }
            }
        }

        localMusicChannel = MethodChannel(messenger, "kgka_music_hl/local_music").apply {
            setMethodCallHandler { call, result ->
                when (call.method) {
                    "openFolder" -> result.success(openFolder(call.argument<String>("path")))
                    "hasPermission" -> {
                        result.success(hasReadAudioPermission())
                    }
                    "requestPermission" -> {
                        if (hasReadAudioPermission()) {
                            result.success(true)
                        } else {
                            val activity = currentActivity
                            if (activity == null) {
                                result.success(false)
                            } else {
                                pendingPermissionResult?.success(false)
                                pendingPermissionResult = result
                                requestAudioPermission(activity)
                            }
                        }
                    }
                    "getLocalSongs" -> {
                        if (!hasReadAudioPermission()) {
                            result.error("no_permission", "READ_MEDIA_AUDIO permission not granted", null)
                            return@setMethodCallHandler
                        }
                        if (isDetached || localMusicExecutor.isShutdown) {
                            result.success(emptyList<Map<String, Any?>>())
                            return@setMethodCallHandler
                        }
                        missingAlbumArtIds.clear()
                        try {
                            localMusicExecutor.execute {
                                val outcome = runCatching { queryLocalSongs() }
                                mainHandler.post {
                                    if (isDetached) return@post
                                    outcome.onSuccess { songs ->
                                        result.success(songs)
                                    }.onFailure { error ->
                                        result.error("query_failed", error.message, null)
                                    }
                                }
                            }
                        } catch (_: RejectedExecutionException) {
                            result.success(emptyList<Map<String, Any?>>())
                        }
                    }
                    "getAlbumArt" -> {
                        val albumId = call.argument<Number>("albumId")?.toLong()
                        val sizePx = (call.argument<Number>("sizePx")?.toInt() ?: 512)
                            .coerceIn(64, 1024)
                        if (albumId == null || albumId <= 0 || missingAlbumArtIds.contains(albumId)) {
                            result.success(null)
                            return@setMethodCallHandler
                        }
                        if (isDetached || albumArtExecutor.isShutdown) {
                            result.success(null)
                            return@setMethodCallHandler
                        }
                        try {
                            albumArtExecutor.execute {
                                val outcome = runCatching { getAlbumArtBytes(albumId, sizePx) }
                                outcome.onSuccess { bytes ->
                                    if (bytes == null) {
                                        if (missingAlbumArtIds.size >= 512) {
                                            missingAlbumArtIds.clear()
                                        }
                                        missingAlbumArtIds.add(albumId)
                                    }
                                }
                                mainHandler.post {
                                    if (isDetached) return@post
                                    outcome.onSuccess { bytes ->
                                        result.success(bytes)
                                    }.onFailure { error ->
                                        result.error("album_art_failed", error.message, null)
                                    }
                                }
                            }
                        } catch (_: RejectedExecutionException) {
                            result.success(null)
                        }
                    }
                    else -> result.notImplemented()
                }
            }
        }

        desktopLyricsChannel = MethodChannel(
            messenger,
            "kgka_music_hl/desktop_lyrics"
        )
        registerLyricsStateReceiver()
        desktopLyricsChannel?.setMethodCallHandler { call, result ->
            when (call.method) {
                "checkPermission" -> {
                    result.success(Settings.canDrawOverlays(appContext))
                }
                "requestPermission" -> {
                    val intent = Intent(
                        Settings.ACTION_MANAGE_OVERLAY_PERMISSION,
                        Uri.parse("package:${appContext.packageName}")
                    ).apply {
                        addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                    }
                    runCatching {
                        (currentActivity ?: appContext).startActivity(intent)
                    }
                    result.success(null)
                }
                "show" -> {
                    if (!Settings.canDrawOverlays(appContext)) {
                        result.error("no_permission", "No overlay permission", null)
                        return@setMethodCallHandler
                    }
                    val title = call.argument<String>("title") ?: ""
                    val artist = call.argument<String>("artist") ?: ""
                    val intent = Intent(appContext, LyricsOverlayService::class.java).apply {
                        action = LyricsOverlayService.ACTION_SHOW
                        putExtra(LyricsOverlayService.EXTRA_TITLE, title)
                        putExtra(LyricsOverlayService.EXTRA_ARTIST, artist)
                        putExtra(LyricsOverlayService.EXTRA_CURRENT_LYRIC, call.argument<String>("current") ?: "")
                        putExtra(LyricsOverlayService.EXTRA_NEXT_LYRIC, call.argument<String>("next") ?: "")
                        putExtra(LyricsOverlayService.EXTRA_IS_PLAYING, call.argument<Boolean>("isPlaying") ?: false)
                    }
                    try {
                        ContextCompat.startForegroundService(appContext, intent)
                        result.success(null)
                    } catch (error: IllegalStateException) {
                        Log.w("LyricsOverlay", "show startForegroundService blocked: ${error.message}")
                        result.error("service_start_blocked", error.message, null)
                    } catch (error: SecurityException) {
                        Log.w("LyricsOverlay", "show startForegroundService denied: ${error.message}")
                        result.error("service_start_denied", error.message, null)
                    }
                }
                "hide" -> {
                    if (LyricsOverlayService.isServiceRunning) {
                        val intent = Intent(appContext, LyricsOverlayService::class.java).apply {
                            action = LyricsOverlayService.ACTION_HIDE
                        }
                        if (!dispatchToRunningOverlay(intent)) {
                            appContext.stopService(Intent(appContext, LyricsOverlayService::class.java))
                        }
                    }
                    result.success(null)
                }
                "updateLyrics" -> {
                    if (LyricsOverlayService.isServiceRunning) {
                        val current = call.argument<String>("current") ?: ""
                        val next = call.argument<String>("next") ?: ""
                        val intent = Intent(appContext, LyricsOverlayService::class.java).apply {
                            action = LyricsOverlayService.ACTION_UPDATE_LYRICS
                            putExtra(LyricsOverlayService.EXTRA_CURRENT_LYRIC, current)
                            putExtra(LyricsOverlayService.EXTRA_NEXT_LYRIC, next)
                        }
                        dispatchToRunningOverlay(intent)
                    }
                    result.success(null)
                }
                "updatePlayState" -> {
                    if (LyricsOverlayService.isServiceRunning) {
                        val isPlaying = call.argument<Boolean>("isPlaying") ?: false
                        val intent = Intent(appContext, LyricsOverlayService::class.java).apply {
                            action = LyricsOverlayService.ACTION_UPDATE_PLAY_STATE
                            putExtra(LyricsOverlayService.EXTRA_IS_PLAYING, isPlaying)
                        }
                        dispatchToRunningOverlay(intent)
                    }
                    result.success(null)
                }
                "isVisible" -> {
                    result.success(LyricsOverlayService.isOverlayShowing)
                }
                "updateKaraokeProgress" -> {
                    if (LyricsOverlayService.isServiceRunning) {
                        val progress = call.argument<Double>("progress")?.toFloat() ?: 0f
                        val lineDurationMs = call.argument<Int>("lineDurationMs") ?: 0
                        val isPlaying = call.argument<Boolean>("isPlaying") ?: false
                        val intent = Intent(appContext, LyricsOverlayService::class.java).apply {
                            action = LyricsOverlayService.ACTION_UPDATE_KARAOKE
                            putExtra(LyricsOverlayService.EXTRA_PROGRESS, progress)
                            putExtra(LyricsOverlayService.EXTRA_LINE_DURATION_MS, lineDurationMs)
                            putExtra(LyricsOverlayService.EXTRA_IS_PLAYING, isPlaying)
                        }
                        dispatchToRunningOverlay(intent)
                    }
                    result.success(null)
                }
                "updateSettings" -> {
                    val opacity = call.argument<Double>("opacity")?.toFloat() ?: 0.8f
                    val locked = call.argument<Boolean>("locked") ?: false
                    val passthrough = call.argument<Boolean>("passthrough") ?: false
                    // 颜色值小于 2^31 时经 MethodChannel 到达为 Integer，需经 Number 转换
                    val textColorLong =
                        (call.argument<Number>("textColor"))?.toLong() ?: 0xFFFFFFFFL
                    val backgroundColorLong =
                        (call.argument<Number>("backgroundColor"))?.toLong() ?: 0xFF1A1A2EL
                    val fontSize = call.argument<Double>("fontSize")?.toFloat() ?: 16f
                    LyricsOverlayService.saveSettingsToPrefs(
                        context = appContext,
                        opacity = opacity,
                        locked = locked,
                        passthrough = passthrough,
                        textColor = textColorLong.toInt(),
                        backgroundColor = backgroundColorLong.toInt(),
                        fontSizeSp = fontSize,
                    )
                    if (LyricsOverlayService.isServiceRunning) {
                        val intent = Intent(appContext, LyricsOverlayService::class.java).apply {
                            action = LyricsOverlayService.ACTION_UPDATE_SETTINGS
                            putExtra(LyricsOverlayService.EXTRA_OPACITY, opacity)
                            putExtra(LyricsOverlayService.EXTRA_LOCKED, locked)
                            putExtra(LyricsOverlayService.EXTRA_PASSTHROUGH, passthrough)
                            putExtra(LyricsOverlayService.EXTRA_TEXT_COLOR, textColorLong.toInt())
                            putExtra(LyricsOverlayService.EXTRA_BACKGROUND_COLOR, backgroundColorLong.toInt())
                            putExtra(LyricsOverlayService.EXTRA_FONT_SIZE, fontSize)
                        }
                        dispatchToRunningOverlay(intent)
                    }
                    result.success(null)
                }
                "setAppForeground" -> {
                    val isForeground = call.argument<Boolean>("isForeground") ?: false
                    if (LyricsOverlayService.isServiceRunning) {
                        val intent = Intent(appContext, LyricsOverlayService::class.java).apply {
                            action = LyricsOverlayService.ACTION_SET_APP_FOREGROUND
                            putExtra(LyricsOverlayService.EXTRA_IS_FOREGROUND, isForeground)
                        }
                        if (!dispatchToRunningOverlay(intent) && isForeground) {
                            appContext.stopService(Intent(appContext, LyricsOverlayService::class.java))
                        }
                    }
                    result.success(null)
                }
                else -> result.notImplemented()
            }
        }

        // SuperLyricApi 歌词发布到系统服务（Binder IPC 放后台队列，避免阻塞 UI 线程）
        superLyricChannel = MethodChannel(
            messenger,
            "kgka_music_hl/super_lyric",
            StandardMethodCodec.INSTANCE,
            messenger.makeBackgroundTaskQueue()
        )
        superLyricChannel?.setMethodCallHandler { call, result ->
            synchronized(superLyricLock) {
                if (isDetached) {
                    when (call.method) {
                        "unregisterPublisher" -> result.success(null)
                        "debugState" -> result.success(
                            mapOf(
                                "serviceAvailable" to false,
                                "localRegisteredFlag" to false,
                                "publisherRegistered" to false,
                            )
                        )
                        else -> result.success(false)
                    }
                    return@setMethodCallHandler
                }
                when (call.method) {
                    "isAvailable" -> {
                        runCatching {
                            SuperLyricHelper.isAvailable()
                        }.onSuccess { available ->
                            result.success(available)
                        }.onFailure { error ->
                            Log.w(TAG_SUPER_LYRIC, "isAvailable failed: ${error.message}")
                            result.success(false)
                        }
                    }
                    "registerPublisher" -> {
                        runCatching {
                            val registered = ensureSuperLyricRegistered()
                            Log.d(TAG_SUPER_LYRIC, "registerPublisher: registered=$registered")
                            result.success(registered)
                        }.onFailure { error ->
                            superLyricRegistered = false
                            Log.w(TAG_SUPER_LYRIC, "registerPublisher failed: ${error.message}")
                            result.success(false)
                        }
                    }
                    "unregisterPublisher" -> {
                        runCatching {
                            val registered = superLyricRegistered ||
                                runCatching { SuperLyricHelper.isPublisherRegistered() }.getOrDefault(false)
                            if (registered) {
                                SuperLyricHelper.unregisterPublisher()
                            }
                            superLyricRegistered = false
                            result.success(null)
                        }.onFailure {
                            superLyricRegistered = false
                            result.success(null)
                        }
                    }
                    "sendLyric" -> {
                        runCatching {
                            // 自愈：以系统服务的真实注册状态为准，未注册或服务重启后自动补注册。
                            ensureSuperLyricRegistered()
                            val title = call.argument<String>("title") ?: ""
                            val artist = call.argument<String>("artist") ?: ""
                            val album = call.argument<String>("album") ?: ""
                            val lyricText = call.argument<String>("lyricText") ?: ""
                            // ⚠️ Dart int 经 MethodChannel 传输后，能放进 32 位时是 Integer，
                            // 直接 cast Long 会抛 ClassCastException，必须经 Number.toLong() 转换
                            val lyricStartTime =
                                (call.argument<Number>("lyricStartTime"))?.toLong() ?: 0L
                            val lyricEndTime =
                                (call.argument<Number>("lyricEndTime"))?.toLong() ?: 0L
                            val secondaryText = call.argument<String>("secondaryText")
                            val translationText = call.argument<String>("translationText")
                            val words = call.argument<List<Map<String, Any>>>("words")

                            val lyricData = SuperLyricData()
                                .setTitle(title)
                                .setArtist(artist)
                                .setAlbum(album)

                            // 主歌词行（含逐字）
                            val lyricWords: Array<SuperLyricWord>? = words?.mapNotNull { w ->
                                val wordText = w["word"] as? String
                                val wordStart = (w["startTime"] as? Number)?.toLong()
                                val wordEnd = (w["endTime"] as? Number)?.toLong()
                                if (wordText != null && wordStart != null && wordEnd != null) {
                                    SuperLyricWord(wordText, wordStart, wordEnd)
                                } else null
                            }?.takeIf { it.isNotEmpty() }?.toTypedArray()

                            val mainLyric = if (lyricWords != null) {
                                SuperLyricLine(lyricText, lyricWords, lyricStartTime, lyricEndTime)
                            } else {
                                SuperLyricLine(lyricText, lyricStartTime, lyricEndTime)
                            }
                            lyricData.setLyric(mainLyric)

                            // 副歌词行（音译/罗马音）
                            if (!secondaryText.isNullOrBlank()) {
                                lyricData.setSecondary(
                                    SuperLyricLine(secondaryText, lyricStartTime, lyricEndTime)
                                )
                            }
                            // 翻译行
                            if (!translationText.isNullOrBlank()) {
                                lyricData.setTranslation(
                                    SuperLyricLine(translationText, lyricStartTime, lyricEndTime)
                                )
                            }
                            SuperLyricHelper.sendLyric(lyricData)
                            Log.d(
                                TAG_SUPER_LYRIC,
                                "sendLyric ok: \"$lyricText\" ($lyricStartTime-$lyricEndTime ms), " +
                                    "words=${lyricWords?.size ?: 0}, " +
                                    "secondary=${!secondaryText.isNullOrBlank()}, " +
                                    "translation=${!translationText.isNullOrBlank()}"
                            )
                            result.success(true)
                        }.onFailure { error ->
                            Log.w(TAG_SUPER_LYRIC, "sendLyric failed: ${error.message}")
                            result.error("send_lyric_failed", error.message, null)
                        }
                    }
                    "sendStop" -> {
                        runCatching {
                            ensureSuperLyricRegistered()
                            SuperLyricHelper.sendStop(SuperLyricData())
                            Log.d(TAG_SUPER_LYRIC, "sendStop ok")
                            result.success(true)
                        }.onFailure { error ->
                            Log.w(TAG_SUPER_LYRIC, "sendStop failed: ${error.message}")
                            result.error("send_stop_failed", error.message, null)
                        }
                    }
                    "debugState" -> {
                        result.success(
                            mapOf(
                                "serviceAvailable" to
                                    (runCatching { SuperLyricHelper.isAvailable() }.getOrNull() ?: false),
                                "localRegisteredFlag" to superLyricRegistered,
                                "publisherRegistered" to
                                    (runCatching { SuperLyricHelper.isPublisherRegistered() }
                                        .getOrNull() ?: false),
                            )
                        )
                    }
                    else -> result.notImplemented()
                }
            }
        }

        // 车载蓝牙歌词广播（5 路系统广播放后台队列执行，避免切句卡顿 UI 线程）
        bluetoothLyricsChannel = MethodChannel(
            messenger,
            "kgka_music_hl/bluetooth_lyrics",
            StandardMethodCodec.INSTANCE,
            messenger.makeBackgroundTaskQueue()
        ).apply {
            setMethodCallHandler { call, result ->
                if (isDetached) {
                    result.success(false)
                    return@setMethodCallHandler
                }
                when (call.method) {
                    "broadcastMetaChanged" -> {
                        runCatching {
                            val title = call.argument<String>("title") ?: ""
                            val artist = call.argument<String>("artist") ?: ""
                            val album = call.argument<String>("album") ?: ""
                            val lyric = call.argument<String>("lyric") ?: ""
                            val positionMs = (call.argument<Number>("positionMs") ?: 0).toLong()
                            val durationMs = (call.argument<Number>("durationMs") ?: 0).toLong()
                            val playing = call.argument<Boolean>("playing") ?: false
                            val track = (call.argument<Number>("track") ?: 0).toInt()
                            val listSize = (call.argument<Number>("listSize") ?: 0).toInt()

                            val extras = Bundle().apply {
                                putString("track", title)
                                putString("artist", artist)
                                putString("album", album)
                                putString("id", "")
                                putLong("position", positionMs)
                                putLong("duration", durationMs)
                                putBoolean("playing", playing)
                                putInt("ListSize", listSize)
                                putInt("trackPos", track)
                                putString("lyric", lyric)
                                // 网易云/部分车机额外字段
                                putString("currentLyric", lyric)
                                putString("DISPLAY_NAME", title)
                            }

                            // 标准 Android 音乐元数据变化广播
                            appContext.sendOrderedBroadcast(Intent("com.android.music.metachanged").apply {
                                putExtras(extras)
                                setPackage(null)
                            }, null)

                            // 注意：per-line 元数据广播只发 metachanged 系。
                            // 严禁在此发送 playbackcomplete / queuechanged /
                            // playstatechanged——这些是"播放完成/队列变化/状态切换"
                            // 语义信号，随歌词逐句误发会导致车机、仪表盘误判切歌
                            // 或清空状态；真实状态变化由 broadcastPlayStateChanged
                            // 专用通道发送。

                            // QQMusic / Netease 自定义广播（很多车机 App 监听）
                            appContext.sendBroadcast(Intent("com.netease.cloudmusic.metachanged").apply {
                                putExtras(Bundle(extras))
                                setPackage(null)
                            })
                            appContext.sendBroadcast(Intent("com.tencent.qqmusic.metachanged").apply {
                                putExtras(Bundle(extras))
                                setPackage(null)
                            })
                            // KuGou/KuWo 广播
                            appContext.sendBroadcast(Intent("com.kugou.android.metachanged").apply {
                                putExtras(Bundle(extras))
                                setPackage(null)
                            })
                            appContext.sendBroadcast(Intent("cn.kuwo.player.metachanged").apply {
                                putExtras(Bundle(extras))
                                setPackage(null)
                            })

                            Log.d(
                                TAG_BLUETOOTH_LYRICS,
                                "metaChanged ok: \"$title\"/\"$artist\", lyric=\"${lyric.take(24)}\", " +
                                    "pos=${positionMs}ms, playing=$playing, track=$track/$listSize, 5 actions sent"
                            )
                            result.success(true)
                        }.onFailure { error ->
                            Log.w(TAG_BLUETOOTH_LYRICS, "broadcastMetaChanged failed: ${error.message}")
                            result.success(false)
                        }
                    }
                    "broadcastPlayStateChanged" -> {
                        runCatching {
                            val title = call.argument<String>("title") ?: ""
                            val artist = call.argument<String>("artist") ?: ""
                            val album = call.argument<String>("album") ?: ""
                            val positionMs = (call.argument<Number>("positionMs") ?: 0).toLong()
                            val durationMs = (call.argument<Number>("durationMs") ?: 0).toLong()
                            val playing = call.argument<Boolean>("playing") ?: false

                            val extras = Bundle().apply {
                                putString("track", title)
                                putString("artist", artist)
                                putString("album", album)
                                putLong("position", positionMs)
                                putLong("duration", durationMs)
                                putBoolean("playing", playing)
                            }
                            appContext.sendBroadcast(Intent("com.android.music.playstatechanged").apply {
                                putExtras(extras)
                                setPackage(null)
                            })
                            appContext.sendBroadcast(Intent("com.netease.cloudmusic.playstatechanged").apply {
                                putExtras(Bundle(extras))
                                setPackage(null)
                            })
                            appContext.sendBroadcast(Intent("com.tencent.qqmusic.playstatechanged").apply {
                                putExtras(extras)
                                setPackage(null)
                            })
                            Log.d(
                                TAG_BLUETOOTH_LYRICS,
                                "playStateChanged ok: \"$title\", playing=$playing, pos=${positionMs}ms"
                            )
                            result.success(true)
                        }.onFailure { error ->
                            Log.w(TAG_BLUETOOTH_LYRICS, "broadcastPlayStateChanged failed: ${error.message}")
                            result.success(false)
                        }
                    }
                    else -> result.notImplemented()
                }
            }
        }
    }

    private fun openFolder(path: String?): Boolean {
        val activity = currentActivity ?: return false
        if (path.isNullOrBlank()) return false
        return runCatching {
            val root = Environment.getExternalStorageDirectory().toPath()
            val dir = File(path).toPath().normalize()
            if (!dir.startsWith(root)) return false
            val uri = DocumentsContract.buildDocumentUri(
                "com.android.externalstorage.documents",
                "primary:${root.relativize(dir)}",
            )
            val view = Intent(Intent.ACTION_VIEW).apply {
                setDataAndType(uri, DocumentsContract.Document.MIME_TYPE_DIR)
            }
            if (view.resolveActivity(activity.packageManager) == null) return false
            activity.startActivity(Intent.createChooser(view, "打开文件夹"))
            true
        }.getOrDefault(false)
    }

    override fun onDetachedFromEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        isDetached = true
        detachActivity(resolvePendingPermission = true)
        songRecognitionEventSink = null
        songRecognitionRecorder?.stop()
        songRecognitionSessionId = null
        songRecognitionRecorder = null
        songRecognitionStreamChannel?.setStreamHandler(null)
        songRecognitionStreamChannel = null
        songRecognitionChannel?.setMethodCallHandler(null)
        songRecognitionChannel = null

        downloadDigestChannel?.setMethodCallHandler(null)
        downloadDigestChannel = null
        deepLinkChannel?.setMethodCallHandler(null)
        deepLinkChannel = null
        BaseMusicWidgetProvider.onWidgetsPresenceChanged = null
        widgetChannel?.setMethodCallHandler(null)
        widgetChannel = null
        screenChannel?.setMethodCallHandler(null)
        screenChannel = null
        deviceChannel?.setMethodCallHandler(null)
        deviceChannel = null
        audioEffectsChannel?.setMethodCallHandler(null)
        audioEffectsChannel = null
        localMusicChannel?.setMethodCallHandler(null)
        localMusicChannel = null
        desktopLyricsChannel?.setMethodCallHandler(null)
        desktopLyricsChannel = null
        superLyricChannel?.setMethodCallHandler(null)
        superLyricChannel = null
        bluetoothLyricsChannel?.setMethodCallHandler(null)
        bluetoothLyricsChannel = null
        AudioServiceListenerGuard.onEngineDetached()
        mediaSessionChannel?.setMethodCallHandler(null)
        mediaSessionChannel = null

        localMusicExecutor.shutdownNow()
        albumArtExecutor.shutdownNow()
        digestBackgroundExecutor.shutdownNow()
        digestInteractiveExecutor.shutdownNow()
        digestTimeoutExecutor.shutdownNow()
        synchronized(audioEffectsLock) {
            releaseEqualizer()
            releaseBassBoost()
            releaseDynamicsProcessing()
        }
        synchronized(superLyricLock) {
            if (superLyricRegistered) {
                runCatching { SuperLyricHelper.unregisterPublisher() }
                superLyricRegistered = false
            }
        }
        if (lyricsStateReceiverRegistered) {
            runCatching { appContext.unregisterReceiver(lyricsStateReceiver) }
            lyricsStateReceiverRegistered = false
        }
    }

    override fun onAttachedToActivity(binding: ActivityPluginBinding) {
        attachActivity(binding, isConfigChange = false)
    }

    override fun onDetachedFromActivityForConfigChanges() {
        detachActivity(resolvePendingPermission = false)
    }

    override fun onReattachedToActivityForConfigChanges(binding: ActivityPluginBinding) {
        attachActivity(binding, isConfigChange = true)
    }

    override fun onDetachedFromActivity() {
        songRecognitionRecorder?.stop()
        songRecognitionSessionId = null
        detachActivity(resolvePendingPermission = true)
    }

    private fun attachActivity(binding: ActivityPluginBinding, isConfigChange: Boolean) {
        activityBinding?.removeRequestPermissionsResultListener(this)
        activityBinding?.removeOnNewIntentListener(this)
        activityBinding = binding
        currentActivity = binding.activity
        binding.addRequestPermissionsResultListener(this)
        binding.addOnNewIntentListener(this)
        applyKeepScreenOn(currentActivity)
        AudioServiceListenerGuard.ensureListenerBound(
            if (isConfigChange) "activity_reattached" else "activity_attached"
        )

        if (!isConfigChange) {
            val intent = binding.activity.intent
            val launchedFromHistory =
                intent != null && (intent.flags and Intent.FLAG_ACTIVITY_LAUNCHED_FROM_HISTORY) != 0
            val uri = if (launchedFromHistory) null else intent?.dataString
            if (uri != null && uri.startsWith("kgka://")) {
                if (!initialLinkConsumed) {
                    initialDeepLink = uri
                } else if (!isDetached) {
                    deepLinkChannel?.invokeMethod("onDeepLink", uri)
                }
            }
        }
    }

    private fun detachActivity(resolvePendingPermission: Boolean) {
        activityBinding?.removeRequestPermissionsResultListener(this)
        activityBinding?.removeOnNewIntentListener(this)
        activityBinding = null
        currentActivity = null
        if (resolvePendingPermission) {
            pendingPermissionResult?.success(false)
            pendingPermissionResult = null
            resolvePendingSongRecognitionPermissionRequests()
        }
    }

    private fun applyKeepScreenOn(activity: Activity?) {
        val window = activity?.window ?: return
        if (keepScreenOn) {
            window.addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
        } else {
            window.clearFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
        }
    }

    override fun onNewIntent(intent: Intent): Boolean {
        val uri = intent.dataString
        if (uri != null && uri.startsWith("kgka://") && !isDetached) {
            deepLinkChannel?.invokeMethod("onDeepLink", uri)
        }
        return false
    }

    override fun onRequestPermissionsResult(
        requestCode: Int,
        permissions: Array<out String>,
        grantResults: IntArray
    ): Boolean {
        if (requestCode == REQUEST_SONG_RECOGNITION_AUDIO) {
            val granted = grantResults.isNotEmpty() &&
                grantResults[0] == PackageManager.PERMISSION_GRANTED
            completeSongRecognitionPermissionRequest(
                if (granted) "granted" else songRecognitionPermissionStatusAfterRequest()
            )
            return true
        }
        if (requestCode != REQUEST_READ_AUDIO) {
            return false
        }
        val granted = grantResults.isNotEmpty() &&
            grantResults[0] == PackageManager.PERMISSION_GRANTED
        pendingPermissionResult?.success(granted)
        pendingPermissionResult = null
        return true
    }

    private fun hasSongRecognitionPermission(): Boolean {
        return ContextCompat.checkSelfPermission(
            appContext,
            Manifest.permission.RECORD_AUDIO
        ) == PackageManager.PERMISSION_GRANTED
    }

    private fun songRecognitionPermissionStatus(): String {
        if (hasSongRecognitionPermission()) {
            return "granted"
        }
        val activity = currentActivity ?: return "denied"
        if (!songRecognitionPermissionRequested) {
            return "denied"
        }
        return if (ActivityCompat.shouldShowRequestPermissionRationale(
                activity,
                Manifest.permission.RECORD_AUDIO
            )
        ) {
            "denied"
        } else {
            "permanentlyDenied"
        }
    }

    private fun songRecognitionPermissionStatusAfterRequest(): String {
        val activity = currentActivity ?: return "denied"
        return if (songRecognitionPermissionRequested &&
            !ActivityCompat.shouldShowRequestPermissionRationale(
                activity,
                Manifest.permission.RECORD_AUDIO
            )
        ) {
            "permanentlyDenied"
        } else {
            "denied"
        }
    }

    private fun requestSongRecognitionPermission(result: MethodChannel.Result) {
        if (hasSongRecognitionPermission()) {
            result.success("granted")
            return
        }

        val activity = currentActivity
        if (activity == null) {
            result.success("denied")
            return
        }

        var shouldRequest = false
        synchronized(songRecognitionPermissionLock) {
            pendingSongRecognitionPermissionResults += result
            if (!songRecognitionPermissionRequestInFlight) {
                songRecognitionPermissionRequestInFlight = true
                songRecognitionPermissionRequested = true
                shouldRequest = true
            }
        }
        if (!shouldRequest) {
            return
        }

        try {
            ActivityCompat.requestPermissions(
                activity,
                arrayOf(Manifest.permission.RECORD_AUDIO),
                REQUEST_SONG_RECOGNITION_AUDIO
            )
        } catch (error: RuntimeException) {
            completeSongRecognitionPermissionRequest("denied")
        }
    }

    private fun completeSongRecognitionPermissionRequest(status: String) {
        val results = synchronized(songRecognitionPermissionLock) {
            songRecognitionPermissionRequestInFlight = false
            pendingSongRecognitionPermissionResults.toList().also {
                pendingSongRecognitionPermissionResults.clear()
            }
        }
        results.forEach { it.success(status) }
    }

    private fun resolvePendingSongRecognitionPermissionRequests() {
        completeSongRecognitionPermissionRequest("denied")
    }

    private class DigestIdleTimeoutException(message: String) : Exception(message)

    private fun computeFileSha256(path: String, idleTimeoutMs: Long?): ByteArray {
        if (idleTimeoutMs == null || idleTimeoutMs <= 0L) {
            val sha256 = MessageDigest.getInstance("SHA-256")
            File(path).inputStream().use { input ->
                val buffer = ByteArray(256 * 1024)
                while (true) {
                    val count = input.read(buffer)
                    if (count < 0) break
                    sha256.update(buffer, 0, count)
                }
            }
            return sha256.digest()
        }

        val timeoutNanos = TimeUnit.MILLISECONDS.toNanos(idleTimeoutMs)
        val lastProgressNanos = AtomicLong(System.nanoTime())
        val done = CountDownLatch(1)
        val digestRef = AtomicReference<ByteArray?>(null)
        val errorRef = AtomicReference<Throwable?>(null)
        val future = digestTimeoutExecutor.submit {
            try {
                val sha256 = MessageDigest.getInstance("SHA-256")
                val bytes = ByteArray(256 * 1024)
                val buffer = ByteBuffer.wrap(bytes)
                FileInputStream(path).use { fis ->
                    val channel = fis.channel
                    while (true) {
                        buffer.clear()
                        val count = channel.read(buffer)
                        lastProgressNanos.set(System.nanoTime())
                        if (count < 0) break
                        if (count > 0) {
                            sha256.update(bytes, 0, count)
                        }
                    }
                }
                digestRef.set(sha256.digest())
            } catch (t: Throwable) {
                errorRef.set(t)
            } finally {
                done.countDown()
            }
        }

        try {
            while (true) {
                val remainingNanos = timeoutNanos - (System.nanoTime() - lastProgressNanos.get())
                if (remainingNanos <= 0L) {
                    future.cancel(true)
                    throw DigestIdleTimeoutException("SHA-256 read idle timeout (${idleTimeoutMs}ms)")
                }
                if (done.await(remainingNanos, TimeUnit.NANOSECONDS)) {
                    break
                }
            }
        } catch (t: Throwable) {
            future.cancel(true)
            throw t
        }
        errorRef.get()?.let { err ->
            if (err is Exception) throw err
            throw RuntimeException(err)
        }
        return digestRef.get() ?: throw IllegalStateException("Empty digest result")
    }

    private fun readAudioPermission(): String {
        return if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            Manifest.permission.READ_MEDIA_AUDIO
        } else {
            Manifest.permission.READ_EXTERNAL_STORAGE
        }
    }

    private fun hasReadAudioPermission(): Boolean {
        return ContextCompat.checkSelfPermission(appContext, readAudioPermission()) ==
            PackageManager.PERMISSION_GRANTED
    }

    private fun requestAudioPermission(activity: Activity) {
        ActivityCompat.requestPermissions(
            activity,
            arrayOf(readAudioPermission()),
            REQUEST_READ_AUDIO
        )
    }

    private fun queryLocalSongs(): List<Map<String, Any?>> {
        val songs = mutableListOf<Map<String, Any?>>()

        val collection = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            MediaStore.Audio.Media.getContentUri(MediaStore.VOLUME_EXTERNAL)
        } else {
            MediaStore.Audio.Media.EXTERNAL_CONTENT_URI
        }

        val projection = arrayOf(
            MediaStore.Audio.Media._ID,
            MediaStore.Audio.Media.TITLE,
            MediaStore.Audio.Media.ARTIST,
            MediaStore.Audio.Media.ALBUM,
            MediaStore.Audio.Media.DURATION,
            MediaStore.Audio.Media.DATA,
            MediaStore.Audio.Media.ALBUM_ID,
            MediaStore.Audio.Media.IS_MUSIC,
        )

        val selection = "${MediaStore.Audio.Media.IS_MUSIC} != 0"
        val sortOrder = "${MediaStore.Audio.Media.DATE_ADDED} DESC"

        var cursor: Cursor? = null
        try {
            cursor = appContext.contentResolver.query(
                collection,
                projection,
                selection,
                null,
                sortOrder
            )

            cursor?.let {
                val idColumn = it.getColumnIndexOrThrow(MediaStore.Audio.Media._ID)
                val titleColumn = it.getColumnIndexOrThrow(MediaStore.Audio.Media.TITLE)
                val artistColumn = it.getColumnIndexOrThrow(MediaStore.Audio.Media.ARTIST)
                val albumColumn = it.getColumnIndexOrThrow(MediaStore.Audio.Media.ALBUM)
                val durationColumn = it.getColumnIndexOrThrow(MediaStore.Audio.Media.DURATION)
                val dataColumn = it.getColumnIndexOrThrow(MediaStore.Audio.Media.DATA)
                val albumIdColumn = it.getColumnIndexOrThrow(MediaStore.Audio.Media.ALBUM_ID)

                while (it.moveToNext()) {
                    val id = it.getLong(idColumn)
                    val title = it.getString(titleColumn) ?: "未知歌曲"
                    val artist = it.getString(artistColumn) ?: "未知艺人"
                    val album = it.getString(albumColumn) ?: ""
                    val duration = it.getLong(durationColumn)
                    val filePath = it.getString(dataColumn) ?: ""
                    val albumId = it.getLong(albumIdColumn)

                    // 构建专辑封面 URI
                    val albumArtUri = ContentUris.withAppendedId(
                        Uri.parse("content://media/external/audio/albumart"),
                        albumId
                    )

                    if (filePath.isNotEmpty()) {
                        songs.add(
                            mapOf(
                                "id" to filePath,
                                "title" to title,
                                "artist" to artist,
                                "album" to album,
                                "duration" to duration,
                                "filePath" to filePath,
                                "albumArtUri" to albumArtUri.toString(),
                            )
                        )
                    }
                }
            }
        } finally {
            cursor?.close()
        }

        return songs
    }

    private fun dispatchToRunningOverlay(intent: Intent): Boolean {
        if (!LyricsOverlayService.isServiceRunning) {
            return false
        }
        return try {
            appContext.startService(intent)
            true
        } catch (error: IllegalStateException) {
            Log.w("LyricsOverlay", "dispatchToRunningOverlay blocked: ${error.message}")
            false
        } catch (error: SecurityException) {
            Log.w("LyricsOverlay", "dispatchToRunningOverlay denied: ${error.message}")
            false
        }
    }

    private fun registerLyricsStateReceiver() {
        if (lyricsStateReceiverRegistered) {
            return
        }
        val filter = IntentFilter().apply {
            addAction(LyricsOverlayService.ACTION_VISIBILITY_CHANGED)
            addAction(LyricsOverlayService.ACTION_SETTINGS_CHANGED)
        }
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            appContext.registerReceiver(lyricsStateReceiver, filter, Context.RECEIVER_NOT_EXPORTED)
        } else {
            @Suppress("DEPRECATION")
            appContext.registerReceiver(lyricsStateReceiver, filter)
        }
        lyricsStateReceiverRegistered = true
    }

    private fun ensureSuperLyricRegistered(): Boolean {
        val alreadyRegistered = runCatching {
            SuperLyricHelper.isPublisherRegistered()
        }.getOrDefault(false)
        if (alreadyRegistered) {
            superLyricRegistered = true
            return true
        }
        SuperLyricHelper.registerPublisher()
        val confirmed = runCatching {
            SuperLyricHelper.isPublisherRegistered()
        }.getOrDefault(false)
        superLyricRegistered = confirmed
        return confirmed
    }

    private fun equalizerConfig(audioSessionId: Int?): Map<String, Any>? {
        if (audioSessionId == null || audioSessionId <= 0) {
            return null
        }
        val existing = if (equalizerSessionId == audioSessionId) equalizer else null
        val effect = existing ?: Equalizer(0, audioSessionId)
        try {
            val range = effect.bandLevelRange
            val bands = (0 until effect.numberOfBands).map { index ->
                val band = index.toShort()
                mapOf(
                    "centerHz" to effect.getCenterFreq(band) / 1000,
                    "level" to effect.getBandLevel(band).toInt()
                )
            }
            return mapOf(
                "range" to listOf(range[0].toInt(), range[1].toInt()),
                "bands" to bands
            )
        } finally {
            if (existing == null) {
                effect.runCatching { release() }
            }
        }
    }

    private fun configureEqualizer(
        audioSessionId: Int?,
        enabled: Boolean,
        levels: List<Int>
    ): Boolean {
        if (!enabled) {
            if (equalizer != null || lastEqEnabled != false) {
                releaseEqualizer()
                lastEqEnabled = false
            }
            return true
        }
        if (audioSessionId == null || audioSessionId <= 0) {
            return false
        }
        if (equalizer != null &&
            equalizerSessionId == audioSessionId &&
            lastEqEnabled == true &&
            lastEqLevels == levels
        ) {
            return true
        }

        val effect = ensureEqualizer(audioSessionId)
        val range = effect.bandLevelRange
        val bandCount = minOf(effect.numberOfBands.toInt(), levels.size)
        for (index in 0 until bandCount) {
            val level = levels[index].coerceIn(range[0].toInt(), range[1].toInt())
            effect.setBandLevel(index.toShort(), level.toShort())
        }
        effect.enabled = true
        lastEqEnabled = true
        lastEqLevels = levels.toList()
        return true
    }

    private fun ensureEqualizer(audioSessionId: Int): Equalizer {
        if (equalizerSessionId == audioSessionId && equalizer != null) {
            return equalizer!!
        }
        releaseEqualizer()
        return Equalizer(0, audioSessionId).also {
            equalizer = it
            equalizerSessionId = audioSessionId
        }
    }

    private fun releaseEqualizer() {
        equalizer?.runCatching {
            enabled = false
            release()
        }
        equalizer = null
        equalizerSessionId = null
        lastEqEnabled = null
        lastEqLevels = null
    }

    private fun configureBassBoost(
        audioSessionId: Int?,
        enabled: Boolean,
        strength: Int
    ): Boolean {
        if (!enabled) {
            if (bassBoost != null || lastBassEnabled != false) {
                releaseBassBoost()
                lastBassEnabled = false
            }
            return true
        }
        if (audioSessionId == null || audioSessionId <= 0) {
            return false
        }
        val clampedInt = strength.coerceIn(0, 1000)
        if (bassBoost != null &&
            bassBoostSessionId == audioSessionId &&
            lastBassEnabled == true &&
            lastBassStrength == clampedInt
        ) {
            return true
        }

        val effect = if (bassBoostSessionId == audioSessionId && bassBoost != null) {
            bassBoost!!
        } else {
            releaseBassBoost()
            BassBoost(0, audioSessionId).also {
                bassBoost = it
                bassBoostSessionId = audioSessionId
            }
        }

        val clampedStrength = clampedInt.toShort()
        if (effect.strengthSupported) {
            effect.setStrength(clampedStrength)
        } else {
            effect.setStrength(if (clampedStrength > 0) 1000 else 0)
        }
        effect.enabled = true
        lastBassEnabled = true
        lastBassStrength = clampedInt
        return true
    }

    private fun releaseBassBoost() {
        bassBoost?.runCatching {
            enabled = false
            release()
        }
        bassBoost = null
        bassBoostSessionId = null
        lastBassEnabled = null
        lastBassStrength = null
    }

    private fun configureVolumeNormalization(audioSessionId: Int?, enabled: Boolean): Boolean {
        if (!enabled) {
            if (dynamicsProcessing != null || lastNormEnabled != false) {
                releaseDynamicsProcessing()
                lastNormEnabled = false
            }
            return true
        }
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.P) {
            return false
        }
        if (audioSessionId == null || audioSessionId <= 0) {
            // API 28+ 尚未起播时先接受开关，待音频会话就绪后再挂载 DynamicsProcessing。
            return true
        }
        if (dynamicsProcessing != null &&
            dynamicsProcessingSessionId == audioSessionId &&
            lastNormEnabled == true
        ) {
            return true
        }

        try {
            val effect = if (dynamicsProcessingSessionId == audioSessionId && dynamicsProcessing != null) {
                dynamicsProcessing!!
            } else {
                releaseDynamicsProcessing()

                val config = DynamicsProcessing.Config.Builder(
                    DynamicsProcessing.VARIANT_FAVOR_FREQUENCY_RESOLUTION,
                    2, // channels
                    false, // preEq
                    0,
                    true, // mbc
                    1, // 1 band compressor
                    false, // postEq
                    0,
                    true // limiter
                ).build()

                DynamicsProcessing(0, audioSessionId, config).also {
                    dynamicsProcessing = it
                    dynamicsProcessingSessionId = audioSessionId
                }
            }

            val mbcBand = DynamicsProcessing.MbcBand(
                true, // enabled
                20000.0f, // cutoffFrequency
                50.0f, // attackTime
                300.0f, // releaseTime
                2.0f, // ratio: 2:1，温和动态压缩
                -16.0f, // threshold: -16dB
                6.0f, // kneeWidth: 6dB 软拐点平滑过渡
                -60.0f, // noiseGateThreshold
                1.0f, // expanderRatio
                0.0f, // preGain: 0dB
                0.0f // postGain: 0dB，避免产生 6dB 音量突变或削顶破音
            )

            val limiter = DynamicsProcessing.Limiter(
                true, // inUse
                true, // enabled
                0, // linkGroup
                1.0f, // attackTime
                100.0f, // releaseTime
                10.0f, // ratio
                -1.0f, // threshold
                0.0f // postGain
            )

            for (c in 0 until 2) {
                effect.setMbcBandByChannelIndex(c, 0, mbcBand)
                effect.setLimiterByChannelIndex(c, limiter)
            }

            effect.enabled = true
            lastNormEnabled = true
            return true
        } catch (e: Exception) {
            releaseDynamicsProcessing()
            return false
        }
    }

    private fun releaseDynamicsProcessing() {
        dynamicsProcessing?.runCatching {
            enabled = false
            release()
        }
        dynamicsProcessing = null
        dynamicsProcessingSessionId = null
        lastNormEnabled = null
    }

    /// 是否为 Android Automotive 车机设备。
    /// 仅依赖官方 FEATURE_AUTOMOTIVE 标记：国产定制 AOSP 车机通常未声明，
    /// 会判为 false，需用户在设置→个性化手动开启车机模式。
    private fun isAutomotiveDevice(): Boolean {
        return appContext.packageManager.hasSystemFeature(PackageManager.FEATURE_AUTOMOTIVE)
    }

    /// 返回当前 Android 音频输出设备的原始 `AudioDeviceInfo.type` 映射（`id -> type`）。
    ///
    /// `audio_session` 0.2.4 的枚举仅定义到 25（`TYPE_REMOTE_SUBMIX`），会把 Android 12/13+
    /// 的 LE Audio 蓝牙设备（`TYPE_BLE_HEADSET=26`、`TYPE_BLE_SPEAKER=27`、
    /// `TYPE_BLE_BROADCAST=30`）解码为 `unknown`，导致路由监视器误判为无外部输出。
    private fun getAudioOutputDeviceTypes(): Map<String, Int> {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.M) {
            return emptyMap()
        }
        return runCatching {
            val audioManager =
                appContext.getSystemService(Context.AUDIO_SERVICE) as? AudioManager
                    ?: return emptyMap()
            val devices = audioManager.getDevices(AudioManager.GET_DEVICES_OUTPUTS)
            val result = HashMap<String, Int>(devices.size)
            for (device in devices) {
                result[device.id.toString()] = device.type
            }
            result
        }.getOrDefault(emptyMap())
    }

    private fun getAlbumArtBytes(albumId: Long, targetPx: Int = 512): ByteArray? {
        val resolver = appContext.contentResolver
        val albumUri = ContentUris.withAppendedId(
            Uri.parse("content://media/external/audio/albumart"),
            albumId
        )
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            val size = Size(targetPx, targetPx)
            val fromAlbum = runCatching {
                resolver.loadThumbnail(albumUri, size, null)
            }.getOrNull()
            if (fromAlbum != null) {
                return compressAndRecycleBitmap(fromAlbum, targetPx)
            }
            val audioUri = findFirstAudioUriForAlbum(albumId)
            if (audioUri != null) {
                val fromAudio = runCatching {
                    resolver.loadThumbnail(audioUri, size, null)
                }.getOrNull()
                if (fromAudio != null) {
                    return compressAndRecycleBitmap(fromAudio, targetPx)
                }
            }
        }
        return try {
            val bounds = BitmapFactory.Options().apply { inJustDecodeBounds = true }
            resolver.openInputStream(albumUri)?.use { input ->
                BitmapFactory.decodeStream(input, null, bounds)
            }
            if (bounds.outWidth <= 0 || bounds.outHeight <= 0) {
                return null
            }
            var sample = 1
            val maxDim = max(bounds.outWidth, bounds.outHeight)
            while (maxDim / sample > targetPx * 2) {
                sample *= 2
            }
            val decoded = resolver.openInputStream(albumUri)?.use { input ->
                BitmapFactory.decodeStream(
                    input,
                    null,
                    BitmapFactory.Options().apply { inSampleSize = sample }
                )
            } ?: return null
            compressAndRecycleBitmap(decoded, targetPx)
        } catch (_: Exception) {
            null
        }
    }

    private fun findFirstAudioUriForAlbum(albumId: Long): Uri? {
        val resolver = appContext.contentResolver
        val collection = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            MediaStore.Audio.Media.getContentUri(MediaStore.VOLUME_EXTERNAL)
        } else {
            MediaStore.Audio.Media.EXTERNAL_CONTENT_URI
        }
        return runCatching {
            val cursor = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                val queryArgs = Bundle().apply {
                    putString(
                        ContentResolver.QUERY_ARG_SQL_SELECTION,
                        "${MediaStore.Audio.Media.ALBUM_ID} = ?"
                    )
                    putStringArray(
                        ContentResolver.QUERY_ARG_SQL_SELECTION_ARGS,
                        arrayOf(albumId.toString())
                    )
                    putInt(ContentResolver.QUERY_ARG_LIMIT, 1)
                }
                resolver.query(
                    collection,
                    arrayOf(MediaStore.Audio.Media._ID),
                    queryArgs,
                    null
                )
            } else {
                resolver.query(
                    collection,
                    arrayOf(MediaStore.Audio.Media._ID),
                    "${MediaStore.Audio.Media.ALBUM_ID} = ?",
                    arrayOf(albumId.toString()),
                    null
                )
            }
            cursor?.use { c ->
                if (c.moveToFirst()) {
                    val id = c.getLong(0)
                    ContentUris.withAppendedId(collection, id)
                } else {
                    null
                }
            }
        }.getOrNull()
    }

    private fun compressAndRecycleBitmap(bitmap: Bitmap, maxEdge: Int): ByteArray? {
        var scaled: Bitmap = bitmap
        try {
            val maxDim = max(bitmap.width, bitmap.height)
            if (maxDim > maxEdge && maxDim > 0) {
                val ratio = maxEdge.toFloat() / maxDim.toFloat()
                val w = max(1, (bitmap.width * ratio).toInt())
                val h = max(1, (bitmap.height * ratio).toInt())
                scaled = Bitmap.createScaledBitmap(bitmap, w, h, true)
            }
            val out = ByteArrayOutputStream()
            scaled.compress(Bitmap.CompressFormat.JPEG, 85, out)
            return out.toByteArray()
        } catch (_: Exception) {
            return null
        } finally {
            if (scaled !== bitmap && !scaled.isRecycled) {
                scaled.recycle()
            }
            if (!bitmap.isRecycled) {
                bitmap.recycle()
            }
        }
    }
}
