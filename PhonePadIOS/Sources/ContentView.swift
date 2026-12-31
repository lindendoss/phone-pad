import MediaPlayer
import SwiftUI
import UIKit

struct ContentView: View {
    @StateObject private var engine = ControllerEngine()
    @Environment(\.scenePhase) private var scenePhase
    @State private var showHostSheet = false
    @State private var showTuneSheet = false
    @State private var editHost = ""

    var body: some View {
        ZStack {
            Color(red: 0.043, green: 0.051, blue: 0.071).ignoresSafeArea()

            // Hidden MPVolumeView keeps Volume Up/Down usable infinitely with zero iOS HUD
            HiddenVolumeView { slider in
                engine.registerHiddenVolumeSlider(slider)
            }
            .frame(width: 1, height: 1)
            .opacity(0.01)
            .allowsHitTesting(false)

            VStack(spacing: 6) {
                topBar

                // PURE EYES-UP TWO-PAD SURFACE (Left 48% Move/Steer | Right 52% Look/Shoot or Big Drive Pedals!)
                GeometryReader { geo in
                    let gap: CGFloat = 8
                    let usableW = max(200, geo.size.width - gap)
                    let leftW = usableW * 0.48
                    let rightW = usableW - leftW

                    HStack(spacing: gap) {
                        // LEFT HALF: Unmistakable DRIVE / ENTER VEHICLE (F) button + AIM + Floating Move/Steer Stick
                        // (Quick-tap on stick is DISABLED so steering NEVER accidentally exits your boat/car!)
                        VStack(spacing: 6) {
                            HStack(spacing: 6) {
                                HoldButton(
                                    title: engine.controlMode == .drive ? "EXIT (HOLD)" : "DRIVE / ENTER",
                                    subtitle: engine.controlMode == .drive ? "Hold 0.5s · Safe" : "Sit & Drive · F",
                                    accent: engine.controlMode == .drive ? .red : .green,
                                    onHaptic: engine.hapticLight
                                ) { engine.setVehicleEnterExitButton(down: $0) }

                                HoldButton(
                                    title: engine.controlMode == .drive ? "BRAKE" : "AIM",
                                    subtitle: "L2 · Hold",
                                    accent: .cyan,
                                    onHaptic: engine.hapticLight
                                ) {
                                    if engine.controlMode == .drive {
                                        engine.setDriveBrake(down: $0)
                                    } else {
                                        engine.setMouse("r", down: $0)
                                    }
                                }
                            }
                            .frame(height: 46)

                            FloatingStickPad(
                                mode: engine.controlMode,
                                leashEnabled: engine.leashStickEnabled,
                                tiltSteer: engine.horizonRoll,
                                speedZone: engine.stickSpeedZone,
                                magnitude: engine.stickMagnitude,
                                onStick: { x, y in engine.updateStick(x: x, y: y) },
                                onQuickTap: { },
                                onTouchSample: { nx, ny, r, tol, vel, ts, active in
                                    engine.observeTouchSample(
                                        side: .left, nx: nx, ny: ny, radius: r,
                                        tolerance: tol, velocity: vel, timestamp: ts, active: active
                                    )
                                }
                            )
                        }
                        .frame(width: leftW)

                        // RIGHT HALF: Blind corner R1/R2 + Full-Height 1:1 Look Trackpad
                        VStack(spacing: 6) {
                            HStack(spacing: 6) {
                                HoldButton(
                                    title: engine.controlMode == .drive ? "HANDBRAKE" : "COVER",
                                    subtitle: engine.controlMode == .drive ? "Space · Drift" : "R1 · Hold",
                                    accent: .pink,
                                    onHaptic: engine.hapticLight
                                ) {
                                    engine.setKey(engine.controlMode == .drive ? "space" : "q", down: $0)
                                }

                                HoldButton(
                                    title: engine.controlMode == .drive ? "GAS" : "SHOOT",
                                    subtitle: engine.controlMode == .drive ? "W + RT · Hold" : "R2 · Hold",
                                    accent: engine.controlMode == .drive ? .green : .cyan,
                                    onHaptic: engine.hapticLight
                                ) {
                                    if engine.controlMode == .drive {
                                        engine.setDriveGas(down: $0)
                                    } else {
                                        engine.setMouse("l", down: $0)
                                    }
                                }
                            }
                            .frame(height: 46)

                            LookTouchPad(
                                gyroActive: engine.gyroActiveNow,
                                gyroClutched: engine.gyroClutched,
                                pitch: engine.horizonPitch,
                                roll: engine.horizonRoll,
                                onTouchState: { engine.setLookPadTouched($0) },
                                onGyroClutch: { engine.setGyroClutched($0) },
                                onDelta: { dx, dy, dt in engine.addLookDelta(dx: dx, dy: dy, dt: dt) },
                                onSingleTap: { engine.tapShoot() },
                                onHoldFire: { down in
                                    if down { engine.hapticShoot() }
                                    engine.setMouse("l", down: down)
                                },
                                onTouchSample: { nx, ny, r, tol, vel, ts, active in
                                    engine.observeTouchSample(
                                        side: .right, nx: nx, ny: ny, radius: r,
                                        tolerance: tol, velocity: vel, timestamp: ts, active: active
                                    )
                                }
                            )
                        }
                        .frame(width: rightW)
                    }
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 5)

            // Subtle eyes-up toast pill when Flick-Reload, Firm-Jump, Car/Use, or Vol+/− triggers
            if let banner = engine.bannerEvent {
                VStack {
                    Text(banner)
                        .font(.system(size: 13, weight: .heavy))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 7)
                        .background(Color.black.opacity(0.78), in: Capsule())
                        .overlay(Capsule().stroke(Color.cyan.opacity(0.8), lineWidth: 1.5))
                        .padding(.top, 52)
                    Spacer()
                }
                .allowsHitTesting(false)
                .transition(.opacity)
            }

            // Subtle peripheral red border flash when you take a heavy punch/hit
            if engine.impactFlashAlpha > 0.01 {
                RoundedRectangle(cornerRadius: 24)
                    .stroke(Color.red.opacity(engine.impactFlashAlpha), lineWidth: 10)
                    .ignoresSafeArea()
                    .allowsHitTesting(false)
                    .animation(.easeOut(duration: 0.16), value: engine.impactFlashAlpha)
            }

            // 10-Second Personal Hand Calibration Overlay
            if engine.calibrationStage != .idle {
                CalibrationOverlay(engine: engine)
            }
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active {
                engine.reactivateAudioSession()
            } else {
                engine.releaseAll()
            }
        }
        .alert("Mac Host / USB IP", isPresented: $showHostSheet) {
            TextField("identites-Mac-Mini.local or 169.254.203.165", text: $editHost)
                .autocorrectionDisabled()
                .textInputAutocapitalization(.never)
            Button("Connect") {
                let trimmed = editHost.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty {
                    engine.host = trimmed
                    engine.connect()
                }
            }
            Button("Cancel", role: .cancel) {}
        }
        .sheet(isPresented: $showTuneSheet) {
            TuneSheet(engine: engine)
                .presentationDetents([.medium, .large])
        }
    }

