//  PortaMac Host — menu-bar app that lets the PortaMac iPhone app control this Mac.

import AppKit
import ApplicationServices
import ServiceManagement
import SwiftUI

@main
struct PortaMacHostApp: App {
    @StateObject private var server = HostServer()
    @StateObject private var permissions = Permissions()

    var body: some Scene {
        MenuBarExtra {
            HostMenu(server: server, permissions: permissions)
        } label: {
            Image(systemName: server.connectedClient == nil ? "laptopcomputer" : "laptopcomputer.and.iphone")
        }
        .menuBarExtraStyle(.window)
    }
}

struct HostMenu: View {
    @ObservedObject var server: HostServer
    @ObservedObject var permissions: Permissions
    @State private var launchAtLogin = SMAppService.mainApp.status == .enabled

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Circle().fill(server.isListening ? .green : .red).frame(width: 8, height: 8)
                Text("PortaMac").font(.headline)
                Spacer()
                Text(server.isListening ? "Listening" : "Stopped").foregroundStyle(.secondary).font(.caption)
            }

            if let client = server.connectedClient {
                HStack {
                    Label("Connected: \(client)", systemImage: "iphone")
                    Spacer()
                    Button("Disconnect") { server.disconnectClient() }
                }
            }

            GroupBox {
                VStack(alignment: .leading, spacing: 6) {
                    row("Address", HostServer.tailscaleAddress() ?? "Tailscale not running")
                    row("Name", ProcessInfo.processInfo.hostName)
                    row("Port", "\(server.port)")
                    HStack {
                        Text("PIN").foregroundStyle(.secondary)
                        Spacer()
                        Text(server.pin).font(.system(.title3, design: .monospaced)).textSelection(.enabled)
                        Button { server.regeneratePIN() } label: { Image(systemName: "arrow.clockwise") }
                            .buttonStyle(.borderless).help("New PIN")
                    }
                }
            }

            if !permissions.screenRecording || !permissions.accessibility {
                GroupBox("Permissions needed") {
                    VStack(alignment: .leading, spacing: 6) {
                        permissionRow("Screen Recording", granted: permissions.screenRecording) { permissions.requestScreenRecording() }
                        permissionRow("Accessibility", granted: permissions.accessibility) { permissions.requestAccessibility() }
                        Text("After granting Screen Recording, quit and reopen PortaMac.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
            }

            Toggle("Allow non-Tailscale connections (LAN)", isOn: $server.allowNonTailscale)
            Toggle("Launch at login", isOn: $launchAtLogin)
                .onChange(of: launchAtLogin) { _, on in
                    do {
                        if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
                    } catch { launchAtLogin = !on }
                }

            if let err = server.lastError {
                Text(err).font(.caption).foregroundStyle(.red)
            }

            Divider()
            HStack {
                Button(server.isListening ? "Restart" : "Start") { server.start() }
                Spacer()
                Button("Quit") { NSApplication.shared.terminate(nil) }
            }
        }
        .padding(14)
        .frame(width: 320)
        .onAppear {
            permissions.refresh()
        }
    }

    private func row(_ k: String, _ v: String) -> some View {
        HStack {
            Text(k).foregroundStyle(.secondary)
            Spacer()
            Text(v).textSelection(.enabled).lineLimit(1).truncationMode(.middle)
        }
    }

    private func permissionRow(_ name: String, granted: Bool, action: @escaping () -> Void) -> some View {
        HStack {
            Image(systemName: granted ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                .foregroundStyle(granted ? .green : .orange)
            Text(name)
            Spacer()
            if !granted { Button("Grant", action: action) }
        }
    }
}

@MainActor
final class Permissions: ObservableObject {
    @Published var screenRecording = CGPreflightScreenCaptureAccess()
    @Published var accessibility = AXIsProcessTrusted()
    private var timer: Timer?

    init() {
        // Poll so the menu updates after the user flips switches in System Settings.
        timer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refresh() }
        }
    }

    func refresh() {
        screenRecording = CGPreflightScreenCaptureAccess()
        accessibility = AXIsProcessTrusted()
    }

    func requestScreenRecording() {
        if !CGRequestScreenCaptureAccess() {
            NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")!)
        }
    }

    func requestAccessibility() {
        let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        if !AXIsProcessTrustedWithOptions(opts) {
            NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!)
        }
    }
}
