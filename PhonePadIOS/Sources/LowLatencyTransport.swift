import CoreBluetooth
import Foundation
import Network

enum TransportPreference: String, CaseIterable, Identifiable {
    case auto = "Auto (Wired USB → BT)"
    case wiredOnly = "Wired USB Only"
    case bluetoothOnly = "Bluetooth Only"

    var id: String { rawValue }
}

enum ActiveLinkKind: String {
    case usb = "USB"
    case wifi = "WiFi"
    case bluetooth = "BT"
    case websocket = "WS"
    case offline = "Offline"
}

// Bare-metal binary HID transport:
// 1) Wired USB UDP (:8445 directly into native Swift phone-pad-hid — sub-millisecond, zero Python/TCP!)
// 2) Wi-Fi UDP (:8445 directly into native Swift phone-pad-hid)
// 3) CoreBluetooth BLE Write-Without-Response (zero Wi-Fi & zero cable needed!)
final class LowLatencyTransport: NSObject, CBCentralManagerDelegate, CBPeripheralDelegate {
    static let bleServiceUUID = CBUUID(string: "A76E0001-5048-4F4E-4550-414400000001")
    static let bleRxCharUUID  = CBUUID(string: "A76E0002-5048-4F4E-4550-414400000001")
    static let bleTxCharUUID  = CBUUID(string: "A76E0003-5048-4F4E-4550-414400000001")

    static let cgKeyCodes: [String: UInt8] = [
        "a": 0, "s": 1, "d": 2, "f": 3, "h": 4, "g": 5, "z": 6, "x": 7, "c": 8, "v": 9,
        "b": 11, "q": 12, "w": 13, "e": 14, "r": 15, "y": 16, "t": 17,
        "1": 18, "2": 19, "3": 20, "4": 21, "6": 22, "5": 23, "9": 25, "7": 26, "8": 28, "0": 29,
        "o": 31, "u": 32, "i": 34, "p": 35, "l": 37, "j": 38, "k": 40, "n": 45, "m": 46,
        "tab": 48, "space": 49, "backspace": 51, "esc": 53,
        "shift": 56, "ctrl": 59, "alt": 58, "enter": 36,
        "f4": 118, "f7": 98, "f8": 100,
        "left": 123, "right": 124, "down": 125, "up": 126,
    ]

    var preference: TransportPreference = .auto {
        didSet { evaluateBestLink() }
    }

    var onStatusChange: ((ActiveLinkKind, Double?) -> Void)?
    var onHapticImpact: ((Float, Float, Int) -> Void)?

    private let ioQueue = DispatchQueue(label: "phonepad.ll.io", qos: .userInteractive)

    // UDP connections keyed by target IP / Bonjour tag
    private var usbConn: NWConnection?
    private var wifiConn: NWConnection?
    private var bonjourConn: NWConnection?
    private var usbReady = false
    private var wifiReady = false
    private var bonjourReady = false
    private var usbRttMs: Double? = nil
    private var wifiRttMs: Double? = nil
    private var bonjourRttMs: Double? = nil
    private var usbLastPong: TimeInterval = 0
    private var wifiLastPong: TimeInterval = 0
    private var bonjourLastPong: TimeInterval = 0
    private var currentUsbIP: String? = nil
    private var currentWifiIP: String? = nil

    private var browser: NWBrowser?

    // CoreBluetooth BLE Central
    private var central: CBCentralManager!
    private var btPeripheral: CBPeripheral?
    private var btRxChar: CBCharacteristic?
    private var btTxChar: CBCharacteristic?
    private var btReady = false
    private var btRttMs: Double? = nil
    private var btLastPong: TimeInterval = 0
    // BLE delta coalescing (prevents BLE radio queue buildup when active)
    private var btAccumDx: Int32 = 0
    private var btAccumDy: Int32 = 0
    private var btLastMoveSend: TimeInterval = 0

    private var activeLink: ActiveLinkKind = .offline
    private var pingTimer: DispatchSourceTimer?

    override init() {
        super.init()
        central = CBCentralManager(delegate: self, queue: ioQueue)
        startBonjourBrowser()
        startPingLoop()
    }

    var hasDirectLink: Bool {
        activeLink == .usb || activeLink == .wifi || activeLink == .bluetooth
    }

    // MARK: - Endpoint Discovery (USB-C + Wi-Fi via /endpoints + Bonjour _phonepad._udp)

