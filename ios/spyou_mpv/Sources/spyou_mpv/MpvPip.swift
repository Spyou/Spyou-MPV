import AVKit
import CoreMedia
import UIKit

/// Picture in Picture for the mpv player.
///
/// While PiP is up, libmpv stops drawing to the Metal layer and hands each decoded
/// frame (a CVPixelBuffer) to `submit`. We wrap it and give it to an
/// AVSampleBufferDisplayLayer, which is what iOS PiP can show. Needs
/// hwdec=videotoolbox: software-decoded frames are never offered.
final class MpvPip: NSObject, AVPictureInPictureControllerDelegate, AVPictureInPictureSampleBufferPlaybackDelegate {
    let displayLayer = AVSampleBufferDisplayLayer()

    private weak var player: MpvPlayer?
    private weak var metalLayer: MpvMetalLayer?
    private var controller: AVPictureInPictureController?
    private let frameQueue = DispatchQueue(label: "spyou-mpv.pip", qos: .userInitiated)
    private var format: CMVideoFormatDescription?
    private var lastPrime: CFTimeInterval = 0

    private(set) var isActive = false
    private(set) var isStarting = false

    var isSupported: Bool { controller != nil }
    /// True when the app leaving the foreground should start PiP on its own.
    var startsAutomatically: Bool { controller?.canStartPictureInPictureAutomaticallyFromInline == true }
    var keepsPlaybackAlive: Bool { isStarting || isActive }

    init(player: MpvPlayer, metalLayer: MpvMetalLayer) {
        self.player = player
        self.metalLayer = metalLayer
        super.init()

        displayLayer.videoGravity = .resizeAspect
        var timebase: CMTimebase?
        CMTimebaseCreateWithSourceClock(allocator: kCFAllocatorDefault,
                                       sourceClock: CMClockGetHostTimeClock(), timebaseOut: &timebase)
        if let timebase {
            CMTimebaseSetTime(timebase, time: CMClockGetTime(CMClockGetHostTimeClock()))
            CMTimebaseSetRate(timebase, rate: 1)
            displayLayer.controlTimebase = timebase
        }

        guard AVPictureInPictureController.isPictureInPictureSupported() else { return }
        // PiP needs a playback audio session or iOS refuses to start it.
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback)
        try? AVAudioSession.sharedInstance().setActive(true)

