package com.hoilai.mm.music

import android.content.Intent
import android.os.Build
import com.ryanheise.audioservice.AudioServiceActivity
import io.flutter.embedding.engine.FlutterEngine

class MainActivity : AudioServiceActivity() {
    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        // 所有平台通道挂载到共享 FlutterEngine 生命周期，避免 Activity 销毁或重建时
        // 误拆后台播放通道或覆盖新 Activity 的处理器。
        if (!flutterEngine.plugins.has(KaMusicEnginePlugin::class.java)) {
            flutterEngine.plugins.add(KaMusicEnginePlugin())
        }
    }

    override fun onResume() {
        super.onResume()
        AudioServiceListenerGuard.ensureListenerBound("activity_resumed")
        requestHighestRefreshRate()
    }

    override fun onWindowFocusChanged(hasFocus: Boolean) {
        super.onWindowFocusChanged(hasFocus)
        if (hasFocus) requestHighestRefreshRate()
    }

    @Suppress("DEPRECATION") // WindowManager.defaultDisplay is needed below API 30.
    private fun requestHighestRefreshRate() {
        val currentDisplay = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
            display ?: return
        } else {
            windowManager.defaultDisplay
        }
        val activeMode = currentDisplay.mode
        // Only request a refresh-rate change; keep the user's current resolution.
        val matchingModes = currentDisplay.supportedModes.filter {
            it.physicalWidth == activeMode.physicalWidth &&
                it.physicalHeight == activeMode.physicalHeight
        }
        val fastestMode = matchingModes.maxByOrNull { it.refreshRate }
        val preferredModeId = if (
            fastestMode != null && matchingModes.any { it.refreshRate < fastestMode.refreshRate }
        ) {
            if (activeMode.refreshRate == fastestMode.refreshRate) activeMode.modeId
            else fastestMode.modeId
        } else {
            0 // No higher rate to request; let Android choose the mode.
        }
        val attributes = window.attributes
        if (attributes.preferredDisplayModeId != preferredModeId) {
            attributes.preferredDisplayModeId = preferredModeId
            window.attributes = attributes
        }
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        setIntent(intent)
    }
}