    private var topBar: some View {
        HStack(spacing: 6) {
            Button {
                editHost = engine.host
                showHostSheet = true
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: "gamecontroller.fill")
                        .font(.system(size: 12, weight: .bold))
                        .foregroundStyle(
                            LinearGradient(colors: [.cyan, .pink], startPoint: .topLeading, endPoint: .bottomTrailing)
                        )
                    Circle()
                        .fill(engine.activeLink == .usb ? Color.green : (engine.activeLink == .bluetooth ? Color.blue : (engine.isAnyLinkConnected ? Color.cyan : Color.red)))
                        .frame(width: 8, height: 8)
                    Text(engine.linkBadgeText)
                        .font(.system(size: 11.5, weight: .bold))
                        .foregroundStyle(.white)
                }
                .padding(.horizontal, 9)
                .padding(.vertical, 6)
                .background(Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
            }

            pillButton(
                engine.controlMode == .drive ? "🚤 DRIVE" : "🚶 FOOT → DRIVE",
                active: engine.controlMode == .drive,
                color: .green
            ) { engine.toggleControlMode() }

            pillButton(
                engine.gyroMode.rawValue,
                active: engine.gyroMode != .off,
                color: .cyan
            ) { engine.cycleGyroMode() }

            pillButton("Cal", active: engine.calibrationStage != .idle, color: .green) {
                engine.startCalibration()
            }

            pillButton(
                engine.isRecording ? "Rec ●" : "Rec",
                active: engine.isRecording,
                color: .red
            ) { engine.toggleRecording() }

            if let apSrc = engine.airpodsSourceLabel {
                pillButton("🎧 \(apSrc)", active: engine.airpodsEnabled, color: .mint) {
                    engine.zeroAirPodsPose()
                }
            }

            pillButton("Tune", active: showTuneSheet, color: .purple) { showTuneSheet = true }

            Spacer()

            pillButton("View", active: false) { engine.tapKey("v") }
            pillButton("F7", active: false, color: .cyan) { engine.tapKey("f7") }
            pillButton("Pause", active: false) { engine.tapKey("esc") }
        }
        .padding(.horizontal, 8)
        .frame(height: 40)
        .background(Color.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color.white.opacity(0.14), lineWidth: 1))
    }

    private func pillButton(_ label: String, active: Bool, color: Color = .pink, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(label)
                .font(.system(size: 12, weight: .bold))
                .foregroundStyle(.white)
                .padding(.horizontal, 9)
                .padding(.vertical, 6)
                .background(active ? color.opacity(0.38) : Color.white.opacity(0.10), in: RoundedRectangle(cornerRadius: 8))
                .overlay(RoundedRectangle(cornerRadius: 8).stroke(active ? color : Color.white.opacity(0.16), lineWidth: 1))
        }
    }
}

// MARK: - 10-Second Personal Hand Calibration Overlay

struct CalibrationOverlay: View {
    @ObservedObject var engine: ControllerEngine

    var body: some View {
        ZStack {
            Color.black.opacity(0.82).ignoresSafeArea()

            VStack(spacing: 14) {
                switch engine.calibrationStage {
                case .holdStill(let p):
                    Text("Step 1/3 · Hold Phone Still")
                        .font(.title3.bold())
                    Text("Measuring your natural resting hand tremor floor…")
                        .font(.subheadline).foregroundStyle(.gray)
                    ProgressView(value: p).frame(width: 280).tint(.cyan)

                case .sweepWrists(let p):
                    Text("Step 2/3 · Turn Left ↔ Right Comfortably")
                        .font(.title3.bold())
                    Text("Turn your wrists one comfortable sweep to auto-tune Yaw sensitivity")
                        .font(.subheadline).foregroundStyle(.gray)
                    ProgressView(value: p).frame(width: 280).tint(.orange)

                case .hopPhone(let p):
                    Text("Step 3/3 · Hop Phone Up & Down Twice (Jump!)")
                        .font(.title3.bold())
                    Text(String(format: "Do 2 quick vertical hops to calibrate Jump (live vertical: %.2fg)", engine.lastVertG))
                        .font(.subheadline).foregroundStyle(.pink)
                    ProgressView(value: p).frame(width: 280).tint(.pink)

                case .done(let summary):
                    Text("Personal Calibration Applied")
                        .font(.title3.bold()).foregroundStyle(.green)
                    Text(summary)
                        .font(.subheadline).multilineTextAlignment(.center).foregroundStyle(.white)
                    Button("Done") { engine.cancelCalibration() }
                        .buttonStyle(.borderedProminent)

                case .idle:
                    EmptyView()
                }

                if case .done = engine.calibrationStage {
                } else {
                    Button("Cancel") { engine.cancelCalibration() }
                        .font(.footnote).foregroundStyle(.gray)
                }
            }
            .padding(24)
            .background(Color(red: 0.1, green: 0.11, blue: 0.15), in: RoundedRectangle(cornerRadius: 18))
            .overlay(RoundedRectangle(cornerRadius: 18).stroke(Color.white.opacity(0.18), lineWidth: 1))
        }
    }
}

