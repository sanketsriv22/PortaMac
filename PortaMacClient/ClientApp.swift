//  PortaMac — free, open-source remote trackpad, keyboard and screen for your Mac over Tailscale.

import SwiftUI

@main
struct PortaMacApp: App {
    @StateObject private var session = RemoteSession()

    var body: some Scene {
        WindowGroup {
            RootView(session: session)
                .preferredColorScheme(.dark)
        }
    }
}

struct RootView: View {
    @ObservedObject var session: RemoteSession

    var body: some View {
        if session.state == .connected {
            SessionView(session: session)
        } else {
            ConnectView(session: session)
        }
    }
}

// MARK: - Saved hosts

final class HostStore: ObservableObject {
    @Published var hosts: [SavedHost] = [] { didSet { save() } }
    private let key = "savedHosts"

    init() {
        if let d = UserDefaults.standard.data(forKey: key),
           let h = try? JSONDecoder().decode([SavedHost].self, from: d) { hosts = h }
    }
    private func save() {
        if let d = try? JSONEncoder().encode(hosts) { UserDefaults.standard.set(d, forKey: key) }
    }
    func upsert(_ h: SavedHost) {
        if let i = hosts.firstIndex(where: { $0.id == h.id }) { hosts[i] = h } else { hosts.append(h) }
    }
}

struct ConnectView: View {
    @ObservedObject var session: RemoteSession
    @StateObject private var store = HostStore()
    @State private var editing: SavedHost?
    @AppStorage("maxLongSide") private var maxLongSide = 2560
    @AppStorage("bitrateMbps") private var bitrateMbps = 16
    @AppStorage("trackpadSpeed") private var trackpadSpeed = 1.6
    @AppStorage("naturalScroll") private var naturalScroll = true

    var body: some View {
        NavigationStack {
            List {
                statusSection

                Section {
                    if store.hosts.isEmpty {
                        Text("Add your Mac to get started.").foregroundStyle(.secondary)
                    }
                    ForEach(store.hosts) { host in
                        Button { connect(host) } label: {
                            HStack {
                                Image(systemName: "laptopcomputer").font(.title2).frame(width: 36)
                                VStack(alignment: .leading) {
                                    Text(host.name).font(.headline)
                                    Text("\(host.address):\(host.port)").font(.caption).foregroundStyle(.secondary)
                                }
                                Spacer()
                                if session.state == .connecting && session.hostName == host.name { ProgressView() }
                            }
                        }
                        .foregroundStyle(.primary)
                        .swipeActions {
                            Button(role: .destructive) { store.hosts.removeAll { $0.id == host.id } } label: { Label("Delete", systemImage: "trash") }
                            Button { editing = host } label: { Label("Edit", systemImage: "pencil") }.tint(.blue)
                        }
                    }
                } header: { Text("Macs") }

                Section("Quality") {
                    Picker("Resolution", selection: $maxLongSide) {
                        Text("1920 px").tag(1920)
                        Text("2560 px").tag(2560)
                        Text("3456 px (native)").tag(3456)
                    }
                    Stepper("Bitrate: \(bitrateMbps) Mbps", value: $bitrateMbps, in: 4 ... 60, step: 4)
                }

                Section("Trackpad") {
                    VStack(alignment: .leading) {
                        Text("Pointer speed")
                        Slider(value: $trackpadSpeed, in: 0.5 ... 4)
                    }
                    Toggle("Natural scrolling", isOn: $naturalScroll)
                }

                Section("Setup") {
                    Text("1. Install Tailscale on your Mac and iPhone and sign in to the same account.\n2. Run PortaMac Host on the Mac and grant Screen Recording + Accessibility.\n3. Add the Mac here using its Tailscale name (e.g. my-mac) or 100.x address, and the PIN shown in the Mac's menu bar.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
            }
            .navigationTitle("PortaMac")
            .toolbar {
                Button { editing = SavedHost(name: "", address: "", pin: "") } label: { Image(systemName: "plus") }
            }
            .sheet(item: $editing) { host in
                HostEditor(host: host) { store.upsert($0) }
            }
        }
    }

    @ViewBuilder private var statusSection: some View {
        if case .failed(let msg) = session.state {
            Section {
                Label(msg, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange)
            }
        }
    }

    private func connect(_ host: SavedHost) {
        session.connect(to: host, maxLongSide: maxLongSide, bitrateMbps: bitrateMbps)
    }
}

struct HostEditor: View {
    @State var host: SavedHost
    let onSave: (SavedHost) -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                TextField("Name (e.g. Studio Mac)", text: $host.name)
                TextField("Tailscale name or 100.x address", text: $host.address)
                    .textInputAutocapitalization(.never).autocorrectionDisabled().keyboardType(.URL)
                TextField("Port", value: $host.port, format: IntegerFormatStyle<UInt16>().grouping(.never))
                    .keyboardType(.numberPad)
                TextField("PIN", text: $host.pin)
                    .keyboardType(.numberPad).font(.system(.body, design: .monospaced))
            }
            .navigationTitle(host.name.isEmpty ? "Add Mac" : host.name)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        if host.name.isEmpty { host.name = host.address }
                        onSave(host)
                        dismiss()
                    }
                    .disabled(host.address.isEmpty || host.pin.isEmpty)
                }
            }
        }
    }
}
