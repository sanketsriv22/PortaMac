//  TCP server: accepts one PortaMac client at a time (Tailscale peers only by
//  default), checks the pairing PIN, then streams the screen and injects input.

import AppKit
import Network
import ScreenCaptureKit

@MainActor
final class HostServer: ObservableObject {
    @Published private(set) var isListening = false
    @Published private(set) var connectedClient: String?
    @Published private(set) var lastError: String?
    @Published var pin: String {
        didSet { UserDefaults.standard.set(pin, forKey: "pin") }
    }
    @Published var allowNonTailscale: Bool {
        didSet { UserDefaults.standard.set(allowNonTailscale, forKey: "allowNonTailscale") }
    }
    @Published var port: UInt16 {
        didSet { UserDefaults.standard.set(Int(port), forKey: "port") }
    }

    private var listener: NWListener?
    private var session: ClientSession?
    private let queue = DispatchQueue(label: "portamac.server", qos: .userInteractive)

    // brute-force protection
    private var failedAttempts = 0
    private var lockedUntil = Date.distantPast

    init() {
        let d = UserDefaults.standard
        pin = d.string(forKey: "pin") ?? HostServer.newPIN()
        allowNonTailscale = d.bool(forKey: "allowNonTailscale")
        let p = d.integer(forKey: "port")
        port = p > 0 ? UInt16(p) : PortaMac.defaultPort
        UserDefaults.standard.set(pin, forKey: "pin")
        start()
    }

    static func newPIN() -> String { String(format: "%06d", Int.random(in: 0 ... 999_999)) }

    func regeneratePIN() {
        pin = Self.newPIN()
        disconnectClient()
    }

    // MARK: Listener

    func start() {
        stop()
        do {
            let l = try NWListener(using: FramedConnection.tcpParameters(),
                                   on: NWEndpoint.Port(rawValue: port) ?? 7420)
            l.newConnectionHandler = { [weak self] conn in
                Task { @MainActor in self?.accept(conn) }
            }
            l.stateUpdateHandler = { [weak self] state in
                Task { @MainActor in
                    switch state {
                    case .ready: self?.isListening = true; self?.lastError = nil
                    case .failed(let e): self?.isListening = false; self?.lastError = "Listener failed: \(e)"
                    case .cancelled: self?.isListening = false
                    default: break
                    }
                }
            }
            l.start(queue: queue)
            listener = l
        } catch {
            lastError = "Could not listen on port \(port): \(error.localizedDescription)"
        }
    }

    func stop() {
        listener?.cancel()
        listener = nil
        disconnectClient()
        isListening = false
    }

    func disconnectClient() {
        session?.close()
        session = nil
        connectedClient = nil
    }

    private func accept(_ conn: NWConnection) {
        guard allowNonTailscale || Self.isTailscaleOrLoopback(conn.endpoint) else {
            NSLog("PortaMac: rejected non-Tailscale connection from \(conn.endpoint)")
            conn.cancel()
            return
        }
        let s = ClientSession(connection: FramedConnection(conn, queue: queue), queue: queue)
        s.authenticate = { [weak self] hello in
            guard let self else { return "Server unavailable" }
            return await self.check(hello)
        }
        s.onAuthenticated = { [weak self, weak s] name in
            guard let self, let s else { return }
            // Only one client at a time: newest wins.
            if let old = self.session, old !== s { old.close() }
            self.session = s
            self.connectedClient = name
        }
        s.onClosed = { [weak self, weak s] in
            guard let self else { return }
            if self.session === s {
                self.session = nil
                self.connectedClient = nil
            }
        }
        s.start()
    }

    /// Returns nil if the hello is accepted, otherwise a reason string.
    private func check(_ hello: HelloRequest) -> String? {
        if Date() < lockedUntil { return "Too many wrong PINs. Try again in a minute." }
        if hello.version != PortaMac.protocolVersion {
            return "Version mismatch (host \(PortaMac.protocolVersion), client \(hello.version)). Update both apps."
        }
        guard hello.pin == pin else {
            failedAttempts += 1
            if failedAttempts >= 5 { lockedUntil = Date().addingTimeInterval(60); failedAttempts = 0 }
            return "Wrong PIN"
        }
        failedAttempts = 0
        return nil
    }

    // MARK: Address helpers

