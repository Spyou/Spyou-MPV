import Foundation
import UIKit
import QuartzCore
import Metal
import Libmpv

/// One libmpv instance drawing into a CAMetalLayer (Vulkan on MoltenVK).
/// Every mpv call runs on this player's own serial queue.
final class MpvPlayer {
    let id: Int
    let metalLayer = MpvMetalLayer()
    /// Picture in Picture, only created when the `pip` option is "true".
    private(set) var pip: MpvPip?
    private let pauseLock = NSLock()
    private var pausedFlag = true
    var isPaused: Bool { pauseLock.lock(); defer { pauseLock.unlock() }; return pausedFlag }

    private let options: [String: String]
    private let emit: ([String: Any?]) -> Void
    private let queue: DispatchQueue
    private var mpv: OpaquePointer?
    private var destroyed = false

    // Retry state for the vo fallback.
    private var currentVo: String
    private var fileLoaded = false
    private var fellBack = false
    private var lastUrl: String?
    private var lastStart: Double?
    private var lastPlay = true
    private var observers: [NSObjectProtocol] = []

    // What we need to bring a rebuilt core back to where the old one was (queue only).
    private var lastTimePos = 0.0
    private var remembered: [String: String] = [:]
    private var rememberedCommands: [[String]] = []
    private var restorePlay: Bool?       // set while a rebuilt core is loading
    private var hwdecBeforeBackground: String?
    /// True once the app really went to the background (not just a notification-centre pull-down).
    private var wentToBackground = false

    // GPU-loss recovery. Main thread only, except `sawLossInLog` (queue).
    private var sawLossInLog = false
    private var lossPending = false
    private var recovering = false
    private var gaveUp = false
    private var lossDetectedAt: CFTimeInterval = 0
    private var lossAttempts = 0
    private var lastRecovery: CFTimeInterval = 0
    private var probeWork: DispatchWorkItem?
    private var gpuQueue: MTLCommandQueue?
    private var gpuBuffer: MTLBuffer?
    private static let probeInterval: CFTimeInterval = 0.75
    private static let recoveryDeadline: CFTimeInterval = 60
    private static let recoveryCooldown: CFTimeInterval = 10
    private static let maxAttempts = 3

    private static let observed: [(String, mpv_format)] = [
        ("pause", MPV_FORMAT_FLAG),
        ("paused-for-cache", MPV_FORMAT_FLAG),
        ("core-idle", MPV_FORMAT_FLAG),
        ("eof-reached", MPV_FORMAT_FLAG),
        ("seeking", MPV_FORMAT_FLAG),
        ("duration", MPV_FORMAT_DOUBLE),
        ("time-pos", MPV_FORMAT_DOUBLE),
        ("video-params/w", MPV_FORMAT_INT64),
        ("video-params/h", MPV_FORMAT_INT64),
        ("hwdec-current", MPV_FORMAT_STRING),
        ("video-codec", MPV_FORMAT_STRING),
        ("sub-text", MPV_FORMAT_STRING),
        ("demuxer-cache-time", MPV_FORMAT_DOUBLE),
        ("speed", MPV_FORMAT_DOUBLE),
        ("cache-speed", MPV_FORMAT_INT64),
        ("cache-buffering-state", MPV_FORMAT_INT64),
        ("audio-codec", MPV_FORMAT_STRING),
        ("sub-text/ass", MPV_FORMAT_STRING),
        ("track-list", MPV_FORMAT_NODE),
        ("chapter-list", MPV_FORMAT_NODE),
    ]

    init(id: Int, options: [String: String], emit: @escaping ([String: Any?]) -> Void) {
        self.id = id
        self.options = options
        self.emit = emit
        self.queue = DispatchQueue(label: "spyou-mpv-\(id)")
        self.currentVo = options["vo"] ?? "gpu-next"

        metalLayer.contentsGravity = .resize
        metalLayer.framebufferOnly = true
        metalLayer.backgroundColor = UIColor.black.cgColor
        if #available(iOS 16.0, *) { metalLayer.wantsExtendedDynamicRangeContent = true }
        metalLayer.anchorPoint = .zero
        // Start at screen size. A local file can be ready before the view has sized the layer, and
        // mpv gives up on the picture (sound only) if the layer is empty at that moment.
        resize(bounds: UIScreen.main.bounds, scale: UIScreen.main.scale)

        queue.sync { self.setup() }
        if options["pip"] == "true" { pip = MpvPip(player: self, metalLayer: metalLayer) }
        watchLifecycle()
    }

