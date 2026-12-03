//  PortaMac wire protocol — shared by the Mac host and the iPhone client.
//
//  Every message on the TCP stream is framed as:
//
//      [ type: UInt8 ][ length: UInt32 big-endian ][ payload: length bytes ]
//
//  The connection is expected to run over Tailscale (WireGuard), which already
//  encrypts and authenticates peers. The host additionally requires a pairing
//  PIN in the first message.

import Foundation

public enum PortaMac {
    public static let protocolVersion: UInt16 = 1
    public static let defaultPort: UInt16 = 7420
    public static let headerSize = 5
    public static let maxPayload = 32 * 1024 * 1024
}

// MARK: - Message types

public enum MsgType: UInt8 {
    // client -> host
    case hello          = 0x01   // JSON HelloRequest
    case mouseMoveRel   = 0x10   // f32 dx, f32 dy  (points)
    case mouseMoveAbs   = 0x11   // f32 x, f32 y    (0...1 normalized on the streamed display)
    case mouseButton    = 0x12   // u8 button, u8 down, u8 clickCount
    case scroll         = 0x13   // f32 dx, f32 dy  (pixels)
    case key            = 0x20   // u16 macKeyCode, u8 down, u32 modifierFlags
    case text           = 0x21   // UTF-8 text to type
    case command        = 0x30   // u8 HostCommand
    case requestKeyframe = 0x31  // empty
    case ping           = 0x40   // u64 client timestamp (ns)

    // host -> client
    case helloAck       = 0x81   // JSON HelloResponse
    case videoFormat    = 0x82   // u8 count, then [u16 len, bytes] parameter sets (H.264 SPS, PPS)
    case videoFrame     = 0x83   // u8 isKeyframe, u64 ptsMicros, AVCC NAL data
    case status         = 0x84   // JSON HostStatus
    case screenshot     = 0x85   // PNG bytes
    case pong           = 0xC0   // u64 echoed client timestamp
}

public enum MouseButton: UInt8 { case left = 0, right = 1, middle = 2 }

public enum HostCommand: UInt8 {
    case missionControl = 1
    case launchpad      = 2
    case appExpose      = 3
    case spaceLeft      = 4
    case spaceRight     = 5
    case toggleMute     = 6
    case screenshot     = 7
    case showDesktop    = 8
}

/// Modifier bits sent with key events. Values intentionally match
/// CGEventFlags so the host can pass them through directly.
public struct KeyModifiers: OptionSet, Hashable {
    public let rawValue: UInt32
    public init(rawValue: UInt32) { self.rawValue = rawValue }
    public static let shift   = KeyModifiers(rawValue: 0x0002_0000)
    public static let control = KeyModifiers(rawValue: 0x0004_0000)
    public static let option  = KeyModifiers(rawValue: 0x0008_0000)
    public static let command = KeyModifiers(rawValue: 0x0010_0000)
    public static let fn      = KeyModifiers(rawValue: 0x0080_0000)
}

// MARK: - JSON payloads

public struct HelloRequest: Codable {
    public var version: UInt16
    public var pin: String
    public var clientName: String
    public var maxLongSide: Int?   // optional cap on stream resolution (pixels)
    public var bitrateMbps: Int?
    public init(version: UInt16 = PortaMac.protocolVersion, pin: String, clientName: String,
                maxLongSide: Int? = nil, bitrateMbps: Int? = nil) {
        self.version = version; self.pin = pin; self.clientName = clientName
        self.maxLongSide = maxLongSide; self.bitrateMbps = bitrateMbps
    }
}

public struct HelloResponse: Codable {
    public var ok: Bool
    public var reason: String?
    public var hostName: String
    public var displayWidth: Int    // points
    public var displayHeight: Int   // points
    public init(ok: Bool, reason: String? = nil, hostName: String, displayWidth: Int, displayHeight: Int) {
        self.ok = ok; self.reason = reason; self.hostName = hostName
        self.displayWidth = displayWidth; self.displayHeight = displayHeight
    }
}

public struct HostStatus: Codable {
    public var muted: Bool
    public init(muted: Bool) { self.muted = muted }
}

// MARK: - Binary helpers

