import AVFoundation
import Combine
import CoreHaptics
import CoreMotion
import Foundation
import MediaPlayer
import UIKit

enum ControlMode: String, CaseIterable {
    case foot = "Foot"
    case drive = "Drive"
}

enum GyroMode: String, CaseIterable {
    case always = "Gyro: ON"
    case touch = "Gyro: TOUCH"
    case aim = "Gyro: AIM"
    case off = "Gyro: OFF"

    var next: GyroMode {
        let all = Self.allCases
        let idx = (all.firstIndex(of: self) ?? 0) + 1
        return all[idx % all.count]
    }
}

enum AirPodsTurnMode: String, CaseIterable, Identifiable {
    case driveLook = "drive_look"
    case alwaysLook = "always_look"
    case cover = "cover"
    case lookBehind = "look_behind"
    case off = "off"

    var id: String { rawValue }
    var label: String {
        switch self {
        case .driveLook: return "Directional Look (Drive Mode Only)"
        case .alwaysLook: return "Directional Look (Always)"
        case .cover: return "Cover (Q) — Either Way"
        case .lookBehind: return "Look Behind (C) — Either Way"
        case .off: return "Off"
        }
    }
}

enum FootRollAction: String, CaseIterable, Identifiable {
    case cover = "q"
    case lookBehind = "c"
    case crouch = "ctrl"
    case view = "v"
    case off = "off"

    var id: String { rawValue }
    var label: String {
        switch self {
        case .cover: return "Cover / Peek (Q)"
        case .lookBehind: return "Look Behind (C)"
        case .crouch: return "Crouch (Ctrl)"
        case .view: return "Camera View (V)"
        case .off: return "Off"
        }
    }
}

private struct TunePatch: Codable {
    var lookSensitivity: Double?
    var gyroYawRWS: Double?
    var gyroPitchRWS: Double?
    var tremorFloor: Double?
    var rollLookBlend: Double?
    var rollActionDeg: Double?
    var hopJumpThresholdG: Double?
    var flickThresholdG: Double?
    var thumbBaselineRadius: Double?
    var firmPressDeltaPt: Double?
    var squishRateThreshold: Double?
    var airpodsNodThreshold: Double?
    var airpodsTiltDeg: Double?
    var airpodsLookGain: Double?
}

enum AirPodsKeyAction: String, CaseIterable, Identifiable {
    case carUse = "f"
    case reload = "r"
    case lookBehind = "c"
    case cover = "q"
    case jump = "space"
    case view = "v"
    case off = "off"

    var id: String { rawValue }
    var label: String {
        switch self {
        case .carUse: return "Car / Interact (F)"
        case .reload: return "Reload (R)"
        case .lookBehind: return "Look Behind (C)"
        case .cover: return "Cover / Peek (Q)"
        case .jump: return "Jump / Handbrake (Space)"
        case .view: return "Camera View (V)"
        case .off: return "Off"
        }
    }
}

enum HardwareButtonAction: String, CaseIterable, Identifiable {
    case phone = "Phone (T)"
    case map = "Map (M)"
    case view = "Camera View (V)"
    case pause = "Pause (Esc)"
    case shootGas = "Shoot / Gas (LMB)"
    case aimBrake = "Aim / Brake (RMB)"
    case jumpBrake = "Jump / Handbrake (Space)"
    case reload = "Reload (R)"
    case carUse = "Car / Use (F)"
    case off = "Off"

    var id: String { rawValue }

    var isTapAction: Bool {
        switch self {
        case .phone, .map, .view, .pause: return true
        default: return false
        }
    }
}

enum PadSide {
    case left
    case right
}

struct PadTouchTelemetry {
    var active: Bool = false
    var nx: Double = 0
    var ny: Double = 0
    var radius: Double = 0
    var tolerance: Double = 0
    var dRadiusDt: Double = 0
    var velocity: Double = 0
    var lastTimestamp: TimeInterval = 0
}

enum CalibrationStage: Equatable {
    case idle
    case holdStill(progress: Double)
    case sweepWrists(progress: Double)
    case hopPhone(progress: Double)
    case done(summary: String)
}

private struct AirPodsWireConfig: Codable {
    var enabled: Bool
    var telemetryOnly: Bool
    var controlMode: String
    var chinUpAction: String
    var chinDownAction: String
    var tiltAction: String
    var turnMode: String
    var nodThreshold: Double
    var invertNod: Bool
    var tiltThresholdDeg: Double
    var turnThresholdDeg: Double
    var lookGain: Double
    var impactAudioEnabled: Bool
    var impactAudioSens: Double
    var impactRedFlashEnabled: Bool
}

@MainActor
final class ControllerEngine: NSObject, ObservableObject, CMHeadphoneMotionManagerDelegate {
    @Published var host: String = "identites-Mac-Mini.local"
    @Published var port: Int = 8444
    @Published var connected: Bool = false
    @Published var pingMs: Int? = nil
    @Published var rttMsPrecise: Double? = nil
    @Published var activeLink: ActiveLinkKind = .offline
    @Published var transportPreference: TransportPreference = .auto {
        didSet {
            transport.preference = transportPreference
            saveSettings()
        }
    }

    var linkBadgeText: String {
        switch activeLink {
        case .usb, .wifi, .bluetooth:
            if let r = rttMsPrecise {
                return r < 10.0 ? String(format: "%@ %.1fms", activeLink.rawValue, r) : String(format: "%@ %.0fms", activeLink.rawValue, r)
            }
            return activeLink.rawValue
        case .websocket:
            return pingMs.map { "WS \($0)ms" } ?? "WS"
        case .offline:
            return connected ? (pingMs.map { "WS \($0)ms" } ?? "WS") : "Offline"
        }
    }

    var isAnyLinkConnected: Bool {
        activeLink != .offline || connected
    }

    @Published var controlMode: ControlMode = .foot
    @Published var gyroMode: GyroMode = .always
    @Published var lookSensitivity: Double = 1.4 { didSet { saveSettings() } }
    @Published var gyroYawRWS: Double = 2.6 { didSet { saveSettings() } }
    @Published var gyroPitchRWS: Double = 1.8 { didSet { saveSettings() } }
    @Published var tremorFloor: Double = 0.020 { didSet { saveSettings() } }
    @Published var invertGyroX: Bool = false { didSet { saveSettings() } }
    @Published var invertGyroY: Bool = false { didSet { saveSettings() } }

    // Phone Side-to-Side Roll (Option 1 + Option 2 unified on Foot!)
    // - Small wrist roll (< rollActionDeg - 4°): blends smoothly into horizontal look when held upright
    // - Steep deliberate roll (>= rollActionDeg, either side): holds Foot Roll Action (Cover Q / Look Behind C)
    @Published var rollLookBlend: Double = 0.45 { didSet { saveSettings() } }
    @Published var footRollAction: FootRollAction = .cover { didSet { saveSettings(); releaseFootRollKey() } }
    @Published var rollActionDeg: Double = 22.0 { didSet { saveSettings() } }
    @Published var footRollActive: Bool = false

    // Steam-Deck Trackball + Gyro Ratchet Clutch + Leash Stick + Tactile Feel + Game Impact Haptics
    @Published var trackballEnabled: Bool = true { didSet { saveSettings() } }
    @Published var leashStickEnabled: Bool = true { didSet { saveSettings() } }
    @Published var tactileStickEnabled: Bool = true { didSet { saveSettings(); if !tactileStickEnabled { updateStickTexture(mag: 0) } } }
    @Published var gyroClutched: Bool = false
    @Published var recoilHapticsEnabled: Bool = true { didSet { saveSettings() } }
    @Published var impactHapticsEnabled: Bool = true { didSet { saveSettings(); syncAirPodsConfigToMac() } }
    @Published var impactHapticsGain: Double = 1.0 { didSet { saveSettings() } }
    @Published var impactAudioSens: Double = 1.0 { didSet { saveSettings(); syncAirPodsConfigToMac() } }
    @Published var impactRedFlashEnabled: Bool = true { didSet { saveSettings(); syncAirPodsConfigToMac() } }
    @Published var impactFlashAlpha: Double = 0.0

    // Eyes-up gesture controls
    @Published var hopJumpEnabled: Bool = true { didSet { saveSettings() } }
    @Published var hopJumpThresholdG: Double = 0.85 { didSet { saveSettings() } }
    @Published var flickReloadEnabled: Bool = true { didSet { saveSettings() } }
    @Published var flickThresholdG: Double = 1.45 { didSet { saveSettings() } }
    @Published var firmPressJumpEnabled: Bool = false { didSet { saveSettings() } }
    @Published var thumbBaselineRadius: Double = 21.0 { didSet { saveSettings() } }
    @Published var firmPressDeltaPt: Double = 6.5 { didSet { saveSettings() } }
    @Published var squishRateThreshold: Double = 48.0 { didSet { saveSettings() } }
    @Published var lastLiveRadius: Double = 0.0
    @Published var lastLiveSquishRate: Double = 0.0
    @Published var lastVertG: Double = 0.0
    @Published var lastHorizG: Double = 0.0

    // AirPods Pro 6-DOF Motion (works whether paired to Mac OR iPhone!)
    @Published var airpodsEnabled: Bool = true { didSet { saveSettings(); syncAirPodsConfigToMac() } }
    @Published var airpodsTelemetryOnly: Bool = false { didSet { saveSettings(); syncAirPodsConfigToMac() } }
    @Published var airpodsChinUpAction: AirPodsKeyAction = .jump { didSet { saveSettings(); syncAirPodsConfigToMac() } }
    @Published var airpodsChinDownAction: AirPodsKeyAction = .off { didSet { saveSettings(); syncAirPodsConfigToMac() } }
    @Published var airpodsTiltAction: AirPodsKeyAction = .lookBehind { didSet { saveSettings(); syncAirPodsConfigToMac() } }
    @Published var airpodsTurnMode: AirPodsTurnMode = .driveLook { didSet { saveSettings(); syncAirPodsConfigToMac() } }
    @Published var airpodsNodThreshold: Double = 2.05 { didSet { saveSettings(); syncAirPodsConfigToMac() } }
    @Published var airpodsInvertNod: Bool = false { didSet { saveSettings(); syncAirPodsConfigToMac() } }
    @Published var airpodsTiltDeg: Double = 20.0 { didSet { saveSettings(); syncAirPodsConfigToMac() } }
    @Published var airpodsTurnDeg: Double = 24.0 { didSet { saveSettings(); syncAirPodsConfigToMac() } }
    @Published var airpodsLookGain: Double = 1.20 { didSet { saveSettings(); syncAirPodsConfigToMac() } }
    @Published var airpodsConnectedMac: Bool = false
    @Published var airpodsConnectedIOS: Bool = false
    @Published var headYawDeg: Double = 0.0
    @Published var headPitchDeg: Double = 0.0
    @Published var headRollDeg: Double = 0.0

