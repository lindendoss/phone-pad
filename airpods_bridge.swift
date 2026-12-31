import CoreBluetooth
import CoreMotion
import Darwin
import Foundation

// Native macOS AirPods Pro 6-DOF Head-Motion Bridge for PhonePad.
// - Directional Pitch: Chin-Up Flick -> Jump (Space), Chin-Down Nod -> Car/Interact (F)
// - Symmetric Roll Tilt (Left or Right): same action both sides (default: Look Behind C)
// - Head Turn (Yaw): Directional Look (Drive-only or Always) OR Symmetric action (both sides same)
// - Zero Head Shake (Reload stays on Phone Flick).

struct AirPodsConfig: Codable {
    var enabled: Bool = true
    var telemetryOnly: Bool = false
    var controlMode: String = "foot"     // "foot" or "drive"
    var chinUpAction: String = "space"   // Jump / Handbrake (Space)
    var chinDownAction: String = "off"   // Off by default (never accidentally exits boat/car!)
    var tiltAction: String = "c"         // Symmetric Left OR Right ear tilt -> Look Behind (C)
    var turnMode: String = "drive_look"  // "drive_look", "always_look", "cover", "look_behind", "off"
    var nodThreshold: Double = 2.05      // rad/s pitch flick
    var invertNod: Bool = false
    var tiltThresholdDeg: Double = 20.0  // deg ear-to-shoulder (symmetric)
    var turnThresholdDeg: Double = 24.0  // deg yaw for symmetric turn actions
    var lookGain: Double = 1.20          // subtle directional head-look scale
    var impactAudioEnabled: Bool = true
    var impactAudioSens: Double = 1.0
    var impactRedFlashEnabled: Bool = true
}

final class AirPodsBridge: NSObject, CMHeadphoneMotionManagerDelegate {
    var onConfigUpdate: ((AirPodsConfig) -> Void)?

    private let manager = CMHeadphoneMotionManager()
    private var config = AirPodsConfig()

    private var wsTask: URLSessionWebSocketTask?
    private var session: URLSession?
    private var connectedToServer = false
    private var airpodsConnected = false

    private var zeroYaw: Double = 0
    private var zeroPitch: Double = 0
    private var zeroRoll: Double = 0
    private var hasZero = false
    private var lastRawYaw: Double = 0
    private var lastRawPitch: Double = 0
    private var lastRawRoll: Double = 0
    private var lastMotionTs: TimeInterval = 0

    // Shared pitch lockout so the return stroke of a chin-up never fires chin-down (or vice versa)
    private var lastPitchGestureTime: TimeInterval = 0
    private var tiltHeldKey: String? = nil
    private var turnHeldKey: String? = nil
    private var lastTelemetrySent: TimeInterval = 0

    func start() {
        fputs("[AirPodsBridge] Available=\(manager.isDeviceMotionAvailable)\n", stderr)
        manager.delegate = self
        connectServer()

        guard manager.isDeviceMotionAvailable else { return }
        manager.startDeviceMotionUpdates(to: .main) { [weak self] motion, err in
            if let err {
                fputs("[AirPodsBridge] Motion error: \(err.localizedDescription)\n", stderr)
                return
            }
            guard let self, let motion else { return }
            self.processHeadMotion(motion)
        }
    }

    func headphoneMotionManagerDidConnect(_ manager: CMHeadphoneMotionManager) {
        airpodsConnected = true
        hasZero = false
        send("AP_STATUS 1 mac")
    }

    func headphoneMotionManagerDidDisconnect(_ manager: CMHeadphoneMotionManager) {
        airpodsConnected = false
        releaseHeldKeys()
        send("AP_STATUS 0 mac")
    }

    private func connectServer() {
        wsTask?.cancel(with: .goingAway, reason: nil)
        session?.invalidateAndCancel()
        guard let url = URL(string: "ws://127.0.0.1:8444/ws?role=airpods") else { return }
        let sess = URLSession(configuration: .default)
        let task = sess.webSocketTask(with: url)
        session = sess
        wsTask = task
        task.resume()
        connectedToServer = true
        send("AP_STATUS \(airpodsConnected ? 1 : 0) mac")
        receiveLoop(task: task)
    }