public struct ByteWriter {
    public private(set) var data = Data()
    public init() {}
    public mutating func u8(_ v: UInt8) { data.append(v) }
    public mutating func u16(_ v: UInt16) { var b = v.bigEndian; withUnsafeBytes(of: &b) { data.append(contentsOf: $0) } }
    public mutating func u32(_ v: UInt32) { var b = v.bigEndian; withUnsafeBytes(of: &b) { data.append(contentsOf: $0) } }
    public mutating func u64(_ v: UInt64) { var b = v.bigEndian; withUnsafeBytes(of: &b) { data.append(contentsOf: $0) } }
    public mutating func f32(_ v: Float) { u32(v.bitPattern) }
    public mutating func bytes(_ d: Data) { data.append(d) }
}

public struct ByteReader {
    private let data: Data
    private var offset: Int
    public init(_ data: Data) { self.data = data; self.offset = data.startIndex }
    public var remaining: Int { data.endIndex - offset }

    private mutating func take(_ n: Int) -> Data? {
        guard n >= 0, remaining >= n else { return nil }
        let slice = data[offset ..< offset + n]
        offset += n
        return slice
    }
    private mutating func int<T: FixedWidthInteger>(_: T.Type) -> T? {
        guard let d = take(MemoryLayout<T>.size) else { return nil }
        var v: T = 0
        for byte in d { v = (v << 8) | T(byte) }
        return v
    }
    public mutating func u8() -> UInt8? { int(UInt8.self) }
    public mutating func u16() -> UInt16? { int(UInt16.self) }
    public mutating func u32() -> UInt32? { int(UInt32.self) }
    public mutating func u64() -> UInt64? { int(UInt64.self) }
    public mutating func f32() -> Float? { u32().map { Float(bitPattern: $0) } }
    public mutating func bytes(_ n: Int) -> Data? { take(n) }
    public mutating func rest() -> Data { take(remaining) ?? Data() }
}

public enum Frame {
    public static func encode(_ type: MsgType, _ payload: Data = Data()) -> Data {
        var w = ByteWriter()
        w.u8(type.rawValue)
        w.u32(UInt32(payload.count))
        w.bytes(payload)
        return w.data
    }

    public static func json<T: Encodable>(_ type: MsgType, _ value: T) -> Data {
        encode(type, (try? JSONEncoder().encode(value)) ?? Data())
    }

    /// Parses a 5-byte header. Returns nil if malformed or oversized.
    public static func header(_ d: Data) -> (type: UInt8, length: Int)? {
        guard d.count == PortaMac.headerSize else { return nil }
        var r = ByteReader(d)
        guard let t = r.u8(), let len = r.u32(), Int(len) <= PortaMac.maxPayload else { return nil }
        return (t, Int(len))
    }
}

// MARK: - Convenience builders (client side)

public enum Msg {
    public static func mouseMoveRel(_ dx: Float, _ dy: Float) -> Data {
        var w = ByteWriter(); w.f32(dx); w.f32(dy); return Frame.encode(.mouseMoveRel, w.data)
    }
    public static func mouseMoveAbs(_ x: Float, _ y: Float) -> Data {
        var w = ByteWriter(); w.f32(x); w.f32(y); return Frame.encode(.mouseMoveAbs, w.data)
    }
    public static func mouseButton(_ b: MouseButton, down: Bool, clickCount: Int = 1) -> Data {
        var w = ByteWriter(); w.u8(b.rawValue); w.u8(down ? 1 : 0); w.u8(UInt8(clamping: clickCount))
        return Frame.encode(.mouseButton, w.data)
    }
    public static func scroll(_ dx: Float, _ dy: Float) -> Data {
        var w = ByteWriter(); w.f32(dx); w.f32(dy); return Frame.encode(.scroll, w.data)
    }
    public static func key(_ code: UInt16, down: Bool, modifiers: KeyModifiers = []) -> Data {
        var w = ByteWriter(); w.u16(code); w.u8(down ? 1 : 0); w.u32(modifiers.rawValue)
        return Frame.encode(.key, w.data)
    }
    public static func text(_ s: String) -> Data { Frame.encode(.text, Data(s.utf8)) }
    public static func command(_ c: HostCommand) -> Data { Frame.encode(.command, Data([c.rawValue])) }
    public static func ping(_ t: UInt64) -> Data { var w = ByteWriter(); w.u64(t); return Frame.encode(.ping, w.data) }
}