    // MARK: setup

    private func setup() {
        guard let ctx = mpv_create() else { return }
        mpv = ctx

        // The layer pointer is how mpv finds where to draw.
        var layer = Int64(Int(bitPattern: Unmanaged.passUnretained(metalLayer).toOpaque()))
        mpv_set_option(ctx, "wid", MPV_FORMAT_INT64, &layer)

        // Phones with under 2 GB free get smaller caches and cheaper scaling.
        let lowMemory = os_proc_available_memory() < 2 * 1024 * 1024 * 1024
        let mb = 1024 * 1024
        var defaults: [(String, String)] = [
            ("vo", "gpu-next"),
            ("gpu-api", "vulkan"),
            ("gpu-context", "moltenvk"),
            ("hwdec", "videotoolbox"),
            ("hwdec-software-fallback", "300"),
            ("hwdec-extra-frames", lowMemory ? "1" : "3"),
            ("vulkan-swap-mode", "fifo"),
            ("vulkan-queue-count", "1"),
            ("vulkan-async-compute", "no"),
            ("vulkan-async-transfer", "no"),
            ("ao", "audiounit"),
            ("audio-exclusive", "yes"),
            ("audio-channels", "auto"),
            ("audio-fallback-to-null", "yes"),
            ("volume-max", "200"),
            ("volume", "100"),
            ("volume-gain-max", "12"),
            ("volume-gain", "0"),
            ("video-rotate", "no"),
            ("target-colorspace-hint", "yes"),
            ("tone-mapping", "auto"),
            ("hdr-compute-peak", "yes"),
            ("subs-match-os-language", "yes"),
            ("subs-fallback", "yes"),
            ("sub-ass-override", "no"),
            ("demuxer-max-bytes", "\((lowMemory ? 32 : 64) * mb)"),
            ("demuxer-max-back-bytes", "\((lowMemory ? 8 : 32) * mb)"),
            ("demuxer-lavf-o", "protocol_whitelist=[file,crypto,data,http,https,tcp,tls]"),
            ("msg-level", "all=warn"),
            ("idle", "yes"),
            ("keep-open", "yes"),
        ]
        if lowMemory {
            defaults += [("linear-downscaling", "no"), ("correct-downscaling", "no"), ("dscale", "bilinear")]
        }
        for (k, v) in defaults { opt(ctx, k, v) }
        if let font = Bundle.module.url(forResource: "NotoSans-Regular", withExtension: "ttf", subdirectory: "Fonts") {
            opt(ctx, "sub-fonts-dir", font.deletingLastPathComponent().path)
            opt(ctx, "sub-font", "Noto Sans")
        } else {
            NSLog("[spyou_mpv] bundled subtitle font is missing")
        }
        for (k, v) in options {
            switch k {
            case "voFallback", "pip": break // plugin options, not mpv ones
            case "profile": command(["apply-profile", v])
            default: opt(ctx, k, v)
            }
        }

        mpv_initialize(ctx)
        mpv_request_log_messages(ctx, "warn") // only to spot a lost GPU
        for (name, fmt) in Self.observed { mpv_observe_property(ctx, 0, name, fmt) }

        mpv_set_wakeup_callback(ctx, { raw in
            guard let raw else { return }
            let me = Unmanaged<MpvPlayer>.fromOpaque(raw).takeUnretainedValue()
            me.queue.async { me.drainEvents() }
        }, Unmanaged.passUnretained(self).toOpaque())
    }

    /// Set an mpv option and log it if mpv refuses.
    private func opt(_ ctx: OpaquePointer, _ name: String, _ value: String) {
        let status = mpv_set_option_string(ctx, name, value)
        if status < 0 {
            NSLog("[spyou_mpv] mpv option rejected: %@=%@ (%@)", name, value, String(cString: mpv_error_string(status)))
        }
    }

    // MARK: public calls

    func open(url: String, start: Double?, play: Bool) {
        queue.async {
            self.fileLoaded = false
            self.lastUrl = url; self.lastStart = start; self.lastPlay = play
            self.rememberedCommands.removeAll()
            ["aid", "sid", "secondary-sid"].forEach { self.remembered[$0] = nil }
            self.loadNow(url: url, start: start, play: play)
        }
    }