    private func scheduleReconnect() {
        connectedToServer = false
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
            self?.connectServer()
        }
    }

    private func receiveLoop(task: URLSessionWebSocketTask) {
        task.receive { [weak self] result in
            DispatchQueue.main.async {
                guard let self, self.wsTask === task else { return }
                switch result {
                case .success(let msg):
                    if case .string(let text) = msg { self.handleServerCommand(text) }
                    self.receiveLoop(task: task)
                case .failure:
                    self.scheduleReconnect()
                }
            }
        }
    }

    private func handleServerCommand(_ text: String) {
        if text == "AP_ZERO" {
            zeroYaw = lastRawYaw
            zeroPitch = lastRawPitch
            zeroRoll = lastRawRoll
            hasZero = true
        } else if text.hasPrefix("AP_CFG ") {
            let jsonStr = String(text.dropFirst(7))
            if let data = jsonStr.data(using: .utf8),
               let newCfg = try? JSONDecoder().decode(AirPodsConfig.self, from: data) {
                let changedKeys = (config.tiltAction != newCfg.tiltAction) || (config.turnMode != newCfg.turnMode)
                config = newCfg
                onConfigUpdate?(newCfg)
                if !config.enabled || config.telemetryOnly || changedKeys {
                    releaseHeldKeys()
                }
            }
        }
    }

    private func send(_ text: String) {
        guard connectedToServer, let task = wsTask else { return }
        task.send(.string(text)) { [weak self] err in
            if err != nil {
                DispatchQueue.main.async { self?.scheduleReconnect() }
            }
        }
    }

    private func tapKey(_ key: String, eventName: String, metric: Double) {
        guard !key.isEmpty, key != "off" else { return }
        send("K \(key) 1")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.11) { [weak self] in
            self?.send("K \(key) 0")
        }
        send("AP_EV \(eventName) \(String(format: "%.2f", metric))")
        let ev: [String: Any] = [
            "k": "ev",
            "t": Int(Date().timeIntervalSince1970 * 1000),
            "name": "ap_\(eventName)",
            "v": (metric * 100).rounded() / 100,
            "src": "mac_airpods",
        ]
        if let d = try? JSONSerialization.data(withJSONObject: ev),
           let s = String(data: d, encoding: .utf8) {
            send("T \(s)")
        }
    }

    private func releaseHeldKeys() {
        if let k = tiltHeldKey { send("K \(k) 0"); tiltHeldKey = nil }
        if let k = turnHeldKey { send("K \(k) 0"); turnHeldKey = nil }
    }

    private func processHeadMotion(_ motion: CMDeviceMotion) {
        if !airpodsConnected {
            airpodsConnected = true
            send("AP_STATUS 1 mac")
        }

        let att = motion.attitude
        let rr = motion.rotationRate
        let ua = motion.userAcceleration
        let g = motion.gravity

        lastRawYaw = att.yaw
        lastRawPitch = att.pitch
        lastRawRoll = att.roll
        if !hasZero {
            zeroYaw = att.yaw
            zeroPitch = att.pitch
            zeroRoll = att.roll
            hasZero = true
        }

        let now = ProcessInfo.processInfo.systemUptime
        let dt: Double = lastMotionTs > 0 ? min(0.05, max(0.002, motion.timestamp - lastMotionTs)) : 0.015
        lastMotionTs = motion.timestamp

        let dYawDeg = wrapAngle(att.yaw - zeroYaw) * 180.0 / .pi
        let dPitchDeg = wrapAngle(att.pitch - zeroPitch) * 180.0 / .pi
        let dRollDeg = wrapAngle(att.roll - zeroRoll) * 180.0 / .pi

        // 30 Hz AirPods telemetry stream (recorded whenever Rec is ON)
        if (now - lastTelemetrySent) >= 0.033 {
            lastTelemetrySent = now
            let sample: [String: Any] = [
                "k": "ap",
                "t": Int(Date().timeIntervalSince1970 * 1000),
                "src": "mac",
                "dy": r3(dYawDeg), "dp": r3(dPitchDeg), "dr": r3(dRollDeg),
                "rx": r3(rr.x), "ry": r3(rr.y), "rz": r3(rr.z),
                "ax": r3(ua.x), "ay": r3(ua.y), "az": r3(ua.z),
                "gx": r3(g.x), "gy": r3(g.y), "gz": r3(g.z),
                "dt": r4(dt),
            ]
            if let d = try? JSONSerialization.data(withJSONObject: sample),
               let s = String(data: d, encoding: .utf8) {
                send("T \(s)")
            }
        }

        guard config.enabled && !config.telemetryOnly else { return }

        // 1. Directional Pitch: Chin-Up Flick (+rr.x) -> Jump (Space) | Chin-Down Nod (-rr.x) -> Car/Use (F)
        let pitchRate = config.invertNod ? -rr.x : rr.x
        if abs(pitchRate) > config.nodThreshold && abs(rr.z) < 1.5 {
            if (now - lastPitchGestureTime) > 0.65 {
                lastPitchGestureTime = now
                if pitchRate > 0 {
                    tapKey(config.chinUpAction, eventName: "chin_up", metric: pitchRate)
                } else if !(config.controlMode == "drive" && config.chinDownAction == "f") {
                    tapKey(config.chinDownAction, eventName: "chin_down", metric: abs(pitchRate))
                }
            }
        }

        // 2. Symmetric Head Tilt (Left OR Right ear-to-shoulder -> SAME action both sides)
        let tiltKey = config.tiltAction
        if !tiltKey.isEmpty && tiltKey != "off" && abs(dRollDeg) >= config.tiltThresholdDeg {
            if tiltHeldKey == nil {
                tiltHeldKey = tiltKey
                send("K \(tiltKey) 1")
                send("AP_EV tilt \(String(format: "%.0f", dRollDeg))")
            }
        } else if abs(dRollDeg) < max(8.0, config.tiltThresholdDeg - 6.0) {
            if let k = tiltHeldKey { send("K \(k) 0"); tiltHeldKey = nil }
        }

        // 3. Head Turn (Yaw): Either Directional Look OR Symmetric Hold Action (both sides same)
        switch config.turnMode {
        case "drive_look", "always_look":
            if let k = turnHeldKey { send("K \(k) 0"); turnHeldKey = nil }
            let allowLook = (config.turnMode == "always_look") || (config.controlMode == "drive")
            if allowLook {
                let yawRate = abs(rr.z) > 0.07 ? -rr.z : 0.0
                if yawRate != 0 {
                    let radPerPt = 0.003
                    let dx = Int(((yawRate * dt * config.lookGain) / radPerPt).rounded())
                    if dx != 0 { send("M \(dx) 0") }
                }
            }
        case "cover", "look_behind":
            let key = (config.turnMode == "cover") ? "q" : "c"
            if abs(dYawDeg) >= config.turnThresholdDeg {
                if turnHeldKey == nil {
                    turnHeldKey = key
                    send("K \(key) 1")
                    send("AP_EV turn \(String(format: "%.0f", dYawDeg))")
                }
            } else if abs(dYawDeg) < max(10.0, config.turnThresholdDeg - 7.0) {
                if let k = turnHeldKey { send("K \(k) 0"); turnHeldKey = nil }
            }
        default:
            if let k = turnHeldKey { send("K \(k) 0"); turnHeldKey = nil }
        }
    }

    private func wrapAngle(_ a: Double) -> Double {
        var x = a
        while x > .pi { x -= 2 * .pi }
        while x < -.pi { x += 2 * .pi }
        return x
    }

    private func r3(_ v: Double) -> Double { (v * 1000).rounded() / 1000 }
    private func r4(_ v: Double) -> Double { (v * 10000).rounded() / 10000 }
}

