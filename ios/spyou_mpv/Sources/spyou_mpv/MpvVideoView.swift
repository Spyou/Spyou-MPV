import Flutter
import UIKit

/// Hosts the player's Metal layer and keeps it sized to the view.
final class MpvVideoView: UIView {
    private let player: MpvPlayer

    init(player: MpvPlayer) {
        self.player = player
        super.init(frame: .zero)
        backgroundColor = .black
        // PiP's layer sits behind the Metal layer; it needs to be in the tree to work.
        if let d = player.pip?.displayLayer { layer.addSublayer(d) }
        layer.addSublayer(player.metalLayer)
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    override func layoutSubviews() {
        super.layoutSubviews()
        player.resize(bounds: bounds, scale: window?.screen.scale ?? UIScreen.main.scale)
    }

    override func removeFromSuperview() {
        player.pip?.displayLayer.removeFromSuperlayer()
        player.metalLayer.removeFromSuperlayer()
        super.removeFromSuperview()
    }
}

final class MpvPlatformView: NSObject, FlutterPlatformView {
    private let host: MpvVideoView
    init(player: MpvPlayer) { host = MpvVideoView(player: player) }
    func view() -> UIView { host }
}

final class MpvViewFactory: NSObject, FlutterPlatformViewFactory {
    private weak var plugin: SpyouMpvPlugin?
    init(plugin: SpyouMpvPlugin) { self.plugin = plugin }

    func createArgsCodec() -> FlutterMessageCodec & NSObjectProtocol { FlutterStandardMessageCodec.sharedInstance() }

    func create(withFrame frame: CGRect, viewIdentifier viewId: Int64, arguments args: Any?) -> FlutterPlatformView {
        let id = (args as? [String: Any])?["id"] as? Int ?? 0
        return MpvPlatformView(player: plugin!.player(id)!)
    }
}