// MARK: - Hidden MPVolumeView

private struct HiddenVolumeView: UIViewRepresentable {
    let onSliderReady: (UISlider?) -> Void
    func makeUIView(context: Context) -> MPVolumeView {
        let view = MPVolumeView(frame: CGRect(x: -100, y: -100, width: 1, height: 1))
        view.showsVolumeSlider = true
        DispatchQueue.main.async {
            let slider = view.subviews.compactMap { $0 as? UISlider }.first
            onSliderReady(slider)
        }
        return view
    }
    func updateUIView(_ uiView: MPVolumeView, context: Context) {}
}

// MARK: - Tune Sheet

struct TuneSheet: View {
    @ObservedObject var engine: ControllerEngine
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                Section("Connection (Ultra-Low Latency)") {
                    HStack {
                        Text("Active Link")
                        Spacer()
                        Text(engine.linkBadgeText)
                            .fontWeight(.bold)
                            .foregroundStyle(engine.activeLink == .usb ? .green : (engine.activeLink == .bluetooth ? .blue : .cyan))
                    }
                    Picker("Link Mode", selection: $engine.transportPreference) {
                        ForEach(TransportPreference.allCases) { p in
                            Text(p.rawValue).tag(p)
                        }
                    }
                    Text("Wired USB uses direct binary UDP (:8445) straight into macOS CGEvent (< 0.5 ms). Unplugging fails over automatically to Bluetooth LE (no Wi-Fi needed).")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Section("Game Impact Haptics (Punches, Hits & Crashes)") {
                    Toggle("Feel Game Impacts in Phone", isOn: $engine.impactHapticsEnabled)
                    if engine.impactHapticsEnabled {
                        VStack(alignment: .leading) {
                            Text(String(format: "Impact Strength: %.0f%%", engine.impactHapticsGain * 100))
                            Slider(value: $engine.impactHapticsGain, in: 0.3...1.5, step: 0.1)
                        }
                        VStack(alignment: .leading) {
                            Text(String(format: "Audio Impact Sensitivity: %.1fx", engine.impactAudioSens))
                            Slider(value: $engine.impactAudioSens, in: 0.4...2.0, step: 0.1)
                        }
                        Toggle("Red Damage-Flash \"Got Hit\" Shockwave", isOn: $engine.impactRedFlashEnabled)
                        HStack(spacing: 12) {
                            Button("Test Punch 💥") {
                                engine.playGameImpact(intensity: 0.95, sharpness: 0.35, durationMs: 110)
                            }
                            .buttonStyle(.bordered)
                            Button("Test Hit / Boom 💣") {
                                engine.playGameImpact(intensity: 1.0, sharpness: 0.85, durationMs: 165)
                            }
                            .buttonStyle(.bordered)
                        }
                    }
                }
                Section("Eyes-Up Phone Gestures") {
                    Toggle("Hop Phone Up & Down to Jump (Space)", isOn: $engine.hopJumpEnabled)
                    if engine.hopJumpEnabled {
                        VStack(alignment: .leading) {
                            Text(String(format: "Hop Strength: %.2fg (live vertical: %.2fg)", engine.hopJumpThresholdG, engine.lastVertG))
                            Slider(value: $engine.hopJumpThresholdG, in: 0.45...1.80, step: 0.05)
                        }
                    }
                    Toggle("Sideways Flick Phone to Reload (R)", isOn: $engine.flickReloadEnabled)
                    if engine.flickReloadEnabled {
                        VStack(alignment: .leading) {
                            Text(String(format: "Side Flick Strength: %.2fg (live horiz: %.2fg)", engine.flickThresholdG, engine.lastHorizG))
                            Slider(value: $engine.flickThresholdG, in: 0.9...2.6, step: 0.05)
                        }
                    }
                    Toggle("Firm Thumb Press to Jump (Optional)", isOn: $engine.firmPressJumpEnabled)
                    if engine.firmPressJumpEnabled {
                        VStack(alignment: .leading) {
                            Text(String(format: "Thumb Squish: +%.1f pt (live: %.1f pt)", engine.firmPressDeltaPt, engine.lastLiveRadius))
                            Slider(value: $engine.firmPressDeltaPt, in: 3.0...14.0, step: 0.5)
                        }
                    }
                }
                Section("AirPods Pro Head-Motion (Mac & iPhone)") {
                    HStack {
                        Text("Status")
                        Spacer()
                        Text(engine.airpodsSourceLabel.map { "Connected via \($0)" } ?? "Put AirPods Pro in ears")
                            .foregroundStyle(engine.airpodsSourceLabel != nil ? .green : .secondary)
                    }
                    Toggle("Enable AirPods Head Input", isOn: $engine.airpodsEnabled)
                    if engine.airpodsEnabled {
                        Toggle("Record Data Only (No Game Input)", isOn: $engine.airpodsTelemetryOnly)
                        if !engine.airpodsTelemetryOnly {
                            Picker("Chin-Up Flick →", selection: $engine.airpodsChinUpAction) {
                                ForEach(AirPodsKeyAction.allCases) { a in Text(a.label).tag(a) }
                            }
                            Picker("Chin-Down Nod →", selection: $engine.airpodsChinDownAction) {
                                ForEach(AirPodsKeyAction.allCases) { a in Text(a.label).tag(a) }
                            }
                            Picker("Tilt Head (Left or Right) →", selection: $engine.airpodsTiltAction) {
                                ForEach(AirPodsKeyAction.allCases) { a in Text(a.label).tag(a) }
                            }
                            Picker("Turn Head (Left / Right) →", selection: $engine.airpodsTurnMode) {
                                ForEach(AirPodsTurnMode.allCases) { m in Text(m.label).tag(m) }
                            }
                            VStack(alignment: .leading) {
                                Text(String(format: "Nod / Chin-Up Sensitivity: %.2f rad/s", engine.airpodsNodThreshold))
                                Slider(value: $engine.airpodsNodThreshold, in: 1.2...3.5, step: 0.1)
                            }
                            Toggle("Swap Chin-Up / Chin-Down Direction", isOn: $engine.airpodsInvertNod)
                            VStack(alignment: .leading) {
                                Text(String(format: "Tilt Angle (Either Side): %.0f°", engine.airpodsTiltDeg))
                                Slider(value: $engine.airpodsTiltDeg, in: 12...35, step: 1)
                            }
                            if engine.airpodsTurnMode == .driveLook || engine.airpodsTurnMode == .alwaysLook {
                                VStack(alignment: .leading) {
                                    Text(String(format: "Head-Turn Look Gain: %.2fx", engine.airpodsLookGain))
                                    Slider(value: $engine.airpodsLookGain, in: 0.4...2.5, step: 0.1)
                                }
                            }
                            Button("Zero / Recenter Resting Head Pose") {
                                engine.zeroAirPodsPose()
                            }
                        }
                    }
                }
                Section("Live Sensor Stream") {
                    Text(String(format: "Phone IMU: %d Hz · Coalesced Touch: 120–240 Hz · Telemetry: 60 Hz", engine.lastSampleHz))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    if engine.airpodsConnectedIOS {
                        Text(String(format: "Head Pose (iOS): Yaw %.1f° · Pitch %.1f° · Roll %.1f°", engine.headYawDeg, engine.headPitchDeg, engine.headRollDeg))
                            .font(.caption)
                            .foregroundStyle(.cyan)
                    }
                }
                Section("Physical iPhone Volume Buttons") {
                    Picker("Volume Up (+)", selection: $engine.volUpAction) {
                        ForEach(HardwareButtonAction.allCases) { act in
                            Text(act.rawValue).tag(act)
                        }
                    }
                    Picker("Volume Down (−)", selection: $engine.volDownAction) {
                        ForEach(HardwareButtonAction.allCases) { act in
                            Text(act.rawValue).tag(act)
                        }
                    }
                }
                Section("Camera & Gyro Sensitivity") {
                    VStack(alignment: .leading) {
                        Text(String(format: "Touchpad Look: %.1fx", engine.lookSensitivity))
                        Slider(value: $engine.lookSensitivity, in: 0.5...3.5, step: 0.1)
                    }
                    Toggle("Trackball Momentum Spin (Swipe & Brake)", isOn: $engine.trackballEnabled)
                    Toggle("Leash-Tethered Floating Stick (Instant Reverse)", isOn: $engine.leashStickEnabled)
                    Toggle("Tactile Stick Tension & Straight-Ahead Detent", isOn: $engine.tactileStickEnabled)
                    Toggle("Mechanical Auto-Fire Recoil Haptics", isOn: $engine.recoilHapticsEnabled)
                    VStack(alignment: .leading) {
                        Text(String(format: "Gyro Side-to-Side (Yaw): %.1fx RWS", engine.gyroYawRWS))
                        Slider(value: $engine.gyroYawRWS, in: 0.8...5.0, step: 0.2)
                    }
                    VStack(alignment: .leading) {
                        Text(String(format: "Gyro Front/Back (Pitch): %.1fx RWS", engine.gyroPitchRWS))
                        Slider(value: $engine.gyroPitchRWS, in: 0.6...4.0, step: 0.2)
                    }
                    Toggle("Invert Gyro Side-to-Side", isOn: $engine.invertGyroX)
                    Toggle("Invert Gyro Front/Back", isOn: $engine.invertGyroY)
                }
                Section("Phone Side-to-Side Tilt (Roll on Foot)") {
                    VStack(alignment: .leading) {
                        Text(String(format: "Steering-Wheel Look Blend: %.0f%%", engine.rollLookBlend * 100))
                        Slider(value: $engine.rollLookBlend, in: 0.0...1.0, step: 0.05)
                    }
                    Picker("Steep Lean (Left or Right) →", selection: $engine.footRollAction) {
                        ForEach(FootRollAction.allCases) { act in
                            Text(act.label).tag(act)
                        }
                    }
                    if engine.footRollAction != .off {
                        VStack(alignment: .leading) {
                            Text(String(format: "Lean Trigger Angle: %.0f°", engine.rollActionDeg))
                            Slider(value: $engine.rollActionDeg, in: 14...35, step: 1)
                        }
                    }
                }
                Section("Reset") {
                    Button("Reset All Tuning to Defaults", role: .destructive) {
                        engine.resetDefaults()
                    }
                }
                Section("Eyes-Up Cheat Sheet") {
                    Text("• Left Pad: Drag = Creep/Walk/Run/Sprint · Quick Tap = Car/Interact (F)\n• Right Pad: Drag = 1:1 Look · Single Tap = Shoot · Double-Tap & Hold = Auto-Fire\n• Phone Motion: Pan & Tilt = Look · Hop Up & Down = Jump (Space) · Side Flick = Reload (R) · Lean Sideways = Cover (Q) / Steer in DRIVE\n• Volume Buttons: Vol+ = Phone (T), Vol− = Map (M)")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
            .navigationTitle("Tune Eyes-Up Pad")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
    }
}

// MARK: - Hold Button (Top Corner Blind Triggers)

struct HoldButton: View {
    let title: String
    let subtitle: String
    var accent: Color = .pink
    var onHaptic: (() -> Void)? = nil
    let onChange: (Bool) -> Void

