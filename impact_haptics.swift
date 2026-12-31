import AudioToolbox
import CoreAudio
import CoreMedia
import CoreVideo
import Foundation
import ScreenCaptureKit

// Real-time DualSense-style Game Impact Haptics Extractor for macOS:
// 1) CoreAudio Process Tap (CATapDescription) -> 2-Band Adaptive Transient DSP (30-125Hz punch/crash + 450-2500Hz crack)
//    Ignores steady car radio / music via 450ms rolling floor; fires in ~6-10ms on punches, shots, crashes & explosions!
// 2) ScreenCaptureKit 64x36 @ 20Hz Border Red-Flash Detector -> detects GTA's red blood/damage vignette when YOU get hit!
// Emits 5-byte binary frames [0x50, 0x06, intensity_u8, sharpness_u8, durationMs_u8] to both UDP relay & BLE Notify.

struct BiquadFilter {
    private var b0: Double = 1
    private var b1: Double = 0
    private var b2: Double = 0
    private var a1: Double = 0
    private var a2: Double = 0
    private var x1: Double = 0
    private var x2: Double = 0
    private var y1: Double = 0
    private var y2: Double = 0

    init(bandpassHz centerFreq: Double, q: Double, sampleRate: Double = 48000.0) {
        let w0 = 2.0 * .pi * centerFreq / sampleRate
        let alpha = sin(w0) / (2.0 * q)
        let a0 = 1.0 + alpha
        b0 = alpha / a0
        b1 = 0.0
        b2 = -alpha / a0
        a1 = (-2.0 * cos(w0)) / a0
        a2 = (1.0 - alpha) / a0
    }

    @inline(__always)
    mutating func process(_ x: Double) -> Double {
        let y = b0 * x + b1 * x1 + b2 * x2 - a1 * y1 - a2 * y2
        x2 = x1; x1 = x
        y2 = y1; y1 = y
        return y
    }
}

final class GameImpactEngine: NSObject, SCStreamOutput {
    var audioEnabled: Bool = true
    var audioSensitivity: Double = 1.0   // 0.4 .. 2.0 (higher = fires on lighter hits)
    var redFlashEnabled: Bool = true

    private let onImpact: (UInt8, UInt8, UInt8) -> Void

    // CoreAudio Process Tap state
    private let audioQueue = DispatchQueue(label: "phonepad.impact.audio", qos: .userInteractive)
    private var tapID: AudioObjectID = kAudioObjectUnknown
    private var aggDeviceID: AudioObjectID = kAudioObjectUnknown
    private var ioProcID: AudioDeviceIOProcID?

    // 2-Band Adaptive Transient DSP
    private var punchFilter = BiquadFilter(bandpassHz: 75.0, q: 0.85, sampleRate: 48000.0)  // 30-125 Hz thud/punch/explosion
    private var crackFilter = BiquadFilter(bandpassHz: 1200.0, q: 0.90, sampleRate: 48000.0) // 450-2500 Hz bullet/slap crack
    private var floorPunchRMS: Double = 0.025
    private var lastAudioHitTime: TimeInterval = 0

    // ScreenCaptureKit 64x36 @ 20Hz Red Damage-Vignette Detector
    private let videoQueue = DispatchQueue(label: "phonepad.impact.video", qos: .utility)
    private var scStream: SCStream?
    private var baselineRedExcess: Double = 0.05
    private var hasRedBaseline = false
    private var lastRedHitTime: TimeInterval = 0

    init(onImpact: @escaping (UInt8, UInt8, UInt8) -> Void) {
        self.onImpact = onImpact
        super.init()
    }

    func start() {
        audioQueue.async { [weak self] in
            self?.startCoreAudioTap()
        }
        startRedFlashCapture()
    }

    // MARK: - 1. CoreAudio Process Tap (Audio-to-Haptics)

