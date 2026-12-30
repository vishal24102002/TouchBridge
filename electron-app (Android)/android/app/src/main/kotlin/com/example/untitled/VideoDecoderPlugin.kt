package com.example.untitled

import android.media.MediaCodec
import android.media.MediaFormat
import android.os.Build
import android.util.Log
import android.view.Surface
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import io.flutter.view.TextureRegistry
import java.util.concurrent.LinkedBlockingQueue
import java.util.concurrent.TimeUnit

/// Hardware H.264 decoding for VIEWING another TouchBridge device.
///
/// Dart (video_decoder_channel.dart) hands encoded Annex-B access units to
/// this plugin; a MediaCodec decoder renders them straight into a Flutter
/// texture entry, which the UI shows with a `Texture(textureId: ...)` widget.
/// Nothing is ever copied back into Dart, so decoding costs almost no CPU
/// and no per-frame Dart garbage.
///
/// Channel "touchbridge/video_decoder":
///   start(width, height) -> textureId   (re)creates the decoder
///   queue(data, key)     -> 1 accepted, 0 dropped (waiting for a keyframe),
///                           -1 decoder is dead (caller should start again)
///   release()
class VideoDecoderPlugin(
    private val textures: TextureRegistry,
    messenger: BinaryMessenger,
) : MethodChannel.MethodCallHandler {

    companion object {
        private const val TAG = "TouchBridgeDecoder"
    }

    private val channel = MethodChannel(messenger, "touchbridge/video_decoder")
    private var entry: TextureRegistry.SurfaceTextureEntry? = null
    private var surface: Surface? = null
    private var decoder: H264SurfaceDecoder? = null

    init {
        channel.setMethodCallHandler(this)
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "start" -> {
                val w = call.argument<Int>("width") ?: 0
                val h = call.argument<Int>("height") ?: 0
                if (w <= 0 || h <= 0) {
                    result.error("bad_size", "width/height must be positive", null)
                    return
                }
                try {
                    val tex = entry ?: textures.createSurfaceTexture().also { entry = it }
                    tex.surfaceTexture().setDefaultBufferSize(w, h)
                    val surf = surface ?: Surface(tex.surfaceTexture()).also { surface = it }
                    decoder?.release()
                    decoder = null
                    decoder = H264SurfaceDecoder(surf, w, h).also { it.start() }
                    result.success(tex.id())
                } catch (e: Exception) {
                    Log.e(TAG, "Decoder start failed", e)
                    result.error("decoder_start", e.message, null)
                }
            }
            "queue" -> {
                val data = call.argument<ByteArray>("data")
                val key = call.argument<Boolean>("key") ?: false
                val d = decoder
                result.success(if (data == null || d == null) -1 else d.queue(data, key))
            }
            "release" -> {
                releaseAll()
                result.success(null)
            }
            else -> result.notImplemented()
        }
    }

    private fun releaseAll() {
        decoder?.release()
        decoder = null
        try { surface?.release() } catch (_: Exception) {}
        surface = null
        try { entry?.release() } catch (_: Exception) {}
        entry = null
    }

    fun dispose() {
        channel.setMethodCallHandler(null)
        releaseAll()
    }
}

private class H264SurfaceDecoder(
    private val surface: Surface,
    private val width: Int,
    private val height: Int,
) {
    private class Packet(val data: ByteArray)

    companion object {
        private const val TAG = "TouchBridgeDecoder"
        private const val MAX_QUEUE = 12 // ~0.4 s at 30 fps; beyond this we skip to the next keyframe
    }

    private val pending = LinkedBlockingQueue<Packet>()
    @Volatile private var running = false
    @Volatile private var dead = false
    @Volatile private var needKey = true
    private var codec: MediaCodec? = null
    private var thread: Thread? = null
    private var ptsUs = 0L

    fun start() {
        val format = MediaFormat.createVideoFormat(MediaFormat.MIMETYPE_VIDEO_AVC, width, height)
        if (Build.VERSION.SDK_INT >= 30) format.setInteger(MediaFormat.KEY_LOW_LATENCY, 1)
        if (Build.VERSION.SDK_INT >= 23) format.setInteger(MediaFormat.KEY_PRIORITY, 0)
        // Qualcomm's own low-latency switch; other vendors ignore unknown keys.
        format.setInteger("vendor.qti-ext-dec-low-latency.enable", 1)

        val c = MediaCodec.createDecoderByType(MediaFormat.MIMETYPE_VIDEO_AVC)
        try {
            c.configure(format, surface, null, 0)
            c.start()
        } catch (e: Exception) {
            try { c.release() } catch (_: Exception) {}
            throw e
        }
        codec = c
        running = true
        thread = Thread({ loop(c) }, "tb-h264-decode").also { it.start() }
    }

    /// 1 = accepted, 0 = dropped (waiting for a keyframe), -1 = decoder dead.
    fun queue(data: ByteArray, key: Boolean): Int {
        if (dead || !running) return -1
        if (!key) {
            if (needKey) return 0
            if (pending.size > MAX_QUEUE) { // can't keep up: skip ahead to the next keyframe
                pending.clear()
                needKey = true
                return 0
            }
        } else {
            needKey = false
            pending.clear() // a keyframe supersedes anything still waiting
        }
        pending.offer(Packet(data))
        return 1
    }

    private fun loop(c: MediaCodec) {
        val info = MediaCodec.BufferInfo()
        try {
            while (running) {
                val p = pending.poll(5, TimeUnit.MILLISECONDS)
                if (p != null) feed(c, p, info)
                drain(c, info)
            }
        } catch (e: Exception) {
            if (running) Log.w(TAG, "Decoder loop ended: ${e.message}")
            dead = true
        }
    }

    private fun feed(c: MediaCodec, p: Packet, info: MediaCodec.BufferInfo) {
        var idx = -1
        var tries = 0
        while (running && tries < 10) {
            idx = c.dequeueInputBuffer(5_000)
            if (idx >= 0) break
            drain(c, info) // free output buffers so the codec can accept input
            tries++
        }
        if (idx < 0) { // codec is stuck: this packet is lost, so the chain is broken
            needKey = true
            return
        }
        val buf = c.getInputBuffer(idx)
        if (buf == null || p.data.size > buf.capacity()) {
            c.queueInputBuffer(idx, 0, 0, 0, 0)
            needKey = true
            return
        }
        buf.clear()
        buf.put(p.data)
        ptsUs += 33_333
        c.queueInputBuffer(idx, 0, p.data.size, ptsUs, 0)
    }

    private fun drain(c: MediaCodec, info: MediaCodec.BufferInfo) {
        while (true) {
            val out = c.dequeueOutputBuffer(info, 0)
            when {
                out >= 0 -> c.releaseOutputBuffer(out, true) // true = render to the texture
                out == MediaCodec.INFO_TRY_AGAIN_LATER -> return
                else -> { /* output format / buffers changed: keep draining */ }
            }
        }
    }

    fun release() {
        running = false
        try { thread?.join(500) } catch (_: Exception) {}
        thread = null
        try { codec?.stop() } catch (_: Exception) {}
        try { codec?.release() } catch (_: Exception) {}
        codec = null
        pending.clear()
    }
}