    @State private var pressed = false

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 11)
                .fill(pressed ? accent.opacity(0.38) : Color.white.opacity(0.055))
                .overlay(
                    RoundedRectangle(cornerRadius: 11)
                        .stroke(pressed ? accent : Color.white.opacity(0.14), lineWidth: 1.5)
                )
            HStack(spacing: 5) {
                Text(title).font(.system(size: 11.5, weight: .bold)).foregroundStyle(.white)
                Text(subtitle).font(.system(size: 9.5, weight: .medium)).foregroundStyle(.gray)
            }
            MultiTouchHoldOverlay { isDown in
                if isDown && !pressed { onHaptic?() }
                pressed = isDown
                onChange(isDown)
            }
        }
        .scaleEffect(pressed ? 0.96 : 1.0)
    }
}

private struct MultiTouchHoldOverlay: UIViewRepresentable {
    let onChange: (Bool) -> Void
    func makeUIView(context: Context) -> HoldTouchView {
        let v = HoldTouchView(); v.onChange = onChange; return v
    }
    func updateUIView(_ uiView: HoldTouchView, context: Context) { uiView.onChange = onChange }
    final class HoldTouchView: UIView {
        var onChange: ((Bool) -> Void)?
        private var activeTouches = Set<UITouch>()
        override init(frame: CGRect) { super.init(frame: frame); isMultipleTouchEnabled = true; backgroundColor = .clear }
        required init?(coder: NSCoder) { fatalError() }
        override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
            let wasEmpty = activeTouches.isEmpty
            activeTouches.formUnion(touches)
            if wasEmpty && !activeTouches.isEmpty { onChange?(true) }
        }
        override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
            activeTouches.subtract(touches)
            if activeTouches.isEmpty { onChange?(false) }
        }
        override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
            activeTouches.subtract(touches)
            if activeTouches.isEmpty { onChange?(false) }
        }
    }
}