    var airpodsSourceLabel: String? {
        if airpodsConnectedMac { return "Mac" }
        if airpodsConnectedIOS { return "iPhone" }
        return nil
    }

    // Physical iPhone Volume Button mappings
    @Published var volUpAction: HardwareButtonAction = .phone
    @Published var volDownAction: HardwareButtonAction = .map
    @Published var volUpActive: Bool = false
    @Published var volDownActive: Bool = false

    // Visual pulse feedback
    @Published var bannerEvent: String? = nil

    // 60 Hz Full-Sensor Telemetry Recorder
    @Published var isRecording: Bool = false
    @Published var recordedSamples: Int = 0
    @Published var lastSampleHz: Int = 120

    // Personal Hand Calibration
    @Published var calibrationStage: CalibrationStage = .idle

    // Live motion & pad telemetry
    @Published var horizonPitch: Double = 0.0
    @Published var horizonRoll: Double = 0.0
    @Published var gyroActiveNow: Bool = false
    @Published var sliderValue: Double = 0.0
    @Published var stickSpeedZone: String = ""
    @Published var stickMagnitude: Double = 0.0

    private let transport = LowLatencyTransport()
    private var session: URLSession?
    private var wsTask: URLSessionWebSocketTask?
    private var reconnectTask: Task<Void, Never>?
    private var pingTimer: Timer?
    private var pwmTimer: Timer?
    private var telemetryTimer: Timer?
    private var bannerClearWork: DispatchWorkItem?

    private let motionManager = CMMotionManager()
    private let headphoneManager = CMHeadphoneMotionManager()
    private var hapticEngine: CHHapticEngine?
    private var stickTexturePlayer: CHHapticAdvancedPatternPlayer?
    private var stickTextureRunning: Bool = false
    private var inForwardCompassNotch: Bool = false
    private var lastCompassTickTime: TimeInterval = 0.0
    private let fallbackLight = UIImpactFeedbackGenerator(style: .light)
    private let fallbackMedium = UIImpactFeedbackGenerator(style: .medium)
    private let fallbackHeavy = UIImpactFeedbackGenerator(style: .heavy)

    // Full 120 Hz Phone IMU state
    private var rollZero: Double = 0.0
    private var pitchZero: Double = 0.0
    private var lastRawRoll: Double = 0.0
    private var lastRawPitch: Double = 0.0
    private var driveSteerTilt: Double = 0.0
    private var lastMotionTimestamp: TimeInterval = 0.0
    private var lastDt: Double = 1.0 / 120.0
    private var lastYawRate: Double = 0.0
    private var lastPitchRate: Double = 0.0
    private var lastRR: (Double, Double, Double) = (0, 0, 0)
    private var lastUA: (Double, Double, Double) = (0, 0, 0)
    private var lastAccelMag: Double = 0.0
    private var lastG: (Double, Double, Double) = (0, 0, -1)
    private var lastAtt: (Double, Double, Double) = (0, 0, 0)
    private var lastRollDeg: Double = 0.0
    private var footRollHeldKey: String? = nil
    private var lastFlickTime: TimeInterval = 0.0
    private var lastHopJumpTime: TimeInterval = 0.0
    private var gyroStabilizeUntil: TimeInterval = 0.0
    private var isLoadingSettings: Bool = false

    // iOS AirPods Pro IMU state (when paired to iPhone)
    private var apZeroYaw: Double = 0.0
    private var apZeroPitch: Double = 0.0
    private var apZeroRoll: Double = 0.0
    private var apHasZero = false
    private var apLastRawYaw: Double = 0.0
    private var apLastRawPitch: Double = 0.0
    private var apLastRawRoll: Double = 0.0
    private var apLastTs: TimeInterval = 0.0
    private var apLastRR: (Double, Double, Double) = (0, 0, 0)
    private var apLastUA: (Double, Double, Double) = (0, 0, 0)
    private var apLastPitchGestureTime: TimeInterval = 0.0
    private var apTiltHeldKey: String? = nil
    private var apTurnHeldKey: String? = nil

    // Dual-pad rich touch telemetry (coalesced 120-240 Hz!)
    private var leftPadTel = PadTouchTelemetry()
    private var rightPadTel = PadTouchTelemetry()

    // Flagship DSP filters (1-Euro adaptive gyro, thermal bias canceller, 120Hz Sigma-Delta analog stick)
    private var yawOneEuro = OneEuroFilter(minCutoff: 2.2, beta: 0.14, dCutoff: 1.0)
    private var pitchOneEuro = OneEuroFilter(minCutoff: 2.2, beta: 0.14, dCutoff: 1.0)
    private var gyroBias = AdaptiveGyroBias()
    private var sdFwd = SigmaDeltaAxis()
    private var sdSteer = SigmaDeltaAxis()

    // Steam-Deck Trackball momentum + haptic recoil + edge proximity state
    private var trackballVx: Double = 0.0
    private var trackballVy: Double = 0.0
    private var trackballSpinning: Bool = false
    private var trackballTickAccum: Double = 0.0
    private var lastEdgeTickTime: TimeInterval = 0.0
    private var lastRecoilTickTime: TimeInterval = 0.0
    private var endpointPollCounter: Int = 0

    private var stickX: Double = 0.0
    private var stickY: Double = 0.0
    private var sprintLatched: Bool = false
    private var lastZoneIdx: Int = 0
    private var lastGasStep: Int = 0
    private var lastBrakeStep: Int = 0

    private var lookPadTouched: Bool = false
    private var aimHeld: Bool = false
    private var lastFirmJumpTime: TimeInterval = 0.0
    private var rollingRadius: Double = 21.0
    private var rollingRadiusInit = false

    private var keyState: [String: Bool] = [:]
    private var mouseState: [String: Bool] = [:]
    private var pendingDx: Double = 0.0
    private var pendingDy: Double = 0.0

    // Calibration collectors
    private var calTask: Task<Void, Never>?
    private var calTremorSamples: [Double] = []
    private var calPeakYawRad: Double = 0.0
    private var calYawIntegrated: Double = 0.0
    private var calPeakHopG: Double = 0.0

    // Hardware volume button KVO state
    private var volumeObs: NSKeyValueObservation?
    private weak var hiddenVolumeSlider: UISlider?
    private var isResettingVolume = false
    private let volumeAnchor: Float = 0.5
    private var volUpReleaseTimer: Timer?
    private var volDownReleaseTimer: Timer?
    private var lastVolUpTapTime: TimeInterval = 0
    private var lastVolDownTapTime: TimeInterval = 0

    override init() {
        super.init()
        loadSettings()
        transport.preference = transportPreference
        transport.onStatusChange = { [weak self] link, rtt in
            guard let self else { return }
            self.activeLink = link
            self.rttMsPrecise = rtt
            if let rtt {
                self.pingMs = Int(rtt.rounded())
            }
        }
        transport.onHapticImpact = { [weak self] intensity, sharpness, durMs in
            self?.playGameImpact(intensity: intensity, sharpness: sharpness, durationMs: durMs)
        }
        setupHaptics()
        startMotion()
        startHeadphoneMotion()
        startTimers()
        setupVolumeButtons()
        connect()
    }

    // MARK: - Persistent Hillclimb Settings (UserDefaults)

    private func loadSettings() {
        isLoadingSettings = true
        defer { isLoadingSettings = false }
        let d = UserDefaults.standard
        if d.object(forKey: "pp_lookSens") != nil { lookSensitivity = d.double(forKey: "pp_lookSens") }
        if d.object(forKey: "pp_yawRWS") != nil { gyroYawRWS = d.double(forKey: "pp_yawRWS") }
        if d.object(forKey: "pp_pitchRWS") != nil { gyroPitchRWS = d.double(forKey: "pp_pitchRWS") }
        if d.object(forKey: "pp_tremor") != nil { tremorFloor = d.double(forKey: "pp_tremor") }
        if d.object(forKey: "pp_rollBlend") != nil { rollLookBlend = d.double(forKey: "pp_rollBlend") }
        if let raw = d.string(forKey: "pp_footRollAct"), let act = FootRollAction(rawValue: raw) { footRollAction = act }
        if d.object(forKey: "pp_rollDeg") != nil { rollActionDeg = d.double(forKey: "pp_rollDeg") }
        if d.object(forKey: "pp_hopJumpOn") != nil { hopJumpEnabled = d.bool(forKey: "pp_hopJumpOn") }
        if d.object(forKey: "pp_hopJumpG") != nil { hopJumpThresholdG = d.double(forKey: "pp_hopJumpG") }
        if d.object(forKey: "pp_flickG") != nil { flickThresholdG = d.double(forKey: "pp_flickG") }
        if d.object(forKey: "pp_firmJumpOn") != nil { firmPressJumpEnabled = d.bool(forKey: "pp_firmJumpOn") }
        if d.object(forKey: "pp_thumbBase") != nil {
            thumbBaselineRadius = d.double(forKey: "pp_thumbBase")
            rollingRadius = thumbBaselineRadius
        }
        if d.object(forKey: "pp_firmDelta") != nil { firmPressDeltaPt = d.double(forKey: "pp_firmDelta") }
        if d.object(forKey: "pp_squishRate") != nil { squishRateThreshold = d.double(forKey: "pp_squishRate") }
        if d.object(forKey: "pp_apEnabled") != nil { airpodsEnabled = d.bool(forKey: "pp_apEnabled") }
        if d.object(forKey: "pp_apNod") != nil { airpodsNodThreshold = d.double(forKey: "pp_apNod") }
        if d.object(forKey: "pp_apTilt") != nil { airpodsTiltDeg = d.double(forKey: "pp_apTilt") }
        if d.object(forKey: "pp_apLook") != nil { airpodsLookGain = d.double(forKey: "pp_apLook") }
        if d.object(forKey: "pp_invGX") != nil { invertGyroX = d.bool(forKey: "pp_invGX") }
        if d.object(forKey: "pp_invGY") != nil { invertGyroY = d.bool(forKey: "pp_invGY") }
        if d.object(forKey: "pp_invNod") != nil { airpodsInvertNod = d.bool(forKey: "pp_invNod") }
        if d.object(forKey: "pp_trackball") != nil { trackballEnabled = d.bool(forKey: "pp_trackball") }
        if d.object(forKey: "pp_leashStick") != nil { leashStickEnabled = d.bool(forKey: "pp_leashStick") }
        if d.object(forKey: "pp_tactileStick") != nil { tactileStickEnabled = d.bool(forKey: "pp_tactileStick") }
        if d.object(forKey: "pp_recoilHap") != nil { recoilHapticsEnabled = d.bool(forKey: "pp_recoilHap") }
        if d.object(forKey: "pp_impOn") != nil { impactHapticsEnabled = d.bool(forKey: "pp_impOn") }
        if d.object(forKey: "pp_impGain") != nil { impactHapticsGain = d.double(forKey: "pp_impGain") }
        if d.object(forKey: "pp_impSens") != nil { impactAudioSens = d.double(forKey: "pp_impSens") }
        if d.object(forKey: "pp_impRed") != nil { impactRedFlashEnabled = d.bool(forKey: "pp_impRed") }
        if let raw = d.string(forKey: "pp_transport"), let pref = TransportPreference(rawValue: raw) {
            transportPreference = pref
        }
    }

