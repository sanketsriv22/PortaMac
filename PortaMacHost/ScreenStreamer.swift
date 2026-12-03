//  Captures the main display with ScreenCaptureKit and encodes it to
//  low-latency H.264 with VideoToolbox's hardware encoder.

import AppKit
import CoreMedia
import ScreenCaptureKit
import VideoToolbox

final class ScreenStreamer: NSObject, SCStreamOutput, SCStreamDelegate {
    /// H.264 parameter sets (SPS, PPS). Sent before every keyframe.
    var onFormat: (([Data]) -> Void)?
    /// AVCC-formatted frame data, keyframe flag, presentation time in microseconds.
    var onFrame: ((Data, Bool, UInt64) -> Void)?
    /// Return true when the network is backed up and frames should be skipped.
    var shouldDrop: (() -> Bool)?
    var onError: ((Error) -> Void)?

    /// Bounds of the streamed display in global CoreGraphics coordinates (points, top-left origin).
    private(set) var displayBounds: CGRect = .zero
    private(set) var displayID: CGDirectDisplayID = CGMainDisplayID()

    private let captureQueue = DispatchQueue(label: "portamac.capture", qos: .userInteractive)
    private var stream: SCStream?
    private var filter: SCContentFilter?
    private var encoder: VTCompressionSession?
    private var forceKeyframe = true
    private var lastPixelBuffer: CVPixelBuffer?
    private var lastPTS: CMTime = .zero
    private var outputSize: CGSize = .zero

    // MARK: Lifecycle

