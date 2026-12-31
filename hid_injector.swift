import ApplicationServices
import CoreGraphics
import Darwin
import Foundation

// Bare-metal ultra-low-latency macOS CGEvent keyboard + mouse injector for PhonePad.
// Hot path: Direct POSIX UDP binary listener on port 8445 (bypasses Python & TCP completely!).
// Control fallback: Stdin text commands (K / M / B / R) from server.py & AirPods bridge.
//
// Binary protocol (multiple frames may be packed into a single datagram):
//   [0x50, 0x01, dx_i16_le, dy_i16_le]    (6B) Mouse relative delta
//   [0x50, 0x02, cgKeyCode_u8, down_u8]   (4B) Key down/up
//   [0x50, 0x03, btn_u8, down_u8]         (4B) Mouse button (0=L, 1=R, 2=M)
//   [0x50, 0x04]                          (2B) Release all held keys/buttons
//   [0x50, 0x05, ts_u64_le]              (10B) Microsecond hardware ping (echoed immediately)
//   [0x50, 0x06, int_u8, shp_u8, dur_u8]  (5B) Mac->iPhone game impact haptic relay!

let keyMap: [String: CGKeyCode] = [
    "a": 0, "s": 1, "d": 2, "f": 3, "h": 4, "g": 5, "z": 6, "x": 7, "c": 8, "v": 9,
    "b": 11, "q": 12, "w": 13, "e": 14, "r": 15, "y": 16, "t": 17,
    "1": 18, "2": 19, "3": 20, "4": 21, "6": 22, "5": 23, "9": 25, "7": 26, "8": 28, "0": 29,
    "o": 31, "u": 32, "i": 34, "p": 35, "l": 37, "j": 38, "k": 40, "n": 45, "m": 46,
    "tab": 48, "space": 49, "backspace": 51, "esc": 53,
    "shift": 56, "ctrl": 59, "alt": 58, "enter": 36,
    "f4": 118, "f7": 98, "f8": 100,
    "left": 123, "right": 124, "down": 125, "up": 126,
]

let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
let trusted = AXIsProcessTrustedWithOptions(options)
fputs("TRUSTED=\(trusted ? 1 : 0)\n", stderr)
fflush(stderr)

final class HIDEngine {
    private let queue = DispatchQueue(label: "phonepad.hid.post", qos: .userInteractive)
    private let src = CGEventSource(stateID: .hidSystemState)
    private var heldKeys = Set<CGKeyCode>()
    private var lmbDown = false
    private var rmbDown = false
    private var mmbDown = false

    // Cache cursor location & display bounds to eliminate extra CGEvent syscalls on 240Hz moves
    private var cachedLoc = CGPoint(x: 640, y: 360)
    private var lastLocSync: TimeInterval = 0
    private var displayBounds = CGDisplayBounds(CGMainDisplayID())

    private func syncedMouseLocation() -> CGPoint {
        let now = ProcessInfo.processInfo.systemUptime
        if (now - lastLocSync) > 0.20 {
            if let ev = CGEvent(source: nil) {
                cachedLoc = ev.location
            }
            displayBounds = CGDisplayBounds(CGMainDisplayID())
            lastLocSync = now
        }
        return cachedLoc
    }

    private func currentFlags() -> CGEventFlags {
        var f: CGEventFlags = []
        if heldKeys.contains(56) { f.insert(.maskShift) }
        if heldKeys.contains(59) { f.insert(.maskControl) }
        if heldKeys.contains(58) { f.insert(.maskAlternate) }
        return f
    }

    func postKeyCode(_ code: CGKeyCode, down: Bool) {
        queue.async { [self] in
            setKeyCodeSync(code, down: down)
        }
    }

    func postKeyName(_ name: String, down: Bool) {
        guard let code = keyMap[name] else { return }
        postKeyCode(code, down: down)
    }

    func postButton(_ btnIdx: UInt8, down: Bool) {
        queue.async { [self] in
            setButtonSync(btnIdx, down: down)
        }
    }

    func postMove(dx: Double, dy: Double) {
        queue.async { [self] in
            moveMouseSync(dx: dx, dy: dy)
        }
    }

