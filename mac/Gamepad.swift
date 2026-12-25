import Foundation
import GameController

// Forwards connected macOS GameController devices (PS5 DualSense, Xbox,
// Switch Pro, MFi) over DankRelay's control channel as compact 'J...' lines.
final class GamepadBridge {
    var onLine: ((String) -> Void)?
    var onStatus: ((String?) -> Void)?
    private var active: GCController?
    private struct State {
        let bits, lx, ly, rx, ry, lt, rt: Int
    }

    private var lastBits = 0
    private var lastLx = 0, lastLy = 0, lastRx = 0, lastRy = 0
    private var lastLt = 0, lastRt = 0
    private var hasSent = false
    private var pending: State?
    private static let analogInterval = 0.004
    private var flushScheduled = false
    private var lastSent = 0.0
    private var observers = [NSObjectProtocol]()

    func start() {
        let nc = NotificationCenter.default
        observers.append(nc.addObserver(forName: .GCControllerDidConnect, object: nil, queue: .main) { [weak self] n in
            if let c = n.object as? GCController { self?.attach(c) }
        })
        observers.append(nc.addObserver(forName: .GCControllerDidDisconnect, object: nil, queue: .main) { [weak self] n in
            guard let self, let c = n.object as? GCController, c === self.active else { return }
            self.active = nil
            self.reset()
            self.onStatus?(nil)
            if let next = GCController.controllers().first(where: { $0.extendedGamepad != nil }) {
                self.attach(next)
            }
        })
        if let first = GCController.controllers().first(where: { $0.extendedGamepad != nil }) {
            attach(first)
        }
    }

    func stop() {
        for obs in observers { NotificationCenter.default.removeObserver(obs) }
        observers.removeAll()
        active?.extendedGamepad?.valueChangedHandler = nil
        active = nil
        reset()
    }

    func reset() {
        pending = nil
        guard hasSent else { return }
        let neutral = State(bits: 0, lx: 0, ly: 0, rx: 0, ry: 0, lt: 0, rt: 0)
        if !matchesLast(neutral) {
            send(neutral)
        }
    }

    private func matchesLast(_ state: State) -> Bool {
        hasSent && state.bits == lastBits && state.lx == lastLx && state.ly == lastLy &&
            state.rx == lastRx && state.ry == lastRy && state.lt == lastLt && state.rt == lastRt
    }

    private func send(_ state: State) {
        pending = nil
        hasSent = true
        lastBits = state.bits
        lastLx = state.lx
        lastLy = state.ly
        lastRx = state.rx
        lastRy = state.ry
        lastLt = state.lt
        lastRt = state.rt
        onLine?(String(format: "J%x %d %d %d %d %d %d", lastBits, lastLx, lastLy,
                       lastRx, lastRy, lastLt, lastRt))
    }

    private func attach(_ controller: GCController) {
        guard let pad = controller.extendedGamepad else { return }
        active?.extendedGamepad?.valueChangedHandler = nil
        active = controller
        onStatus?(controller.vendorName ?? "Controller")
        pad.valueChangedHandler = { [weak self] gp, _ in
            self?.emit(gp)
        }
        emit(pad)
    }

    private func emit(_ gp: GCExtendedGamepad) {
        var bits = 0
        if gp.buttonA.isPressed { bits |= 1 << 0 }
        if gp.buttonB.isPressed { bits |= 1 << 1 }
        if gp.buttonX.isPressed { bits |= 1 << 2 }
        if gp.buttonY.isPressed { bits |= 1 << 3 }
        if gp.leftShoulder.isPressed { bits |= 1 << 4 }
        if gp.rightShoulder.isPressed { bits |= 1 << 5 }
        if gp.buttonOptions?.isPressed == true { bits |= 1 << 6 }
        if gp.buttonMenu.isPressed { bits |= 1 << 7 }
        if gp.buttonHome?.isPressed == true { bits |= 1 << 8 }
        if gp.leftThumbstickButton?.isPressed == true { bits |= 1 << 9 }
        if gp.rightThumbstickButton?.isPressed == true { bits |= 1 << 10 }
        if gp.dpad.up.isPressed { bits |= 1 << 11 }
        if gp.dpad.down.isPressed { bits |= 1 << 12 }
        if gp.dpad.left.isPressed { bits |= 1 << 13 }
        if gp.dpad.right.isPressed { bits |= 1 << 14 }

        func axis(_ v: Float) -> Int {
            let clamped = max(-1.0, min(1.0, v))
            return Int((clamped * 32767.0).rounded())
        }
        func trig(_ v: Float) -> Int {
            Int((max(0.0, min(1.0, v)) * 255.0).rounded())
        }
        // Negate Y axes: macOS GameController is +Y up; Linux evdev is -Y up.
        let lx = axis(gp.leftThumbstick.xAxis.value)
        let ly = axis(-gp.leftThumbstick.yAxis.value)
        let rx = axis(gp.rightThumbstick.xAxis.value)
        let ry = axis(-gp.rightThumbstick.yAxis.value)
        let lt = trig(gp.leftTrigger.value)
        let rt = trig(gp.rightTrigger.value)

        let state = State(bits: bits, lx: lx, ly: ly, rx: rx, ry: ry, lt: lt, rt: rt)
        guard !matchesLast(state) else {
            pending = nil
            return
        }
        let now = ProcessInfo.processInfo.systemUptime
        let buttonsChanged = bits != lastBits
        if hasSent && !buttonsChanged && now - lastSent < Self.analogInterval {
            pending = state
            scheduleFlush(now)
            return
        }
        lastSent = now
        send(state)
    }

    private func scheduleFlush(_ now: Double) {
        guard !flushScheduled else { return }
        flushScheduled = true
        let wait = max(0.001, Self.analogInterval - (now - lastSent))
        DispatchQueue.main.asyncAfter(deadline: .now() + wait) { [weak self] in
            guard let self else { return }
            self.flushScheduled = false
            guard let state = self.pending else { return }
            let now = ProcessInfo.processInfo.systemUptime
            // An immediate button update may have moved the deadline.
            if now - self.lastSent < Self.analogInterval {
                self.scheduleFlush(now)
                return
            }
            self.lastSent = now
            self.send(state)
        }
    }
}
