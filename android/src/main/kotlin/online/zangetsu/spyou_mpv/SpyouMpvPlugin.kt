package online.zangetsu.spyou_mpv

import android.content.Context
import io.flutter.embedding.engine.plugins.FlutterPlugin
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import io.flutter.view.TextureRegistry

class SpyouMpvPlugin : FlutterPlugin, MethodChannel.MethodCallHandler {
    private lateinit var context: Context
    private lateinit var methods: MethodChannel
    private lateinit var events: EventChannel
    private var sink: EventChannel.EventSink? = null
    private val players = HashMap<Int, MpvPlayer>()
    private var nextId = 1
    private lateinit var textures: TextureRegistry

    override fun onAttachedToEngine(b: FlutterPlugin.FlutterPluginBinding) {
        context = b.applicationContext
        textures = b.textureRegistry
        methods = MethodChannel(b.binaryMessenger, "spyou_mpv").also { it.setMethodCallHandler(this) }
        events = EventChannel(b.binaryMessenger, "spyou_mpv/events").also {
            it.setStreamHandler(object : EventChannel.StreamHandler {
                override fun onListen(args: Any?, s: EventChannel.EventSink?) { sink = s }
                override fun onCancel(args: Any?) { sink = null }
            })
        }
    }

    override fun onDetachedFromEngine(b: FlutterPlugin.FlutterPluginBinding) {
        methods.setMethodCallHandler(null)
        events.setStreamHandler(null)
        players.values.forEach { it.release() }
        players.clear()
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        if (call.method == "create") {
            val opts = (call.argument<Map<String, String>>("options") ?: emptyMap())
            val id = nextId++
            players[id] = MpvPlayer(context, id, opts) { sink?.success(it) }
            result.success(id)
            return
        }
        val p = players[call.argument<Int>("id")]
        if (p == null) { result.error("no_player", "unknown player id", null); return }
        when (call.method) {
            "open" -> {
                // Headers are an mpv option, so set them before loadfile (same thread, in order).
                call.argument<String>("headers")?.let { p.setOption("http-header-fields", it) }
                p.open(call.argument<String>("url")!!, call.argument<Double>("start"), call.argument<Boolean>("play") ?: true)
                result.success(null)
            }
            "createTexture" -> result.success(p.createTexture(textures))
            "setTextureSize" -> { p.setTextureSize(call.argument<Int>("w") ?: 0, call.argument<Int>("h") ?: 0); result.success(null) }
            "releaseTexture" -> { p.releaseTexture(call.argument<Number>("textureId")?.toLong()); result.success(null) }
            "pause" -> { p.setPause(call.argument<Boolean>("pause") ?: true); result.success(null) }
            "seek" -> { p.seek(call.argument<Double>("seconds") ?: 0.0); result.success(null) }
            "setProperty" -> { p.setProperty(call.argument("name")!!, call.argument("value")!!); result.success(null) }
            "getProperty" -> result.success(p.getProperty(call.argument("name")!!))
            "command" -> { p.command(call.argument<List<String>>("args")!!); result.success(null) }
            // Android PiP belongs to the app's Activity, not the plugin.
            "pipSupported" -> result.success(false)
            "pipStart", "pipStop", "pipAuto", "debugGpuLoss" -> result.success(null)
            "dispose" -> { p.release(); players.remove(p.id); result.success(null) }
            else -> result.notImplemented()
        }
    }
}