    private func loadNow(url: String, start: Double?, play: Bool) {
        if let start, start > 0 {
            command(["loadfile", url, "replace", "-1", String(format: "start=+%.3f", start)])
        } else {
            command(["loadfile", url, "replace"])
        }
        setString("pause", play ? "no" : "yes")
    }

    func setPause(_ pause: Bool) { queue.async { self.setString("pause", pause ? "yes" : "no") } }
    func seek(_ seconds: Double) { queue.async { self.command(["seek", String(format: "%.3f", seconds), "absolute+exact"]) } }
    func setProperty(_ name: String, _ value: String) {
        queue.async {
            // Kept so a rebuilt core can get them back. Play state and video track are managed here.
            if name != "pause" && name != "vid" { self.remembered[name] = value }
            self.setString(name, value)
        }
    }
    func setOption(_ name: String, _ value: String) {
        queue.async { if let m = self.mpv { mpv_set_option_string(m, name, value) } }
    }
    func run(_ args: [String]) {
        #if targetEnvironment(simulator)
        // The simulator's fake Metal driver can't allocate the buffer a frame read-back
        // needs, and that aborts the whole app. Real devices are fine.
        if let first = args.first, first.hasPrefix("screenshot") { return }
        #endif
        queue.async {
            if let first = args.first, first == "sub-add" || first == "audio-add" { self.rememberedCommands.append(args) }
            self.command(args)
        }
    }
    func getProperty(_ name: String) -> String? { queue.sync { self.getString(name) } }

    func seekBy(_ seconds: Double) { queue.async { self.command(["seek", String(format: "%.3f", seconds), "relative"]) } }

    func sendPip(_ state: String, detail: String? = nil) { send("pip", name: state, value: detail) }

    func resize(bounds: CGRect, scale: CGFloat) {
        pip?.displayLayer.frame = CGRect(origin: .zero, size: bounds.size)
        metalLayer.contentsScale = scale
        metalLayer.frame = CGRect(origin: .zero, size: bounds.size)
        metalLayer.drawableSize = CGSize(width: bounds.width * scale, height: bounds.height * scale)
    }

    func release() {
        pip?.tearDown()
        observers.forEach(NotificationCenter.default.removeObserver)
        observers.removeAll()
        queue.async {
            guard !self.destroyed, let m = self.mpv else { return }
            self.destroyed = true
            mpv_set_wakeup_callback(m, nil, nil)
            mpv_terminate_destroy(m)
            self.mpv = nil
        }
    }

    // MARK: background / foreground
    // The GPU can't render while the app is in the background, so we stop handing out
    // drawables there (audio keeps going) and resume on return. The video track stays
    // selected throughout: disabling it instead made mpv drop its demuxer cache for the
    // video stream, so returning to the foreground always had to reseek and rebuffer
    // from the network, which is the stall/cache-loss this avoids.