    func start(maxLongSide: Int, bitrateMbps: Int) async throws {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        let mainID = CGMainDisplayID()
        guard let display = content.displays.first(where: { $0.displayID == mainID }) ?? content.displays.first else {
            throw NSError(domain: "PortaMac", code: 1, userInfo: [NSLocalizedDescriptionKey: "No display found"])
        }
        displayID = display.displayID
        displayBounds = CGDisplayBounds(display.displayID)

        let scale = NSScreen.screens.first(where: {
            ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value == display.displayID
        })?.backingScaleFactor ?? 2

        var w = Double(display.width) * scale
        var h = Double(display.height) * scale
        let longSide = max(w, h)
        if longSide > Double(maxLongSide) {
            let f = Double(maxLongSide) / longSide
            w *= f; h *= f
        }
        let width = Int(w) & ~1, height = Int(h) & ~1   // encoder wants even dimensions
        outputSize = CGSize(width: width, height: height)

        try makeEncoder(width: width, height: height, bitrateMbps: bitrateMbps)

        let filter = SCContentFilter(display: display, excludingWindows: [])
        self.filter = filter
        let config = SCStreamConfiguration()
        config.width = width
        config.height = height
        config.minimumFrameInterval = CMTime(value: 1, timescale: 60)
        config.queueDepth = 4
        config.showsCursor = true
        config.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        config.colorSpaceName = CGColorSpace.sRGB

        let stream = SCStream(filter: filter, configuration: config, delegate: self)
        try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: captureQueue)
        try await stream.startCapture()
        self.stream = stream
    }

    func stop() {
        let s = stream
        stream = nil
        Task { try? await s?.stopCapture() }
        captureQueue.async { [weak self] in
            guard let self else { return }
            if let enc = self.encoder {
                VTCompressionSessionCompleteFrames(enc, untilPresentationTimeStamp: .invalid)
                VTCompressionSessionInvalidate(enc)
            }
            self.encoder = nil
            self.lastPixelBuffer = nil
        }
    }

    /// Forces the next frame to be a keyframe. If the screen is idle (no new
    /// frames coming from ScreenCaptureKit) the last frame is re-encoded.
    func requestKeyframe() {
        captureQueue.async { [weak self] in
            guard let self else { return }
            self.forceKeyframe = true
            if let pb = self.lastPixelBuffer {
                let pts = CMTimeAdd(self.lastPTS, CMTime(value: 1, timescale: 600))
                self.encode(pb, pts: pts)
            }
        }
    }

    /// Full-resolution PNG of the streamed display.
    func screenshotPNG() async throws -> Data {
        guard let filter else { throw NSError(domain: "PortaMac", code: 2) }
        let config = SCStreamConfiguration()
        let scale = Int(filter.pointPixelScale)
        config.width = Int(filter.contentRect.width) * max(scale, 1)
        config.height = Int(filter.contentRect.height) * max(scale, 1)
        config.showsCursor = true
        let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
        let rep = NSBitmapImageRep(cgImage: image)
        guard let png = rep.representation(using: .png, properties: [:]) else { throw NSError(domain: "PortaMac", code: 3) }
        return png
    }

    // MARK: Encoder

    private func makeEncoder(width: Int, height: Int, bitrateMbps: Int) throws {
        var session: VTCompressionSession?
        let lowLatency: [CFString: Any] = [
            kVTVideoEncoderSpecification_EnableLowLatencyRateControl: kCFBooleanTrue as Any,
        ]
        var status = VTCompressionSessionCreate(allocator: nil, width: Int32(width), height: Int32(height),
                                                codecType: kCMVideoCodecType_H264,
                                                encoderSpecification: lowLatency as CFDictionary,
                                                imageBufferAttributes: nil, compressedDataAllocator: nil,
                                                outputCallback: nil, refcon: nil, compressionSessionOut: &session)
        if status != noErr || session == nil {
            // Fall back to a regular (still hardware where available) encoder.
            status = VTCompressionSessionCreate(allocator: nil, width: Int32(width), height: Int32(height),
                                                codecType: kCMVideoCodecType_H264, encoderSpecification: nil,
                                                imageBufferAttributes: nil, compressedDataAllocator: nil,
                                                outputCallback: nil, refcon: nil, compressionSessionOut: &session)
        }
        guard status == noErr, let session else {
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(status),
                          userInfo: [NSLocalizedDescriptionKey: "Could not create H.264 encoder (\(status))"])
        }

        func set(_ key: CFString, _ value: Any) { VTSessionSetProperty(session, key: key, value: value as CFTypeRef) }
        set(kVTCompressionPropertyKey_RealTime, kCFBooleanTrue as Any)
        set(kVTCompressionPropertyKey_ProfileLevel, kVTProfileLevel_H264_ConstrainedHigh_AutoLevel)
        set(kVTCompressionPropertyKey_AllowFrameReordering, kCFBooleanFalse as Any)
        set(kVTCompressionPropertyKey_AverageBitRate, NSNumber(value: bitrateMbps * 1_000_000))
        set(kVTCompressionPropertyKey_ExpectedFrameRate, NSNumber(value: 60))
        set(kVTCompressionPropertyKey_MaxKeyFrameInterval, NSNumber(value: 600))
        set(kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration, NSNumber(value: 10))
        set(kVTCompressionPropertyKey_PrioritizeEncodingSpeedOverQuality, kCFBooleanTrue as Any)
        VTCompressionSessionPrepareToEncodeFrames(session)
        encoder = session
    }

    private func encode(_ pixelBuffer: CVPixelBuffer, pts: CMTime) {
        guard let encoder else { return }
        var props: CFDictionary?
        if forceKeyframe {
            props = [kVTEncodeFrameOptionKey_ForceKeyFrame: kCFBooleanTrue] as CFDictionary
            forceKeyframe = false
        }
        lastPTS = pts
        VTCompressionSessionEncodeFrame(encoder, imageBuffer: pixelBuffer, presentationTimeStamp: pts,
                                        duration: .invalid, frameProperties: props, infoFlagsOut: nil) { [weak self] status, _, sample in
            self?.handleEncoded(status: status, sample: sample)
        }
    }

    private func handleEncoded(status: OSStatus, sample: CMSampleBuffer?) {
        guard status == noErr, let sample, let block = sample.dataBuffer else { return }

        let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[CFString: Any]]
        let notSync = (attachments?.first?[kCMSampleAttachmentKey_NotSync] as? Bool) ?? false
        let isKeyframe = !notSync

        if isKeyframe, let fmt = sample.formatDescription {
            var count = 0
            CMVideoFormatDescriptionGetH264ParameterSetAtIndex(fmt, parameterSetIndex: 0, parameterSetPointerOut: nil,
                                                               parameterSetSizeOut: nil, parameterSetCountOut: &count,
                                                               nalUnitHeaderLengthOut: nil)
            var sets: [Data] = []
            for i in 0 ..< count {
                var ptr: UnsafePointer<UInt8>?
                var size = 0
                if CMVideoFormatDescriptionGetH264ParameterSetAtIndex(fmt, parameterSetIndex: i, parameterSetPointerOut: &ptr,
                                                                      parameterSetSizeOut: &size, parameterSetCountOut: nil,
                                                                      nalUnitHeaderLengthOut: nil) == noErr, let ptr {
                    sets.append(Data(bytes: ptr, count: size))
                }
            }
            onFormat?(sets)
        }

        let length = CMBlockBufferGetDataLength(block)
        var data = Data(count: length)
        let copyStatus = data.withUnsafeMutableBytes { raw -> OSStatus in
            guard let base = raw.baseAddress else { return -1 }
            return CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: length, destination: base)
        }
        guard copyStatus == noErr else { return }

        let seconds = sample.presentationTimeStamp.seconds
        let pts = UInt64(max(0, seconds.isFinite ? seconds : 0) * 1_000_000)
        onFrame?(data, isKeyframe, pts)
    }

    // MARK: SCStreamOutput

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, sampleBuffer.isValid, let pixelBuffer = sampleBuffer.imageBuffer else { return }

        // Only encode frames that actually contain new content.
        guard let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
              let rawStatus = attachments.first?[.status] as? Int,
              let frameStatus = SCFrameStatus(rawValue: rawStatus),
              frameStatus == .complete else { return }

        lastPixelBuffer = pixelBuffer

        if shouldDrop?() == true {
            // Network is behind: skip this frame and resync with a keyframe later.
            forceKeyframe = true
            return
        }
        encode(pixelBuffer, pts: sampleBuffer.presentationTimeStamp)
    }

    // MARK: SCStreamDelegate

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        onError?(error)
    }
}
