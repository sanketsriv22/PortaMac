//  Connection to a PortaMac host: handshake, video, status, latency, screenshots, recording.

import AVFoundation
import CoreMedia
import Network
import UIKit

struct SavedHost: Codable, Identifiable, Hashable {
    var id = UUID()
    var name: String
    var address: String     // Tailscale MagicDNS name or 100.x.y.z
    var port: UInt16 = PortaMac.defaultPort
    var pin: String
}

struct ShareItem: Identifiable {
    let id = UUID()
    let items: [Any]
}

final class RemoteSession: ObservableObject {
    enum State: Equatable { case idle, connecting, connected, failed(String) }

    @Published private(set) var state: State = .idle
    @Published private(set) var hostName = ""
    @Published private(set) var displaySize = CGSize(width: 1512, height: 982)   // Mac points
    @Published private(set) var videoSize = CGSize.zero
    @Published private(set) var muted = false
    @Published private(set) var latencyMs: Int?
    @Published private(set) var isRecording = false
    @Published var shareItem: ShareItem?

    let video = VideoPipeline()
    private var conn: FramedConnection?
    private let netQueue = DispatchQueue(label: "portamac.net", qos: .userInteractive)
    private var pingTimer: Timer?

    init() {
        video.onNeedKeyframe = { [weak self] in self?.send(Frame.encode(.requestKeyframe)) }
        video.onVideoSize = { [weak self] size in DispatchQueue.main.async { self?.videoSize = size } }
    }

    // MARK: Connect / disconnect

    func connect(to host: SavedHost, maxLongSide: Int, bitrateMbps: Int) {
        disconnect()
        state = .connecting
        hostName = host.name

        let deviceName = UIDevice.current.name
        let c = FramedConnection(host: host.address.trimmingCharacters(in: .whitespaces), port: host.port, queue: netQueue)
        conn = c
        c.onReady = { [weak c] in
            let hello = HelloRequest(pin: host.pin, clientName: deviceName,
                                     maxLongSide: maxLongSide, bitrateMbps: bitrateMbps)
            c?.send(Frame.json(.hello, hello))
        }
        c.onMessage = { [weak self] type, payload in self?.handle(type, payload) }
        c.onClose = { [weak self, weak c] err in
            DispatchQueue.main.async {
                guard let self, self.conn === c else { return }
                self.cleanup()
                if case .failed = self.state { return }
                if self.state == .connecting {
                    self.state = .failed(Self.describe(err) ?? "Could not reach the Mac. Is Tailscale on and PortaMac Host running?")
                } else {
                    self.state = .failed(Self.describe(err) ?? "Connection closed")
                }
            }
        }
        c.start()

        // Give up if the handshake takes too long.
        DispatchQueue.main.asyncAfter(deadline: .now() + 12) { [weak self, weak c] in
            guard let self, let c, self.conn === c, self.state == .connecting else { return }
            self.state = .failed("Timed out. Check that Tailscale is connected on both devices.")
            self.cleanup()
        }
    }

    func disconnect() {
        cleanup()
        state = .idle
    }

    private func cleanup() {
        pingTimer?.invalidate()
        pingTimer = nil
        if isRecording { stopRecording() }
        conn?.cancel()
        conn = nil
        latencyMs = nil
        video.reset()
    }

    private static func describe(_ err: Error?) -> String? {
        guard let err else { return nil }
        if let nw = err as? NWError {
            switch nw {
            case .posix(let code) where code == .ECONNREFUSED:
                return "Connection refused. Is PortaMac Host running on the Mac?"
            case .posix(let code) where code == .ETIMEDOUT || code == .EHOSTUNREACH || code == .ENETUNREACH:
                return "Mac unreachable. Check Tailscale on both devices."
            case .dns:
                return "Unknown host name. Use the Mac's Tailscale name or 100.x address."
            default: break
            }
        }
        return err.localizedDescription
    }

    // MARK: Sending (callable from any thread)

    func send(_ data: Data) {
        conn?.send(data)
    }

    func command(_ c: HostCommand) { send(Msg.command(c)) }

    func requestKeyframe() { send(Frame.encode(.requestKeyframe)) }

    // MARK: Receiving (net queue)

