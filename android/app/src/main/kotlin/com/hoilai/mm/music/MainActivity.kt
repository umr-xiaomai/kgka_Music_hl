package com.hoilai.mm.music

import android.content.Intent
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
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        setIntent(intent)
    }
}