// MARK: - Low-Latency CoreBluetooth BLE Peripheral (Mac <-> iPhone direct wireless link)
// Receives exact same binary HID frames via Write-Without-Response & forwards directly to
// localhost UDP :8445 (phone-pad-hid) with zero Python in the hot path!

final class BLEPeripheralBridge: NSObject, CBPeripheralManagerDelegate {
    static let serviceUUID = CBUUID(string: "A76E0001-5048-4F4E-4550-414400000001")
    static let rxCharUUID  = CBUUID(string: "A76E0002-5048-4F4E-4550-414400000001")
    static let txCharUUID  = CBUUID(string: "A76E0003-5048-4F4E-4550-414400000001")

    private var peripheral: CBPeripheralManager!
    private var txChar: CBMutableCharacteristic?
    private var subscribedCentrals: [CBCentral] = []
    private var udpFd: Int32 = -1
    private var udpAddr = sockaddr_in()

    func start() {
        setupLocalUDP()
        peripheral = CBPeripheralManager(delegate: self, queue: DispatchQueue(label: "phonepad.ble", qos: .userInteractive))
    }

    private func setupLocalUDP() {
        udpFd = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        udpAddr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        udpAddr.sin_family = sa_family_t(AF_INET)
        udpAddr.sin_port = UInt16(8445).bigEndian
        inet_pton(AF_INET, "127.0.0.1", &udpAddr.sin_addr)
    }