    static func isTailscaleOrLoopback(_ endpoint: NWEndpoint) -> Bool {
        guard case let .hostPort(host, _) = endpoint else { return false }
        switch host {
        case .ipv4(let a):
            return a.isLoopback || isTailscaleV4(a)
        case .ipv6(let a):
            if a.isLoopback { return true }
            if let v4 = a.asIPv4 { return v4.isLoopback || isTailscaleV4(v4) }
            let b = [UInt8](a.rawValue)
            // Tailscale ULA range fd7a:115c:a1e0::/48
            return b.count == 16 && b[0] == 0xFD && b[1] == 0x7A && b[2] == 0x11 && b[3] == 0x5C && b[4] == 0xA1 && b[5] == 0xE0
        default:
            return false
        }
    }

    static func isTailscaleV4(_ a: IPv4Address) -> Bool {
        let b = [UInt8](a.rawValue)
        return b.count == 4 && b[0] == 100 && (b[1] & 0xC0) == 64   // 100.64.0.0/10
    }

    /// This Mac's Tailscale IPv4 address, if Tailscale is running.
    static func tailscaleAddress() -> String? {
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return nil }
        defer { freeifaddrs(ifaddr) }
        for ptr in sequence(first: first, next: { $0.pointee.ifa_next }) {
            guard let sa = ptr.pointee.ifa_addr, sa.pointee.sa_family == UInt8(AF_INET) else { continue }
            var addr = sa.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr }
            let bytes = withUnsafeBytes(of: &addr) { Array($0) }
            if bytes[0] == 100 && (bytes[1] & 0xC0) == 64 {
                return bytes.map(String.init).joined(separator: ".")
            }
        }
        return nil
    }
}

// MARK: - One connected client

final class ClientSession {
    private let conn: FramedConnection
    private let queue: DispatchQueue
    private let streamer = ScreenStreamer()
    private let injector = InputInjector()
    private var authenticated = false
    private var closed = false

    var authenticate: ((HelloRequest) async -> String?)?
    var onAuthenticated: (@MainActor (String) -> Void)?
    var onClosed: (@MainActor () -> Void)?

    init(connection: FramedConnection, queue: DispatchQueue) {
        self.conn = connection
        self.queue = queue
    }

    func start() {
        conn.onMessage = { [weak self] type, payload in self?.handle(type, payload) }
        conn.onClose = { [weak self] _ in self?.teardown() }
        conn.start()
        // Drop connections that never authenticate.
        queue.asyncAfter(deadline: .now() + 10) { [weak self] in
            guard let self, !self.authenticated else { return }
            self.close()
        }
    }

    func close() {
        conn.cancel()
        queue.async { [weak self] in self?.teardown() }
    }

    private func teardown() {
        guard !closed else { return }
        closed = true
        streamer.stop()
        injector.releaseAll()
        let cb = onClosed
        Task { @MainActor in cb?() }
    }

    // MARK: Messages

    private func handle(_ rawType: UInt8, _ payload: Data) {
        guard let type = MsgType(rawValue: rawType) else { return }
        if !authenticated {
            guard type == .hello else { close(); return }
            handleHello(payload)
            return
        }
        var r = ByteReader(payload)
        switch type {
        case .mouseMoveRel:
            if let dx = r.f32(), let dy = r.f32() { injector.moveRelative(dx: CGFloat(dx), dy: CGFloat(dy)) }
        case .mouseMoveAbs:
            if let x = r.f32(), let y = r.f32() { injector.moveAbsolute(nx: CGFloat(x), ny: CGFloat(y)) }
        case .mouseButton:
            if let b = r.u8(), let down = r.u8(), let count = r.u8(), let button = MouseButton(rawValue: b) {
                injector.button(button, down: down != 0, clickCount: Int(count))
            }
        case .scroll:
            if let dx = r.f32(), let dy = r.f32() { injector.scroll(dx: CGFloat(dx), dy: CGFloat(dy)) }
        case .key:
            if let code = r.u16(), let down = r.u8(), let flags = r.u32() {
                injector.key(code: code, down: down != 0, flags: flags)
            }
        case .text:
            if let s = String(data: payload, encoding: .utf8) { injector.type(s) }
        case .command:
            if let c = r.u8().flatMap(HostCommand.init(rawValue:)) { run(c) }
        case .requestKeyframe:
            streamer.requestKeyframe()
        case .ping:
            if let t = r.u64() { var w = ByteWriter(); w.u64(t); conn.send(Frame.encode(.pong, w.data)) }
        default:
            break
        }
    }

