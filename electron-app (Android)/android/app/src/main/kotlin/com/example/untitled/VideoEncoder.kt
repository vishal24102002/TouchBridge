package com.example.untitled

import android.media.MediaCodec
import android.media.MediaCodecInfo
import android.media.MediaFormat
import android.os.Build
import android.os.Bundle
import android.util.Log
import android.view.Surface

/// Hardware H.264 encoder fed directly from the screen-capture VirtualDisplay
/// (the VirtualDisplay renders into [start]'s input Surface, so frames go
/// GPU -> encoder with no CPU copies, unlike the JPEG path's
/// ImageReader -> Bitmap -> scale -> compress chain).
///
/// Output is Annex-B (start-code) H.264 delivered through [onPacket]:
///   TYPE_CONFIG  UTF-8 JSON {"codec":"avc1.xxxxxx","width":W,"height":H}
///   TYPE_KEY     keyframe, always with SPS/PPS in front, so it decodes alone
///   TYPE_DELTA   everything else
/// This is the same packet vocabulary server.py and the viewers use; the
/// Dart host (host_server_service.dart) relays it to connected viewers.
///
/// Tuned for latency: Baseline profile, no B-frames, realtime priority and
/// (API 30+) the low-latency hint. KEY_REPEAT_PREVIOUS_FRAME_AFTER makes the
/// encoder re-emit the last frame when the screen is static, so viewers
/// always receive something at least every half second.
class VideoEncoder(
    val width: Int,
    val height: Int,
    private val bitrate: Int,
    private val fps: Int,
    private val onPacket: (type: Int, data: ByteArray) -> Unit,
) {
    companion object {
        private const val TAG = "TouchBridgeEncoder"
        const val TYPE_CONFIG = 1
        const val TYPE_KEY = 2
        const val TYPE_DELTA = 3

        /// Index of the NAL header byte of the first NAL of [type] found in
        /// the first [maxScan] bytes of an Annex-B buffer, or -1.
        fun findNal(data: ByteArray, type: Int, maxScan: Int = 256): Int {
            val limit = minOf(data.size - 4, maxScan)
            var i = 0
            while (i < limit) {
                if (data[i] == 0.toByte() && data[i + 1] == 0.toByte()) {
                    if (data[i + 2] == 1.toByte()) {
                        if ((data[i + 3].toInt() and 0x1f) == type) return i + 3
                        i += 3
                        continue
                    }
                    if (data[i + 2] == 0.toByte() && data[i + 3] == 1.toByte() && i + 4 < data.size) {
                        if ((data[i + 4].toInt() and 0x1f) == type) return i + 4
                        i += 4
                        continue
                    }
                }
                i++
            }
            return -1
        }
    }

    private var codec: MediaCodec? = null
    private var thread: Thread? = null
    @Volatile private var running = false
    private var csd: ByteArray? = null
    private var configSent = false

    private fun buildFormat(full: Boolean): MediaFormat {
        val f = MediaFormat.createVideoFormat(MediaFormat.MIMETYPE_VIDEO_AVC, width, height)
        f.setInteger(
            MediaFormat.KEY_COLOR_FORMAT,
            MediaCodecInfo.CodecCapabilities.COLOR_FormatSurface
        )
        f.setInteger(MediaFormat.KEY_BIT_RATE, bitrate)
        f.setInteger(MediaFormat.KEY_FRAME_RATE, fps)
        f.setInteger(MediaFormat.KEY_I_FRAME_INTERVAL, 2) // seconds
        f.setLong(MediaFormat.KEY_REPEAT_PREVIOUS_FRAME_AFTER, 500_000L) // microseconds
        if (full) {
            f.setInteger(
                MediaFormat.KEY_PROFILE,
                MediaCodecInfo.CodecProfileLevel.AVCProfileBaseline
            )
            f.setInteger(
                MediaFormat.KEY_BITRATE_MODE,
                MediaCodecInfo.EncoderCapabilities.BITRATE_MODE_VBR
            )
            if (Build.VERSION.SDK_INT >= 23) f.setInteger(MediaFormat.KEY_PRIORITY, 0)
            if (Build.VERSION.SDK_INT >= 29) f.setInteger(MediaFormat.KEY_MAX_B_FRAMES, 0)
            if (Build.VERSION.SDK_INT >= 30) f.setInteger(MediaFormat.KEY_LATENCY, 1)
        }
        return f
    }

    /// Some devices reject one of the optional keys above, so try the full
    /// low-latency format first and fall back to the bare minimum.
    private fun createConfigured(): MediaCodec {
        var lastError: Exception? = null
        for (full in booleanArrayOf(true, false)) {
            var c: MediaCodec? = null
            try {
                c = MediaCodec.createEncoderByType(MediaFormat.MIMETYPE_VIDEO_AVC)
                c.configure(buildFormat(full), null, null, MediaCodec.CONFIGURE_FLAG_ENCODE)
                return c
            } catch (e: Exception) {
                lastError = e
                Log.w(TAG, "Encoder configure failed (full=$full): ${e.message}")
                try { c?.release() } catch (_: Exception) {}
            }
        }
        throw IllegalStateException("H.264 encoder could not be configured", lastError)
    }

    /// Creates and starts the encoder. Returns the Surface the capture
    /// VirtualDisplay must render into. Throws if no usable encoder exists
    /// (the caller then falls back to the JPEG path).
    fun start(): Surface {
        val c = createConfigured()
        val surface: Surface
        try {
            surface = c.createInputSurface()
            c.start()
        } catch (e: Exception) {
            try { c.release() } catch (_: Exception) {}
            throw e
        }
        codec = c
        running = true
        thread = Thread({ drainLoop(c) }, "tb-h264-drain").also { it.start() }
        return surface
    }

    /// Ask for a fresh keyframe (a new viewer joined, or one fell behind).
    fun requestKeyFrame() {
        try {
            val b = Bundle()
            b.putInt(MediaCodec.PARAMETER_KEY_REQUEST_SYNC_FRAME, 0)
            codec?.setParameters(b)
        } catch (_: Exception) {
            // encoder already stopping — nothing to do
        }
    }

    fun stop() {
        running = false
        try { thread?.join(500) } catch (_: Exception) {}
        thread = null
        try { codec?.stop() } catch (_: Exception) {}
        try { codec?.release() } catch (_: Exception) {}
        codec = null
    }

    private fun drainLoop(c: MediaCodec) {
        val info = MediaCodec.BufferInfo()
        while (running) {
            val idx = try {
                c.dequeueOutputBuffer(info, 100_000)
            } catch (e: Exception) {
                break // codec stopped/released from another thread
            }
            when {
                idx >= 0 -> {
                    try {
                        val buf = c.getOutputBuffer(idx)
                        if (buf != null && info.size > 0) {
                            buf.position(info.offset)
                            buf.limit(info.offset + info.size)
                            val data = ByteArray(info.size)
                            buf.get(data)
                            handleOutput(data, info.flags)
                        }
                    } finally {
                        try { c.releaseOutputBuffer(idx, false) } catch (_: Exception) {}
                    }
                }
                else -> { /* INFO_TRY_AGAIN_LATER / format or buffers changed */ }
            }
        }
    }

    private fun handleOutput(data: ByteArray, flags: Int) {
        if (flags and MediaCodec.BUFFER_FLAG_CODEC_CONFIG != 0) {
            csd = data // SPS + PPS; prepended to keyframes below
            emitConfig(data)
            return
        }
        val isKey = flags and MediaCodec.BUFFER_FLAG_KEY_FRAME != 0
        if (isKey) {
            val params = csd
            // Make every keyframe self-contained (SPS/PPS first) so a viewer
            // that joins mid-stream can start decoding from it alone.
            val out = if (params != null && findNal(data, 7) < 0) params + data else data
            if (!configSent) emitConfig(out) // encoders that put SPS inline
            onPacket(TYPE_KEY, out)
        } else if (configSent) {
            onPacket(TYPE_DELTA, data)
        }
    }

    private fun emitConfig(source: ByteArray) {
        val sps = findNal(source, 7)
        val codecString = if (sps >= 0 && sps + 3 < source.size) {
            "avc1." +
                "%02x".format(source[sps + 1].toInt() and 0xff) +
                "%02x".format(source[sps + 2].toInt() and 0xff) +
                "%02x".format(source[sps + 3].toInt() and 0xff)
        } else {
            "avc1.42001f"
        }
        val json = "{\"codec\":\"$codecString\",\"width\":$width,\"height\":$height}"
        configSent = true
        onPacket(TYPE_CONFIG, json.toByteArray(Charsets.UTF_8))
    }
}