// MARK: - Left Giant Pad (Floating Stick + Quick Tap Car/Interact + Firm Press Jump)

struct FloatingStickPad: View {
    let mode: ControlMode
    let leashEnabled: Bool
    let tiltSteer: Double
    let speedZone: String
    let magnitude: Double
    let onStick: (Double, Double) -> Void
    let onQuickTap: () -> Void
    let onTouchSample: (Double, Double, Double, Double, Double, TimeInterval, Bool) -> Void

    @State private var anchor: CGPoint? = nil
    @State private var knobOffset: CGSize = .zero

    private var ringColor: Color {
        if magnitude >= 0.88 { return .pink }
        if magnitude >= 0.64 { return .orange }
        if magnitude >= 0.14 { return .cyan }
        return .white.opacity(0.25)
    }

    var body: some View {
        GeometryReader { geo in
            let center = anchor ?? CGPoint(x: geo.size.width * 0.46, y: geo.size.height * 0.54)
            ZStack {
                RoundedRectangle(cornerRadius: 18)
                    .fill(Color.white.opacity(0.045))
                    .overlay(RoundedRectangle(cornerRadius: 18).stroke(Color.white.opacity(0.14), lineWidth: 1.5))

                VStack {
                    HStack {
                        Text(mode == .drive ? "STEER · SAFE (NO TAP-EXIT) · HOP = HANDBRAKE" : "MOVE · HOLD 'DRIVE / ENTER' TO SIT · HOP = JUMP")
                            .font(.system(size: 9, weight: .semibold))
                            .foregroundStyle(.gray)
                        Spacer()
                        if !speedZone.isEmpty {
                            Text(speedZone)
                                .font(.system(size: 10, weight: .heavy))
                                .foregroundStyle(ringColor)
                        }
                    }
                    .padding(9)
                    Spacer()
                    if mode == .drive {
                        GeometryReader { barGeo in
                            ZStack(alignment: .leading) {
                                Capsule().fill(Color.white.opacity(0.08))
                                Capsule()
                                    .fill(Color.orange.opacity(0.9))
                                    .frame(width: barGeo.size.width * 0.16)
                                    .offset(x: barGeo.size.width * (0.42 + tiltSteer * 0.42))
                            }
                        }
                        .frame(height: 6)
                        .padding(.horizontal, 14)
                        .padding(.bottom, 8)
                    }
                }

                // Concentric progressive speed rings
                Circle()
                    .stroke(Color.cyan.opacity(anchor == nil ? 0.12 : 0.28), lineWidth: 1)
                    .frame(width: 78, height: 78)
                    .position(center)

                Circle()
                    .stroke(style: StrokeStyle(lineWidth: 1.5, dash: [6, 5]))
                    .foregroundStyle(ringColor.opacity(anchor == nil ? 0.32 : 0.68))
                    .frame(width: 126, height: 126)
                    .position(center)

                Circle()
                    .fill(ringColor.opacity(anchor == nil ? 0.42 : 0.85))
                    .overlay(Circle().stroke(Color.white, lineWidth: 2))
                    .overlay(
                        Image(systemName: "gamecontroller.fill")
                            .font(.system(size: 16, weight: .bold))
                            .foregroundStyle(.white.opacity(anchor == nil ? 0.65 : 0.95))
                    )
                    .frame(width: 52, height: 52)
                    .position(x: center.x + knobOffset.width, y: center.y + knobOffset.height)

                FloatingStickOverlay(
                    leashEnabled: leashEnabled,
                    onUpdate: { newAnchor, nx, ny in
                        anchor = newAnchor
                        knobOffset = CGSize(width: nx * 52, height: ny * 52)
                        onStick(nx, ny)
                    },
                    onQuickTap: onQuickTap,
                    onTouchSample: onTouchSample
                )
            }
        }
    }
}