    private func startCoreAudioTap() {
        let tapDesc = CATapDescription(stereoGlobalTapButExcludeProcesses: [])
        tapDesc.name = "PhonePad Game Impact Tap"
        tapDesc.muteBehavior = .unmuted

        var newTapID = AudioObjectID(kAudioObjectUnknown)
        let status = AudioHardwareCreateProcessTap(tapDesc, &newTapID)
        guard status == noErr else {
            fputs("[ImpactHaptics] AudioHardwareCreateProcessTap failed (status=\(status)) — grant System Audio Recording permission if prompted.\n", stderr)
            return
        }
        tapID = newTapID

        let aggDesc: [String: Any] = [
            kAudioAggregateDeviceNameKey: "PhonePadImpactAgg",
            kAudioAggregateDeviceUIDKey: "com.identitehome.phonepad.impact.\(UUID().uuidString)",
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceTapListKey: [
                [
                    kAudioSubTapDriftCompensationKey: true,
                    kAudioSubTapUIDKey: tapDesc.uuid.uuidString,
                ]
            ],
        ]

        var newAggID = AudioObjectID(kAudioObjectUnknown)
        let aggStatus = AudioHardwareCreateAggregateDevice(aggDesc as CFDictionary, &newAggID)
        guard aggStatus == noErr else {
            fputs("[ImpactHaptics] AudioHardwareCreateAggregateDevice failed (status=\(aggStatus))\n", stderr)
            return
        }
        aggDeviceID = newAggID

        var procID: AudioDeviceIOProcID?
        let procStatus = AudioDeviceCreateIOProcIDWithBlock(&procID, aggDeviceID, audioQueue) { [weak self] _, inInputData, _, _, _ in
            self?.processAudioBuffers(inInputData)
        }
        guard procStatus == noErr, let procID else {
            fputs("[ImpactHaptics] AudioDeviceCreateIOProcIDWithBlock failed (status=\(procStatus))\n", stderr)
            return
        }
        ioProcID = procID

        let startStatus = AudioDeviceStart(aggDeviceID, procID)
        if startStatus == noErr {
            fputs("[ImpactHaptics] CoreAudio Process Tap LIVE (2-band adaptive transient DSP active)\n", stderr)
        } else {
            fputs("[ImpactHaptics] AudioDeviceStart failed (status=\(startStatus))\n", stderr)
        }
    }

