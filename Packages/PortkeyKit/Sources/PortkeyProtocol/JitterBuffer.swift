import Foundation

/// Adaptive playout delay for the phone.
///
/// Frames carry the host's capture time; the phone only knows when they arrive. `offset` tracks the smallest
/// (arrival − capture) seen recently, i.e. the fastest the link has been. Each frame is shown at
/// `capture + offset + delay`, where `delay` follows the recent spread of late arrivals (a high percentile),
/// clamped to [minDelay, maxDelay]. On a clean link delay settles near zero; when frames start arriving late
/// it grows just enough to absorb them, then decays slowly. Frames that would show later than a newer frame's
/// deadline, or more than `maxDelay` late, are presented immediately rather than held.
public final class JitterBuffer {
    public struct Config {
        public var minDelayMs = 0.0
        public var maxDelayMs = 100.0
        public var percentile = 1.0        // follow the worst recent lateness: periodic stalls (AWDL) need the whole stall absorbed
        public var windowFrames = 180        // ~3 s at 60 fps
        public var decayPerFrameMs = 0.05    // how fast the delay shrinks once the link calms down
        public init() {}
    }
    public private(set) var delayMs: Double = 0
    public var config: Config
    private var lateness: [Double] = []      // ms later than the best-case path, per frame
    private var offsetNanos: Int64?
    private var offsetRefreshAt: UInt64 = 0
    private var minRecent: Int64 = .max

    public init(config: Config = Config()) { self.config = config; delayMs = config.minDelayMs }

    /// Returns the local time (same clock as `arrivalNanos`) at which the frame should be displayed.
    public func schedule(captureNanos: UInt64, arrivalNanos: UInt64) -> UInt64 {
        let transit = Int64(bitPattern: arrivalNanos &- captureNanos)   // includes the unknown clock offset
        // best-case transit: minimum over a sliding ~2 s window, so it follows clock drift and route changes
        minRecent = min(minRecent, transit)
        if offsetNanos == nil || arrivalNanos >= offsetRefreshAt {
            offsetNanos = min(offsetNanos.map { $0 + 1_000_000 } ?? minRecent, minRecent)   // allow 1 ms upward drift per window
            minRecent = transit
            offsetRefreshAt = arrivalNanos + 2_000_000_000
        }
        let offset = offsetNanos!
        let lateMs = Double(transit - offset) / 1e6
        lateness.append(max(0, lateMs))
        if lateness.count > config.windowFrames { lateness.removeFirst(lateness.count - config.windowFrames) }

        let sorted = lateness.sorted()
        let target = sorted[min(sorted.count - 1, Int(Double(sorted.count) * config.percentile))]
        if target > delayMs { delayMs = target }                                     // grow at once
        else { delayMs = max(target, delayMs - config.decayPerFrameMs) }             // shrink slowly
        delayMs = min(max(delayMs, config.minDelayMs), config.maxDelayMs)

        let ideal = Int64(bitPattern: captureNanos) + offset + Int64(delayMs * 1e6)
        return UInt64(max(Int64(bitPattern: arrivalNanos), ideal))
    }
}