        let source = AVPictureInPictureController.ContentSource(
            sampleBufferDisplayLayer: displayLayer, playbackDelegate: self)
        controller = AVPictureInPictureController(contentSource: source)
        controller?.delegate = self
        metalLayer.pipSink = self
    }

    /// Back in the foreground: if the system says Picture in Picture is not showing, make sure we
    /// are not still holding the video back for it.
    func resyncAfterForeground() {
        DispatchQueue.main.async {
            guard let c = self.controller, !c.isPictureInPictureActive else { return }
            self.isStarting = false
            self.isActive = false
            self.metalLayer?.pipConsumesVideo = false
        }
    }

    func setAutomatic(_ on: Bool) { controller?.canStartPictureInPictureAutomaticallyFromInline = on }

    func start() {
        DispatchQueue.main.async {
            guard let c = self.controller, !c.isPictureInPictureActive else { return }
            self.isStarting = true
            self.metalLayer?.pipConsumesVideo = true
            c.startPictureInPicture()
        }
    }

    func stop() {
        DispatchQueue.main.async { self.controller?.stopPictureInPicture() }
    }

    func tearDown() {
        metalLayer?.pipSink = nil
        metalLayer?.pipConsumesVideo = false
        controller = nil
        frameQueue.async { self.flush() }
    }

    // MARK: frames (called on libmpv's render thread)

    func submit(_ pixelBuffer: CVPixelBuffer, consuming: Bool) {
        // Outside PiP keep the layer primed with a recent frame (twice a second) so
        // PiP has a picture the moment it starts. Inside PiP every frame goes through.
        let now = CACurrentMediaTime()
        if !consuming {
            if now - lastPrime < 0.5 { return }
            lastPrime = now
        }
        frameQueue.async { [weak self] in self?.enqueue(pixelBuffer) }
    }

    private func enqueue(_ pixelBuffer: CVPixelBuffer) {
        if format == nil || !CMVideoFormatDescriptionMatchesImageBuffer(format!, imageBuffer: pixelBuffer) {
            var f: CMVideoFormatDescription?
            CMVideoFormatDescriptionCreateForImageBuffer(allocator: nil, imageBuffer: pixelBuffer, formatDescriptionOut: &f)
            format = f
        }
        guard let format else { return }

        var timing = CMSampleTimingInfo(
            duration: .invalid,
            presentationTimeStamp: CMClockGetTime(CMClockGetHostTimeClock()),
            decodeTimeStamp: .invalid)
        var sample: CMSampleBuffer?
        CMSampleBufferCreateReadyWithImageBuffer(
            allocator: nil, imageBuffer: pixelBuffer, formatDescription: format,
            sampleTiming: &timing, sampleBufferOut: &sample)
        guard let sample else { return }

        // Show it now; we are not scheduling against a timeline.
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true),
           CFArrayGetCount(attachments) > 0 {
            let dict = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0), to: CFMutableDictionary.self)
            CFDictionarySetValue(dict,
                Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
        }

        if #available(iOS 17.0, *) {
            let r = displayLayer.sampleBufferRenderer
            if r.status == .failed { r.flush() }
            if r.isReadyForMoreMediaData { r.enqueue(sample) }
        } else {
            if displayLayer.status == .failed { displayLayer.flush() }
            if displayLayer.isReadyForMoreMediaData { displayLayer.enqueue(sample) }
        }
    }

    private func flush() {
        if #available(iOS 17.0, *) {
            displayLayer.sampleBufferRenderer.flush(removingDisplayedImage: true, completionHandler: nil)
        } else {
            displayLayer.flushAndRemoveImage()
        }
    }

    // MARK: AVPictureInPictureControllerDelegate

    func pictureInPictureControllerWillStartPictureInPicture(_ c: AVPictureInPictureController) {
        isStarting = true
        metalLayer?.pipConsumesVideo = true
    }

    func pictureInPictureControllerDidStartPictureInPicture(_ c: AVPictureInPictureController) {
        isStarting = false
        isActive = true
        player?.sendPip("started")
    }

    func pictureInPictureController(_ c: AVPictureInPictureController,
                                    failedToStartPictureInPictureWithError error: Error) {
        isStarting = false
        isActive = false
        metalLayer?.pipConsumesVideo = false
        player?.sendPip("error", detail: error.localizedDescription)
    }

    func pictureInPictureController(_ c: AVPictureInPictureController,
                                    restoreUserInterfaceForPictureInPictureStopWithCompletionHandler done: @escaping (Bool) -> Void) {
        // The user tapped "back to app". Dart can bring its player screen forward.
        player?.sendPip("restore")
        done(true)
    }

    func pictureInPictureControllerDidStopPictureInPicture(_ c: AVPictureInPictureController) {
        isStarting = false
        isActive = false
        metalLayer?.pipConsumesVideo = false
        frameQueue.async { self.flush() }
        player?.sendPip("stopped")
    }

    // MARK: AVPictureInPictureSampleBufferPlaybackDelegate

    func pictureInPictureController(_ c: AVPictureInPictureController, setPlaying playing: Bool) {
        player?.setPause(!playing)
    }

    func pictureInPictureControllerTimeRangeForPlayback(_ c: AVPictureInPictureController) -> CMTimeRange {
        // Live-style range: PiP shows play/pause and skip buttons, no scrubber.
        CMTimeRange(start: .zero, duration: .positiveInfinity)
    }

    func pictureInPictureControllerIsPlaybackPaused(_ c: AVPictureInPictureController) -> Bool {
        player?.isPaused ?? true
    }

    func pictureInPictureController(_ c: AVPictureInPictureController, didTransitionToRenderSize newRenderSize: CMVideoDimensions) {}

    func pictureInPictureController(_ c: AVPictureInPictureController, skipByInterval skipInterval: CMTime,
                                    completion completionHandler: @escaping () -> Void) {
        player?.seekBy(CMTimeGetSeconds(skipInterval))
        completionHandler()
    }
}