    private func processAudioBuffers(_ bufferListPtr: UnsafePointer<AudioBufferList>) {
        guard audioEnabled else { return }
        let buffers = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: bufferListPtr))
        var punchSumSq: Double = 0
        var crackSumSq: Double = 0
        var totalFrames: Int = 0

        for buf in buffers {
            guard let mData = buf.mData, buf.mDataByteSize >= 4 else { continue }
            let channels = max(1, Int(buf.mNumberChannels))
            let floatCount = Int(buf.mDataByteSize) / MemoryLayout<Float>.size
            let frames = floatCount / channels
            guard frames > 0 else { continue }
            let ptr = mData.assumingMemoryBound(to: Float.self)
            for f in 0..<frames {
                var mono: Double = 0
                for c in 0..<channels {
                    mono += Double(ptr[f * channels + c])
                }
                mono /= Double(channels)
                let p = punchFilter.process(mono)
                let k = crackFilter.process(mono)
                punchSumSq += p * p
                crackSumSq += k * k
            }
            totalFrames += frames
        }
        guard totalFrames > 0 else { return }

        let punchRMS = sqrt(punchSumSq / Double(totalFrames))
        let crackRMS = sqrt(crackSumSq / Double(totalFrames))

        // Slow adaptive background floor (~450ms) so steady car radio / music never spams vibrations!
        let ratio = punchRMS / max(floorPunchRMS, 0.014)
        let alphaFloor = (punchRMS > floorPunchRMS) ? 0.03 : 0.08
        floorPunchRMS = floorPunchRMS * (1.0 - alphaFloor) + punchRMS * alphaFloor

        // Sensitivity scales required crest ratio (default 1.0 -> fires cleanly at ~2.45x spike above floor)
        let minRatio = max(1.6, 2.55 / max(0.4, audioSensitivity))
        let minAbsRMS = max(0.018, 0.038 / max(0.4, audioSensitivity))

        guard ratio >= minRatio && punchRMS >= minAbsRMS else { return }

        let now = ProcessInfo.processInfo.systemUptime
        guard (now - lastAudioHitTime) >= 0.075 else { return }
        lastAudioHitTime = now

        // Map impact energy -> intensity (0.35..1.0), spectral balance -> sharpness (0.20 dull thud .. 0.96 crack)
        let strength = min(1.0, max(0.32, (punchRMS * 3.2 + (ratio - minRatio) * 0.22) * min(1.35, audioSensitivity)))
        let crackShare = crackRMS / max(punchRMS + crackRMS, 0.001)
        let sharpness = min(0.96, max(0.20, 0.22 + crackShare * 1.15))

        // Big booming impacts (crashes/explosions/heavy hits) get longer decaying rumble tails (up to 165ms)
        let durMs: Int = (strength > 0.72 && sharpness < 0.60) ? Int(75.0 + (strength - 0.72) * 320.0) : Int(28.0 + strength * 42.0)

        let intU8 = UInt8(min(255, max(1, Int((strength * 255.0).rounded()))))
        let shpU8 = UInt8(min(255, max(1, Int((sharpness * 255.0).rounded()))))
        let durU8 = UInt8(min(255, max(15, durMs)))
        onImpact(intU8, shpU8, durU8)
    }

    // MARK: - 2. ScreenCaptureKit 64x36 @ 20Hz Red Damage-Vignette Detector ("YOU GOT HIT!")

    private func startRedFlashCapture() {
        Task {
            do {
                let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
                let filter: SCContentFilter
                if let fdsWin = content.windows.first(where: {
                    let app = $0.owningApplication?.applicationName ?? ""
                    let title = $0.title ?? ""
                    return (app.localizedCaseInsensitiveContains("Florida") || title.localizedCaseInsensitiveContains("Grand Theft") || app.localizedCaseInsensitiveContains("wine")) && $0.frame.width > 400
                }) {
                    filter = SCContentFilter(desktopIndependentWindow: fdsWin)
                    fputs("[ImpactHaptics] Red-Flash Hit Detector locked onto game window (\(fdsWin.owningApplication?.applicationName ?? "Game"))\n", stderr)
                } else if let display = content.displays.first {
                    filter = SCContentFilter(display: display, excludingWindows: [])
                    fputs("[ImpactHaptics] Red-Flash Hit Detector watching main display (64x36 @ 20Hz)\n", stderr)
                } else {
                    return
                }

                let cfg = SCStreamConfiguration()
                cfg.width = 64
                cfg.height = 36
                cfg.minimumFrameInterval = CMTime(value: 1, timescale: 20)
                cfg.pixelFormat = kCVPixelFormatType_32BGRA
                cfg.showsCursor = false
                cfg.capturesAudio = false

                let stream = SCStream(filter: filter, configuration: cfg, delegate: nil)
                try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: videoQueue)
                try await stream.startCapture()
                self.scStream = stream
            } catch {
                fputs("[ImpactHaptics] Red-Flash ScreenCaptureKit inactive (\(error.localizedDescription)) — Audio-to-Haptics still active!\n", stderr)
            }
        }
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, redFlashEnabled,
              let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }

        CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }

        guard let base = CVPixelBufferGetBaseAddress(pixelBuffer) else { return }
        let width = CVPixelBufferGetWidth(pixelBuffer)
        let height = CVPixelBufferGetHeight(pixelBuffer)
        let bpr = CVPixelBufferGetBytesPerRow(pixelBuffer)
        let bytes = base.assumingMemoryBound(to: UInt8.self)

        // Inspect outer 5-pixel vignette border where GTA's red blood/hit flash appears
        let border = 5
        var redExcessSum: Double = 0
        var count: Int = 0
        for y in 0..<height {
            let isRowBorder = (y < border) || (y >= height - border)
            let rowPtr = bytes + y * bpr
            for x in 0..<width {
                if !isRowBorder && x >= border && x < (width - border) { continue }
                let off = x * 4
                let b = Double(rowPtr[off]) / 255.0
                let g = Double(rowPtr[off + 1]) / 255.0
                let r = Double(rowPtr[off + 2]) / 255.0
                let excess = max(0.0, r - max(g, b))
                redExcessSum += excess
                count += 1
            }
        }
        guard count > 0 else { return }
        let avgRedExcess = redExcessSum / Double(count)

        if !hasRedBaseline {
            baselineRedExcess = avgRedExcess
            hasRedBaseline = true
            return
        }

        let deltaRed = avgRedExcess - baselineRedExcess
        baselineRedExcess = baselineRedExcess * 0.94 + avgRedExcess * 0.06

        // Sharp red vignette flash across screen edges -> unmistakable heavy "YOU GOT HIT" shockwave!
        if deltaRed > 0.115 && avgRedExcess > 0.16 {
            let now = ProcessInfo.processInfo.systemUptime
            if (now - lastRedHitTime) > 0.38 {
                lastRedHitTime = now
                // Max intensity (255), crisp heavy bite (205), deep 155ms shockwave!
                onImpact(255, 205, 155)
            }
        }
    }
}