    private func saveSettings() {
        guard !isLoadingSettings else { return }
        let d = UserDefaults.standard
        d.set(lookSensitivity, forKey: "pp_lookSens")
        d.set(gyroYawRWS, forKey: "pp_yawRWS")
        d.set(gyroPitchRWS, forKey: "pp_pitchRWS")
        d.set(tremorFloor, forKey: "pp_tremor")
        d.set(rollLookBlend, forKey: "pp_rollBlend")
        d.set(footRollAction.rawValue, forKey: "pp_footRollAct")
        d.set(rollActionDeg, forKey: "pp_rollDeg")
        d.set(hopJumpEnabled, forKey: "pp_hopJumpOn")
        d.set(hopJumpThresholdG, forKey: "pp_hopJumpG")
        d.set(flickThresholdG, forKey: "pp_flickG")
        d.set(firmPressJumpEnabled, forKey: "pp_firmJumpOn")
        d.set(thumbBaselineRadius, forKey: "pp_thumbBase")
        d.set(firmPressDeltaPt, forKey: "pp_firmDelta")
        d.set(squishRateThreshold, forKey: "pp_squishRate")
        d.set(airpodsEnabled, forKey: "pp_apEnabled")
        d.set(airpodsNodThreshold, forKey: "pp_apNod")
        d.set(airpodsTiltDeg, forKey: "pp_apTilt")
        d.set(airpodsLookGain, forKey: "pp_apLook")
        d.set(invertGyroX, forKey: "pp_invGX")
        d.set(invertGyroY, forKey: "pp_invGY")
        d.set(airpodsInvertNod, forKey: "pp_invNod")
        d.set(trackballEnabled, forKey: "pp_trackball")
        d.set(leashStickEnabled, forKey: "pp_leashStick")
        d.set(tactileStickEnabled, forKey: "pp_tactileStick")
        d.set(recoilHapticsEnabled, forKey: "pp_recoilHap")
        d.set(impactHapticsEnabled, forKey: "pp_impOn")
        d.set(impactHapticsGain, forKey: "pp_impGain")
        d.set(impactAudioSens, forKey: "pp_impSens")
        d.set(impactRedFlashEnabled, forKey: "pp_impRed")
        d.set(transportPreference.rawValue, forKey: "pp_transport")
    }

    func resetDefaults() {
        isLoadingSettings = true
        lookSensitivity = 1.4
        gyroYawRWS = 2.6
        gyroPitchRWS = 1.8
        tremorFloor = 0.020
        rollLookBlend = 0.45
        footRollAction = .cover
        rollActionDeg = 22.0
        hopJumpEnabled = true
        hopJumpThresholdG = 0.85
        flickThresholdG = 1.45
        firmPressJumpEnabled = false
        thumbBaselineRadius = 21.0
        rollingRadius = 21.0
        firmPressDeltaPt = 6.5
        squishRateThreshold = 48.0
        airpodsNodThreshold = 2.05
        airpodsTiltDeg = 20.0
        airpodsLookGain = 1.20
        invertGyroX = false
        invertGyroY = false
        airpodsInvertNod = false
        isLoadingSettings = false
        saveSettings()
        syncAirPodsConfigToMac()
        hapticMedium()
        flashBanner("Defaults Restored")
    }

    private func applyTunePatch(_ jsonStr: String) {
        guard let data = jsonStr.data(using: .utf8),
              let patch = try? JSONDecoder().decode(TunePatch.self, from: data) else { return }
        isLoadingSettings = true
        if let v = patch.lookSensitivity { lookSensitivity = min(3.5, max(0.5, v)) }
        if let v = patch.gyroYawRWS { gyroYawRWS = min(5.0, max(0.8, v)) }
        if let v = patch.gyroPitchRWS { gyroPitchRWS = min(4.0, max(0.6, v)) }
        if let v = patch.tremorFloor { tremorFloor = min(0.08, max(0.01, v)) }
        if let v = patch.rollLookBlend { rollLookBlend = min(1.0, max(0.0, v)) }
        if let v = patch.rollActionDeg { rollActionDeg = min(35.0, max(14.0, v)) }
        if let v = patch.hopJumpThresholdG { hopJumpThresholdG = min(1.8, max(0.45, v)) }
        if let v = patch.flickThresholdG { flickThresholdG = min(2.8, max(1.0, v)) }
        if let v = patch.thumbBaselineRadius { thumbBaselineRadius = v; rollingRadius = v }
        if let v = patch.firmPressDeltaPt { firmPressDeltaPt = min(14.0, max(3.0, v)) }
        if let v = patch.squishRateThreshold { squishRateThreshold = min(120.0, max(20.0, v)) }
        if let v = patch.airpodsNodThreshold { airpodsNodThreshold = min(3.5, max(1.2, v)) }
        if let v = patch.airpodsTiltDeg { airpodsTiltDeg = min(35.0, max(12.0, v)) }
        if let v = patch.airpodsLookGain { airpodsLookGain = min(2.5, max(0.4, v)) }
        isLoadingSettings = false
        saveSettings()
        syncAirPodsConfigToMac()
        hapticReload()
        flashBanner("Hillclimb Tuning Applied!")
    }

    private func releaseFootRollKey() {
        if let k = footRollHeldKey {
            setKey(k, down: false)
            footRollHeldKey = nil
        }
        footRollActive = false
    }

    // MARK: - CoreHaptics Eyes-Up Tactile Signatures

    private func setupHaptics() {
        fallbackLight.prepare()
        fallbackMedium.prepare()
        fallbackHeavy.prepare()
        guard CHHapticEngine.capabilitiesForHardware().supportsHaptics else { return }
        do {
            let eng = try CHHapticEngine()
            eng.resetHandler = { [weak self] in
                Task { @MainActor [weak self] in
                    try? self?.hapticEngine?.start()
                    self?.stickTexturePlayer = nil
                    self?.stickTextureRunning = false
                }
            }
            try eng.start()
            hapticEngine = eng
        } catch {
            hapticEngine = nil
        }
    }

    private func ensureStickTexturePlayer() -> CHHapticAdvancedPatternPlayer? {
        if let p = stickTexturePlayer { return p }
        guard let eng = hapticEngine else { return nil }
        do {
            let ev = CHHapticEvent(
                eventType: .hapticContinuous,
                parameters: [
                    CHHapticEventParameter(parameterID: .hapticIntensity, value: 0.25),
                    CHHapticEventParameter(parameterID: .hapticSharpness, value: 0.22),
                ],
                relativeTime: 0,
                duration: 1.0
            )
            let pat = try CHHapticPattern(events: [ev], parameters: [])
            let player = try eng.makeAdvancedPlayer(with: pat)
            player.loopEnabled = true
            stickTexturePlayer = player
            return player
        } catch {
            return nil
        }
    }

    /// Continuous subtle velvet stick-pull tension (0 at deadzone -> subtle hum at Walk/Run -> crisp drive at Sprint)
    private func updateStickTexture(mag: Double) {
        guard tactileStickEnabled, mag >= 0.14 else {
            if stickTextureRunning {
                try? stickTexturePlayer?.stop(atTime: CHHapticTimeImmediate)
                stickTextureRunning = false
            }
            return
        }
        guard let player = ensureStickTexturePlayer() else { return }
        let norm = min(1.0, max(0.0, (mag - 0.14) / 0.86))
        // Scale relative to pattern's base 0.25 intensity: 0.18..0.95 -> ~0.045..0.24 real motor intensity (subtle, non-fatiguing!)
        let dynIntensity = Float(0.18 + norm * norm * 0.77)
        let dynSharpness = Float(0.16 + norm * 0.22)
        do {
            if !stickTextureRunning {
                try player.start(atTime: CHHapticTimeImmediate)
                stickTextureRunning = true
            }
            try player.sendParameters([
                CHHapticDynamicParameter(parameterID: .hapticIntensityControl, value: dynIntensity, relativeTime: 0),
                CHHapticDynamicParameter(parameterID: .hapticSharpnessControl, value: dynSharpness, relativeTime: 0),
            ], atTime: CHHapticTimeImmediate)
        } catch {
            stickTextureRunning = false
            stickTexturePlayer = nil
        }
    }

    func playTexture(intensity: Float, sharpness: Float, doublePulse: Bool = false) {
        guard let eng = hapticEngine else {
            if intensity > 0.75 { fallbackHeavy.impactOccurred() }
            else if intensity > 0.45 { fallbackMedium.impactOccurred() }
            else { fallbackLight.impactOccurred() }
            return
        }
        do {
            var events = [
                CHHapticEvent(
                    eventType: .hapticTransient,
                    parameters: [
                        CHHapticEventParameter(parameterID: .hapticIntensity, value: intensity),
                        CHHapticEventParameter(parameterID: .hapticSharpness, value: sharpness),
                    ],
                    relativeTime: 0
                )
            ]
            if doublePulse {
                events.append(
                    CHHapticEvent(
                        eventType: .hapticTransient,
                        parameters: [
                            CHHapticEventParameter(parameterID: .hapticIntensity, value: min(1.0, intensity + 0.15)),
                            CHHapticEventParameter(parameterID: .hapticSharpness, value: min(1.0, sharpness + 0.2)),
                        ],
                        relativeTime: 0.065
                    )
                )
            }
            let pattern = try CHHapticPattern(events: events, parameters: [])
            let player = try eng.makePlayer(with: pattern)
            try player.start(atTime: 0)
        } catch {
            fallbackLight.impactOccurred()
        }
    }

    func hapticLight() { playTexture(intensity: 0.35, sharpness: 0.4) }
    func hapticMedium() { playTexture(intensity: 0.65, sharpness: 0.65) }
    func hapticJump() { playTexture(intensity: 0.95, sharpness: 0.25) }
    func hapticShoot() { playTexture(intensity: 0.80, sharpness: 0.95) }
    func hapticReload() { playTexture(intensity: 0.75, sharpness: 0.85, doublePulse: true) }
    func hapticInteract() { playTexture(intensity: 0.60, sharpness: 0.55, doublePulse: true) }

    /// DualSense-style real-time game impact player (punches, bullet hits, crashes, explosions!)
    func playGameImpact(intensity: Float, sharpness: Float, durationMs: Int) {
        guard impactHapticsEnabled else { return }
        let scaled = min(1.0, max(0.15, intensity * Float(impactHapticsGain)))

        // Subtle peripheral red border flash on heavy hits (eyes-up confirmation!)
        if scaled >= 0.78 && durationMs >= 100 {
            impactFlashAlpha = min(0.55, Double(scaled) * 0.50)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.14) { [weak self] in
                self?.impactFlashAlpha = 0.0
            }
        }

