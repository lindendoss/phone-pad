import Foundation

// Flagship bare-metal DSP primitives for PhonePad:
// 1) OneEuroFilter (Casiez et al., CHI 2012) — zero-lag fast flicks + rock-steady slow sniper aim
// 2) AdaptiveGyroBias — continuous thermal drift cancellation whenever the phone is stationary
// 3) SigmaDeltaAxis — 120Hz first-order error-diffusion analog-to-digital modulator (audiophile DAC math)

struct OneEuroFilter {
    var minCutoff: Double
    var beta: Double
    var dCutoff: Double

    private var hasPrev = false
    private var xPrev: Double = 0
    private var dxPrev: Double = 0

    init(minCutoff: Double = 2.2, beta: Double = 0.12, dCutoff: Double = 1.0) {
        self.minCutoff = minCutoff
        self.beta = beta
        self.dCutoff = dCutoff
    }

    mutating func reset() {
        hasPrev = false
        xPrev = 0
        dxPrev = 0
    }

    @inline(__always)
    private func alpha(cutoff: Double, dt: Double) -> Double {
        let tau = 1.0 / (2.0 * .pi * max(cutoff, 0.01))
        return 1.0 / (1.0 + tau / max(dt, 0.001))
    }

    mutating func filter(_ x: Double, dt: Double) -> Double {
        if !hasPrev {
            hasPrev = true
            xPrev = x
            dxPrev = 0
            return x
        }
        let dx = (x - xPrev) / max(dt, 0.001)
        let aD = alpha(cutoff: dCutoff, dt: dt)
        let dxHat = aD * dx + (1.0 - aD) * dxPrev
        let cutoff = minCutoff + beta * abs(dxHat)
        let aX = alpha(cutoff: cutoff, dt: dt)
        let xHat = aX * x + (1.0 - aX) * xPrev
        xPrev = xHat
        dxPrev = dxHat
        return xHat
    }
}

struct AdaptiveGyroBias {
    private(set) var biasX: Double = 0
    private(set) var biasY: Double = 0
    private(set) var biasZ: Double = 0
    private var quietDuration: Double = 0

    mutating func update(rx: Double, ry: Double, rz: Double, dt: Double) -> (Double, Double, Double) {
        let cx = rx - biasX
        let cy = ry - biasY
        let cz = rz - biasZ
        let mag = sqrt(cx * cx + cy * cy + cz * cz)
        if mag < 0.032 {
            quietDuration += dt
            if quietDuration > 0.35 {
                let k = min(0.05, dt * 0.65)
                biasX += (rx - biasX) * k
                biasY += (ry - biasY) * k
                biasZ += (rz - biasZ) * k
            }
        } else {
            quietDuration = 0
        }
        return (rx - biasX, ry - biasY, rz - biasZ)
    }

    mutating func reset() {
        biasX = 0; biasY = 0; biasZ = 0; quietDuration = 0
    }
}

/// First-order Sigma-Delta modulator at 120 Hz: converts continuous duty in [0, 1]
/// into minimum-ripple binary key pulses with instant 0 ms edge response!
struct SigmaDeltaAxis {
    private var err: Double = 0
    private var wasActive = false

    mutating func reset() {
        err = 0
        wasActive = false
    }

    @inline(__always)
    mutating func step(duty: Double) -> Bool {
        if duty <= 0.001 {
            err = 0
            wasActive = false
            return false
        }
        if duty >= 0.999 {
            err = 0
            wasActive = true
            return true
        }
        // Instant 0ms edge fire the very first tick you leave deadzone!
        if !wasActive {
            wasActive = true
            err = duty - 1.0
            return true
        }
        err += duty
        if err >= 0.5 {
            err -= 1.0
            return true
        }
        return false
    }
}