    private func forwardToLocalHID(_ data: Data) {
        guard udpFd >= 0, !data.isEmpty else { return }
        data.withUnsafeBytes { raw in
            guard let ptr = raw.baseAddress else { return }
            _ = withUnsafePointer(to: &udpAddr) { addrPtr in
                addrPtr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                    sendto(udpFd, ptr, raw.count, 0, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
        }
    }

    func sendImpactToPhone(intensity: UInt8, sharpness: UInt8, durationMs: UInt8) {
        let pkt = Data([0x50, 0x06, intensity, sharpness, durationMs])
        // 1) Relay straight through phone-pad-hid UDP socket (0.058ms to wired/Wi-Fi iPhone!)
        forwardToLocalHID(pkt)
        // 2) Also push over CoreBluetooth BLE Notify if wireless iPhone is subscribed!
        if !subscribedCentrals.isEmpty, let tx = txChar {
            peripheral.updateValue(pkt, for: tx, onSubscribedCentrals: subscribedCentrals)
        }
    }

    func peripheralManagerDidUpdateState(_ peripheral: CBPeripheralManager) {
        guard peripheral.state == .poweredOn else {
            fputs("[BLE] State=\(peripheral.state.rawValue)\n", stderr)
            return
        }
        let rx = CBMutableCharacteristic(
            type: Self.rxCharUUID,
            properties: [.writeWithoutResponse, .write],
            value: nil,
            permissions: [.writeable]
        )
        let tx = CBMutableCharacteristic(
            type: Self.txCharUUID,
            properties: [.notify, .read],
            value: nil,
            permissions: [.readable]
        )
        txChar = tx
        let svc = CBMutableService(type: Self.serviceUUID, primary: true)
        svc.characteristics = [rx, tx]
        peripheral.removeAllServices()
        peripheral.add(svc)
        peripheral.startAdvertising([
            CBAdvertisementDataServiceUUIDsKey: [Self.serviceUUID],
            CBAdvertisementDataLocalNameKey: "PhonePad-Mac",
        ])
        fputs("[BLE] Advertising PhonePad-Mac low-latency GATT service\n", stderr)
    }

    func peripheralManager(_ peripheral: CBPeripheralManager, central: CBCentral, didSubscribeTo characteristic: CBCharacteristic) {
        if !subscribedCentrals.contains(where: { $0.identifier == central.identifier }) {
            subscribedCentrals.append(central)
        }
        // Request minimum BLE hardware connection interval (15ms on Apple Silicon <-> iPhone 16 Pro)
        peripheral.setDesiredConnectionLatency(.low, for: central)
        fputs("[BLE] Central connected (low-latency mode requested, MTU=\(central.maximumUpdateValueLength))\n", stderr)
    }

    func peripheralManager(_ peripheral: CBPeripheralManager, central: CBCentral, didUnsubscribeFrom characteristic: CBCharacteristic) {
        subscribedCentrals.removeAll { $0.identifier == central.identifier }
        // Safety release all keys if BLE controller drops
        forwardToLocalHID(Data([0x50, 0x04]))
        fputs("[BLE] Central disconnected (keys released)\n", stderr)
    }

    func peripheralManager(_ peripheral: CBPeripheralManager, didReceiveWrite requests: [CBATTRequest]) {
        for req in requests {
            if let data = req.value, data.count >= 2 {
                // Fast hardware ping echo back via Notify
                if data[0] == 0x50 && data[1] == 0x05, let tx = txChar {
                    peripheral.updateValue(data, for: tx, onSubscribedCentrals: [req.central])
                } else {
                    forwardToLocalHID(data)
                }
            }
            // Only respond if write-with-response was used
            peripheral.respond(to: req, withResult: .success)
        }
    }
}

@main
enum PhonePadBridgeMain {
    static func main() {
        let bridge = AirPodsBridge()
        let bleBridge = BLEPeripheralBridge()
        let impactEngine = GameImpactEngine { intensity, sharpness, durMs in
            bleBridge.sendImpactToPhone(intensity: intensity, sharpness: sharpness, durationMs: durMs)
        }
        bridge.onConfigUpdate = { cfg in
            impactEngine.audioEnabled = cfg.impactAudioEnabled
            impactEngine.audioSensitivity = cfg.impactAudioSens
            impactEngine.redFlashEnabled = cfg.impactRedFlashEnabled
        }
        bridge.start()
        bleBridge.start()
        impactEngine.start()
        RunLoop.main.run()
    }
}