    func postReleaseAll() {
        queue.async { [self] in
            releaseAllSync()
        }
    }

    func postBinaryBatch(_ data: Data) {
        queue.async { [self] in
            data.withUnsafeBytes { raw in
                guard let base = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
                let count = raw.count
                var i = 0
                while i + 1 < count {
                    if base[i] != 0x50 { i += 1; continue }
                    let kind = base[i + 1]
                    switch kind {
                    case 0x01: // Mouse Move (6B)
                        guard i + 6 <= count else { return }
                        let dx = Int16(bitPattern: UInt16(base[i + 2]) | (UInt16(base[i + 3]) << 8))
                        let dy = Int16(bitPattern: UInt16(base[i + 4]) | (UInt16(base[i + 5]) << 8))
                        moveMouseSync(dx: Double(dx), dy: Double(dy))
                        i += 6
                    case 0x02: // Key (4B)
                        guard i + 4 <= count else { return }
                        setKeyCodeSync(CGKeyCode(base[i + 2]), down: base[i + 3] != 0)
                        i += 4
                    case 0x03: // Mouse Button (4B)
                        guard i + 4 <= count else { return }
                        setButtonSync(base[i + 2], down: base[i + 3] != 0)
                        i += 4
                    case 0x04: // Release All (2B)
                        releaseAllSync()
                        i += 2
                    default:
                        i += 2
                    }
                }
            }
        }
    }

    private func setKeyCodeSync(_ code: CGKeyCode, down: Bool) {
        if down && heldKeys.contains(code) { return }
        if !down && !heldKeys.contains(code) { return }
        if down { heldKeys.insert(code) } else { heldKeys.remove(code) }
        if let ev = CGEvent(keyboardEventSource: src, virtualKey: code, keyDown: down) {
            ev.flags = currentFlags()
            ev.post(tap: .cghidEventTap)
        }
    }

    private func setButtonSync(_ btnIdx: UInt8, down: Bool) {
        let loc = syncedMouseLocation()
        let type: CGEventType
        let cgBtn: CGMouseButton
        switch btnIdx {
        case 0:
            if lmbDown == down { return }
            lmbDown = down
            type = down ? .leftMouseDown : .leftMouseUp
            cgBtn = .left
        case 1:
            if rmbDown == down { return }
            rmbDown = down
            type = down ? .rightMouseDown : .rightMouseUp
            cgBtn = .right
        case 2:
            if mmbDown == down { return }
            mmbDown = down
            type = down ? .otherMouseDown : .otherMouseUp
            cgBtn = .center
        default:
            return
        }
        if let ev = CGEvent(mouseEventSource: src, mouseType: type, mouseCursorPosition: loc, mouseButton: cgBtn) {
            ev.flags = currentFlags()
            ev.post(tap: .cghidEventTap)
        }
    }

    private func moveMouseSync(dx: Double, dy: Double) {
        if dx == 0 && dy == 0 { return }
        var loc = syncedMouseLocation()
        loc.x = min(max(loc.x + dx, displayBounds.minX + 2), displayBounds.maxX - 2)
        loc.y = min(max(loc.y + dy, displayBounds.minY + 2), displayBounds.maxY - 2)
        cachedLoc = loc

        let type: CGEventType
        let btn: CGMouseButton
        if lmbDown {
            type = .leftMouseDragged; btn = .left
        } else if rmbDown {
            type = .rightMouseDragged; btn = .right
        } else if mmbDown {
            type = .otherMouseDragged; btn = .center
        } else {
            type = .mouseMoved; btn = .left
        }
        if let ev = CGEvent(mouseEventSource: src, mouseType: type, mouseCursorPosition: loc, mouseButton: btn) {
            ev.setIntegerValueField(.mouseEventDeltaX, value: Int64(dx.rounded()))
            ev.setIntegerValueField(.mouseEventDeltaY, value: Int64(dy.rounded()))
            ev.flags = currentFlags()
            ev.post(tap: .cghidEventTap)
        }
    }