    func updateDiscoveredEndpoints(usbIPs: [String], wifiIPs: [String], udpPort: UInt16 = 8445) {
        ioQueue.async { [self] in
            if let ip = usbIPs.first, ip != currentUsbIP || usbConn == nil {
                currentUsbIP = ip
                connectUDP(host: ip, port: udpPort, slot: .usb)
            }
            if let ip = wifiIPs.first, ip != currentWifiIP || wifiConn == nil {
                currentWifiIP = ip
                connectUDP(host: ip, port: udpPort, slot: .wifi)
            }
        }
    }

    private func startBonjourBrowser() {
        let params = NWParameters.udp
        params.includePeerToPeer = true
        let b = NWBrowser(for: .bonjour(type: "_phonepad._udp", domain: "local."), using: params)
        b.browseResultsChangedHandler = { [weak self] results, _ in
            guard let self else { return }
            if let first = results.first {
                self.connectBonjourUDP(endpoint: first.endpoint)
            }
        }
        b.start(queue: ioQueue)
        browser = b
    }

    private func makeLowLatencyUDPParams() -> NWParameters {
        let params = NWParameters.udp
        params.serviceClass = .interactiveVideo // DSCP Expedited Forwarding / lowest OS queue priority
        params.allowLocalEndpointReuse = true
        params.includePeerToPeer = true
        return params
    }

    private enum UDPSlot { case usb, wifi, bonjour }

    private func connectUDP(host: String, port: UInt16, slot: UDPSlot) {
        guard let nwPort = NWEndpoint.Port(rawValue: port) else { return }
        let conn = NWConnection(host: NWEndpoint.Host(host), port: nwPort, using: makeLowLatencyUDPParams())
        attachUDP(conn: conn, slot: slot)
    }

    private func connectBonjourUDP(endpoint: NWEndpoint) {
        if bonjourConn != nil && bonjourReady { return }
        let conn = NWConnection(to: endpoint, using: makeLowLatencyUDPParams())
        attachUDP(conn: conn, slot: .bonjour)
    }