    private func watchLifecycle() {
        let nc = NotificationCenter.default
        observers.append(nc.addObserver(forName: UIApplication.willResignActiveNotification, object: nil, queue: nil) { [weak self] _ in
            self?.queue.async {
                if self?.hwdecBeforeBackground == nil { self?.hwdecBeforeBackground = self?.getString("hwdec-current") }
                self?.sendLifecycle("inactive")
            }
        })
        observers.append(nc.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: nil) { [weak self] _ in
            self?.queue.async { self?.wentToBackground = true; self?.sendLifecycle("background") }
            // Keep drawing if Picture in Picture is up or about to start by itself.
            if let pip = self?.pip, pip.keepsPlaybackAlive || pip.startsAutomatically { return }
            self?.metalLayer.renderingSuspended = true
        })
        observers.append(nc.addObserver(forName: UIApplication.willEnterForegroundNotification, object: nil, queue: nil) { [weak self] _ in
            self?.metalLayer.renderingSuspended = false
        })
        observers.append(nc.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: nil) { [weak self] _ in
            // Picture in Picture can be cancelled by a quick app switch without telling us. If it
            // isn't really up, give the screen its video back, or the picture stays frozen.
            self?.pip?.resyncAfterForeground()
            self?.restoreHardwareDecodingIfLost()
            // The Flutter side only hears pause *changes*; say where we really are, so a button
            // that got out of step with mpv can't stay wrong.
            self?.queue.async { self?.reportRealState() }
            DispatchQueue.main.async { if self?.lossPending == true { self?.scheduleProbe(after: 0) } }
        })
    }

    // MARK: hardware decoding after an interruption
    // A call, Siri or a long background stay can take VideoToolbox away from us. Either the
    // decoder shows up as "no", or it looks fine but frames stop. Turning hwdec off and on
    // again brings it back.

    private func restoreHardwareDecodingIfLost() {
        let configured = options["hwdec"] ?? "videotoolbox"
        guard configured != "no" else { return }
        if pip?.isActive == true { queue.async { self.hwdecBeforeBackground = nil; self.wentToBackground = false }; return }
        queue.async {
            // Only after a real stay in the background. Pulling down the notification centre also
            // ends in "active", but nothing was taken from us, and the frame check below can
            // misfire there (drawing pauses) and restart the decoder for nothing.
            let wasBackground = self.wentToBackground
            self.wentToBackground = false
            let before = self.hwdecBeforeBackground ?? ""
            self.hwdecBeforeBackground = nil
            guard wasBackground else { return }
            guard !before.isEmpty, before != "no" else { return }
            let now = self.getString("hwdec-current") ?? ""
            if now.isEmpty || now == "no" { self.reinitHwdec(configured, why: "decoder lost"); return }
            self.checkFramesAdvance(configured)
        }
    }

    private func checkFramesAdvance(_ configured: String) {
        guard getString("pause") != "yes" else { return }
        let start = Int(getString("estimated-frame-number") ?? "") ?? 0
        queue.asyncAfter(deadline: .now() + 1.2) {
            guard self.mpv != nil, self.getString("pause") != "yes" else { return }
            if ["seeking", "paused-for-cache", "eof-reached"].contains(where: { self.getString($0) == "yes" }) { return }
            let end = Int(self.getString("estimated-frame-number") ?? "") ?? 0
            if end <= start { self.reinitHwdec(configured, why: "frames stopped at \(end)") }
        }
    }

    private func reinitHwdec(_ configured: String, why: String) {
        NSLog("[spyou_mpv] reinitialising hwdec=%@ (%@)", configured, why)
        setString("hwdec", "no")
        setString("hwdec", configured)
    }

    // MARK: lost GPU
    // iOS can take the GPU away (VK_ERROR_DEVICE_LOST); mpv's renderer is then dead for good.
    // We stop it drawing, wait until the GPU answers again, then build a fresh core and
    // reload the same file at the same position with the same settings.

    /// Called on `queue` when mpv logs that the device was lost (also by the test hook).
    private func onDeviceLost() {
        guard !sawLossInLog else { return }
        sawLossInLog = true
        let pos = lastTimePos, playing = !isPaused
        DispatchQueue.main.async { self.handleDeviceLost(position: pos, playing: playing) }
    }

    /// Test hook: pretend mpv reported a lost GPU.
    func simulateGpuLoss() { queue.async { self.onDeviceLost() } }

    private var lossPosition = 0.0
    private var lossPlaying = true

    private func handleDeviceLost(position: Double, playing: Bool) {
        guard !destroyed, !gaveUp, !lossPending, !recovering else { return }
        lossPending = true
        lossDetectedAt = CACurrentMediaTime()
        lossPosition = position
        lossPlaying = playing
        NSLog("[spyou_mpv] GPU device lost at %.1fs; waiting for the GPU", position)
        metalLayer.renderingSuspended = true
        scheduleProbe(after: 0)
    }

    private func scheduleProbe(after delay: CFTimeInterval) {
        probeWork?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.probeStep() }
        probeWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func probeStep() {
        guard lossPending, !recovering, !destroyed else { return }
        if CACurrentMediaTime() - lossDetectedAt > Self.recoveryDeadline { giveUp("the GPU never came back"); return }
        scheduleProbe(after: Self.probeInterval)
        probeGpu { [weak self] ok in
            guard let self, ok, self.lossPending, !self.recovering else { return }
            self.probeWork?.cancel()
            self.rebuild()
        }
    }

    private func probeGpu(_ done: @escaping (Bool) -> Void) {
        if gpuQueue == nil {
            guard let device = metalLayer.device ?? MTLCreateSystemDefaultDevice(),
                  let q = device.makeCommandQueue(),
                  let b = device.makeBuffer(length: 4, options: .storageModePrivate) else { done(false); return }
            gpuQueue = q; gpuBuffer = b
        }
        guard let cb = gpuQueue?.makeCommandBuffer(), let blit = cb.makeBlitCommandEncoder(), let buf = gpuBuffer else {
            done(false); return
        }
        blit.fill(buffer: buf, range: 0..<4, value: 0)
        blit.endEncoding()
        cb.addCompletedHandler { c in
            let ok = c.status == .completed && c.error == nil
            DispatchQueue.main.async { done(ok) }
        }
        cb.commit()
    }

    private func rebuild() {
        let now = CACurrentMediaTime()
        if now - lastRecovery > Self.recoveryCooldown { lossAttempts = 0 }
        guard lossAttempts < Self.maxAttempts else { giveUp("rebuilt \(lossAttempts) times and it keeps failing"); return }
        lossAttempts += 1
        lastRecovery = now
        lossPending = false
        recovering = true
        let pos = lossPosition, play = lossPlaying
        NSLog("[spyou_mpv] GPU is back; rebuilding the player (attempt %d, resume at %.1fs)", lossAttempts, pos)
        queue.async {
            guard !self.destroyed else { return }
            if let m = self.mpv {
                mpv_set_wakeup_callback(m, nil, nil)
                mpv_terminate_destroy(m)
                self.mpv = nil
            }
            self.sawLossInLog = false
            self.fileLoaded = false
            self.setup()
            guard self.mpv != nil, let url = self.lastUrl else {
                DispatchQueue.main.async { self.giveUp("could not create a new player") }
                return
            }
            self.restorePlay = play
            self.metalLayer.renderingSuspended = false
            self.loadNow(url: url, start: pos, play: false)
        }
    }

    /// After the rebuilt core has loaded the file: put back the settings, then play or stay paused.
    private func finishRestore(play: Bool) {
        rememberedCommands.forEach { command($0) }
        remembered.forEach { setString($0.key, $0.value) }
        setString("pause", play ? "no" : "yes")
        DispatchQueue.main.async { self.recovering = false }
    }

    private func giveUp(_ why: String) {
        probeWork?.cancel()
        lossPending = false
        recovering = false
        gaveUp = true
        metalLayer.renderingSuspended = false
        NSLog("[spyou_mpv] GPU recovery abandoned: %@", why)
        send("end-file", value: ["reason": "error", "error": "Video output was lost and could not be restarted."])
    }

    // MARK: mpv helpers (call on `queue`)

    private func command(_ args: [String]) {
        guard let m = mpv else { return }
        var c: [UnsafePointer<CChar>?] = args.map { UnsafePointer(strdup($0)) }
        c.append(nil)
        defer { c.forEach { free(UnsafeMutablePointer(mutating: $0)) } }
        mpv_command(m, &c)
    }

    private func setString(_ name: String, _ value: String) {
        guard let m = mpv else { return }
        mpv_set_property_string(m, name, value)
    }

    private func getString(_ name: String) -> String? {
        guard let m = mpv, let c = mpv_get_property_string(m, name) else { return nil }
        defer { mpv_free(c) }
        return String(cString: c)
    }

    // MARK: lifecycle report

    /// Tells the Flutter side (and its log) about app state changes, with the pause/video state.
    private func sendLifecycle(_ what: String) {
        let paused = getString("pause") ?? "?", vid = getString("vid") ?? "?"
        send("lifecycle", name: what, value: "pause=\(paused) vid=\(vid) hwdec=\(getString("hwdec-current") ?? "?") pip=\(pip?.isActive == true)")
    }

    /// Sends mpv's real pause state again, even though it did not change. mpv only reports
    /// changes, and a player that starts already playing never reports one, so the Flutter side
    /// would keep its "paused" default while the video plays.
    private func sendRealPause() {
        guard let flag = getString("pause") else { return }
        let paused = flag == "yes"
        pauseLock.lock(); pausedFlag = paused; pauseLock.unlock()
        send("property", name: "pause", value: paused)
    }

    private func reportRealState() {
        sendRealPause()
        sendLifecycle("active")
    }

    // MARK: events

    private func send(_ event: String, name: String? = nil, value: Any? = nil) {
        DispatchQueue.main.async { [id, emit] in
            emit(["id": id, "event": event, "name": name, "value": value])
        }
    }

    private func drainEvents() {
        while let m = mpv {
            let ev = mpv_wait_event(m, 0).pointee
            if ev.event_id == MPV_EVENT_NONE { break }
            switch ev.event_id {
            case MPV_EVENT_PROPERTY_CHANGE: onProperty(ev)
            case MPV_EVENT_FILE_LOADED:
                fileLoaded = true
                if let play = restorePlay { restorePlay = nil; finishRestore(play: play) }
                send("file-loaded")
                sendRealPause()
            case MPV_EVENT_LOG_MESSAGE:
                let m = ev.data.assumingMemoryBound(to: mpv_event_log_message.self).pointee
                if let t = m.text, String(cString: t).contains("VK_ERROR_DEVICE_LOST") { onDeviceLost() }
            case MPV_EVENT_END_FILE:
                let e = ev.data.assumingMemoryBound(to: mpv_event_end_file.self).pointee
                let reason: String
                switch e.reason {
                case MPV_END_FILE_REASON_EOF: reason = "eof"
                case MPV_END_FILE_REASON_STOP: reason = "stop"
                case MPV_END_FILE_REASON_ERROR: reason = "error"
                case MPV_END_FILE_REASON_REDIRECT: reason = "redirect"
                default: reason = "quit"
                }
                let err = e.error < 0 ? String(cString: mpv_error_string(e.error)) : nil
                send("end-file", value: ["reason": reason, "error": err])
                maybeFallBack(reason: reason)
            case MPV_EVENT_SHUTDOWN: return
            default: break
            }
        }
    }

    private func onProperty(_ ev: mpv_event) {
        let p = ev.data.assumingMemoryBound(to: mpv_event_property.self).pointee
        let name = String(cString: p.name)
        guard let data = p.data else { send("property", name: name, value: nil); return }
        switch p.format {
        case MPV_FORMAT_FLAG:
            let flag = data.assumingMemoryBound(to: Int32.self).pointee != 0
            if name == "pause" { pauseLock.lock(); pausedFlag = flag; pauseLock.unlock() }
            send("property", name: name, value: flag)
        case MPV_FORMAT_INT64:
            send("property", name: name, value: Int(data.assumingMemoryBound(to: Int64.self).pointee))
        case MPV_FORMAT_DOUBLE:
            let d = data.assumingMemoryBound(to: Double.self).pointee
            if name == "time-pos" { lastTimePos = d }
            send("property", name: name, value: d)
        case MPV_FORMAT_STRING:
            let s = data.assumingMemoryBound(to: UnsafePointer<CChar>?.self).pointee.map { String(cString: $0) }
            send("property", name: name, value: s)
        case MPV_FORMAT_NODE:
            let node = data.assumingMemoryBound(to: mpv_node.self).pointee
            // Same shape as Android: tracks/chapters go to Dart as a JSON string.
            if let obj = Self.nodeToAny(node),
               let json = try? JSONSerialization.data(withJSONObject: obj),
               let text = String(data: json, encoding: .utf8) {
                send("property", name: name, value: text)
            }
        default: break
        }
    }

    private static func nodeToAny(_ n: mpv_node) -> Any? {
        switch n.format {
        case MPV_FORMAT_STRING: return n.u.string.map { String(cString: $0) }
        case MPV_FORMAT_FLAG: return n.u.flag != 0
        case MPV_FORMAT_INT64: return n.u.int64
        case MPV_FORMAT_DOUBLE: return n.u.double_
        case MPV_FORMAT_NODE_ARRAY:
            guard let l = n.u.list?.pointee, let v = l.values else { return [] }
            return (0..<Int(l.num)).map { nodeToAny(v[$0]) ?? NSNull() }
        case MPV_FORMAT_NODE_MAP:
            guard let l = n.u.list?.pointee, let v = l.values, let k = l.keys else { return [:] }
            var out: [String: Any] = [:]
            for i in 0..<Int(l.num) { if let key = k[i] { out[String(cString: key)] = nodeToAny(v[i]) ?? NSNull() } }
            return out
        default: return nil
        }
    }

    /// If the first load fails and the caller named a fallback `vo`, switch and
    /// retry the same file once.
    private func maybeFallBack(reason: String) {
        guard let fallback = options["voFallback"], let url = lastUrl else { return }
        if reason != "error" || fileLoaded || fellBack || fallback == currentVo { return }
        fellBack = true
        currentVo = fallback
        send("vo-fallback", value: fallback)
        setString("vo", fallback)
        loadNow(url: url, start: lastStart, play: lastPlay)
    }
}