private struct FloatingStickOverlay: UIViewRepresentable {
    let leashEnabled: Bool
    let onUpdate: (CGPoint?, Double, Double) -> Void
    let onQuickTap: () -> Void
    let onTouchSample: (Double, Double, Double, Double, Double, TimeInterval, Bool) -> Void

    func makeUIView(context: Context) -> FloatingStickView {
        let v = FloatingStickView()
        v.leashEnabled = leashEnabled
        v.onUpdate = onUpdate
        v.onQuickTap = onQuickTap
        v.onTouchSample = onTouchSample
        return v
    }
    func updateUIView(_ uiView: FloatingStickView, context: Context) {
        uiView.leashEnabled = leashEnabled
        uiView.onUpdate = onUpdate
        uiView.onQuickTap = onQuickTap
        uiView.onTouchSample = onTouchSample
    }

    final class FloatingStickView: UIView {
        var leashEnabled: Bool = true
        var onUpdate: ((CGPoint?, Double, Double) -> Void)?
        var onQuickTap: (() -> Void)?
        var onTouchSample: ((Double, Double, Double, Double, Double, TimeInterval, Bool) -> Void)?

        private var trackedTouch: UITouch?
        private var origin: CGPoint = .zero
        private var startLoc: CGPoint = .zero
        private var lastLoc: CGPoint = .zero
        private var lastTs: TimeInterval = 0
        private var startTime: TimeInterval = 0
        private var maxMoved: CGFloat = 0

        override init(frame: CGRect) {
            super.init(frame: frame)
            isMultipleTouchEnabled = true
            backgroundColor = .clear
        }
        required init?(coder: NSCoder) { fatalError() }

        private func emitSample(_ t: UITouch, active: Bool) {
            let p = t.preciseLocation(in: self)
            let w = max(Double(bounds.width), 1.0)
            let h = max(Double(bounds.height), 1.0)
            let dt = lastTs > 0 ? max(0.001, t.timestamp - lastTs) : 0.008
            let vel = active ? Double(hypot(p.x - lastLoc.x, p.y - lastLoc.y)) / dt : 0.0
            lastLoc = p
            lastTs = t.timestamp
            onTouchSample?(
                Double(p.x) / w, Double(p.y) / h,
                Double(t.majorRadius), Double(t.majorRadiusTolerance),
                vel, t.timestamp, active
            )
        }

        override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
            guard trackedTouch == nil, let t = touches.first else { return }
            trackedTouch = t
            let p = t.preciseLocation(in: self)
            startLoc = p
            lastLoc = p
            lastTs = t.timestamp
            startTime = t.timestamp
            maxMoved = 0
            origin = CGPoint(
                x: min(max(p.x, 60), max(60, bounds.width - 60)),
                y: min(max(p.y, 60), max(60, bounds.height - 60))
            )
            emitSample(t, active: true)
            onUpdate?(origin, 0, 0)
        }
        override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
            guard let t = trackedTouch, touches.contains(t) else { return }
            let coalesced = event?.coalescedTouches(for: t) ?? [t]
            let maxR: CGFloat = 54
            let margin: CGFloat = 38
            var dx: Double = 0
            var dy: Double = 0
            for ct in coalesced {
                let p = ct.preciseLocation(in: self)
                maxMoved = max(maxMoved, hypot(p.x - startLoc.x, p.y - startLoc.y))
                emitSample(ct, active: true)
                var vx = p.x - origin.x
                var vy = p.y - origin.y
                let dist = hypot(vx, vy)
                // Leash-Tethered Floating Origin: drags smoothly behind thumb past 100% radius
                // so reversing direction responds in ~2mm instead of 30mm!
                if leashEnabled && dist > maxR {
                    let nx = vx / dist
                    let ny = vy / dist
                    let targetX = p.x - nx * maxR
                    let targetY = p.y - ny * maxR
                    origin = CGPoint(
                        x: min(max(targetX, margin), max(margin, bounds.width - margin)),
                        y: min(max(targetY, margin), max(margin, bounds.height - margin))
                    )
                    vx = p.x - origin.x
                    vy = p.y - origin.y
                }
                dx = Double(vx / maxR)
                dy = Double(vy / maxR)
            }
            let mag = hypot(dx, dy)
            if mag > 1.0 { dx /= mag; dy /= mag }
            onUpdate?(origin, dx, dy)
        }
        override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
            guard let t = trackedTouch, touches.contains(t) else { return }
            let elapsed = t.timestamp - startTime
            emitSample(t, active: false)
            trackedTouch = nil
            onUpdate?(nil, 0, 0)
            if maxMoved < 11.0 && elapsed < 0.24 {
                onQuickTap?()
            }
        }
        override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
            guard let t = trackedTouch, touches.contains(t) else { return }
            emitSample(t, active: false)
            trackedTouch = nil
            onUpdate?(nil, 0, 0)
        }
    }
}

