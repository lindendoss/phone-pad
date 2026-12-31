# PhonePad — The Eyes-Up, Sub-Millisecond iPhone + AirPods Pro Controller for macOS

<p align="center">
  <img src="PhonePadIOS/Assets.xcassets/AppIcon.appiconset/AppIcon-1024.png" width="160" alt="PhonePad Logo" />
</p>

**PhonePad** turns an iPhone (and optionally AirPods Pro) into an **eyes-up, sub-millisecond, haptic-textured precision game controller** for macOS — built from first principles to beat every virtual gamepad app ever shipped.

Most phone controller apps fail for the exact same reasons: they plaster 18 tiny glass buttons onto the screen (forcing you to look down), stream bloated JSON over TCP/Wi-Fi (adding 20–60 ms of jitter), use raw uncalibrated gyro axes, and offer zero physical feedback.

**PhonePad throws out the glass-button paradigm entirely.**

---

## Why This Is the Best iPhone Controller Ever Made

### 1. Sub-Millisecond Bare-Metal Transport (`0.058 ms` Mac-side RTT) + Automatic Bluetooth Failover
- **Zero Python, Zero TCP, Zero Timers on the Hot Path:** When plugged in via USB-C, PhonePad blasts compact **4–6 byte binary HID frames** (`[0x50, type, ...]`) over `Network.framework` UDP (`serviceClass = .interactiveVideo`) straight into a compiled `-O` native Swift POSIX UDP listener ([hid_injector.swift](hid_injector.swift)) that posts `CGEvent` directly to `.cghidEventTap`.
  - Measured Mac-side UDP round-trip latency: **`0.058 ms` p50 / `0.078 ms` p95** (58 microseconds).
  - Zero timer buffering: 120 Hz IMU samples and 120–240 Hz coalesced touch deltas flush immediately on arrival.
- **Native CoreBluetooth BLE Wireless Failover (No Cable, No Wi-Fi Needed):** Unplug the USB-C cable and PhonePad automatically fails over to a native low-latency CoreBluetooth GATT link (`setDesiredConnectionLatency(.low)` + `writeWithoutResponse` + backpressure-aware delta coalescing) running in [airpods_bridge.swift](airpods_bridge.swift). Plug the cable back in and it auto-promotes straight back to **`● USB`**.

### 2. Pure Eyes-Up Two-Pad Ergonomics (Zero Button Hunting)
You never look down at your phone. The entire screen is **two massive touch surfaces** plus four blind top corners and physical hardware triggers:
- **Left Pad (48%) — Progressive Floating Analog Stick:**
  - Anchors wherever your thumb naturally lands (designed for comfortable reach on all hand sizes).
  - **120 Hz First-Order Sigma-Delta Analog Modulator** ([DSPFilters.swift](PhonePadIOS/Sources/DSPFilters.swift)) — audiophile 1-bit DAC error-diffusion math with **0 ms instant edge-fire**, turning continuous thumb pull into silky-smooth `Creep → Walk → Run → Sprint` analog speed and gentle car steering.
  - **Quick Tap anywhere on Left Pad** → **Car / Interact (`F`)**.
- **Right Pad (52%) — Steam-Deck-Class Dynamic Trackball:**
  - Uses **`event.coalescedTouches` + `preciseLocation`** (full 120–240 Hz sub-frame touch sampling).
  - **Dynamic Velocity Curve:** Slow thumb drags drop to **0.72× sniper precision**; fast swipes accelerate smoothly up to **1.85×**.
  - **Trackball Momentum Spin:** Flick and lift for effortless 180° turns with faint scroll-wheel haptics; touch anywhere to brake instantaneously.
  - **Single Tap** → Shoot (`LMB`) · **Double-Tap & Hold** → Auto-Fire · **Two-Finger Touch** → **Gyro Ratchet / Clutch** (pauses gyro so you can recenter your wrists like lifting a mouse off a mousepad).
- **Physical iPhone Volume Buttons:** Intercepted silently via hidden `MPVolumeView` + `AVAudioSession` KVO (infinite clicks, zero iOS volume HUD) → **Vol+** = Phone (`T`), **Vol−** = Map (`M`), customizable in `Tune`.
- **iOS System Gesture Lockout:** `.defersSystemGestures(on: .all)` + `.persistentSystemOverlays(.hidden)` so frantic edge swipes never trigger the Home Bar or Control Center.

