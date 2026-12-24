import Foundation
import GameController

// Forwards connected macOS GameController devices (PS5 DualSense, Xbox,
// Switch Pro, MFi) over DankRelay's control channel as compact 'J...' lines.
final class GamepadBridge {
    var onLine: ((String) -> Void)?
    var onStatus: ((String?) -> Void)?
    private var active: GCController?
    private var lastLine = ""
    private var pendingLine: String?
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
        pendingLine = nil
        reset()
    }

    func reset() {
        let neutral = "J0 0 0 0 0 0 0"
        if lastLine != neutral && !lastLine.isEmpty {
            lastLine = neutral
            onLine?(neutral)
        }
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

        let line = String(format: "J%x %d %d %d %d %d %d", bits, lx, ly, rx, ry, lt, rt)
        guard line != lastLine else { pendingLine = nil; return }
        let now = ProcessInfo.processInfo.systemUptime
        // Allow immediate button changes; coalesce pure analog updates to ~250 Hz
        // without dropping the final state (e.g. return-to-neutral).
        let buttonsChanged = line.split(separator: " ").first != lastLine.split(separator: " ").first
        if !buttonsChanged && now - lastSent < 0.004 {
            pendingLine = line
            if !flushScheduled {
                flushScheduled = true
                let wait = max(0.001, 0.004 - (now - lastSent))
                DispatchQueue.main.asyncAfter(deadline: .now() + wait) { [weak self] in
                    guard let self else { return }
                    self.flushScheduled = false
                    if let pending = self.pendingLine, pending != self.lastLine {
                        self.pendingLine = nil
                        self.lastSent = ProcessInfo.processInfo.systemUptime
                        self.lastLine = pending
                        self.onLine?(pending)
                    }
                }
            }
            return
        }
        pendingLine = nil
        lastSent = now
        lastLine = line
        onLine?(line)
    }
}
