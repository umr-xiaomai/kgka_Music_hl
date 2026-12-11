package com.hoilai.mm.music.widget

import android.content.Context

/**
 * 小部件状态存储：Flutter 经 MethodChannel 推送，Provider 读取渲染。
 *
 * 写入 SharedPreferences 而不是内存，保证 App 进程被杀后小部件仍显示最后
 * 一次状态（无法继续刷新，但不会变成空白）。
 */
object WidgetStateStore {
    private const val PREFS = "kamusic_widget_state"

    fun save(context: Context, args: Map<*, *>) {
        val prefs = context.getSharedPreferences(PREFS, Context.MODE_PRIVATE)
        prefs.edit()
            .putBoolean("hasSong", args["hasSong"] as? Boolean ?: false)
            .putString("title", args["title"] as? String ?: "")
            .putString("artist", args["artist"] as? String ?: "")
            .putString("album", args["album"] as? String ?: "")
            .putBoolean("playing", args["playing"] as? Boolean ?: false)
            .putLong("positionMs", (args["positionMs"] as? Number)?.toLong() ?: 0L)
            .putLong("durationMs", (args["durationMs"] as? Number)?.toLong() ?: 0L)
            .putString("coverPath", args["coverPath"] as? String ?: "")
            .putBoolean("liked", args["liked"] as? Boolean ?: false)
            .putBoolean("loggedIn", args["loggedIn"] as? Boolean ?: false)
            .apply()
    }

    data class State(
        val hasSong: Boolean,
        val title: String,
        val artist: String,
        val album: String,
        val playing: Boolean,
        val positionMs: Long,
        val durationMs: Long,
        val coverPath: String,
        val liked: Boolean,
        val loggedIn: Boolean,
    )

    fun read(context: Context): State {
        val prefs = context.getSharedPreferences(PREFS, Context.MODE_PRIVATE)
        return State(
            hasSong = prefs.getBoolean("hasSong", false),
            title = prefs.getString("title", "") ?: "",
            artist = prefs.getString("artist", "") ?: "",
            album = prefs.getString("album", "") ?: "",
            playing = prefs.getBoolean("playing", false),
            positionMs = prefs.getLong("positionMs", 0L),
            durationMs = prefs.getLong("durationMs", 0L),
            coverPath = prefs.getString("coverPath", "") ?: "",
            liked = prefs.getBoolean("liked", false),
            loggedIn = prefs.getBoolean("loggedIn", false),
        )
    }
}