// MARK: - Right Giant Pad (1:1 Coalesced Look + Single Tap Shoot + 2xHold Auto-Fire + Firm Press Jump)

struct LookTouchPad: View {
    let gyroActive: Bool
    let gyroClutched: Bool
    let pitch: Double
    let roll: Double
    let onTouchState: (Bool) -> Void
    let onGyroClutch: (Bool) -> Void
    let onDelta: (Double, Double, Double) -> Void
    let onSingleTap: () -> Void
    let onHoldFire: (Bool) -> Void
    let onTouchSample: (Double, Double, Double, Double, Double, TimeInterval, Bool) -> Void

    @State private var firingFlash = false

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 18)
                .fill(firingFlash ? Color.pink.opacity(0.22) : (gyroClutched ? Color.orange.opacity(0.10) : Color.white.opacity(0.045)))
                .overlay(
                    RoundedRectangle(cornerRadius: 18)
                        .stroke(
                            firingFlash ? Color.pink : (gyroClutched ? Color.orange : (gyroActive ? Color.cyan.opacity(0.60) : Color.white.opacity(0.14))),
                            lineWidth: 1.5
                        )
                )

            // Ultra-subtle artificial horizon watermark inside the Look Pad (zero space wasted!)
            ZStack {
                Circle()
                    .stroke(Color.white.opacity(0.07), lineWidth: 1.2)
                Rectangle()
                    .fill(gyroClutched ? Color.orange.opacity(0.45) : (gyroActive ? Color.cyan.opacity(0.25) : Color.white.opacity(0.10)))
                    .frame(width: 72, height: 2)
                    .offset(y: CGFloat(pitch * 22))
                    .rotationEffect(.degrees(roll * 38))
            }
            .frame(width: 84, height: 84)
            .clipped()
            .allowsHitTesting(false)

            VStack {
                HStack {
                    Text(gyroClutched ? "GYRO CLUTCHED · RECENTER WRISTS" : "LOOK · TAP = SHOOT · 2×HOLD = AUTO · 2-FINGER = CLUTCH")
                        .font(.system(size: 8.5, weight: .semibold))
                        .foregroundStyle(gyroClutched ? .orange : (gyroActive ? .cyan.opacity(0.85) : .gray))
                    Spacer()
                }
                .padding(9)
                Spacer()
                HStack {
                    Spacer()
                    Text("Vol+ Phone · Vol− Map")
                        .font(.system(size: 8.5, weight: .semibold))
                        .foregroundStyle(.gray.opacity(0.7))
                        .padding(9)
                }
            }
            .allowsHitTesting(false)

            LookTouchOverlay(
                onTouchState: onTouchState,
                onGyroClutch: onGyroClutch,
                onDelta: onDelta,
                onSingleTap: {
                    firingFlash = true
                    onSingleTap()
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { firingFlash = false }
                },
                onHoldFire: { down in
                    firingFlash = down
                    onHoldFire(down)
                },
                onTouchSample: onTouchSample
            )
        }
    }
}

private struct LookTouchOverlay: UIViewRepresentable {
    let onTouchState: (Bool) -> Void
    let onGyroClutch: (Bool) -> Void
    let onDelta: (Double, Double, Double) -> Void
    let onSingleTap: () -> Void
    let onHoldFire: (Bool) -> Void
    let onTouchSample: (Double, Double, Double, Double, Double, TimeInterval, Bool) -> Void

    func makeUIView(context: Context) -> LookTouchView {
        let v = LookTouchView()
        v.onTouchState = onTouchState
        v.onGyroClutch = onGyroClutch
        v.onDelta = onDelta
        v.onSingleTap = onSingleTap
        v.onHoldFire = onHoldFire
        v.onTouchSample = onTouchSample
        return v
    }
    func updateUIView(_ uiView: LookTouchView, context: Context) {
        uiView.onTouchState = onTouchState
        uiView.onGyroClutch = onGyroClutch
        uiView.onDelta = onDelta
        uiView.onSingleTap = onSingleTap
        uiView.onHoldFire = onHoldFire
        uiView.onTouchSample = onTouchSample
    }

    final class LookTouchView: UIView {
        var onTouchState: ((Bool) -> Void)?
        var onGyroClutch: ((Bool) -> Void)?
        var onDelta: ((Double, Double, Double) -> Void)?
        var onSingleTap: (() -> Void)?
        var onHoldFire: ((Bool) -> Void)?
        var onTouchSample: ((Double, Double, Double, Double, Double, TimeInterval, Bool) -> Void)?

        private var activeTouches = Set<UITouch>()
        private var primaryTouch: UITouch?
        private var startLoc: CGPoint = .zero
        private var lastLoc: CGPoint = .zero
        private var lastTs: TimeInterval = 0
        private var startTime: TimeInterval = 0
        private var maxMoved: CGFloat = 0
        private var lastTapEndTime: TimeInterval = 0
        private var isHoldFiring = false

        override init(frame: CGRect) {
            super.init(frame: frame)
            isMultipleTouchEnabled = true
            backgroundColor = .clear
        }
        required init?(coder: NSCoder) { fatalError() }

        private func emitSample(_ t: UITouch, loc: CGPoint, active: Bool) {
            let w = max(Double(bounds.width), 1.0)
            let h = max(Double(bounds.height), 1.0)
            let dt = lastTs > 0 ? max(0.001, t.timestamp - lastTs) : 0.008
            let vel = active ? Double(hypot(loc.x - lastLoc.x, loc.y - lastLoc.y)) / dt : 0.0
            lastTs = t.timestamp
            onTouchSample?(
                Double(loc.x) / w, Double(loc.y) / h,
                Double(t.majorRadius), Double(t.majorRadiusTolerance),
                vel, t.timestamp, active
            )
        }

