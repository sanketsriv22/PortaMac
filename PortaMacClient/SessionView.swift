//  The remote-control screen: live Mac screen + side and bottom control pills.
//  Adapts to iPhone Duo: folded (outer screen) defaults to trackpad mode,
//  unfolded (inner screen) defaults to direct touch on the Mac's screen.

import SwiftUI
import UIKit

/// iPhone Duo display geometry (Apple tech specs, 2026):
///   outer 5.4" — 1398 × 2034 px @3x ≈ 466 × 678 pt  → folded
///   inner 7.6" — 1878 × 2670 px @3x ≈ 626 × 890 pt  → unfolded
/// The short side cleanly separates the two screens.
enum DuoLayout {
    static let foldedShortSideMax: CGFloat = 550

    static func isFolded(_ size: CGSize) -> Bool {
        min(size.width, size.height) < foldedShortSideMax
    }
}

struct CanvasRepresentable: UIViewRepresentable {
    let session: RemoteSession
    let mode: InputMode
    let videoSize: CGSize
    let displaySize: CGSize
    let trackpadSpeed: Double
    let naturalScroll: Bool
    @Binding var keyboardVisible: Bool
    let canvasRef: (RemoteCanvasView) -> Void

    func makeUIView(context: Context) -> RemoteCanvasView {
        let v = RemoteCanvasView()
        v.session = session
        v.onKeyboardVisibility = { visible in
            DispatchQueue.main.async { keyboardVisible = visible }
        }
        canvasRef(v)
        return v
    }

    func updateUIView(_ v: RemoteCanvasView, context: Context) {
        v.mode = mode
        v.videoSize = videoSize
        v.macDisplaySize = displaySize
        v.trackpadSpeed = CGFloat(trackpadSpeed)
        v.naturalScroll = naturalScroll
        v.setNeedsLayout()
        if keyboardVisible && !v.isFirstResponder { _ = v.becomeFirstResponder() }
        if !keyboardVisible && v.isFirstResponder { _ = v.resignFirstResponder() }
    }
}

struct SessionView: View {
    @ObservedObject var session: RemoteSession
    @AppStorage("trackpadSpeed") private var trackpadSpeed = 1.6
    @AppStorage("naturalScroll") private var naturalScroll = true

    @State private var modeOverride: InputMode?
    @State private var lastCompact: Bool?
    @State private var keyboardVisible = false
    @State private var controlsVisible = true
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        GeometryReader { geo in
            let compact = DuoLayout.isFolded(geo.size)   // outer screen = folded
            let mode = modeOverride ?? (compact ? .trackpad : .touch)

            ZStack {
                Color.black.ignoresSafeArea()

                CanvasRepresentable(session: session, mode: mode, videoSize: session.videoSize,
                                    displaySize: session.displaySize, trackpadSpeed: trackpadSpeed,
                                    naturalScroll: naturalScroll, keyboardVisible: $keyboardVisible,
                                    canvasRef: { _ in })
                    .ignoresSafeArea(.container)

                if session.videoSize == .zero {
                    VStack(spacing: 12) {
                        ProgressView().tint(.white)
                        Text("Waiting for video…").foregroundStyle(.secondary)
                    }
                    .allowsHitTesting(false)
                }

                if controlsVisible {
                    HStack {
                        Spacer()
                        sidePill
                    }
                    .padding(.trailing, 8)

                    VStack {
                        Spacer()
                        bottomPill(mode: mode, compact: compact)
                    }
                    .padding(.bottom, keyboardVisible ? 4 : 12)
                }

                // small handle to bring controls back
                if !controlsVisible {
                    VStack {
                        HStack {
                            Spacer()
                            Button { withAnimation { controlsVisible = true } } label: {
                                Image(systemName: "chevron.left.circle.fill")
                                    .font(.title2).foregroundStyle(.white.opacity(0.6))
                            }
                            .padding(8)
                        }
                        Spacer()
                    }
                }
            }
            .onChange(of: compact) { _, newValue in
                // Folding/unfolding resets to the sensible default for that screen.
                if lastCompact != nil && lastCompact != newValue { modeOverride = nil }
                lastCompact = newValue
            }
            .onAppear { lastCompact = compact }
        }
        .statusBarHidden(true)
        .persistentSystemOverlays(.hidden)
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { session.requestKeyframe() }
        }
        .sheet(item: $session.shareItem) { item in
            ShareSheet(items: item.items)
        }
    }

    // MARK: Side pill (status, back, mute, share)

    private var sidePill: some View {
        VStack(spacing: 18) {
            VStack(spacing: 2) {
                Image(systemName: "wifi")
                    .foregroundStyle(latencyColor)
                Text(session.latencyMs.map { "\($0)ms" } ?? "—")
                    .font(.system(size: 10, weight: .semibold, design: .rounded))
                    .foregroundStyle(.white.opacity(0.8))
            }
            pillButton("chevron.left") { session.disconnect() }
            pillButton(session.muted ? "speaker.slash.fill" : "speaker.wave.2.fill") { session.command(.toggleMute) }
            pillButton("square.and.arrow.up") { session.command(.screenshot) }
            pillButton("chevron.right") { withAnimation { controlsVisible = false } }
        }
        .padding(.vertical, 14)
        .padding(.horizontal, 8)
        .background(.ultraThinMaterial, in: Capsule())
        .environment(\.colorScheme, .dark)
    }

    private var latencyColor: Color {
        guard let ms = session.latencyMs else { return .gray }
        return ms < 40 ? .green : (ms < 100 ? .yellow : .red)
    }

    // MARK: Bottom pill (keyboard, mode, Mission Control, Launchpad, record, rotate)

    private func bottomPill(mode: InputMode, compact: Bool) -> some View {
        HStack(spacing: 22) {
            pillButton(keyboardVisible ? "keyboard.chevron.compact.down" : "keyboard") {
                keyboardVisible.toggle()
            }
            pillButton(mode == .touch ? "hand.point.up.left" : "rectangle.and.hand.point.up.left") {
                modeOverride = (mode == .touch) ? .trackpad : .touch
            }
            pillButton("square.grid.3x3") { session.command(.launchpad) }
            pillButton("rectangle.3.group") { session.command(.missionControl) }
            pillButton(session.isRecording ? "stop.circle.fill" : "record.circle",
                       tint: session.isRecording ? .red : .white) {
                session.isRecording ? session.stopRecording() : session.startRecording()
            }
            pillButton("rotate.right") { rotate() }
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 10)
        .background(.ultraThinMaterial, in: Capsule())
        .environment(\.colorScheme, .dark)
    }

    private func pillButton(_ symbol: String, tint: Color = .white, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 19, weight: .medium))
                .foregroundStyle(tint)
                .frame(width: 30, height: 30)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func rotate() {
        guard let scene = UIApplication.shared.connectedScenes.first(where: { $0.activationState == .foregroundActive }) as? UIWindowScene else { return }
        let landscape = scene.interfaceOrientation.isLandscape
        scene.requestGeometryUpdate(.iOS(interfaceOrientations: landscape ? .portrait : .landscapeRight)) { _ in }
        scene.keyWindow?.rootViewController?.setNeedsUpdateOfSupportedInterfaceOrientations()
    }
}

struct ShareSheet: UIViewControllerRepresentable {
    let items: [Any]
    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }
    func updateUIViewController(_ vc: UIActivityViewController, context: Context) {}
}