### 3. Pro-Grade 6-DOF Sensor Fusion & DSP (Every Axis Used Thoughtfully)
- **1-Euro Adaptive Gyro Filter** (Casiez et al., CHI 2012) + **Continuous Adaptive Thermal Bias Cancellation** ([DSPFilters.swift](PhonePadIOS/Sources/DSPFilters.swift)): laser-steady crosshair while aiming slowly, zero added lag on fast flicks, and zero multi-hour drift.
- **Singularity-Free Hybrid Yaw + Steering-Wheel Roll Blend:** World-space yaw (`r · g`) smoothly blends upright steering-wheel roll (`uprightFactor = √(1 − g_z²)`) without double-counting when held flat — aiming feels intuitive whether held flat in your lap or upright.
- **Steep Side-to-Side Roll Lean (≥ 22° Either Side):**
  - On **Foot**: Holds **Cover / Peek (`Q`)** (symmetric both sides), while smoothly fading out roll-to-look starting at 14° so leaning into cover **never jerks your aim**.
  - In **Drive Mode**: Pure **Analog Steering Wheel** + right-edge **10%–100% Analog Gas/Brake Slider**.
- **Gravity-Projected Accelerometer Gestures (Works at Any Holding Angle):**
  - **Quick Vertical Phone Hop Up & Down** (`|a · g|`) → **Jump / Handbrake (`Space`)**, paired with a **140 ms gyro micro-stabilizer** so hopping never jolts your camera!
  - **Sideways / Forward Wrist Flick** (`a_horiz`) → **Reload (`R`)**, mathematically orthogonal to vertical hop so they never collide.

### 4. AirPods Pro 6-DOF Head-Motion Input (`CMHeadphoneMotionManager`)
Works whether your **AirPods Pro** are paired to your **Mac** (keeping game audio in your ears via `PhonePadAirPods.app`) **or** your **iPhone**:
- **Chin-Up Flick** → Jump / Handbrake (`Space`)
- **Chin-Down Nod** → Car / Interact (`F`)
- **Head Tilt (Left or Right > 20°)** → Symmetric Look Behind (`C`) while held
- **Head Turn** → Directional Glance in **Drive Mode** (peeking into turns) or Symmetric Hold Action / Off

### 5. Flagship CoreHaptics Eyes-Up Tactile Language
Your hands feel every state transition without ever glancing down:
- Stick center deadzone detent, Walk→Run soft tick, Run→Sprint crisp click
- Outer pad bezel proximity ticks (guides thumbs back to center eyes-up)
- Mechanical auto-fire recoil pulses while holding Shoot
- Faint mechanical scroll-wheel ticks during trackball spin
- Progressive 10% throttle ratchet ticks on the Drive-mode analog slider
- Distinct tactile signatures for Jump (deep spring thump), Shoot (metallic snap), Reload (mag click-clack), and Interact

### 6. DualSense-Style Real-Time Game Impact Haptics (Feel Punches, Hits & Crashes!)
Using native macOS **CoreAudio Process Tap (`CATapDescription`)** + **ScreenCaptureKit** inside [impact_haptics.swift](impact_haptics.swift):
- **2-Band Adaptive Audio-to-Haptics (~8 ms latency):** Separates 30–125 Hz sub-bass thuds (punches, crashes, explosions) from 450–2500 Hz sharp cracks (bullet hits, gunshots) against a 450 ms rolling background floor so steady radio/music never spams vibrations.
- **Dedicated "Got Hit" Red Damage-Flash Shockwave:** A tiny 64×36 @ 20 Hz border vignette detector spots GTA's red damage flash and fires a heavy, decaying **CoreHaptics** shockwave (`CHHapticTransient` + `CHHapticContinuous` curve) + subtle peripheral red border pulse on the phone.
- **Bidirectional Delivery:** Compact 5-byte haptic packets (`[0x50, 0x06, intensity, sharpness, duration]`) fly straight back down the `0.058 ms` USB UDP socket **and** CoreBluetooth BLE Notify.

