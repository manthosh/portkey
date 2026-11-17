import Foundation
import ScreenCaptureKit
import VideoToolbox
import PortkeyProtocol

/// ScreenCaptureKit stream of one display → VideoToolbox HEVC (real time, no reordering, speed over quality).
/// Emits parameter sets on every keyframe and AVCC frame data with the capture time.
final class CaptureEncoder: NSObject, SCStreamOutput, @unchecked Sendable {
    var onConfig: ((Data) -> Void)?                          // `.videoConfig` payload
    var onFrame: ((FrameHeader, Data) -> Void)?
    var onError: ((String) -> Void)?
    private(set) var encodeMs: [Double] = []

    private let displayID: CGDirectDisplayID
    private let pixelsWide: Int, pixelsHigh: Int
    private var stream: SCStream?
    private var session: VTCompressionSession?
    private var frameId: UInt32 = 0
    private var forceKey = true
    private let lock = NSLock()
    private let captureQueue = DispatchQueue(label: "portkey.capture", qos: .userInteractive)

    init(displayID: CGDirectDisplayID, pixelsWide: Int, pixelsHigh: Int) {
        self.displayID = displayID; self.pixelsWide = pixelsWide; self.pixelsHigh = pixelsHigh
    }

    func requestKeyframe() { lock.lock(); forceKey = true; lock.unlock() }
    /// target bitrate (bits/s); settable live — the session lowers it when the link can't keep up
    var bitrate = 12_000_000 { didSet { if let s = session { Self.applyBitrate(s, bitrate) } } }
    private static func applyBitrate(_ enc: VTCompressionSession, _ bps: Int) {
        VTSessionSetProperty(enc, key: kVTCompressionPropertyKey_AverageBitRate, value: bps as CFNumber)
        // hard cap: 1.5× the average over any 1 s, so a busy screen (or the lock screen's moving wallpaper) can't burst past the link
        VTSessionSetProperty(enc, key: kVTCompressionPropertyKey_DataRateLimits, value: [bps * 3 / 16, 1] as CFArray)
    }
    func drainEncodeStats() -> [Double] { lock.lock(); defer { encodeMs = []; lock.unlock() }; return encodeMs }

    func start() async throws {
        var s: VTCompressionSession?
        let st = VTCompressionSessionCreate(allocator: nil, width: Int32(pixelsWide), height: Int32(pixelsHigh), codecType: kCMVideoCodecType_HEVC,
                                            encoderSpecification: [kVTVideoEncoderSpecification_EnableLowLatencyRateControl: true] as CFDictionary,
                                            imageBufferAttributes: nil, compressedDataAllocator: nil, outputCallback: nil, refcon: nil,
                                            compressionSessionOut: &s)
        guard st == noErr, let enc = s else { throw NSError(domain: "Portkey", code: Int(st), userInfo: [NSLocalizedDescriptionKey: "HEVC encoder unavailable"]) }
        VTSessionSetProperty(enc, key: kVTCompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        VTSessionSetProperty(enc, key: kVTCompressionPropertyKey_AllowFrameReordering, value: kCFBooleanFalse)
        Self.applyBitrate(enc, bitrate)
        VTSessionSetProperty(enc, key: kVTCompressionPropertyKey_ExpectedFrameRate, value: 60 as CFNumber)
        VTSessionSetProperty(enc, key: kVTCompressionPropertyKey_MaxKeyFrameInterval, value: 1200 as CFNumber)
        VTSessionSetProperty(enc, key: kVTCompressionPropertyKey_PrioritizeEncodingSpeedOverQuality, value: kCFBooleanTrue)
        VTCompressionSessionPrepareToEncodeFrames(enc)
        session = enc

        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        guard let display = content.displays.first(where: { $0.displayID == displayID }) else {
            throw NSError(domain: "Portkey", code: 1, userInfo: [NSLocalizedDescriptionKey: "Screen capture can't see the phone display"])
        }
        let cfg = SCStreamConfiguration()
        cfg.width = pixelsWide; cfg.height = pixelsHigh
        cfg.minimumFrameInterval = CMTime(value: 1, timescale: 60)
        cfg.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
        cfg.queueDepth = 4
        cfg.showsCursor = true
        let sc = SCStream(filter: SCContentFilter(display: display, excludingWindows: []), configuration: cfg, delegate: nil)
        try sc.addStreamOutput(self, type: .screen, sampleHandlerQueue: captureQueue)
        try await sc.startCapture()
        stream = sc
    }

    func stop() {
        let s = stream; stream = nil
        Task { try? await s?.stopCapture() }
        if let enc = session { VTCompressionSessionCompleteFrames(enc, untilPresentationTimeStamp: .invalid); VTCompressionSessionInvalidate(enc) }
        session = nil
    }

    func stream(_ s: SCStream, didOutputSampleBuffer sb: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, let enc = session,
              let att = (CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]])?.first,
              let raw = att[.status] as? Int, SCFrameStatus(rawValue: raw) == .complete,
              let px = CMSampleBufferGetImageBuffer(sb) else { return }
        let captured = monotonicNanos()
        lock.lock(); let key = forceKey; forceKey = false; frameId &+= 1; let id = frameId; lock.unlock()
        let props = key ? [kVTEncodeFrameOptionKey_ForceKeyFrame: true] as CFDictionary : nil
        VTCompressionSessionEncodeFrame(enc, imageBuffer: px, presentationTimeStamp: CMSampleBufferGetPresentationTimeStamp(sb),
                                        duration: .invalid, frameProperties: props, infoFlagsOut: nil) { [weak self] status, _, out in
            guard let self, status == noErr, let out else { return }
            self.lock.lock(); self.encodeMs.append(Double(monotonicNanos() - captured) / 1e6); self.lock.unlock()
            self.emit(out, captured: captured, id: id)
        }
    }

    private func emit(_ sb: CMSampleBuffer, captured: UInt64, id: UInt32) {
        let att = (CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: false) as? [[CFString: Any]])?.first
        let isKey = !((att?[kCMSampleAttachmentKey_NotSync] as? Bool) ?? false)
        guard let bb = CMSampleBufferGetDataBuffer(sb) else { return }
        var len = 0; var ptr: UnsafeMutablePointer<CChar>?
        guard CMBlockBufferGetDataPointer(bb, atOffset: 0, lengthAtOffsetOut: nil, totalLengthOut: &len, dataPointerOut: &ptr) == noErr, let ptr else { return }
        if isKey, let fd = CMSampleBufferGetFormatDescription(sb) {
            var count = 0, w = ByteWriter()
            CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(fd, parameterSetIndex: 0, parameterSetPointerOut: nil, parameterSetSizeOut: nil,
                                                               parameterSetCountOut: &count, nalUnitHeaderLengthOut: nil)
            for i in 0 ..< count {
                var p: UnsafePointer<UInt8>?; var n = 0
                CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(fd, parameterSetIndex: i, parameterSetPointerOut: &p, parameterSetSizeOut: &n,
                                                                   parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil)
                if let p { w.u32(UInt32(n)); w.bytes(Data(bytes: p, count: n)) }
            }
            onConfig?(w.data)
        }
        onFrame?(FrameHeader(frameId: id, captureNanos: captured, isKeyframe: isKey), Data(bytes: ptr, count: len))
    }
}
