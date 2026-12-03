# PortaMac

**Your Mac, in your hand. Free and open source.**

PortaMac turns your iPhone into a live screen, trackpad and keyboard for your Mac. It connects straight to your Mac over [Tailscale](https://tailscale.com), so it works from anywhere with no port forwarding, no cloud relay and no account. **Made for iPhone Duo.** Folded, the 5.4" outer screen is a trackpad. Unfold it and the 7.6" inner screen shows your Mac, which you touch directly. The app switches modes the moment you fold or unfold. It runs on other iPhones too, but the Duo is the target.

> ⚠️ **Status: early, not yet tested on hardware.** The first version was written before it was ever compiled. Expect a round of build fixes.

## Features

- **Live Mac screen** using hardware H.264 encoding (ScreenCaptureKit + VideoToolbox), up to 60 fps, low latency
- **Two input modes**, picked automatically when you fold or unfold:
  - **Touch:** tap to click, drag to draw, select or move windows, two-finger scroll, two-finger tap to right-click
  - **Trackpad:** MacBook-style pointer with acceleration, tap to click, tap-then-drag, two-finger scroll and right-click, three-finger swipes for Mission Control, App Exposé and Spaces
- **Full keyboard:** an iOS keyboard with dictation, plus a bar with esc, tab, ⌃ ⌥ ⌘ ⇧ (tap = one-shot, double-tap = lock), arrows, home/end/page up/page down and F1–F12. Hardware keyboards are passed through.
- **Controls:** latency indicator, disconnect, mute the Mac, share a full-res screenshot, Launchpad, Mission Control, screen recording (saved as .mov) and rotate
- **Secure by default:** the host only accepts connections from Tailscale addresses (100.64.0.0/10, fd7a:115c:a1e0::/48) **and** a 6-digit PIN. Wrong PINs are rate-limited.

## Setup

### 1. Tailscale
Install Tailscale on your Mac and iPhone and sign in to the same tailnet. Turn on MagicDNS so you can use names like `my-mac` instead of IPs.

### 2. Build
You need a Mac with Xcode 16 or later.

```sh
brew install xcodegen
git clone https://github.com/sanketsriv22/PortaMac.git
cd PortaMac
xcodegen          # creates PortaMac.xcodeproj
open PortaMac.xcodeproj
```

In Xcode, choose your team under **Signing & Capabilities** for both targets (a free Apple ID works). If the bundle ID is taken, change `PM_BUNDLE_PREFIX` in `project.yml`.

### 3. Mac host
Run the **PortaMacHost** scheme. A laptop icon appears in the menu bar. Click it and:
- grant **Screen Recording** and **Accessibility**, then quit and reopen the host
- note the **Tailscale address** and **PIN**
- optionally turn on **Launch at login**

> Each rebuild with a different signature can reset the macOS permissions. Signing with your Apple team keeps them.

### 4. iPhone app
Run the **PortaMac** scheme on your iPhone, tap **+**, and enter your Mac's Tailscale name (or 100.x address) and the PIN.

> With a free Apple ID, sideloaded apps expire after 7 days and need re-running from Xcode. A paid developer account removes that limit and enables TestFlight.

## How it works

```
 iPhone (PortaMac)                                Mac (PortaMac Host)
 ┌──────────────────────┐   Tailscale / WireGuard   ┌───────────────────────────┐
 │ AVSampleBufferDisplay│ ◀──── H.264 frames ────── │ ScreenCaptureKit          │
 │ Layer (HW decode)    │                           │  → VideoToolbox H.264     │
 │                      │                           │                           │
 │ Touch / trackpad /   │ ───── input events ─────▶ │ CGEvent injection         │
 │ keyboard → messages  │      (TCP :7420)          │ (mouse, scroll, keys)     │
 └──────────────────────┘                           └───────────────────────────┘
```

- **Protocol** (`Shared/Protocol.swift`): each message is `[type u8][length u32][payload]` over one TCP connection with Nagle disabled. Tailscale (WireGuard) provides the encryption, and the PIN adds app-level pairing.
- **Backpressure:** if more than 4 sends are queued, the host drops frames and resyncs with a keyframe, so latency stays low on weak networks.
- **Idle screens:** ScreenCaptureKit only sends frames when something changes. On a keyframe request, the host re-encodes the last frame.

## Project layout

| Path | What |
|---|---|
| `Shared/` | Wire protocol + framed TCP connection (used by both apps) |
| `PortaMacHost/` | macOS menu-bar host: capture, encode, server, input injection |
| `PortaMacClient/` | iOS app: connect screen, video, touch/trackpad/keyboard canvas, controls |
| `project.yml` | XcodeGen project definition |

## Roadmap

- [ ] First hardware test and build fixes
- [ ] Pinch-to-zoom and pan in touch mode
- [ ] Mac audio streaming
- [ ] Clipboard sync
- [ ] Multiple displays / display picker
- [ ] HEVC option
- [ ] Bonjour / Tailscale peer discovery
- [ ] App icon

## License

MIT. Free forever.