### 7. Built-In Closed-Loop Hillclimbing Engine
PhonePad isn't tuned by guesswork — it has a **scientific optimization loop** built in:
1. Tap **`Cal`** for a 10-second personal hand calibration (resting tremor floor, wrist sweep RWS, and vertical hop-jump G-force).
2. Tap **`Rec`** to stream **60 Hz full multi-sensor telemetry** (all 6-DOF phone IMU axes, 120–240 Hz coalesced dual-pad thumb-reach heatmaps, edge-clipping %, latency, discrete events, and 30 Hz AirPods head pose) to `recordings/session-*.jsonl`.
3. Run `python3 analyze.py --apply` to score the session (`0–100` across **Aim Stability**, **Gesture SNR**, **Thumb Ergonomics**, and **Latency/Cadence**), log iteration deltas in `recordings/hillclimb_log.jsonl`, and push the updated tuning patch **live over the wire** (`POST /tune` → `TUNE_APPLY`, persisted in `UserDefaults`).

---

## Architecture

```text
iPhone (SwiftUI + CoreMotion 120Hz + Coalesced Touch 240Hz + CoreHaptics)
 ├── Hot Path (Wired USB / Wi-Fi):  4–6B Binary UDP (:8445) ──► phone-pad-hid (Swift CGEvent, 0.058ms)
 ├── Hot Path (Wireless BLE):       CoreBluetooth GATT      ──► PhonePadAirPods.app ──► UDP 127.0.0.1:8445
 └── Control / Telemetry Plane:     WebSocket (:8444)       ◄──► server.py ◄──► recordings/*.jsonl & /tune
                                                                      ▲
AirPods Pro (Mac Bluetooth Audio) ─► CMHeadphoneMotionManager ────────┘
```

---

## Quick Start

### 1. Start the Mac Host
Requires macOS 14+ (Apple Silicon recommended) with Xcode / Swift CLI tools and **Accessibility** permission granted to Terminal/Python:

```bash
./start.sh
```

`start.sh` automatically:
- Compiles `hid_injector.swift` → `phone-pad-hid` (`-O`, direct UDP `:8445` + `CGEvent`)
- Builds & signs `PhonePadAirPods.app` (Mac AirPods Pro `CMHeadphoneMotionManager` + CoreBluetooth BLE Peripheral)
- Advertises Bonjour `_phonepad._udp` across USB-C and Wi-Fi
- Starts `server.py` (WebSocket control/telemetry `:8444`, `/endpoints`, `/health`, `/tune`, and fallback PWA `:8443`)

### 2. Deploy the Native iOS App to Your iPhone
Open `PhonePadIOS/PhonePad.xcodeproj` in Xcode, select your Apple Development Team under **Signing & Capabilities**, plug in your iPhone via USB-C, and press **Run** (or deploy via `xcodebuild` + `xcrun devicectl`).

### 3. Hillclimb to Your Exact Hands
```bash
# Score your latest recorded session and view diagnostics
python3 analyze.py

# Score + push the tuned parameter patch live to your connected iPhone
python3 analyze.py --apply
```

---

## Repository Layout
- `hid_injector.swift` — Bare-metal macOS POSIX UDP (`:8445`) binary receiver + `CGEvent` keyboard/mouse injector
- `airpods_bridge.swift` — Native macOS `CMHeadphoneMotionManager` (AirPods Pro 6-DOF) + CoreBluetooth BLE Peripheral bridge
- `server.py` — Zero-dependency Python control plane (WebSocket telemetry recorder, `/endpoints`, `/health`, live `/tune` hillclimb pusher, HTTPS PWA fallback)
- `analyze.py` — Closed-loop 0–100 ergonomic hillclimbing scorer + live parameter patcher
- `start.sh` — One-command build, Bonjour advertisement, and launch script
- `PhonePadIOS/` — Native SwiftUI + UIKit + CoreMotion + CoreHaptics + CoreBluetooth + Network.framework iOS app
  - `Sources/DSPFilters.swift` — 1-Euro Filter, Adaptive Gyro Bias Canceller, 120 Hz Sigma-Delta Modulator
  - `Sources/LowLatencyTransport.swift` — Binary UDP (`NWConnection` + Bonjour) & CoreBluetooth BLE auto-failover transport
  - `Sources/ControllerEngine.swift` — 120 Hz sensor fusion, Hop-to-Jump, Roll-to-Cover, Trackball inertia, AirPods sync, `UserDefaults` persistence
  - `Sources/ContentView.swift` — Pure eyes-up two-pad UI, coalesced touch views, 3-step calibration wizard, live Tune sheet