    private func handleHello(_ payload: Data) {
        guard let hello = try? JSONDecoder().decode(HelloRequest.self, from: payload) else { close(); return }
        guard let authenticate else { close(); return }
        Task {
            let rejection: String? = await authenticate(hello)
            let bounds = CGDisplayBounds(CGMainDisplayID())
            let host = Host.current().localizedName ?? "Mac"
            if let rejection {
                conn.send(Frame.json(.helloAck, HelloResponse(ok: false, reason: rejection, hostName: host,
                                                             displayWidth: 0, displayHeight: 0)))
                queue.asyncAfter(deadline: .now() + 0.5) { [weak self] in self?.close() }
                return
            }
            let muted = SystemControls.isMuted()
            queue.sync {
                // Mark authenticated before the client can possibly reply to the ack.
                self.authenticated = true
                conn.send(Frame.json(.helloAck, HelloResponse(ok: true, hostName: host,
                                                             displayWidth: Int(bounds.width), displayHeight: Int(bounds.height))))
                conn.send(Frame.json(.status, HostStatus(muted: muted)))
            }
            let name = hello.clientName
            let cb = onAuthenticated
            await MainActor.run { cb?(name) }
            await startStreaming(maxLongSide: min(max(hello.maxLongSide ?? 2560, 640), 4096),
                                 bitrate: min(max(hello.bitrateMbps ?? 16, 2), 80))
        }
    }

    private func startStreaming(maxLongSide: Int, bitrate: Int) async {
        streamer.onFormat = { [weak self] sets in
            var w = ByteWriter()
            w.u8(UInt8(sets.count))
            for s in sets { w.u16(UInt16(s.count)); w.bytes(s) }
            self?.conn.send(Frame.encode(.videoFormat, w.data))
        }
        streamer.onFrame = { [weak self] data, key, pts in
            var w = ByteWriter()
            w.u8(key ? 1 : 0)
            w.u64(pts)
            w.bytes(data)
            self?.conn.send(Frame.encode(.videoFrame, w.data))
        }
        // If more than a few frames are queued in the socket, skip frames.
        streamer.shouldDrop = { [weak self] in (self?.conn.inFlight ?? 0) > 4 }
        streamer.onError = { [weak self] err in
            NSLog("PortaMac: capture stopped: \(err)")
            self?.close()
        }
        do {
            try await streamer.start(maxLongSide: maxLongSide, bitrateMbps: bitrate)
            injector.displayBounds = streamer.displayBounds
        } catch {
            NSLog("PortaMac: could not start capture: \(error)")
            close()
        }
    }

    // MARK: Commands

    private func run(_ c: HostCommand) {
        switch c {
        case .missionControl:
            SystemControls.openSystemApp(["Mission Control"])
        case .launchpad:
            SystemControls.openSystemApp(["Launchpad", "Apps"])
        case .appExpose:
            injector.tap(code: 125, flags: .maskControl)   // ⌃↓
        case .spaceLeft:
            injector.tap(code: 123, flags: .maskControl)   // ⌃←
        case .spaceRight:
            injector.tap(code: 124, flags: .maskControl)   // ⌃→
        case .showDesktop:
            injector.tap(code: 103)                        // F11
        case .toggleMute:
            let muted = SystemControls.toggleMute()
            conn.send(Frame.json(.status, HostStatus(muted: muted)))
        case .screenshot:
            Task {
                if let png = try? await streamer.screenshotPNG() {
                    conn.send(Frame.encode(.screenshot, png))
                }
            }
        }
    }
}

// MARK: - System helpers

enum SystemControls {
    static func openSystemApp(_ names: [String]) {
        for name in names {
            for dir in ["/System/Applications", "/Applications"] {
                let url = URL(fileURLWithPath: "\(dir)/\(name).app")
                if FileManager.default.fileExists(atPath: url.path) {
                    DispatchQueue.main.async { NSWorkspace.shared.open(url) }
                    return
                }
            }
        }
    }

    /// NSAppleScript must run on the main thread.
    @discardableResult
    private static func applescript(_ source: String) -> NSAppleEventDescriptor? {
        let run = { () -> NSAppleEventDescriptor? in
            var err: NSDictionary?
            return NSAppleScript(source: source)?.executeAndReturnError(&err)
        }
        return Thread.isMainThread ? run() : DispatchQueue.main.sync(execute: run)
    }

    static func isMuted() -> Bool {
        applescript("output muted of (get volume settings)")?.booleanValue ?? false
    }

    static func toggleMute() -> Bool {
        let now = !isMuted()
        applescript("set volume output muted \(now)")
        return now
    }
}
