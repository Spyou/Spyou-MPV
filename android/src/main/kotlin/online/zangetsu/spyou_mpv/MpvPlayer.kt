package online.zangetsu.spyou_mpv

import android.content.Context
import android.media.AudioAttributes
import android.media.AudioFocusRequest
import android.media.AudioManager
import android.graphics.SurfaceTexture
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.util.Log
import android.view.Surface
import android.view.SurfaceControl
import android.view.SurfaceHolder
import android.view.SurfaceView
import android.view.TextureView
import android.widget.FrameLayout
import `is`.xyz.mpv.MPV
import `is`.xyz.mpv.MPVNode
import java.io.File
import java.util.concurrent.Executors
import java.util.concurrent.atomic.AtomicBoolean

/**
 * One libmpv instance plus the Android surface it draws on.
 *
 * Every mpv call runs on this player's own single thread, so the UI thread never
 * blocks on libmpv. Events go back to Dart through [emit] on the main thread.
 */
internal class MpvPlayer(
    private val context: Context,
    val id: Int,
    private val options: Map<String, String>,
    private val emit: (Map<String, Any?>) -> Unit,
) {
    private val main = Handler(Looper.getMainLooper())
    private val worker = Executors.newSingleThreadExecutor { r ->
        Thread(r, "SpyouMpv-$id").apply { isDaemon = true }
    }
    private val released = AtomicBoolean(false)
    private val mpv = MPV(context)
    private var surfaceAttached = false
    private var host: Host? = null

    // ---- audio focus -------------------------------------------------------
    // Ask for focus when playback starts so other apps stop. Pause on a call or another
    // app taking over, and resume after a short interruption if we were playing.
    // Everything here runs on the main thread. Pass option audioFocus=false to opt out.
    private val audioManager = context.getSystemService(Context.AUDIO_SERVICE) as AudioManager
    private val useAudioFocus = options["audioFocus"] != "false"
    @Volatile private var paused = true
    private var hasFocus = false
    private var resumeOnGain = false

    private val focusListener = AudioManager.OnAudioFocusChangeListener { change ->
        when (change) {
            AudioManager.AUDIOFOCUS_GAIN -> {
                hasFocus = true
                if (resumeOnGain) { resumeOnGain = false; setPause(false) }
            }
            AudioManager.AUDIOFOCUS_LOSS -> { abandonFocus(); setPause(true) }
            AudioManager.AUDIOFOCUS_LOSS_TRANSIENT -> {
                hasFocus = false
                resumeOnGain = resumeOnGain || !paused
                setPause(true)
            }
            // AUDIOFOCUS_LOSS_TRANSIENT_CAN_DUCK: the system lowers our volume itself.
        }
    }

    private val focusRequest: AudioFocusRequest? =
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            AudioFocusRequest.Builder(AudioManager.AUDIOFOCUS_GAIN)
                .setAudioAttributes(
                    AudioAttributes.Builder()
                        .setUsage(AudioAttributes.USAGE_MEDIA)
                        .setContentType(AudioAttributes.CONTENT_TYPE_MOVIE)
                        .build()
                )
                .setOnAudioFocusChangeListener(focusListener)
                .build()
        } else null

    @Suppress("DEPRECATION")
    private fun requestFocus() {
        resumeOnGain = false
        if (!useAudioFocus || hasFocus) return
        val r = if (focusRequest != null) audioManager.requestAudioFocus(focusRequest)
        else audioManager.requestAudioFocus(focusListener, AudioManager.STREAM_MUSIC, AudioManager.AUDIOFOCUS_GAIN)
        hasFocus = r == AudioManager.AUDIOFOCUS_REQUEST_GRANTED
    }

    @Suppress("DEPRECATION")
    private fun abandonFocus() {
        hasFocus = false
        resumeOnGain = false
        if (focusRequest != null) audioManager.abandonAudioFocusRequest(focusRequest)
        else audioManager.abandonAudioFocus(focusListener)
    }

    private val observed = mapOf(
        "pause" to MPV.mpvFormat.MPV_FORMAT_FLAG,
        "paused-for-cache" to MPV.mpvFormat.MPV_FORMAT_FLAG,
        "core-idle" to MPV.mpvFormat.MPV_FORMAT_FLAG,
        "eof-reached" to MPV.mpvFormat.MPV_FORMAT_FLAG,
        "seeking" to MPV.mpvFormat.MPV_FORMAT_FLAG,
        "duration" to MPV.mpvFormat.MPV_FORMAT_DOUBLE,
        "time-pos" to MPV.mpvFormat.MPV_FORMAT_DOUBLE,
        "video-params/w" to MPV.mpvFormat.MPV_FORMAT_INT64,
        "video-params/h" to MPV.mpvFormat.MPV_FORMAT_INT64,
        "hwdec-current" to MPV.mpvFormat.MPV_FORMAT_STRING,
        "video-codec" to MPV.mpvFormat.MPV_FORMAT_STRING,
        "sub-text" to MPV.mpvFormat.MPV_FORMAT_STRING,
        "demuxer-cache-time" to MPV.mpvFormat.MPV_FORMAT_DOUBLE,
        "speed" to MPV.mpvFormat.MPV_FORMAT_DOUBLE,
        "cache-speed" to MPV.mpvFormat.MPV_FORMAT_INT64,
        "cache-buffering-state" to MPV.mpvFormat.MPV_FORMAT_INT64,
        "audio-codec" to MPV.mpvFormat.MPV_FORMAT_STRING,
        "sub-text/ass" to MPV.mpvFormat.MPV_FORMAT_STRING,
        "track-list" to MPV.mpvFormat.MPV_FORMAT_NODE,
        "chapter-list" to MPV.mpvFormat.MPV_FORMAT_NODE,
    )

    // Retry state for the vo fallback (see Observer.event).
    @Volatile private var fileLoaded = false
    @Volatile private var fellBack = false
    private var lastUrl: String? = null
    private var lastStart: Double? = null
    private var lastPlay = true

    init {
        // mpv's TLS needs a CA file; the library ships one as an asset.
        val ca = File(context.filesDir, "cacert.pem")
        if (!ca.exists()) {
            runCatching { context.assets.open("cacert.pem").use { i -> ca.outputStream().use { i.copyTo(it) } } }
        }
        // libmpv looks for subfont.ttf in its config dir to draw subtitles (Android has
        // no system font config); the library ships one as an asset.
        val subfont = File(context.filesDir, "subfont.ttf")
        if (!subfont.exists()) {
            runCatching { context.assets.open("subfont.ttf").use { i -> subfont.outputStream().use { i.copyTo(it) } } }
        }
        mpv.setConfigDir(context.filesDir.path)
        mpv.setCacheDir(context.cacheDir.path)
        // mpv's own `fast` preset (cheaper scaling and dithering) suits phones. Pass
        // options["profile"] to use another one, or "none" to skip it.
        val profile = options["profile"] ?: "fast"
        if (profile != "none") mpv.command("apply-profile", profile)

        // Defaults first, caller's options last so they win.
        val cacheBytes = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O_MR1) 64 * 1024 * 1024 else 32 * 1024 * 1024
        opt("vo", "gpu-next")
        opt("hwdec", "auto")
        opt("tls-verify", "yes")
        opt("tls-ca-file", ca.path)
        opt("ytdl", "no")
        opt("msg-level", "all=warn")
        opt("demuxer-max-bytes", "$cacheBytes")
        opt("demuxer-max-back-bytes", "$cacheBytes")
        // Only these protocols may be opened by playlists and sub-requests.
        opt("demuxer-lavf-o", "protocol_whitelist=[file,crypto,data,http,https,tcp,tls]")
        opt("volume-max", "400")
        opt("vd-lavc-film-grain", "cpu")
        opt("sub-use-margins", "yes")
        opt("sub-ass-force-margins", "no")
        opt("sub-margin-y", "24")
        opt("sub-margin-x", "24")
        opt("sub-ass-override", "no")
        options.forEach { (k, v) ->
            when (k) {
                "voFallback", "pip", "profile" -> Unit // plugin options, handled above or elsewhere
                else -> opt(k, v)
            }
        }
        // Keep the core alive after an error so the next loadfile still works.
        mpv.setOptionString("idle", "yes")
        mpv.setOptionString("force-window", "no")
        mpv.addObserver(Observer())
        observed.forEach { (name, fmt) -> mpv.observeProperty(name, fmt) }
    }

    @Volatile private var currentVo = options["vo"] ?: "gpu-next"
    private fun voName() = currentVo

    /** Set an mpv option and say so in the log if mpv refuses it. */
    private fun opt(name: String, value: String) {
        val status = mpv.setOptionString(name, value)
        if (status < 0) Log.w(TAG, "mpv option rejected: $name=$value (status $status)")
    }

    fun exec(block: () -> Unit) {
        if (released.get()) return
        runCatching { worker.execute { if (!released.get()) runCatching(block).onFailure { Log.w(TAG, "mpv call failed", it) } } }
    }

    fun <T> call(block: () -> T?): T? {
        if (released.get()) return null
        return runCatching { worker.submit<T?> { block() }.get() }.getOrNull()
    }

    fun open(url: String, startSeconds: Double?, play: Boolean) = exec {
        fileLoaded = false
        lastUrl = url; lastStart = startSeconds; lastPlay = play
        // Per-file headers etc. are set as options before loadfile by the caller.
        if (startSeconds != null && startSeconds > 0) {
            mpv.command("loadfile", url, "replace", "-1", "start=+%.3f".format(java.util.Locale.US, startSeconds))
        } else {
            mpv.command("loadfile", url, "replace")
        }
        mpv.setPropertyBoolean("pause", !play)
    }

    fun setPause(pause: Boolean) = exec { mpv.setPropertyBoolean("pause", pause) }
    fun seek(seconds: Double) = exec { mpv.command("seek", "%.3f".format(java.util.Locale.US, seconds), "absolute+exact") }
    fun setProperty(name: String, value: String) = exec { mpv.setPropertyString(name, value) }
    fun getProperty(name: String): String? = call { mpv.getPropertyString(name) }
    fun command(args: List<String>) = exec { mpv.command(*args.toTypedArray()) }
    fun setOption(name: String, value: String) = exec { mpv.setOptionString(name, value) }

    // ---- surface -----------------------------------------------------------

    fun createHost(): FrameLayout = Host(context).also { host = it }

    fun detachHost() {
        host = null
        exec { detachSurfaceNow() }
    }

    private fun attach(surface: Surface) = exec {
        mpv.attachSurface(surface)
        surfaceAttached = true
        mpv.setOptionString("force-window", "yes")
        mpv.setPropertyString("vo", voName())
    }

    private fun resize(w: Int, h: Int) = exec { mpv.setPropertyString("android-surface-size", "${w}x$h") }

    private fun detachSurfaceNow() {
        if (!surfaceAttached) return
        surfaceAttached = false
        runCatching {
            try {
                mpv.setPropertyString("vo", "null")
                mpv.setPropertyString("force-window", "no")
            } finally {
                mpv.detachSurface()
            }
        }
    }

    private inner class Host(context: Context) : FrameLayout(context) {
        init {
            // A TextureView, hosted as a texture-layer platform view. The SurfaceView route
            // needs hybrid composition, which stalled Flutter's own drawing in apps with
            // a busy screen on top of the video (frozen controls while mpv kept playing).
            addView(textureView())
        }

        // API 29+: draw into our own SurfaceControl layer so the video goes straight
        // to the compositor instead of through an extra copy.
        private fun surfaceView() = SurfaceView(context).apply {
            holder.addCallback(object : SurfaceHolder.Callback {
                private lateinit var layer: SurfaceControl
                private lateinit var output: Surface

                override fun surfaceCreated(h: SurfaceHolder) {
                    val f = h.surfaceFrame
                    layer = SurfaceControl.Builder()
                        .setName("spyou-mpv video")
                        .setParent(surfaceControl)
                        .setBufferSize(f.width(), f.height())
                        .build()
                    output = Surface(layer)
                    SurfaceControl.Transaction().use { it.setLayer(layer, 1).setVisibility(layer, true).apply() }
                    attach(output)
                }

                override fun surfaceChanged(h: SurfaceHolder, format: Int, w: Int, hh: Int) {
                    SurfaceControl.Transaction().use { it.setBufferSize(layer, w, hh).apply() }
                    resize(w, hh)
                }

                override fun surfaceDestroyed(h: SurfaceHolder) {
                    val oldLayer = layer
                    val oldOutput = output
                    SurfaceControl.Transaction().use { it.reparent(oldLayer, null).apply() }
                    exec { detachSurfaceNow() }
                    oldOutput.release()
                    oldLayer.release()
                }
            })
        }

        private fun textureView() = TextureView(context).apply {
            surfaceTextureListener = object : TextureView.SurfaceTextureListener {
                private lateinit var output: Surface
                override fun onSurfaceTextureAvailable(t: SurfaceTexture, w: Int, h: Int) {
                    output = Surface(t); attach(output); resize(w, h)
                }
                override fun onSurfaceTextureSizeChanged(t: SurfaceTexture, w: Int, h: Int) = resize(w, h)
                override fun onSurfaceTextureDestroyed(t: SurfaceTexture): Boolean {
                    val o = output
                    exec { detachSurfaceNow() }
                    o.release(); t.release()
                    return false
                }
                override fun onSurfaceTextureUpdated(t: SurfaceTexture) = Unit
            }
        }
    }

    // ---- events ------------------------------------------------------------

    private fun send(event: String, name: String? = null, value: Any? = null) {
        if (released.get()) return
        main.post { emit(mapOf("id" to id, "event" to event, "name" to name, "value" to value)) }
    }

    private inner class Observer : MPV.EventObserver {
        override fun eventProperty(property: String) = send("property", property, null)
        override fun eventProperty(property: String, value: Long) = send("property", property, value)
        override fun eventProperty(property: String, value: Boolean) {
            if (property == "pause") {
                paused = value
                if (!value) main.post { if (!released.get()) requestFocus() }
            }
            send("property", property, value)
        }
        override fun eventProperty(property: String, value: String) = send("property", property, value)
        override fun eventProperty(property: String, value: Double) = send("property", property, value)
        // track-list / chapter-list arrive as nodes; Dart parses the JSON.
        override fun eventProperty(property: String, value: MPVNode) = send("property", property, value.toJson())
        override fun event(eventId: Int, data: MPVNode) {
            when (eventId) {
                MPV.mpvEvent.MPV_EVENT_FILE_LOADED -> { fileLoaded = true; send("file-loaded") }
                MPV.mpvEvent.MPV_EVENT_END_FILE -> {
                    val reason = data["reason"]?.asString() ?: "unknown"
                    val error = data["file_error"]?.asString()
                    send("end-file", value = mapOf("reason" to reason, "error" to error))
                    maybeFallBack(reason)
                }
            }
        }
    }

    /**
     * Some devices can't run gpu-next. If the first load fails with an error and
     * the caller named a fallback `vo`, switch to it and retry the same file once.
     */
    private fun maybeFallBack(reason: String) {
        val fallback = options["voFallback"] ?: return
        val url = lastUrl ?: return
        if (reason != "error" || fileLoaded || fellBack || fallback == voName()) return
        fellBack = true
        currentVo = fallback
        send("vo-fallback", value = fallback)
        exec {
            mpv.setPropertyString("vo", fallback)
            open(url, lastStart, lastPlay)
        }
    }

    fun release() {
        if (!released.compareAndSet(false, true)) return
        main.post { abandonFocus() }
        // Runs on the worker so it queues behind any in-flight mpv call.
        runCatching {
            worker.execute {
                detachSurfaceNow()
                runCatching { mpv.close() }
                worker.shutdown()
            }
        }
    }

    private companion object { const val TAG = "SpyouMpv" }
}