    private func attachUDP(conn: NWConnection, slot: UDPSlot) {
        switch slot {
        case .usb:     usbConn?.cancel(); usbConn = conn; usbReady = false
        case .wifi:    wifiConn?.cancel(); wifiConn = conn; wifiReady = false
        case .bonjour: bonjourConn?.cancel(); bonjourConn = conn; bonjourReady = false
        }
        conn.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            let isReady = (state == .ready)
            switch slot {
            case .usb:     self.usbReady = isReady
            case .wifi:    self.wifiReady = isReady
            case .bonjour: self.bonjourReady = isReady
            }
            if isReady {
                self.receiveUDPLoop(conn: conn, slot: slot)
                self.sendPing(on: conn)
            }
            self.evaluateBestLink()
        }
        conn.start(queue: ioQueue)
    }

    private func receiveUDPLoop(conn: NWConnection, slot: UDPSlot) {
        conn.receiveMessage { [weak self] data, _, _, err in
            guard let self else { return }
            if let data, data.count >= 5, data[0] == 0x50 {
                if data[1] == 0x05 && data.count >= 10 {
                    let sentUs = data.subdata(in: 2..<10).withUnsafeBytes { $0.load(as: UInt64.self) }
                    let nowUs = UInt64(ProcessInfo.processInfo.systemUptime * 1_000_000.0)
                    if nowUs >= sentUs {
                        let rttMs = Double(nowUs - sentUs) / 1000.0
                        let now = ProcessInfo.processInfo.systemUptime
                        switch slot {
                        case .usb:     self.usbRttMs = rttMs; self.usbLastPong = now
                        case .wifi:    self.wifiRttMs = rttMs; self.wifiLastPong = now
                        case .bonjour: self.bonjourRttMs = rttMs; self.bonjourLastPong = now
                        }
                        self.evaluateBestLink()
                    }
                } else if data[1] == 0x06 {
                    let intensity = Float(data[2]) / 255.0
                    let sharpness = Float(data[3]) / 255.0
                    let durMs = Int(data[4])
                    let cb = self.onHapticImpact
                    DispatchQueue.main.async { cb?(intensity, sharpness, durMs) }
                }
            }
            if err == nil {
                self.receiveUDPLoop(conn: conn, slot: slot)
            }
        }
    }

    private func sendPing(on conn: NWConnection?) {
        guard let conn else { return }
        let pkt = encodePing()
        conn.send(content: pkt, completion: .idempotent)
    }

    private func startPingLoop() {
        let t = DispatchSource.makeTimerSource(queue: ioQueue)
        t.schedule(deadline: .now() + 0.3, repeating: 1.0)
        t.setEventHandler { [weak self] in
            guard let self else { return }
            if self.usbReady { self.sendPing(on: self.usbConn) }
            if self.wifiReady { self.sendPing(on: self.wifiConn) }
            if self.bonjourReady { self.sendPing(on: self.bonjourConn) }
            if self.btReady, let p = self.btPeripheral, let rx = self.btRxChar {
                p.writeValue(self.encodePing(), for: rx, type: .withoutResponse)
            }
            self.evaluateBestLink()
        }
        t.resume()
        pingTimer = t
    }

    private func evaluateBestLink() {
        let now = ProcessInfo.processInfo.systemUptime
        let usbAlive = usbReady && (now - usbLastPong) < 3.2
        let bonjourAlive = bonjourReady && (now - bonjourLastPong) < 3.2
        let wifiAlive = wifiReady && (now - wifiLastPong) < 3.2
        let btAlive = btReady && (btLastPong == 0 || (now - btLastPong) < 4.5)

        let chosen: ActiveLinkKind
        let rtt: Double?

        switch preference {
        case .wiredOnly:
            if usbAlive { chosen = .usb; rtt = usbRttMs }
            else if bonjourAlive && (bonjourRttMs ?? 99) < 1.2 { chosen = .usb; rtt = bonjourRttMs }
            else { chosen = .offline; rtt = nil }
        case .bluetoothOnly:
            if btAlive { chosen = .bluetooth; rtt = btRttMs }
            else { chosen = .offline; rtt = nil }
        case .auto:
            // Strict latency hierarchy: Wired USB (<1ms) > Bonjour fastest > Wi-Fi UDP > Bluetooth BLE
            if usbAlive {
                chosen = .usb; rtt = usbRttMs
            } else if bonjourAlive && (!wifiAlive || (bonjourRttMs ?? 99) <= (wifiRttMs ?? 99)) {
                chosen = ((bonjourRttMs ?? 99) < 1.1) ? .usb : .wifi
                rtt = bonjourRttMs
            } else if wifiAlive {
                chosen = .wifi; rtt = wifiRttMs
            } else if btAlive {
                chosen = .bluetooth; rtt = btRttMs
            } else {
                chosen = .offline; rtt = nil
            }
        }

        activeLink = chosen
        let cb = onStatusChange
        DispatchQueue.main.async {
            cb?(chosen, rtt)
        }
    }

    // MARK: - Bare-Metal Binary Packet Encoders & Immediate Dispatch (Zero Timer Wait!)

    @inline(__always)
    private func encodePing() -> Data {
        var us = UInt64(ProcessInfo.processInfo.systemUptime * 1_000_000.0).littleEndian
        var d = Data([0x50, 0x05])
        withUnsafeBytes(of: &us) { d.append(contentsOf: $0) }
        return d
    }

    @inline(__always)
    private func encodeMove(dx: Int16, dy: Int16) -> Data {
        let udx = UInt16(bitPattern: dx)
        let udy = UInt16(bitPattern: dy)
        return Data([
            0x50, 0x01,
            UInt8(udx & 0xFF), UInt8((udx >> 8) & 0xFF),
            UInt8(udy & 0xFF), UInt8((udy >> 8) & 0xFF),
        ])
    }

    @inline(__always)
    private func encodeKey(code: UInt8, down: Bool) -> Data {
        Data([0x50, 0x02, code, down ? 1 : 0])
    }

    @inline(__always)
    private func encodeButton(idx: UInt8, down: Bool) -> Data {
        Data([0x50, 0x03, idx, down ? 1 : 0])
    }

    @discardableResult
    func sendMove(dx: Int, dy: Int) -> Bool {
        guard dx != 0 || dy != 0 else { return true }
        let cdx = Int16(clamping: dx)
        let cdy = Int16(clamping: dy)
        let link = activeLink
        guard link != .offline else { return false }

        if link == .bluetooth {
            ioQueue.async { [self] in
                btAccumDx += Int32(cdx)
                btAccumDy += Int32(cdy)
                let now = ProcessInfo.processInfo.systemUptime
                // Pace BLE mouse writes to ~75Hz (13ms) so Bluetooth radio buffer stays empty = lowest latency!
                guard (now - btLastMoveSend) >= 0.013,
                      let p = btPeripheral, let rx = btRxChar, p.canSendWriteWithoutResponse else { return }
                let sdx = Int16(clamping: btAccumDx)
                let sdy = Int16(clamping: btAccumDy)
                btAccumDx = 0; btAccumDy = 0
                btLastMoveSend = now
                p.writeValue(encodeMove(dx: sdx, dy: sdy), for: rx, type: .withoutResponse)
            }
            return true
        }

        let pkt = encodeMove(dx: cdx, dy: cdy)
        return sendRawUDP(pkt)
    }

    @discardableResult
    func sendKey(name: String, down: Bool) -> Bool {
        guard let code = Self.cgKeyCodes[name] else { return false }
        return sendImmediatePacket(encodeKey(code: code, down: down))
    }

    @discardableResult
    func sendTapKey(name: String) -> Bool {
        guard let code = Self.cgKeyCodes[name] else { return false }
        var pkt = encodeKey(code: code, down: true)
        pkt.append(encodeKey(code: code, down: false))
        return sendImmediatePacket(pkt)
    }

    @discardableResult
    func sendMouseButton(name: String, down: Bool) -> Bool {
        let idx: UInt8 = (name == "l") ? 0 : (name == "r" ? 1 : 2)
        return sendImmediatePacket(encodeButton(idx: idx, down: down))
    }

    @discardableResult
    func sendReleaseAll() -> Bool {
        return sendImmediatePacket(Data([0x50, 0x04]))
    }

    private func sendImmediatePacket(_ pkt: Data) -> Bool {
        let link = activeLink
        guard link != .offline else { return false }
        if link == .bluetooth {
            ioQueue.async { [self] in
                guard let p = btPeripheral, let rx = btRxChar else { return }
                p.writeValue(pkt, for: rx, type: .withoutResponse)
            }
            return true
        }
        return sendRawUDP(pkt)
    }

    private func sendRawUDP(_ pkt: Data) -> Bool {
        ioQueue.async { [self] in
            let now = ProcessInfo.processInfo.systemUptime
            if usbReady && (now - usbLastPong) < 3.2, let c = usbConn {
                c.send(content: pkt, completion: .idempotent)
            } else if bonjourReady && (now - bonjourLastPong) < 3.2, let c = bonjourConn {
                c.send(content: pkt, completion: .idempotent)
            } else if wifiReady && (now - wifiLastPong) < 3.2, let c = wifiConn {
                c.send(content: pkt, completion: .idempotent)
            }
        }
        return true
    }

    // MARK: - CoreBluetooth Central Delegate

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        if central.state == .poweredOn {
            central.scanForPeripherals(withServices: [Self.bleServiceUUID], options: [
                CBCentralManagerScanOptionAllowDuplicatesKey: false
            ])
        } else {
            btReady = false
            evaluateBestLink()
        }
    }

    func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral, advertisementData: [String: Any], rssi RSSI: NSNumber) {
        guard btPeripheral == nil else { return }
        btPeripheral = peripheral
        peripheral.delegate = self
        central.stopScan()
        central.connect(peripheral, options: nil)
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        peripheral.discoverServices([Self.bleServiceUUID])
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        btReady = false
        btRxChar = nil
        btTxChar = nil
        btPeripheral = nil
        btRttMs = nil
        evaluateBestLink()
        if central.state == .poweredOn {
            central.scanForPeripherals(withServices: [Self.bleServiceUUID], options: nil)
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        guard let svc = peripheral.services?.first(where: { $0.uuid == Self.bleServiceUUID }) else { return }
        peripheral.discoverCharacteristics([Self.bleRxCharUUID, Self.bleTxCharUUID], for: svc)
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        for c in service.characteristics ?? [] {
            if c.uuid == Self.bleRxCharUUID { btRxChar = c }
            if c.uuid == Self.bleTxCharUUID {
                btTxChar = c
                peripheral.setNotifyValue(true, for: c)
            }
        }
        if btRxChar != nil {
            btReady = true
            btLastPong = ProcessInfo.processInfo.systemUptime
            if let rx = btRxChar {
                peripheral.writeValue(encodePing(), for: rx, type: .withoutResponse)
            }
            evaluateBestLink()
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        guard let data = characteristic.value, data.count >= 5, data[0] == 0x50 else { return }
        if data[1] == 0x05 && data.count >= 10 {
            let sentUs = data.subdata(in: 2..<10).withUnsafeBytes { $0.load(as: UInt64.self) }
            let nowUs = UInt64(ProcessInfo.processInfo.systemUptime * 1_000_000.0)
            if nowUs >= sentUs {
                btRttMs = Double(nowUs - sentUs) / 1000.0
                btLastPong = ProcessInfo.processInfo.systemUptime
                evaluateBestLink()
            }
        } else if data[1] == 0x06 {
            let intensity = Float(data[2]) / 255.0
            let sharpness = Float(data[3]) / 255.0
            let durMs = Int(data[4])
            let cb = self.onHapticImpact
            DispatchQueue.main.async { cb?(intensity, sharpness, durMs) }
        }
    }
}