    private func handle(_ rawType: UInt8, _ payload: Data) {
        guard let type = MsgType(rawValue: rawType) else { return }
        switch type {
        case .videoFrame:
            video.handleFrame(payload)
        case .videoFormat:
            video.handleFormat(payload)
        case .helloAck:
            guard let ack = try? JSONDecoder().decode(HelloResponse.self, from: payload) else { return }
            DispatchQueue.main.async {
                if ack.ok {
                    self.state = .connected
                    self.hostName = ack.hostName
                    if ack.displayWidth > 0 {
                        self.displaySize = CGSize(width: ack.displayWidth, height: ack.displayHeight)
                    }
                    self.startPinging()
                } else {
                    self.state = .failed(ack.reason ?? "Rejected by host")
                    self.cleanup()
                }
            }
        case .status:
            if let s = try? JSONDecoder().decode(HostStatus.self, from: payload) {
                DispatchQueue.main.async { self.muted = s.muted }
            }
        case .screenshot:
            if let img = UIImage(data: payload) {
                DispatchQueue.main.async { self.shareItem = ShareItem(items: [img]) }
            }
        case .pong:
            var r = ByteReader(payload)
            if let t = r.u64() {
                let now = DispatchTime.now().uptimeNanoseconds
                let ms = Int((now &- t) / 1_000_000)
                DispatchQueue.main.async { self.latencyMs = ms }
            }
        default:
            break
        }
    }

    private func startPinging() {
        pingTimer?.invalidate()
        pingTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            self?.send(Msg.ping(DispatchTime.now().uptimeNanoseconds))
        }
        send(Msg.ping(DispatchTime.now().uptimeNanoseconds))
    }

    // MARK: Recording

    func startRecording() {
        guard !isRecording else { return }
        video.startRecording()
        isRecording = true
        requestKeyframe()   // recordings must begin on a keyframe
    }

    func stopRecording() {
        guard isRecording else { return }
        isRecording = false
        video.stopRecording { [weak self] url in
            guard let url else { return }
            DispatchQueue.main.async { self?.shareItem = ShareItem(items: [url]) }
        }
    }
}

// MARK: - Video

/// Turns received H.264 into CMSampleBuffers and hands them to an
/// AVSampleBufferDisplayLayer (hardware decode + display). Runs on the net queue.
final class VideoPipeline {
    let displayLayer = AVSampleBufferDisplayLayer()
    var onNeedKeyframe: (() -> Void)?
    var onVideoSize: ((CGSize) -> Void)?

    private let lock = NSLock()
    private var format: CMVideoFormatDescription?
    private var waitingForKeyframe = true
    private var recorder: Recorder?
    private var wantsRecording = false

    init() {
        displayLayer.videoGravity = .resizeAspect
        displayLayer.backgroundColor = UIColor.black.cgColor
    }

    func reset() {
        lock.lock(); defer { lock.unlock() }
        format = nil
        waitingForKeyframe = true
        displayLayer.sampleBufferRenderer.flush(removingDisplayedImage: true, completionHandler: nil)
    }

    func handleFormat(_ payload: Data) {
        var r = ByteReader(payload)
        guard let count = r.u8(), count > 0 else { return }
        var sets: [Data] = []
        for _ in 0 ..< count {
            guard let len = r.u16(), let d = r.bytes(Int(len)) else { return }
            sets.append(Data(d))
        }

        let buffers: [UnsafeMutablePointer<UInt8>] = sets.map { d in
            let p = UnsafeMutablePointer<UInt8>.allocate(capacity: d.count)
            d.copyBytes(to: p, count: d.count)
            return p
        }
        defer { buffers.forEach { $0.deallocate() } }
        let pointers: [UnsafePointer<UInt8>] = buffers.map { UnsafePointer($0) }
        let sizes = sets.map { $0.count }

        var fmt: CMFormatDescription?
        let status = CMVideoFormatDescriptionCreateFromH264ParameterSets(
            allocator: kCFAllocatorDefault, parameterSetCount: sets.count,
            parameterSetPointers: pointers, parameterSetSizes: sizes,
            nalUnitHeaderLength: 4, formatDescriptionOut: &fmt)
        guard status == noErr, let fmt else { return }

        lock.lock()
        let changed = format.map { !CMFormatDescriptionEqual($0, otherFormatDescription: fmt) } ?? true
        if changed { format = fmt }
        lock.unlock()

        if changed {
            let dims = CMVideoFormatDescriptionGetDimensions(fmt)
            onVideoSize?(CGSize(width: Int(dims.width), height: Int(dims.height)))
        }
    }