    private func releaseAllSync() {
        for code in Array(heldKeys) {
            if let ev = CGEvent(keyboardEventSource: src, virtualKey: code, keyDown: false) {
                ev.post(tap: .cghidEventTap)
            }
        }
        heldKeys.removeAll()
        if lmbDown { setButtonSync(0, down: false) }
        if rmbDown { setButtonSync(1, down: false) }
        if mmbDown { setButtonSync(2, down: false) }
    }
}

let hid = HIDEngine()

// Start direct non-blocking POSIX UDP binary receiver on port 8445 (ZERO Python / TCP overhead!)
let udpPort = UInt16(ProcessInfo.processInfo.environment["PHONEPAD_UDP_PORT"] ?? "8445") ?? 8445
let udpQueue = DispatchQueue(label: "phonepad.udp.rx", qos: .userInteractive)
udpQueue.async {
    let fd = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
    guard fd >= 0 else {
        fputs("[HID] UDP socket failed\n", stderr)
        return
    }
    var yes: Int32 = 1
    setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
    var tos: Int32 = 0x10 // IPTOS_LOWDELAY
    setsockopt(fd, IPPROTO_IP, IP_TOS, &tos, socklen_t(MemoryLayout<Int32>.size))

    var addr = sockaddr_in()
    addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    addr.sin_family = sa_family_t(AF_INET)
    addr.sin_port = udpPort.bigEndian
    addr.sin_addr = in_addr(s_addr: INADDR_ANY)

    let bound = withUnsafePointer(to: &addr) { ptr in
        ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
            Darwin.bind(fd, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
        }
    }
    guard bound == 0 else {
        fputs("[HID] UDP bind failed on :\(udpPort)\n", stderr)
        close(fd)
        return
    }
    fputs("UDP_READY=\(udpPort)\n", stderr)
    fflush(stderr)

    var buf = [UInt8](repeating: 0, count: 512)
    var srcAddr = sockaddr_in()
    var lastPhoneAddr = sockaddr_in()
    var hasPhoneAddr = false
    let loopbackAddr = inet_addr("127.0.0.1")

    while true {
        var srcLen = socklen_t(MemoryLayout<sockaddr_in>.size)
        let n = withUnsafeMutablePointer(to: &srcAddr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                recvfrom(fd, &buf, buf.count, 0, sa, &srcLen)
            }
        }
        guard n >= 2 else { continue }

        // Remember latest remote iPhone UDP address so Mac impact haptics blast straight back!
        if srcAddr.sin_addr.s_addr != loopbackAddr {
            lastPhoneAddr = srcAddr
            hasPhoneAddr = true
        }

        // Fast-path microsecond hardware Ping echo right on the RX thread (< 20us!)
        if buf[0] == 0x50 && buf[1] == 0x05 && n >= 10 {
            _ = withUnsafePointer(to: &srcAddr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                    sendto(fd, &buf, n, 0, sa, srcLen)
                }
            }
            continue
        }

        // Fast-path Mac -> iPhone Impact Haptic relay ([0x50, 0x06, intensity, sharpness, durMs])
        if buf[0] == 0x50 && buf[1] == 0x06 && n >= 5 {
            if hasPhoneAddr {
                _ = withUnsafePointer(to: &lastPhoneAddr) { ptr in
                    ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                        sendto(fd, &buf, 5, 0, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
                    }
                }
            }
            continue
        }

        hid.postBinaryBatch(Data(buf[0..<n]))
    }
}

// Stdin text fallback (for server.py WS & AirPods bridge)
while let line = readLine() {
    let parts = line.split(separator: " ")
    guard let cmd = parts.first else { continue }
    switch cmd {
    case "K":
        if parts.count >= 3 {
            hid.postKeyName(String(parts[1]), down: parts[2] == "1")
        }
    case "B":
        if parts.count >= 3 {
            let idx: UInt8 = parts[1] == "l" ? 0 : (parts[1] == "r" ? 1 : 2)
            hid.postButton(idx, down: parts[2] == "1")
        }
    case "M":
        if parts.count >= 3, let dx = Double(parts[1]), let dy = Double(parts[2]) {
            hid.postMove(dx: dx, dy: dy)
        }
    case "R":
        hid.postReleaseAll()
    default:
        break
    }
}
hid.postReleaseAll()