        guard let eng = hapticEngine else {
            if scaled > 0.7 { fallbackHeavy.impactOccurred() }
            else if scaled > 0.4 { fallbackMedium.impactOccurred() }
            else { fallbackLight.impactOccurred() }
            return
        }
        do {
            var events: [CHHapticEvent] = [
                CHHapticEvent(
                    eventType: .hapticTransient,
                    parameters: [
                        CHHapticEventParameter(parameterID: .hapticIntensity, value: scaled),
                        CHHapticEventParameter(parameterID: .hapticSharpness, value: sharpness),
                    ],
                    relativeTime: 0
                )
            ]
            var curves: [CHHapticParameterCurve] = []
            if durationMs > 50 {
                let durSec = min(0.30, max(0.055, Double(durationMs) / 1000.0))
                events.append(
                    CHHapticEvent(
                        eventType: .hapticContinuous,
                        parameters: [
                            CHHapticEventParameter(parameterID: .hapticIntensity, value: min(1.0, scaled * 0.88)),
                            CHHapticEventParameter(parameterID: .hapticSharpness, value: max(0.15, sharpness * 0.55)),
                        ],
                        relativeTime: 0.012,
                        duration: durSec
                    )
                )
                curves.append(
                    CHHapticParameterCurve(
                        parameterID: .hapticIntensityControl,
                        controlPoints: [
                            .init(relativeTime: 0.012, value: 1.0),
                            .init(relativeTime: 0.012 + durSec * 0.45, value: 0.55),
                            .init(relativeTime: 0.012 + durSec, value: 0.0),
                        ],
                        relativeTime: 0
                    )
                )
            }
            let pattern = try CHHapticPattern(events: events, parameterCurves: curves)
            let player = try eng.makePlayer(with: pattern)
            try player.start(atTime: 0)
        } catch {
            fallbackHeavy.impactOccurred()
        }
    }

    func flashBanner(_ text: String) {
        bannerEvent = text
        bannerClearWork?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.bannerEvent = nil }
        bannerClearWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8, execute: work)
    }

    // MARK: - 60 Hz Full-Sensor Telemetry Recorder

    func toggleRecording() {
        hapticMedium()
        if isRecording {
            isRecording = false
            sendRaw("REC_STOP")
            flashBanner("Saved \(recordedSamples) samples")
        } else {
            recordedSamples = 0
            isRecording = true
            sendRaw("REC_START")
            flashBanner("Recording 60Hz Full Sensors…")
        }
    }

    func logEvent(_ name: String, extra: [String: Any] = [:]) {
        guard isRecording else { return }
        var obj: [String: Any] = ["k": "ev", "t": Int(Date().timeIntervalSince1970 * 1000), "name": name]
        for (k, v) in extra { obj[k] = v }
        if let data = try? JSONSerialization.data(withJSONObject: obj),
           let str = String(data: data, encoding: .utf8) {
            sendRaw("T \(str)")
        }
    }

    // MARK: - 10-Second Personal Hand Calibration

    func startCalibration() {
        calTask?.cancel()
        calTremorSamples.removeAll()
        calPeakYawRad = 0
        calYawIntegrated = 0
        calPeakHopG = 0
        hapticMedium()

        calTask = Task { @MainActor [weak self] in
            guard let self else { return }
            for step in 0...25 {
                guard !Task.isCancelled else { return }
                self.calibrationStage = .holdStill(progress: Double(step) / 25.0)
                try? await Task.sleep(nanoseconds: 100_000_000)
            }
            self.hapticLight()

            self.calYawIntegrated = 0
            self.calPeakYawRad = 0
            for step in 0...30 {
                guard !Task.isCancelled else { return }
                self.calibrationStage = .sweepWrists(progress: Double(step) / 30.0)
                try? await Task.sleep(nanoseconds: 100_000_000)
            }
            self.hapticLight()

            self.calPeakHopG = 0
            for step in 0...30 {
                guard !Task.isCancelled else { return }
                self.calibrationStage = .hopPhone(progress: Double(step) / 30.0)
                try? await Task.sleep(nanoseconds: 100_000_000)
            }

            var notes: [String] = []
            if !self.calTremorSamples.isEmpty {
                let rms = sqrt(self.calTremorSamples.map { $0 * $0 }.reduce(0, +) / Double(self.calTremorSamples.count))
                self.tremorFloor = min(0.08, max(0.012, rms * 1.4))
                notes.append(String(format: "Tremor %.3f rad/s", self.tremorFloor))
            }
            if self.calPeakYawRad > 0.18 {
                let idealYaw = min(4.6, max(1.4, 1.48 / self.calPeakYawRad))
                self.gyroYawRWS = (idealYaw * 5.0).rounded() / 5.0
                self.gyroPitchRWS = ((idealYaw * 0.70) * 5.0).rounded() / 5.0
                notes.append(String(format: "Yaw %.1fx · Pitch %.1fx", self.gyroYawRWS, self.gyroPitchRWS))
            }
            if self.calPeakHopG > 0.55 {
                let idealHop = min(1.5, max(0.50, self.calPeakHopG * 0.62))
                self.hopJumpThresholdG = (idealHop * 20.0).rounded() / 20.0
                notes.append(String(format: "Hop Jump %.2fg (peak %.2fg)", self.hopJumpThresholdG, self.calPeakHopG))
            }
            self.calibrateMotion()
            self.hapticReload()
            self.calibrationStage = .done(summary: notes.isEmpty ? "Calibrated!" : notes.joined(separator: "\n"))
        }
    }

    func cancelCalibration() {
        calTask?.cancel()
        calibrationStage = .idle
    }

    // MARK: - Coalesced 120-240 Hz Touch Telemetry + Squish-Velocity Firm-Press Jump

    func observeTouchSample(
        side: PadSide,
        nx: Double,
        ny: Double,
        radius: Double,
        tolerance: Double,
        velocity: Double,
        timestamp: TimeInterval,
        active: Bool
    ) {
        var tel = (side == .left) ? leftPadTel : rightPadTel
        if !active {
            tel.active = false
            tel.dRadiusDt = 0
            tel.velocity = 0
            tel.lastTimestamp = 0
            if side == .left { leftPadTel = tel } else { rightPadTel = tel }
            return
        }

        var dRdT: Double = 0
        if tel.active && tel.lastTimestamp > 0 && radius > 1.0 && tel.radius > 1.0 {
            let dt = timestamp - tel.lastTimestamp
            if dt > 0.001 && dt < 0.2 {
                dRdT = (radius - tel.radius) / dt
            }
        }
        tel.active = true
        tel.nx = min(1.0, max(0.0, nx))
        tel.ny = min(1.0, max(0.0, ny))
        tel.radius = radius
        tel.tolerance = tolerance
        tel.dRadiusDt = dRdT
        tel.velocity = velocity
        tel.lastTimestamp = timestamp
        if side == .left { leftPadTel = tel } else { rightPadTel = tel }

        // Eyes-up tactile pad bezel proximity tick (guides smaller thumbs back to center without looking!)
        if nx < 0.05 || nx > 0.95 || ny < 0.05 || ny > 0.95 {
            let now = ProcessInfo.processInfo.systemUptime
            if (now - lastEdgeTickTime) > 0.40 {
                lastEdgeTickTime = now
                playTexture(intensity: 0.24, sharpness: 0.75)
            }
        }

        if radius > 1.0 {
            lastLiveRadius = radius
            if abs(dRdT) < 400 {
                lastLiveSquishRate = dRdT
            }
            observeThumbRadius(radius, squishRate: dRdT)
        }
    }

    func observeThumbRadius(_ radius: Double, squishRate: Double = 0.0) {
        guard radius > 1.0 else { return }
        lastLiveRadius = radius

        if !rollingRadiusInit {
            rollingRadius = radius
            rollingRadiusInit = true
            return
        }
        if radius < rollingRadius + firmPressDeltaPt * 0.6 {
            rollingRadius = rollingRadius * 0.96 + radius * 0.04
        }

        guard firmPressJumpEnabled else { return }
        let base = max(thumbBaselineRadius, rollingRadius)
        let absoluteHit = radius >= (base + firmPressDeltaPt)
        // Fast deliberate squish velocity catches intentional firm press 20-40ms earlier!
        let velocityHit = squishRate >= squishRateThreshold && radius >= (base + firmPressDeltaPt * 0.65)
        if absoluteHit || velocityHit {
            let now = ProcessInfo.processInfo.systemUptime
            if (now - lastFirmJumpTime) > 0.45 {
                lastFirmJumpTime = now
                triggerJump(source: velocityHit && !absoluteHit ? "firm_squish_jump" : "firm_jump", radius: radius, squishRate: squishRate)
            }
        }
    }

    func triggerJump(source: String = "tap", radius: Double = 0, squishRate: Double = 0) {
        hapticJump()
        flashBanner(controlMode == .drive ? "HANDBRAKE" : "JUMP")
        logEvent(source, extra: ["r": r1(radius), "dr": r1(squishRate)])
        setKey("space", down: true)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) { [weak self] in
            self?.setKey("space", down: false)
        }
    }

    private var enterPressStart: TimeInterval = 0
    private var exitHoldWorkItem: DispatchWorkItem?
    @Published var exitHoldArmed: Bool = false

    /// Dedicated Enter / Take Over Vehicle (F) button:
    /// - FOOT mode: immediate F press with >=180ms minimum hold (reliably sits down at boat wheel / enters car!)
    /// - DRIVE mode: requires deliberate 0.50s hold before firing F so accidental brushes NEVER exit the boat/car!
    func setVehicleEnterExitButton(down: Bool) {
        if controlMode == .foot {
            if down {
                enterPressStart = ProcessInfo.processInfo.systemUptime
                hapticInteract()
                flashBanner("DRIVE / ENTER VEHICLE (F)")
                logEvent("vehicle_enter_down")
                setKey("f", down: true)
            } else {
                let elapsed = ProcessInfo.processInfo.systemUptime - enterPressStart
                let remain = max(0.0, 0.18 - elapsed)
                if remain > 0.005 {
                    DispatchQueue.main.asyncAfter(deadline: .now() + remain) { [weak self] in
                        self?.setKey("f", down: false)
                    }
                } else {
                    setKey("f", down: false)
                }
            }
        } else {
            // DRIVE mode: 0.50s hold-to-exit guard prevents accidental standing up while driving!
            if down {
                exitHoldWorkItem?.cancel()
                exitHoldArmed = true
                hapticLight()
                flashBanner("HOLD 0.5s TO EXIT VEHICLE…")
                let item = DispatchWorkItem { [weak self] in
                    guard let self, self.exitHoldArmed else { return }
                    self.exitHoldArmed = false
                    self.hapticJump()
                    self.flashBanner("EXITING VEHICLE (F)")
                    self.logEvent("vehicle_exit_confirmed")
                    self.setKey("f", down: true)
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.18) { [weak self] in
                        self?.setKey("f", down: false)
                    }
                }
                exitHoldWorkItem = item
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.50, execute: item)
            } else {
                if exitHoldArmed {
                    exitHoldWorkItem?.cancel()
                    exitHoldWorkItem = nil
                    exitHoldArmed = false
                }
            }
        }
    }

    func triggerCarInteract() {
        hapticInteract()
        flashBanner("DRIVE / ENTER (F)")
        logEvent("car_interact")
        setKey("f", down: true)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.18) { [weak self] in
            self?.setKey("f", down: false)
        }
    }

    // MARK: - AirPods Pro 6-DOF Motion (iOS Native + Mac Bridge Sync)

    private func startHeadphoneMotion() {
        guard headphoneManager.isDeviceMotionAvailable else { return }
        headphoneManager.delegate = self
        headphoneManager.startDeviceMotionUpdates(to: .main) { [weak self] motion, _ in
            guard let self, let motion else { return }
            self.processIOSHeadMotion(motion)
        }
    }

    nonisolated func headphoneMotionManagerDidConnect(_ manager: CMHeadphoneMotionManager) {
        Task { @MainActor [weak self] in
            self?.airpodsConnectedIOS = true
            self?.apHasZero = false
            self?.flashBanner("🎧 AirPods Pro Connected (iPhone)")
        }
    }

    nonisolated func headphoneMotionManagerDidDisconnect(_ manager: CMHeadphoneMotionManager) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.airpodsConnectedIOS = false
            self.releaseIOSTiltKey()
        }
    }

    private func releaseIOSTiltKey() {
        if let k = apTiltHeldKey {
            setKey(k, down: false)
            apTiltHeldKey = nil
        }
        if let k = apTurnHeldKey {
            setKey(k, down: false)
            apTurnHeldKey = nil
        }
    }

    func zeroAirPodsPose() {
        hapticLight()
        apZeroYaw = apLastRawYaw
        apZeroPitch = apLastRawPitch
        apZeroRoll = apLastRawRoll
        apHasZero = true
        sendRaw("AP_ZERO")
        flashBanner("🎧 Head Pose Zeroed")
    }

    func syncAirPodsConfigToMac() {
        let cfg = AirPodsWireConfig(
            enabled: airpodsEnabled,
            telemetryOnly: airpodsTelemetryOnly,
            controlMode: controlMode == .drive ? "drive" : "foot",
            chinUpAction: airpodsChinUpAction.rawValue,
            chinDownAction: airpodsChinDownAction.rawValue,
            tiltAction: airpodsTiltAction.rawValue,
            turnMode: airpodsTurnMode.rawValue,
            nodThreshold: airpodsNodThreshold,
            invertNod: airpodsInvertNod,
            tiltThresholdDeg: airpodsTiltDeg,
            turnThresholdDeg: airpodsTurnDeg,
            lookGain: airpodsLookGain,
            impactAudioEnabled: impactHapticsEnabled,
            impactAudioSens: impactAudioSens,
            impactRedFlashEnabled: impactHapticsEnabled && impactRedFlashEnabled
        )
        if let data = try? JSONEncoder().encode(cfg),
           let str = String(data: data, encoding: .utf8) {
            sendRaw("AP_CFG \(str)")
        }
        if !airpodsEnabled || airpodsTelemetryOnly {
            releaseIOSTiltKey()
        }
    }

    private func processIOSHeadMotion(_ motion: CMDeviceMotion) {
        if !airpodsConnectedIOS { airpodsConnectedIOS = true }
        let att = motion.attitude
        let rr = motion.rotationRate
        let ua = motion.userAcceleration

        apLastRawYaw = att.yaw
        apLastRawPitch = att.pitch
        apLastRawRoll = att.roll
        apLastRR = (rr.x, rr.y, rr.z)
        apLastUA = (ua.x, ua.y, ua.z)

        if !apHasZero {
            apZeroYaw = att.yaw
            apZeroPitch = att.pitch
            apZeroRoll = att.roll
            apHasZero = true
        }

        let now = ProcessInfo.processInfo.systemUptime
        let dt: Double = apLastTs > 0 ? min(0.05, max(0.002, motion.timestamp - apLastTs)) : 0.015
        apLastTs = motion.timestamp

        let dYawDeg = wrapAngle(att.yaw - apZeroYaw) * 180.0 / .pi
        let dPitchDeg = wrapAngle(att.pitch - apZeroPitch) * 180.0 / .pi
        let dRollDeg = wrapAngle(att.roll - apZeroRoll) * 180.0 / .pi
        headYawDeg = dYawDeg
        headPitchDeg = dPitchDeg
        headRollDeg = dRollDeg

        // If Mac bridge is already active, avoid double-injecting
        guard !airpodsConnectedMac else { return }
        guard airpodsEnabled && !airpodsTelemetryOnly else { return }

        // 1. Directional Pitch: Chin-Up Flick -> Jump (Space) | Chin-Down Nod -> Car/Use (F)
        let pitchRate = airpodsInvertNod ? -rr.x : rr.x
        if abs(pitchRate) > airpodsNodThreshold && abs(rr.z) < 1.5 {
            if (now - apLastPitchGestureTime) > 0.65 {
                apLastPitchGestureTime = now
                if pitchRate > 0 {
                    let k = airpodsChinUpAction.rawValue
                    if k != "off" {
                        hapticJump()
                        flashBanner("🎧 CHIN UP · \(airpodsChinUpAction.label)")
                        logEvent("ap_chin_up", extra: ["v": r2(pitchRate), "src": "ios"])
                        setKey(k, down: true)
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.11) { [weak self] in self?.setKey(k, down: false) }
                    }
                } else {
                    let k = airpodsChinDownAction.rawValue
                    if k != "off" && !(controlMode == .drive && k == "f") {
                        hapticInteract()
                        flashBanner("🎧 NOD · \(airpodsChinDownAction.label)")
                        logEvent("ap_chin_down", extra: ["v": r2(abs(pitchRate)), "src": "ios"])
                        setKey(k, down: true)
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.11) { [weak self] in self?.setKey(k, down: false) }
                    }
                }
            }
        }

        // 2. Symmetric Head Tilt (Left OR Right -> SAME action both sides)
        let tiltKey = airpodsTiltAction.rawValue
        if abs(dRollDeg) >= airpodsTiltDeg && tiltKey != "off" {
            if apTiltHeldKey == nil {
                apTiltHeldKey = tiltKey
                setKey(tiltKey, down: true)
                hapticLight()
                flashBanner("🎧 TILT · \(airpodsTiltAction.label)")
                logEvent("ap_tilt", extra: ["deg": r1(dRollDeg), "src": "ios"])
            }
        } else if abs(dRollDeg) < max(8.0, airpodsTiltDeg - 6.0) {
            if let k = apTiltHeldKey { setKey(k, down: false); apTiltHeldKey = nil }
        }

        // 3. Head Turn (Yaw): Directional Look OR Symmetric Hold Action (both sides same)
        switch airpodsTurnMode {
        case .driveLook, .alwaysLook:
            if let k = apTurnHeldKey { setKey(k, down: false); apTurnHeldKey = nil }
            let allowLook = (airpodsTurnMode == .alwaysLook) || (controlMode == .drive)
            if allowLook {
                let yawRate = abs(rr.z) > 0.07 ? -rr.z : 0.0
                if yawRate != 0 {
                    pendingDx += (yawRate * dt * airpodsLookGain) / 0.003
                }
            }
        case .cover, .lookBehind:
            let key = (airpodsTurnMode == .cover) ? "q" : "c"
            if abs(dYawDeg) >= airpodsTurnDeg {
                if apTurnHeldKey == nil {
                    apTurnHeldKey = key
                    setKey(key, down: true)
                    hapticLight()
                    flashBanner("🎧 TURN · \(airpodsTurnMode == .cover ? "Cover (Q)" : "Look Behind (C)")")
                    logEvent("ap_turn", extra: ["deg": r1(dYawDeg), "src": "ios"])
                }
            } else if abs(dYawDeg) < max(10.0, airpodsTurnDeg - 7.0) {
                if let k = apTurnHeldKey { setKey(k, down: false); apTurnHeldKey = nil }
            }
        case .off:
            if let k = apTurnHeldKey { setKey(k, down: false); apTurnHeldKey = nil }
        }
    }

    private func wrapAngle(_ a: Double) -> Double {
        var x = a
        while x > .pi { x -= 2 * .pi }
        while x < -.pi { x += 2 * .pi }
        return x
    }

    // MARK: - Physical Volume Buttons

    func registerHiddenVolumeSlider(_ slider: UISlider?) {
        self.hiddenVolumeSlider = slider
        resetVolumeToAnchor()
    }

    private func setupVolumeButtons() {
        let audio = AVAudioSession.sharedInstance()
        try? audio.setCategory(.ambient, options: [.mixWithOthers])
        try? audio.setActive(true)

        volumeObs = audio.observe(\.outputVolume, options: [.old, .new]) { [weak self] _, change in
            guard let newVal = change.newValue, let oldVal = change.oldValue else { return }
            Task { @MainActor [weak self] in
                self?.handleVolumeChange(oldVal: oldVal, newVal: newVal)
            }
        }
    }

    func reactivateAudioSession() {
        try? AVAudioSession.sharedInstance().setActive(true)
        try? hapticEngine?.start()
        resetVolumeToAnchor()
    }

    private func resetVolumeToAnchor() {
        guard let slider = hiddenVolumeSlider else { return }
        isResettingVolume = true
        slider.setValue(volumeAnchor, animated: false)
        slider.sendActions(for: .touchUpInside)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.06) { [weak self] in
            self?.isResettingVolume = false
        }
    }

    private func handleVolumeChange(oldVal: Float, newVal: Float) {
        if isResettingVolume { return }
        let delta = newVal - oldVal
        if abs(delta) < 0.005 { return }

        triggerHardwareButton(isUp: delta > 0)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.025) { [weak self] in
            self?.resetVolumeToAnchor()
        }
    }

    private func triggerHardwareButton(isUp: Bool) {
        let action = isUp ? volUpAction : volDownAction
        guard action != .off else { return }

        if action.isTapAction {
            let now = ProcessInfo.processInfo.systemUptime
            if isUp {
                guard (now - lastVolUpTapTime) > 0.25 else { return }
                lastVolUpTapTime = now
                volUpActive = true
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.18) { [weak self] in self?.volUpActive = false }
            } else {
                guard (now - lastVolDownTapTime) > 0.25 else { return }
                lastVolDownTapTime = now
                volDownActive = true
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.18) { [weak self] in self?.volDownActive = false }
            }
            hapticMedium()
            flashBanner(action.rawValue)
            logEvent(isUp ? "vol_up" : "vol_down", extra: ["act": action.rawValue])
            switch action {
            case .phone: tapKey("t")
            case .map:   tapKey("m")
            case .view:  tapKey("v")
            case .pause: tapKey("esc")
            default: break
            }
            return
        }

        hapticMedium()
        applyHardwareAction(action, down: true)

        if isUp {
            volUpActive = true
            volUpReleaseTimer?.invalidate()
            volUpReleaseTimer = Timer.scheduledTimer(withTimeInterval: 0.28, repeats: false) { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.volUpActive = false
                    self.applyHardwareAction(self.volUpAction, down: false)
                }
            }
        } else {
            volDownActive = true
            volDownReleaseTimer?.invalidate()
            volDownReleaseTimer = Timer.scheduledTimer(withTimeInterval: 0.28, repeats: false) { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.volDownActive = false
                    self.applyHardwareAction(self.volDownAction, down: false)
                }
            }
        }
    }

    private func applyHardwareAction(_ action: HardwareButtonAction, down: Bool) {
        switch action {
        case .shootGas:  setMouse("l", down: down)
        case .aimBrake:  setMouse("r", down: down)
        case .jumpBrake: setKey("space", down: down)
        case .reload:    setKey("r", down: down)
        case .carUse:    setKey("f", down: down)
        case .phone, .map, .view, .pause, .off: break
        }
    }

    // MARK: - WebSocket Transport

    func connect() {
        disconnect(sendRelease: false)
        guard let url = URL(string: "ws://\(host):\(port)/ws") else { return }
        let cfg = URLSessionConfiguration.default
        cfg.waitsForConnectivity = false
        let sess = URLSession(configuration: cfg)
        let task = sess.webSocketTask(with: url)
        self.session = sess
        self.wsTask = task
        task.resume()
        connected = true
        syncAirPodsConfigToMac()
        discoverMacEndpoints()
        receiveLoop(task: task)
    }

    private func discoverMacEndpoints() {
        guard let url = URL(string: "http://\(host):\(port)/endpoints") else { return }
        Task { [weak self] in
            guard let (data, _) = try? await URLSession.shared.data(from: url),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }
            let usb = obj["usb"] as? [String] ?? []
            let wifi = obj["wifi"] as? [String] ?? []
            let udpPort = UInt16(obj["udp_port"] as? Int ?? 8445)
            await MainActor.run { [weak self] in
                self?.transport.updateDiscoveredEndpoints(usbIPs: usb, wifiIPs: wifi, udpPort: udpPort)
            }
        }
    }

    func disconnect(sendRelease: Bool = true) {
        if sendRelease { sendRaw("R") }
        reconnectTask?.cancel()
        reconnectTask = nil
        wsTask?.cancel(with: .goingAway, reason: nil)
        wsTask = nil
        session?.invalidateAndCancel()
        session = nil
        connected = false
        pingMs = nil
    }

    private func scheduleReconnect() {
        connected = false
        pingMs = nil
        reconnectTask?.cancel()
        reconnectTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 800_000_000)
            guard !Task.isCancelled else { return }
            self?.connect()
        }
    }

    private func receiveLoop(task: URLSessionWebSocketTask) {
        task.receive { [weak self] result in
            Task { @MainActor [weak self] in
                guard let self, self.wsTask === task else { return }
                switch result {
                case .success(let msg):
                    if case .string(let text) = msg {
                        self.handleServerMessage(text)
                    }
                    self.receiveLoop(task: task)
                case .failure:
                    self.scheduleReconnect()
                }
            }
        }
    }

    private func handleServerMessage(_ text: String) {
        if text.hasPrefix("P "), let sent = Double(text.dropFirst(2)) {
            let now = ProcessInfo.processInfo.systemUptime * 1000.0
            pingMs = max(0, Int((now - sent).rounded()))
        } else if text.hasPrefix("AP_STATUS ") {
            let on = text.hasPrefix("AP_STATUS 1")
            if on != airpodsConnectedMac {
                airpodsConnectedMac = on
                if on {
                    flashBanner("🎧 AirPods Pro Connected (Mac)")
                    syncAirPodsConfigToMac()
                }
            }
        } else if text.hasPrefix("TUNE_APPLY ") {
            applyTunePatch(String(text.dropFirst(11)))
        } else if text.hasPrefix("AP_EV ") {
            let parts = text.split(separator: " ")
            if parts.count >= 2 {
                let kind = String(parts[1])
                switch kind {
                case "chin_up":
                    hapticJump()
                    flashBanner("🎧 CHIN UP · \(airpodsChinUpAction.label)")
                case "chin_down":
                    hapticInteract()
                    flashBanner("🎧 NOD · \(airpodsChinDownAction.label)")
                case "tilt":
                    hapticLight()
                    flashBanner("🎧 TILT · \(airpodsTiltAction.label)")
                case "turn":
                    hapticLight()
                    flashBanner("🎧 TURN · \(airpodsTurnMode == .cover ? "Cover (Q)" : "Look Behind (C)")")
                default:
                    break
                }
            }
        }
    }

    func sendRaw(_ text: String) {
        guard let task = wsTask else { return }
        task.send(.string(text)) { [weak self] err in
            if err != nil {
                Task { @MainActor [weak self] in
                    self?.scheduleReconnect()
                }
            }
        }
    }

    func setKey(_ name: String, down: Bool) {
        if keyState[name] == down { return }
        keyState[name] = down
        if !transport.sendKey(name: name, down: down) {
            sendRaw("K \(name) \(down ? 1 : 0)")
        }
    }

    func setMouse(_ btn: String, down: Bool) {
        if btn == "r" { aimHeld = down }
        if mouseState[btn] == down { return }
        mouseState[btn] = down
        if !transport.sendMouseButton(name: btn, down: down) {
            sendRaw("B \(btn) \(down ? 1 : 0)")
        }
    }

    func tapKey(_ name: String) {
        hapticLight()
        setKey(name, down: true)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.09) { [weak self] in
            self?.setKey(name, down: false)
        }
    }

    func tapShoot() {
        hapticShoot()
        logEvent("shoot_tap")
        setMouse("l", down: true)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.065) { [weak self] in
            self?.setMouse("l", down: false)
        }
    }

    func setLookPadTouched(_ touched: Bool) {
        lookPadTouched = touched
        if touched {
            // Instant trackball brake the millisecond your thumb touches the pad!
            trackballSpinning = false
            trackballVx = 0
            trackballVy = 0
        } else {
            // Launch smooth trackball spin if thumb lifted off a fast swipe!
            let speed = hypot(trackballVx, trackballVy)
            if trackballEnabled && speed > 420.0 {
                trackballSpinning = true
                trackballTickAccum = 0
            } else {
                trackballSpinning = false
                trackballVx = 0
                trackballVy = 0
            }
        }
    }

    func setGyroClutched(_ clutched: Bool) {
        guard clutched != gyroClutched else { return }
        gyroClutched = clutched
        playTexture(intensity: clutched ? 0.35 : 0.48, sharpness: 0.90)
        if clutched {
            flashBanner("GYRO CLUTCH · RECENTER WRISTS")
        }
    }

    func addLookDelta(dx: Double, dy: Double, dt: Double = 0.008) {
        // Steam-Deck-class dynamic velocity curve:
        // - Slow micro-aim (< 220 pt/s): 0.72x fine sniper precision
        // - Fast flick (> 750 pt/s): smooth boost up to 1.85x for effortless 180s
        let clampedDt = max(0.003, min(0.04, dt))
        let instVx = dx / clampedDt
        let instVy = dy / clampedDt
        let speed = hypot(instVx, instVy)
        let accelScale: Double
        if speed < 220.0 {
            accelScale = 0.72 + (speed / 220.0) * 0.28
        } else {
            let extra = min(1.0, (speed - 220.0) / 680.0)
            accelScale = 1.0 + 0.85 * extra * extra
        }
        // Exponentially track swipe velocity for trackball spin release
        trackballVx = trackballVx * 0.55 + (instVx * accelScale * lookSensitivity) * 0.45
        trackballVy = trackballVy * 0.55 + (instVy * accelScale * lookSensitivity) * 0.45

        pendingDx += dx * lookSensitivity * accelScale
        pendingDy += dy * lookSensitivity * accelScale
        flushLookNow()
    }

    @inline(__always)
    private func flushLookNow() {
        if abs(pendingDx) >= 0.45 || abs(pendingDy) >= 0.45 {
            let dx = Int(pendingDx.rounded())
            let dy = Int(pendingDy.rounded())
            pendingDx -= Double(dx)
            pendingDy -= Double(dy)
            if dx != 0 || dy != 0 {
                if !transport.sendMove(dx: dx, dy: dy) {
                    sendRaw("M \(dx) \(dy)")
                }
            }
        }
    }

    func updateStick(x: Double, y: Double) {
        stickX = x
        stickY = y
        let mag = min(1.0, hypot(x, y))
        stickMagnitude = mag

        let zoneIdx: Int
        let label: String
        if mag < 0.14 {
            zoneIdx = 0; label = ""
        } else if mag < 0.36 {
            zoneIdx = 1; label = controlMode == .drive ? "\(Int(mag * 100))%" : "CREEP"
        } else if mag < 0.64 {
            zoneIdx = 2; label = controlMode == .drive ? "\(Int(mag * 100))%" : "WALK"
        } else if mag < 0.88 {
            zoneIdx = 3; label = controlMode == .drive ? "\(Int(mag * 100))%" : "RUN"
        } else {
            zoneIdx = 4; label = controlMode == .drive ? "FULL" : "SPRINT"
        }
        stickSpeedZone = label
        if zoneIdx != lastZoneIdx {
            // Eyes-up tactile detents: center deadzone tick, Walk->Run tick, Run->Sprint click!
            if (zoneIdx == 0 && lastZoneIdx > 0) || (zoneIdx == 1 && lastZoneIdx == 0) {
                playTexture(intensity: 0.22, sharpness: 0.50)
            } else if zoneIdx == 3 {
                playTexture(intensity: 0.36, sharpness: 0.40)
            } else if zoneIdx == 4 {
                playTexture(intensity: 0.72, sharpness: 0.88)
            }
            lastZoneIdx = zoneIdx
        }

        let shouldSprint = (controlMode == .foot) && mag >= 0.88 && y < -0.35
        if shouldSprint != sprintLatched {
            sprintLatched = shouldSprint
            setKey("shift", down: shouldSprint)
        }

        // Tactile #2A: Whisper-light "Straight Ahead" (W) compass detent so you feel straight-forward eyes-up!
        if tactileStickEnabled && mag >= 0.30 && y < -0.20 {
            let angleDeg = abs(atan2(x, -y) * 180.0 / .pi)
            if !inForwardCompassNotch && angleDeg <= 7.0 {
                inForwardCompassNotch = true
                let now = ProcessInfo.processInfo.systemUptime
                if (now - lastCompassTickTime) > 0.25 {
                    lastCompassTickTime = now
                    playTexture(intensity: 0.24, sharpness: 0.92)
                }
            } else if inForwardCompassNotch && angleDeg >= 13.0 {
                inForwardCompassNotch = false
            }
        } else {
            inForwardCompassNotch = false
        }

        // Tactile #2B: Continuous velvety stick-pull tension proportional to thumb displacement!
        updateStickTexture(mag: mag)

        // Immediate 0ms edge-response Sigma-Delta step on stick change!
        stepSigmaDeltaStick()
    }

    /// Universal Car + Boat Throttle: holds BOTH W (keyboard/Kerosene gas) and LMB (FDS RT boat/car throttle)
    func setDriveGas(down: Bool) {
        if down { hapticLight() }
        setKey("w", down: down)
        setMouse("l", down: down)
    }

    /// Universal Car + Boat Brake/Reverse: holds BOTH S (keyboard/Kerosene brake) and RMB (FDS LT reverse)
    func setDriveBrake(down: Bool) {
        if down { hapticLight() }
        setKey("s", down: down)
        setMouse("r", down: down)
    }

    func updateVerticalSlider(_ value: Double, active: Bool) {
        sliderValue = active ? value : 0.0
        if !active {
            if controlMode == .drive {
                setDriveGas(down: false)
                setDriveBrake(down: false)
                setKey("space", down: false)
                lastGasStep = 0
                lastBrakeStep = 0
            }
            return
        }
        if controlMode == .drive {
            if value > 0.10 {
                setDriveBrake(down: false)
                setKey("space", down: false)
                lastBrakeStep = 0
                let step = min(10, max(1, Int(((value - 0.10) / 0.90 * 10.0).rounded(.up))))
                setDriveGas(down: true)
                if step != lastGasStep {
                    lastGasStep = step
                    playTexture(intensity: Float(0.22 + Double(step) * 0.05), sharpness: 0.60)
                }
            } else if value < -0.10 {
                setDriveGas(down: false)
                lastGasStep = 0
                let mag = min(1.0, (-value - 0.10) / 0.90)
                let step = min(9, max(1, Int((mag * 9.0).rounded(.up))))
                setDriveBrake(down: true)
                if step != lastBrakeStep {
                    lastBrakeStep = step
                    playTexture(intensity: Float(0.25 + Double(step) * 0.05), sharpness: 0.35)
                }
                let handbrake = value < -0.86
                if handbrake && !(keyState["space"] ?? false) { hapticJump() }
                setKey("space", down: handbrake)
            } else {
                setDriveGas(down: false)
                setDriveBrake(down: false)
                setKey("space", down: false)
                lastGasStep = 0
                lastBrakeStep = 0
            }
        }
    }

    func toggleControlMode() {
        hapticInteract()
        releaseAll()
        controlMode = (controlMode == .foot) ? .drive : .foot
        flashBanner(controlMode == .drive ? "DRIVE MODE" : "FOOT MODE")
        calibrateMotion()
        syncAirPodsConfigToMac()
    }

    func cycleGyroMode() {
        hapticLight()
        gyroMode = gyroMode.next
        flashBanner(gyroMode.rawValue)
    }

    func calibrateMotion() {
        hapticMedium()
        rollZero = lastRawRoll
        pitchZero = lastRawPitch
        apZeroYaw = apLastRawYaw
        apZeroPitch = apLastRawPitch
        apZeroRoll = apLastRawRoll
        apHasZero = true
        sendRaw("AP_ZERO")
    }

    func releaseAll() {
        volUpReleaseTimer?.invalidate()
        volDownReleaseTimer?.invalidate()
        volUpActive = false
        volDownActive = false
        releaseIOSTiltKey()
        releaseFootRollKey()
        keyState.removeAll()
        mouseState.removeAll()
        aimHeld = false
        lookPadTouched = false
        gyroClutched = false
        trackballSpinning = false
        trackballVx = 0
        trackballVy = 0
        sdFwd.reset()
        sdSteer.reset()
        sprintLatched = false
        lastZoneIdx = 0
        lastGasStep = 0
        lastBrakeStep = 0
        stickX = 0
        stickY = 0
        stickMagnitude = 0
        stickSpeedZone = ""
        sliderValue = 0
        inForwardCompassNotch = false
        updateStickTexture(mag: 0)
        if !transport.sendReleaseAll() {
            sendRaw("R")
        } else {
            sendRaw("R")
        }
    }

    // MARK: - 120 Hz Sensor-Fused CoreMotion (Full 6-DOF + Attitude + Flick)

    private func startMotion() {
        guard motionManager.isDeviceMotionAvailable else { return }
        motionManager.deviceMotionUpdateInterval = 1.0 / 120.0
        motionManager.startDeviceMotionUpdates(using: .xArbitraryZVertical, to: .main) { [weak self] motion, _ in
            guard let self, let motion else { return }
            self.processMotion(motion)
        }
    }

    private func processMotion(_ motion: CMDeviceMotion) {
        let orientation = UIApplication.shared.connectedScenes
            .compactMap { ($0 as? UIWindowScene)?.interfaceOrientation }
            .first ?? .landscapeRight
        let sign: Double = (orientation == .landscapeLeft) ? -1.0 : 1.0

        let g = motion.gravity
        let rawR = motion.rotationRate
        let ua = motion.userAcceleration
        let att = motion.attitude

        let dt: Double
        if lastMotionTimestamp > 0 {
            dt = min(0.05, max(0.001, motion.timestamp - lastMotionTimestamp))
        } else {
            dt = 1.0 / 120.0
        }
        lastMotionTimestamp = motion.timestamp
        lastDt = dt
        lastSampleHz = Int((1.0 / max(dt, 0.004)).rounded())

        // Continuous adaptive thermal gyro bias cancellation (eliminates multi-hour camera drift!)
        let (crx, cry, crz) = gyroBias.update(rx: rawR.x, ry: rawR.y, rz: rawR.z, dt: dt)
        let r = CMRotationRate(x: crx, y: cry, z: crz)

        let accelMag = sqrt(ua.x * ua.x + ua.y * ua.y + ua.z * ua.z)
        // Gravity-projected decomposition (works at ANY holding angle!):
        // - aVert: pure up/down vertical acceleration along gravity -> Hop-to-Jump (Space)
        // - aHoriz: pure sideways/forward horizontal acceleration -> Side-Flick-to-Reload (R)
        let aVert = abs(ua.x * g.x + ua.y * g.y + ua.z * g.z)
        let aHoriz = sqrt(max(0.0, accelMag * accelMag - aVert * aVert))
        lastRR = (r.x, r.y, r.z)
        lastUA = (ua.x, ua.y, ua.z)
        lastAccelMag = accelMag
        lastVertG = aVert
        lastHorizG = aHoriz
        lastG = (g.x, g.y, g.z)
        lastAtt = (att.roll, att.pitch, att.yaw)

        let now = ProcessInfo.processInfo.systemUptime

        // 1A. Quick Phone Hop Up & Down -> JUMP / HANDBRAKE (Space)!
        //     Separates cleanly from Reload because vertical G dominates horizontal G,
        //     and briefly stabilizes gyro for 140ms so hopping never jerks your camera!
        if hopJumpEnabled && calibrationStage == .idle {
            if aVert > hopJumpThresholdG && aVert > aHoriz * 1.15 {
                if (now - lastHopJumpTime) > 0.48 {
                    lastHopJumpTime = now
                    gyroStabilizeUntil = now + 0.14
                    hapticJump()
                    flashBanner(controlMode == .drive ? "HOP · HANDBRAKE" : "HOP · JUMP")
                    logEvent("hop_jump", extra: ["av": r2(aVert), "ah": r2(aHoriz)])
                    setKey("space", down: true)
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) { [weak self] in
                        self?.setKey("space", down: false)
                    }
                }
            }
        }

        // 1B. Sideways / Forward Flick -> RELOAD (R) (horizontal dominates vertical)
        if flickReloadEnabled && calibrationStage == .idle {
            if aHoriz > flickThresholdG && aHoriz >= aVert {
                if (now - lastFlickTime) > 0.85 && (now - lastHopJumpTime) > 0.30 {
                    lastFlickTime = now
                    gyroStabilizeUntil = now + 0.12
                    hapticReload()
                    flashBanner("FLICK · RELOAD (R)")
                    logEvent("flick_reload", extra: ["ah": r2(aHoriz), "av": r2(aVert)])
                    tapKey("r")
                }
            }
        }

        // 2. Roll (steering-wheel tilt):
        //    - Drive Mode: analog steering
        //    - Foot Mode Option 1: symmetric steep roll (>= rollActionDeg) holds Cover (Q) / Look Behind (C)
        //    - Foot Mode Option 2: gentle wrist roll (< rollActionDeg - 4°) blends cleanly into horizontal look!
        let rawRoll = g.y * sign
        lastRawRoll = rawRoll
        let rollDelta = rawRoll - rollZero
        let rollDeg = asin(max(-1.0, min(1.0, rollDelta))) * 180.0 / .pi
        lastRollDeg = rollDeg

        if abs(rollDelta) < 0.075 {
            driveSteerTilt = 0
        } else {
            let norm = min(1.0, (abs(rollDelta) - 0.075) / 0.465)
            driveSteerTilt = rollDelta >= 0 ? norm : -norm
        }
        horizonRoll = driveSteerTilt

        if controlMode == .foot && calibrationStage == .idle && footRollAction != .off {
            let absDeg = abs(rollDeg)
            if absDeg >= rollActionDeg {
                if footRollHeldKey == nil {
                    let k = footRollAction.rawValue
                    footRollHeldKey = k
                    footRollActive = true
                    setKey(k, down: true)
                    hapticMedium()
                    flashBanner("ROLL · \(footRollAction.label)")
                    logEvent("phone_roll_lean", extra: ["deg": r1(rollDeg), "act": k])
                }
            } else if absDeg < max(8.0, rollActionDeg - 6.0) {
                releaseFootRollKey()
            }
        } else if footRollHeldKey != nil {
            releaseFootRollKey()
        }

        let rawPitchG = g.z
        lastRawPitch = rawPitchG
        horizonPitch = max(-1.0, min(1.0, (rawPitchG - pitchZero) * 1.8))

        // 3. Singularity-Free Hybrid World-Yaw + Upright Steering-Wheel Roll Blend (Option 2!)
        //    - When phone is flat (|g.z| ≈ 1), r·g already captures 100% of r.z -> uprightFactor ≈ 0 (zero double-count!)
        //    - When phone is upright (|g.z| ≈ 0), uprightFactor ≈ 1 -> steering-wheel twist (-r.z) blends smoothly into Look!
        //    - Fades smoothly to 0 as you approach the steep Cover lean angle so leaning into Cover never jerks aim!
        let worldYaw = (r.x * g.x + r.y * g.y + r.z * g.z)
        let uprightFactor = sqrt(max(0.0, 1.0 - g.z * g.z))
        let leanFade: Double
        if controlMode == .foot && footRollAction != .off {
            let fadeStart = max(8.0, rollActionDeg - 8.0)
            let fadeEnd = max(fadeStart + 2.0, rollActionDeg - 2.0)
            leanFade = max(0.0, min(1.0, (fadeEnd - abs(rollDeg)) / (fadeEnd - fadeStart)))
        } else {
            leanFade = 1.0
        }
        let rollAssist = (controlMode == .foot) ? (rollLookBlend * uprightFactor * leanFade * (-r.z)) : 0.0
        let rawYawRate = (worldYaw + rollAssist) * (invertGyroX ? -1.0 : 1.0)
        let pitchSign: Double = (orientation == .landscapeLeft) ? 1.0 : -1.0
        let rawPitchRate = (r.y * pitchSign) * (invertGyroY ? -1.0 : 1.0)
        lastYawRate = rawYawRate
        lastPitchRate = rawPitchRate

        switch calibrationStage {
        case .holdStill:
            calTremorSamples.append(hypot(rawYawRate, rawPitchRate))
            return
        case .sweepWrists:
            calYawIntegrated += rawYawRate * dt
            calPeakYawRad = max(calPeakYawRad, abs(calYawIntegrated))
            return
        case .hopPhone:
            if aVert > aHoriz { calPeakHopG = max(calPeakHopG, aVert) }
            return
        default:
            break
        }

        let active: Bool
        switch gyroMode {
        case .always: active = !gyroClutched
        case .touch:  active = (lookPadTouched || aimHeld) && !gyroClutched
        case .aim:    active = aimHeld && !gyroClutched
        case .off:    active = false
        }
        gyroActiveNow = active
        guard active else { return }

        // Micro-stabilizer during the 140ms hop/flick impulse so camera stays rock-steady while jumping!
        if now < gyroStabilizeUntil { return }

        // 1-Euro Adaptive Low-Pass Filter: rock-steady sniper hold + zero-lag fast flicks!
        let filtYaw = yawOneEuro.filter(rawYawRate, dt: dt)
        let filtPitch = pitchOneEuro.filter(rawPitchRate, dt: dt)
        let shapedYaw = shapeGyroRate(filtYaw)
        let shapedPitch = shapeGyroRate(filtPitch)

        let radPerPt = 0.003
        let modeScale = (controlMode == .drive) ? 0.65 : 1.0
        pendingDx += (shapedYaw * dt * gyroYawRWS * modeScale) / radPerPt
        pendingDy += (shapedPitch * dt * gyroPitchRWS * modeScale) / radPerPt
        flushLookNow()
    }

    private func shapeGyroRate(_ rate: Double) -> Double {
        let mag = abs(rate)
        let s: Double = rate >= 0 ? 1.0 : -1.0
        if mag < tremorFloor { return 0.0 }
        let linearStart = max(0.11, tremorFloor * 3.5)
        if mag < linearStart {
            let t = (mag - tremorFloor) / (linearStart - tremorFloor)
            return s * mag * (0.35 + 0.65 * t * t)
        }
        if mag > 1.4 {
            let extra = min(1.0, (mag - 1.4) / 2.2)
            return s * mag * (1.0 + 0.65 * extra)
        }
        return rate
    }

    private func startTimers() {
        pingTimer = Timer.scheduledTimer(withTimeInterval: 1.5, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.connected else { return }
                let now = ProcessInfo.processInfo.systemUptime * 1000.0
                self.sendRaw(String(format: "P %.1f", now))
                // Auto-promote back to Wired USB if cable was replugged!
                self.endpointPollCounter += 1
                if self.activeLink != .usb && (self.endpointPollCounter % 2 == 0) {
                    self.discoverMacEndpoints()
                }
            }
        }

        // 60 Hz full multi-sensor telemetry stream while Recording is ON
        telemetryTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 60.0, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.isRecording, self.connected else { return }
                self.recordedSamples += 1
                var obj: [String: Any] = [
                    "k": "s",
                    "t": Int(Date().timeIntervalSince1970 * 1000),
                    "dt": self.r4(self.lastDt),
                    "m": self.controlMode == .drive ? "d" : "f",
                    "ga": self.gyroActiveNow ? 1 : 0,
                    // Full Phone 6-DOF + Attitude
                    "yr": self.r3(self.lastYawRate),
                    "pr": self.r3(self.lastPitchRate),
                    "rx": self.r3(self.lastRR.0), "ry": self.r3(self.lastRR.1), "rz": self.r3(self.lastRR.2),
                    "ax": self.r3(self.lastUA.0), "ay": self.r3(self.lastUA.1), "az": self.r3(self.lastUA.2),
                    "am": self.r3(self.lastAccelMag), "av": self.r3(self.lastVertG), "ah": self.r3(self.lastHorizG),
                    "gx": self.r3(self.lastG.0), "gy": self.r3(self.lastG.1), "gz": self.r3(self.lastG.2),
                    "ar": self.r3(self.lastAtt.0), "ap": self.r3(self.lastAtt.1), "ayw": self.r3(self.lastAtt.2),
                    "rd": self.r1(self.lastRollDeg), "rba": self.footRollActive ? 1 : 0,
                    // Stick + Zones
                    "sx": self.r2(self.stickX), "sy": self.r2(self.stickY),
                    "z": self.stickSpeedZone.isEmpty ? "idle" : self.stickSpeedZone,
                    "r": self.r1(self.lastLiveRadius),
                    "dr": self.r1(self.lastLiveSquishRate),
                ]
                if let p = self.pingMs { obj["p"] = p }
                if self.leftPadTel.active {
                    obj["lx"] = self.r3(self.leftPadTel.nx)
                    obj["ly"] = self.r3(self.leftPadTel.ny)
                    obj["lr"] = self.r1(self.leftPadTel.radius)
                    obj["lt"] = self.r1(self.leftPadTel.tolerance)
                    obj["ldr"] = self.r1(self.leftPadTel.dRadiusDt)
                    obj["lv"] = Int(self.leftPadTel.velocity.rounded())
                }
                if self.rightPadTel.active {
                    obj["rxp"] = self.r3(self.rightPadTel.nx)
                    obj["ryp"] = self.r3(self.rightPadTel.ny)
                    obj["rr"] = self.r1(self.rightPadTel.radius)
                    obj["rt"] = self.r1(self.rightPadTel.tolerance)
                    obj["rdr"] = self.r1(self.rightPadTel.dRadiusDt)
                    obj["rv"] = Int(self.rightPadTel.velocity.rounded())
                }
                if self.airpodsConnectedIOS {
                    obj["hdy"] = self.r2(self.headYawDeg)
                    obj["hdp"] = self.r2(self.headPitchDeg)
                    obj["hdr"] = self.r2(self.headRollDeg)
                    obj["hrx"] = self.r3(self.apLastRR.0)
                    obj["hry"] = self.r3(self.apLastRR.1)
                    obj["hrz"] = self.r3(self.apLastRR.2)
                    obj["hax"] = self.r3(self.apLastUA.0)
                    obj["hay"] = self.r3(self.apLastUA.1)
                    obj["haz"] = self.r3(self.apLastUA.2)
                }
                if let data = try? JSONSerialization.data(withJSONObject: obj),
                   let str = String(data: data, encoding: .utf8) {
                    self.sendRaw("T \(str)")
                }
            }
        }

        // 120 Hz Engine Tick: Sigma-Delta Analog Stick + Trackball Inertia + Auto-Fire Recoil Haptics
        pwmTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 120.0, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.stepSigmaDeltaStick()
                self.stepTrackballAndRecoil()
            }
        }
    }

    private func stepSigmaDeltaStick() {
        let steer: Double
        if abs(stickX) > 0.13 {
            steer = stickX
        } else if controlMode == .drive {
            steer = driveSteerTilt
        } else {
            steer = 0.0
        }
        let fwd = stickY
        let mag = min(1.0, hypot(steer, fwd))

        let useGentleScale: Bool
        if controlMode == .foot {
            useGentleScale = mag >= 0.14 && mag < 0.64
        } else {
            useGentleScale = abs(fwd) < 0.14 && abs(steer) >= 0.14 && abs(steer) < 0.56
        }
        setKey("g", down: useGentleScale)

        // First-order Sigma-Delta analog duty modulation at 120 Hz
        let absFwd = abs(fwd)
        let fwdDuty: Double
        if absFwd >= 0.36 { fwdDuty = 1.0 }
        else if absFwd >= 0.14 { fwdDuty = (absFwd - 0.14) / 0.22 }
        else { fwdDuty = 0.0 }
        let fwdActive = sdFwd.step(duty: fwdDuty)
        setKey("w", down: fwd < 0 && fwdActive)
        setKey("s", down: fwd > 0 && fwdActive)

        let absSteer = abs(steer)
        let steerDuty: Double
        if absSteer >= 0.78 || (useGentleScale && absSteer >= 0.38) { steerDuty = 1.0 }
        else if absSteer >= 0.14 { steerDuty = min(1.0, useGentleScale ? (absSteer / 0.38) : (absSteer / 0.78)) }
        else { steerDuty = 0.0 }
        let steerActive = sdSteer.step(duty: steerDuty)
        setKey("a", down: steer < 0 && steerActive)
        setKey("d", down: steer > 0 && steerActive)
    }

    private func stepTrackballAndRecoil() {
        let dt = 1.0 / 120.0
        if trackballSpinning {
            let decay = 0.915 // crisp Steam-Deck trackball friction
            trackballVx *= decay
            trackballVy *= decay
            let dx = trackballVx * dt
            let dy = trackballVy * dt * 0.45 // damp vertical spin so 180 turns stay level on horizon!
            pendingDx += dx
            pendingDy += dy
            flushLookNow()

            // Ultra-faint mechanical scroll-wheel spin haptics
            trackballTickAccum += hypot(dx, dy)
            if trackballTickAccum >= 26.0 {
                trackballTickAccum = 0
                playTexture(intensity: 0.16, sharpness: 0.85)
            }
            if hypot(trackballVx, trackballVy) < 35.0 {
                trackballSpinning = false
                trackballVx = 0
                trackballVy = 0
            }
        }

        // Rhythmic mechanical recoil pulses while holding Shoot (LMB) on Foot
        if recoilHapticsEnabled && controlMode == .foot && (mouseState["l"] ?? false) {
            let now = ProcessInfo.processInfo.systemUptime
            if (now - lastRecoilTickTime) >= 0.095 {
                lastRecoilTickTime = now
                playTexture(intensity: 0.58, sharpness: 0.92)
            }
        }
    }

    private func r1(_ v: Double) -> Double { (v * 10).rounded() / 10 }
    private func r2(_ v: Double) -> Double { (v * 100).rounded() / 100 }
    private func r3(_ v: Double) -> Double { (v * 1000).rounded() / 1000 }
    private func r4(_ v: Double) -> Double { (v * 10000).rounded() / 10000 }
}