    func handleFrame(_ payload: Data) {
        var r = ByteReader(payload)
        guard let keyByte = r.u8(), let pts = r.u64() else { return }
        let isKey = keyByte != 0
        let nal = r.rest()

        lock.lock()
        let fmt = format
        if !isKey && waitingForKeyframe { lock.unlock(); return }
        if isKey { waitingForKeyframe = false }
        lock.unlock()
        guard let fmt, !nal.isEmpty else { return }

        guard let sample = Self.makeSample(nal, format: fmt, pts: pts) else { return }

        lock.lock()
        if wantsRecording && recorder == nil && isKey {
            recorder = try? Recorder(format: fmt)
        }
        let rec = recorder
        lock.unlock()
        rec?.append(sample, isKeyframe: isKey)

        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true),
           CFArrayGetCount(attachments) > 0 {
            let dict = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0), to: CFMutableDictionary.self)
            CFDictionarySetValue(dict,
                                 Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                                 Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
        }

        let renderer = displayLayer.sampleBufferRenderer
        if renderer.status == .failed || renderer.requiresFlushToResumeDecoding {
            // e.g. after the app was backgrounded: flush and resync on a keyframe.
            renderer.flush()
            lock.lock(); waitingForKeyframe = true; lock.unlock()
            onNeedKeyframe?()
            return
        }
        renderer.enqueue(sample)
    }

    private static func makeSample(_ data: Data, format: CMVideoFormatDescription, pts: UInt64) -> CMSampleBuffer? {
        let length = data.count
        var block: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: length,
                                                 blockAllocator: kCFAllocatorDefault, customBlockSource: nil,
                                                 offsetToData: 0, dataLength: length,
                                                 flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &block) == noErr,
              let block else { return nil }
        let copied = data.withUnsafeBytes { raw -> OSStatus in
            guard let base = raw.baseAddress else { return -1 }
            return CMBlockBufferReplaceDataBytes(with: base, blockBuffer: block, offsetIntoDestination: 0, dataLength: length)
        }
        guard copied == noErr else { return nil }

        var timing = CMSampleTimingInfo(duration: .invalid,
                                        presentationTimeStamp: CMTime(value: CMTimeValue(pts), timescale: 1_000_000),
                                        decodeTimeStamp: .invalid)
        var size = length
        var sample: CMSampleBuffer?
        guard CMSampleBufferCreateReady(allocator: kCFAllocatorDefault, dataBuffer: block, formatDescription: format,
                                        sampleCount: 1, sampleTimingEntryCount: 1, sampleTimingArray: &timing,
                                        sampleSizeEntryCount: 1, sampleSizeArray: &size, sampleBufferOut: &sample) == noErr
        else { return nil }
        return sample
    }

    // MARK: Recording

    func startRecording() {
        lock.lock(); wantsRecording = true; lock.unlock()
    }

    func stopRecording(_ done: @escaping (URL?) -> Void) {
        lock.lock()
        wantsRecording = false
        let rec = recorder
        recorder = nil
        lock.unlock()
        guard let rec else { done(nil); return }
        rec.finish(done)
    }
}

/// Writes the received H.264 stream straight into a .mov (no re-encoding).
final class Recorder {
    let url: URL
    private let writer: AVAssetWriter
    private let input: AVAssetWriterInput
    private var started = false

    init(format: CMFormatDescription) throws {
        let stamp = ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: ":", with: "-")
        url = FileManager.default.temporaryDirectory.appendingPathComponent("PortaMac-\(stamp).mov")
        writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        input = AVAssetWriterInput(mediaType: .video, outputSettings: nil, sourceFormatHint: format)
        input.expectsMediaDataInRealTime = true
        writer.add(input)
    }

    func append(_ sample: CMSampleBuffer, isKeyframe: Bool) {
        if !started {
            guard isKeyframe else { return }
            guard writer.startWriting() else { return }
            writer.startSession(atSourceTime: sample.presentationTimeStamp)
            started = true
        }
        if input.isReadyForMoreMediaData { input.append(sample) }
    }

    func finish(_ done: @escaping (URL?) -> Void) {
        guard started else { writer.cancelWriting(); done(nil); return }
        input.markAsFinished()
        writer.finishWriting { [self] in
            done(writer.status == .completed ? url : nil)
        }
    }
}