        override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
            activeTouches.formUnion(touches)
            // Two fingers on Right Pad -> instant Gyro Ratchet / Clutch to recenter wrists!
            if activeTouches.count >= 2 {
                onGyroClutch?(true)
                maxMoved = 999 // suppress tap-shoot when clutching
            }
            guard primaryTouch == nil, let t = touches.first else { return }
            primaryTouch = t
            let loc = t.preciseLocation(in: self)
            startLoc = loc
            lastLoc = loc
            lastTs = t.timestamp
            maxMoved = 0
            startTime = t.timestamp
            onTouchState?(true)
            emitSample(t, loc: loc, active: true)

            if activeTouches.count == 1 && (t.timestamp - lastTapEndTime) < 0.28 {
                isHoldFiring = true
                onHoldFire?(true)
            }
        }

        override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
            guard let t = primaryTouch, touches.contains(t) else { return }
            let coalesced = event?.coalescedTouches(for: t) ?? [t]
            var totalDx: Double = 0
            var totalDy: Double = 0
            let firstTs = lastTs
            for ct in coalesced {
                let loc = ct.preciseLocation(in: self)
                totalDx += Double(loc.x - lastLoc.x)
                totalDy += Double(loc.y - lastLoc.y)
                emitSample(ct, loc: loc, active: true)
                lastLoc = loc
                maxMoved = max(maxMoved, hypot(loc.x - startLoc.x, loc.y - startLoc.y))
            }
            let totalDt = firstTs > 0 ? max(0.003, lastTs - firstTs) : 0.008
            if totalDx != 0 || totalDy != 0 {
                onDelta?(totalDx, totalDy, totalDt)
            }
        }

        override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
            activeTouches.subtract(touches)
            if activeTouches.count < 2 {
                onGyroClutch?(false)
            }
            guard let t = primaryTouch, touches.contains(t) else { return }
            let elapsed = t.timestamp - startTime
            emitSample(t, loc: t.preciseLocation(in: self), active: false)
            primaryTouch = nil
            onTouchState?(false)

            if isHoldFiring {
                isHoldFiring = false
                onHoldFire?(false)
                lastTapEndTime = 0
                return
            }

            if maxMoved < 11.0 && elapsed < 0.24 {
                lastTapEndTime = t.timestamp
                onSingleTap?()
            }
        }

        override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
            activeTouches.subtract(touches)
            if activeTouches.count < 2 {
                onGyroClutch?(false)
            }
            guard let t = primaryTouch, touches.contains(t) else { return }
            emitSample(t, loc: t.preciseLocation(in: self), active: false)
            primaryTouch = nil
            onTouchState?(false)
            if isHoldFiring {
                isHoldFiring = false
                onHoldFire?(false)
            }
        }
    }
}

// MARK: - Drive-Mode 10%-100% Analog Gas / Brake Vertical Edge Slider

struct VerticalEdgeSlider: View {
    let value: Double
    let onChange: (Double, Bool) -> Void

    var body: some View {
        GeometryReader { geo in
            ZStack {
                RoundedRectangle(cornerRadius: 14)
                    .fill(Color.white.opacity(0.05))
                    .overlay(RoundedRectangle(cornerRadius: 14).stroke(Color.white.opacity(0.14), lineWidth: 1.5))

                VStack {
                    Text(value > 0.1 ? "\(Int(value * 100))%" : "GAS")
                        .font(.system(size: 8.5, weight: .bold))
                        .foregroundStyle(.green.opacity(0.9))
                        .padding(.top, 6)
                    Spacer()
                    Text(value < -0.86 ? "HBRK" : (value < -0.1 ? "\(Int(-value * 100))%" : "BRK"))
                        .font(.system(size: 8.5, weight: .bold))
                        .foregroundStyle(.red.opacity(0.9))
                        .padding(.bottom, 6)
                }

                Capsule()
                    .fill(value > 0.1 ? Color.green : (value < -0.1 ? Color.red : Color.white.opacity(0.35)))
                    .frame(width: 28, height: 14)
                    .position(
                        x: geo.size.width / 2,
                        y: geo.size.height * CGFloat(0.5 - value * 0.40)
                    )

                VerticalSliderOverlay(onChange: onChange)
            }
        }
    }
}

private struct VerticalSliderOverlay: UIViewRepresentable {
    let onChange: (Double, Bool) -> Void
    func makeUIView(context: Context) -> SliderTouchView {
        let v = SliderTouchView(); v.onChange = onChange; return v
    }
    func updateUIView(_ uiView: SliderTouchView, context: Context) { uiView.onChange = onChange }
    final class SliderTouchView: UIView {
        var onChange: ((Double, Bool) -> Void)?
        private var trackedTouch: UITouch?
        override init(frame: CGRect) { super.init(frame: frame); isMultipleTouchEnabled = true; backgroundColor = .clear }
        required init?(coder: NSCoder) { fatalError() }
        override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
            guard trackedTouch == nil, let t = touches.first else { return }
            trackedTouch = t; report(t)
        }
        override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
            guard let t = trackedTouch, touches.contains(t) else { return }
            report(t)
        }
        override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
            guard let t = trackedTouch, touches.contains(t) else { return }
            trackedTouch = nil; onChange?(0, false)
        }
        override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
            guard let t = trackedTouch, touches.contains(t) else { return }
            trackedTouch = nil; onChange?(0, false)
        }
        private func report(_ touch: UITouch) {
            let y = touch.location(in: self).y
            let h = max(bounds.height, 1)
            let norm = max(-1.0, min(1.0, 1.0 - 2.0 * Double(y / h)))
            onChange?(norm, true)
        }
    }
}
