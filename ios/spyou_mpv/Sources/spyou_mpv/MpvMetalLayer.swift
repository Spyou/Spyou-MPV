import QuartzCore
import CoreVideo

/// The layer mpv draws into. The patched libmpv looks this object up by the `wid`
/// pointer and calls the two selectors below, so their ObjC names are fixed by that
/// build. The Swift names are ours.
final class MpvMetalLayer: CAMetalLayer {
    weak var pipSink: MpvPip?

    private let lock = NSLock()
    private var consumes = false

    /// While true, mpv skips drawing and only hands frames over (Picture in Picture is up).
    @objc(nuvioPiPConsumesVideo)
    var pipConsumesVideo: Bool {
        get { lock.lock(); defer { lock.unlock() }; return consumes }
        set { lock.lock(); consumes = newValue; lock.unlock() }
    }

    /// Called by libmpv on its render thread for every decoded VideoToolbox frame.
    @objc(nuvioEnqueuePiPFrame:presentationTime:isPictureInPictureFrame:)
    func enqueuePipFrame(_ pixelBuffer: CVPixelBuffer, presentationTime: Double, isPictureInPictureFrame: Bool) {
        pipSink?.submit(pixelBuffer, consuming: isPictureInPictureFrame)
    }
}
