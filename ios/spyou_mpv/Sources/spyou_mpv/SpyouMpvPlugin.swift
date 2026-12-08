import Flutter
import UIKit

public class SpyouMpvPlugin: NSObject, FlutterPlugin, FlutterStreamHandler {
    private var players: [Int: MpvPlayer] = [:]
    private var nextId = 1
    private var sink: FlutterEventSink?

    public static func register(with registrar: FlutterPluginRegistrar) {
        let instance = SpyouMpvPlugin()
        let channel = FlutterMethodChannel(name: "spyou_mpv", binaryMessenger: registrar.messenger())
        registrar.addMethodCallDelegate(instance, channel: channel)
        FlutterEventChannel(name: "spyou_mpv/events", binaryMessenger: registrar.messenger())
            .setStreamHandler(instance)
        registrar.register(MpvViewFactory(plugin: instance), withId: "spyou_mpv/view")
    }

    public func onListen(withArguments arguments: Any?, eventSink events: @escaping FlutterEventSink) -> FlutterError? {
        sink = events
        return nil
    }

    public func onCancel(withArguments arguments: Any?) -> FlutterError? {
        sink = nil
        return nil
    }

    func player(_ id: Int) -> MpvPlayer? { players[id] }

    public func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
        let a = call.arguments as? [String: Any] ?? [:]
        if call.method == "create" {
            let opts = (a["options"] as? [String: String]) ?? [:]
            let id = nextId
            nextId += 1
            players[id] = MpvPlayer(id: id, options: opts) { [weak self] in self?.sink?($0) }
            result(id)
            return
        }
        guard let id = a["id"] as? Int, let p = players[id] else {
            result(FlutterError(code: "no_player", message: "unknown player id", details: nil))
            return
        }
        switch call.method {
        case "open":
            if let h = a["headers"] as? String { p.setOption("http-header-fields", h) }
            p.open(url: a["url"] as! String, start: a["start"] as? Double, play: (a["play"] as? Bool) ?? true)
            result(nil)
        case "pause": p.setPause((a["pause"] as? Bool) ?? true); result(nil)
        case "seek": p.seek((a["seconds"] as? Double) ?? 0); result(nil)
        case "setProperty": p.setProperty(a["name"] as! String, a["value"] as! String); result(nil)
        case "getProperty": result(p.getProperty(a["name"] as! String))
        case "command": p.run(a["args"] as! [String]); result(nil)
        case "pipSupported": result(p.pip?.isSupported ?? false)
        case "pipStart": p.pip?.start(); result(nil)
        case "pipStop": p.pip?.stop(); result(nil)
        case "pipAuto": p.pip?.setAutomatic((a["on"] as? Bool) ?? false); result(nil)
        case "debugGpuLoss": p.simulateGpuLoss(); result(nil) // for tests: act as if the GPU was lost
        case "dispose": p.release(); players[id] = nil; result(nil)
        default: result(FlutterMethodNotImplemented)
        }
    }
}
