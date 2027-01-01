package com.hoilai.mm.music

import android.media.AudioFormat
import android.media.AudioRecord
import android.media.MediaRecorder
import android.os.Process
import kotlin.math.sqrt

/**
 * In-memory microphone capture for song recognition.
 *
 * The recorder owns only the AudioRecord instance and a short-lived worker
 * buffer. It never creates or writes an audio file.
 */
internal class SongRecognitionRecorder(
    private val onChunk: (String?, ByteArray, Double) -> Unit,
    private val onReadError: (String?, String) -> Unit,
) {
    companion object {
        const val SAMPLE_RATE = 8_000
        const val CHANNELS = 1
        private const val CHANNEL_CONFIG = AudioFormat.CHANNEL_IN_MONO
        private const val AUDIO_FORMAT = AudioFormat.ENCODING_PCM_16BIT
        private const val CHUNK_SAMPLES = 1_200
        private const val CHUNK_BYTES = CHUNK_SAMPLES * 2
        private const val ZERO_READ_TIMEOUT_NANOS = 3_000_000_000L
    }

    class StartFailure(
        val code: String,
        message: String,
        cause: Throwable? = null,
    ) : Exception(message, cause)

    private val lifecycleLock = Any()
    private var activeSessionId: String? = null
    @Volatile
    private var audioRecord: AudioRecord? = null
    private var captureThread: Thread? = null

    fun currentSessionId(): String? = synchronized(lifecycleLock) { activeSessionId }

    fun start(
        sampleRate: Int = SAMPLE_RATE,
        channels: Int = CHANNELS,
        sessionId: String? = null,
    ) {
        if (sampleRate != SAMPLE_RATE || channels != CHANNELS) {
            throw StartFailure(
                "INIT_FAILED",
                "Only ${SAMPLE_RATE} Hz mono capture is supported"
            )
        }

        stop()

        val minBufferSize = AudioRecord.getMinBufferSize(
            SAMPLE_RATE,
            CHANNEL_CONFIG,
            AUDIO_FORMAT
        )
        if (minBufferSize <= 0) {
            throw StartFailure("INIT_FAILED", "Invalid AudioRecord buffer size")
        }

        val bufferSize = maxOf(minBufferSize * 2, CHUNK_BYTES)
        val record = try {
            AudioRecord(
                MediaRecorder.AudioSource.MIC,
                SAMPLE_RATE,
                CHANNEL_CONFIG,
                AUDIO_FORMAT,
                bufferSize
            )
        } catch (error: SecurityException) {
            throw StartFailure("INIT_FAILED", "Unable to initialize microphone", error)
        } catch (error: RuntimeException) {
            throw StartFailure("MIC_BUSY", "Unable to open microphone", error)
        }

        if (record.state != AudioRecord.STATE_INITIALIZED) {
            runCatching { record.release() }
            throw StartFailure("INIT_FAILED", "AudioRecord is not initialized")
        }

        var started = false
        try {
            record.startRecording()
            if (record.recordingState != AudioRecord.RECORDSTATE_RECORDING) {
                throw StartFailure("INIT_FAILED", "AudioRecord did not enter recording state")
            }
            val thread = Thread(
                {
                    try {
                        captureLoop(record, sessionId)
                    } finally {
                        releaseRecord(record)
                    }
                },
                "SongRecognitionRecorder"
            )
            synchronized(lifecycleLock) {
                activeSessionId = sessionId
                audioRecord = record
                captureThread = thread
                thread.start()
                started = true
            }
        } catch (error: SecurityException) {
            throw StartFailure("INIT_FAILED", "Unable to start microphone", error)
        } catch (error: RuntimeException) {
            throw StartFailure("MIC_BUSY", "Unable to start microphone", error)
        } finally {
            // 启动成功后由采集线程独占释放权，阻塞读取返回前不能释放。
            if (!started) releaseRecord(record)
        }
    }

    fun stop(sessionId: String? = null) {
        val thread = synchronized(lifecycleLock) {
            if (sessionId != null && activeSessionId != sessionId) return
            val record = audioRecord ?: return
            val worker = captureThread
            clearSession()
            runCatching { record.stop() }
            worker
        }

        thread?.interrupt()
        if (thread != null && thread !== Thread.currentThread()) {
            runCatching { thread.join(500L) }
        }
    }

    private fun clearSession() {
        audioRecord = null
        captureThread = null
        activeSessionId = null
    }

    private fun releaseRecord(record: AudioRecord) {
        synchronized(lifecycleLock) {
            // 慢读返回时可能已开始下一次识曲。
            if (audioRecord === record) clearSession()
        }
        runCatching { record.release() }
    }

    private fun captureLoop(record: AudioRecord, sessionId: String?) {
        runCatching { Process.setThreadPriority(Process.THREAD_PRIORITY_AUDIO) }
        val buffer = ByteArray(CHUNK_BYTES)
        var zeroReadSince = 0L

        while (audioRecord === record) {
            val readBytes = try {
                record.read(buffer, 0, buffer.size, AudioRecord.READ_BLOCKING)
            } catch (error: Throwable) {
                if (audioRecord === record) {
                    onReadError(sessionId, error.message ?: "AudioRecord read failed")
                }
                return
            }

            if (readBytes < 0) {
                if (audioRecord === record) {
                    onReadError(sessionId, "AudioRecord.read returned $readBytes")
                }
                return
            }
            if (readBytes == 0) {
                if (zeroReadSince == 0L) zeroReadSince = System.nanoTime()
                if (System.nanoTime() - zeroReadSince >= ZERO_READ_TIMEOUT_NANOS &&
                    audioRecord === record
                ) {
                    onReadError(sessionId, "AudioRecord 未返回有效音频帧")
                    return
                }
                continue
            }
            zeroReadSince = 0L
            if (audioRecord !== record) return

            val pcm = buffer.copyOf(readBytes)
            onChunk(sessionId, pcm, calculateRms(pcm))
        }
    }

    private fun calculateRms(pcm: ByteArray): Double {
        val sampleCount = pcm.size / 2
        if (sampleCount == 0) return 0.0

        var sumSquares = 0.0
        var offset = 0
        repeat(sampleCount) {
            val sample =
                (pcm[offset].toInt() and 0xFF) or
                    ((pcm[offset + 1].toInt() and 0xFF) shl 8)
            val signedSample = sample.toShort().toInt()
            val normalized = signedSample / 32_768.0
            sumSquares += normalized * normalized
            offset += 2
        }

        val rawRms = sqrt(sumSquares / sampleCount.toDouble())
        if (rawRms == 0.0) return 0.0
        return (rawRms * 2.5).coerceIn(0.0, 1.0)
    }
}
