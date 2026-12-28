// SwitchitupPadNavigator.swift: Full controller navigation for Switchitup UI (TV & iPad).
// Maps ALL controllers (Nintendo Joy-Con/Pro, Xbox, PlayStation) to Nintendo's physical layout:
//   A = Right (Confirm), B = Bottom (Back), X = Top, Y = Left
// Respects per-controller stick inversion & button remapping profiles (including split Joy-Con L & R separately).
// Active ONLY while Switchitup menus are presented; completely detaches all handlers when
// gameplay starts or resumes so ZERO CPU/polling overhead occurs during play.
import Foundation
import GameController
import Combine

enum SwitchPadCommand {
    case up, down, left, right
    case confirm      // Physical Right (Nintendo A)
    case back         // Physical Bottom (Nintendo B)
    case secondaryX   // Physical Top (Nintendo X)
    case secondaryY   // Physical Left (Nintendo Y)
    case prevTab      // L1 / LB
    case nextTab      // R1 / RB
    case options      // + / Menu
    case home         // Home / Guide button
    case screenshot   // Capture / Share button
}

final class SwitchitupPadNavigator: ObservableObject {
    let commands = PassthroughSubject<SwitchPadCommand, Never>()
    private var active = false
    private var observers: [NSObjectProtocol] = []
    private var lastDirTime: TimeInterval = 0

    func start() {
        guard !active else { return }
        active = true
        for c in GCController.controllers() { attach(c) }
        let nc = NotificationCenter.default
        observers.append(nc.addObserver(forName: .GCControllerDidConnect, object: nil, queue: .main) { [weak self] n in
            if let c = n.object as? GCController { self?.attach(c) }
        })
    }

    func stop() {
        guard active else { return }
        active = false
        for o in observers { NotificationCenter.default.removeObserver(o) }
        observers.removeAll()
        for c in GCController.controllers() { detach(c) }
    }

    /// Re-attaches all connected controllers (e.g. immediately after toggling Joy-Con split mode).
    func reattachAll() {
        guard active else { return }
        for c in GCController.controllers() {
            detach(c)
            attach(c)
        }
    }

    private func emit(_ cmd: SwitchPadCommand) {
        DispatchQueue.main.async { [weak self] in
            guard let self, self.active else { return }
            self.commands.send(cmd)
        }
    }

    private func emitMappedButton(_ logical: String, style: SwitchPadStyle) {
        let prof = SwitchControllerProfile.load(for: style)
        let mapped: String
        switch logical {
        case "A":  mapped = prof.mapA
        case "B":  mapped = prof.mapB
        case "X":  mapped = prof.mapX
        case "Y":  mapped = prof.mapY
        case "L":  mapped = prof.mapL
        case "R":  mapped = prof.mapR
        case "ZL": mapped = prof.mapZL
        case "ZR": mapped = prof.mapZR
        default:   mapped = logical
        }
        switch mapped {
        case "A":  emit(.confirm)
        case "B":  emit(.back)
        case "X":  emit(.secondaryX)
        case "Y":  emit(.secondaryY)
        case "L", "ZL": emit(.prevTab)
        case "R", "ZR": emit(.nextTab)
        case "+", "-":  emit(.options)
        default:   emit(.confirm)
        }
    }

    private func emitDirection(_ rawDx: Float, _ rawDy: Float, style: SwitchPadStyle? = nil) {
        var dx = rawDx
        var dy = rawDy
        if let style {
            let prof = SwitchControllerProfile.load(for: style)
            if prof.invertLX { dx = -dx }
            if prof.invertLY { dy = -dy }
        }
        let now = ProcessInfo.processInfo.systemUptime
        guard now - lastDirTime >= 0.16 else { return }
        if abs(dx) > 0.55 && abs(dx) >= abs(dy) {
            lastDirTime = now
            emit(dx > 0 ? .right : .left)
        } else if abs(dy) > 0.55 {
            lastDirTime = now
            emit(dy > 0 ? .up : .down)
        }
    }

    private func classify(_ c: GCController) -> SwitchPadStyle {
        let cat = c.productCategory.lowercased()
        let ven = (c.vendorName ?? "").lowercased()
        if cat.contains("joy-con (l/r)") || (cat.contains("joy-con") && c.extendedGamepad != nil) { return .joyConPair }
        if cat.contains("joy-con (l)") { return .joyConL }
        if cat.contains("joy-con (r)") { return .joyConR }
        if cat.contains("xbox") || ven.contains("xbox") || ven.contains("microsoft") { return .xbox }
        if cat.contains("dualsense") || cat.contains("dualshock") || ven.contains("sony") || ven.contains("playstation") { return .playstation }
        if cat.contains("pro controller") || ven.contains("nintendo") { return .pro }
        return .generic
    }

    private func attach(_ c: GCController) {
        guard active else { return }
        let cat = c.productCategory
        let style = classify(c)
        let isNintendoLabelled = (cat == "Switch Pro Controller") || cat.contains("Joy-Con")
        let isCombinedJC = cat.contains("Joy-Con (L/R)") || (cat.contains("Joy-Con") && c.extendedGamepad != nil)
        let isSplit = sw_joycon_split_mode_get() != 0

        if let g = c.extendedGamepad {
            if let homeBtn = c.physicalInputProfile.buttons[GCInputButtonHome] {
                homeBtn.preferredSystemGestureState = .disabled
                homeBtn.pressedChangedHandler = { [weak self] _, _, down in if down { self?.emit(.home) } }
            }
            if let shareBtn = c.physicalInputProfile.buttons[GCInputButtonShare] {
                shareBtn.preferredSystemGestureState = .disabled
                shareBtn.pressedChangedHandler = { [weak self] _, _, down in if down { self?.emit(.screenshot) } }
            }

            if isCombinedJC && isSplit {
                // Split combined Joy-Con in menus:
                // Player 1: Left Joy-Con (-) held horizontally (verified working); its D-pad navigates menus
                // like a normal direction pad (in game it is the face buttons, per jc1_sideways_buttons)
                g.leftThumbstick.valueChangedHandler = { [weak self] _, x, y in self?.emitDirection(-y, x, style: .joyConL) }
                g.dpad.valueChangedHandler = { [weak self] _, x, y in self?.emitDirection(-y, x, style: .joyConL) }
                // Player 2: Right Joy-Con (+) held horizontally (90° CW: SL/SR on top, stick on left, ABXY on right)
                g.rightThumbstick.valueChangedHandler = { [weak self] _, x, y in self?.emitDirection(y, -x, style: .joyConR) }
                g.buttonX.pressedChangedHandler = { [weak self] _, _, down in if down { self?.emitMappedButton("A", style: .joyConR) } }
                g.buttonA.pressedChangedHandler = { [weak self] _, _, down in if down { self?.emitMappedButton("B", style: .joyConR) } }
                g.buttonY.pressedChangedHandler = { [weak self] _, _, down in if down { self?.emitMappedButton("X", style: .joyConR) } }
                g.buttonB.pressedChangedHandler = { [weak self] _, _, down in if down { self?.emitMappedButton("Y", style: .joyConR) } }
            } else {
                // Unified Nintendo physical layout (A=Right, B=Bottom, X=Top, Y=Left) for ALL controllers
                let confirmBtn = isNintendoLabelled ? g.buttonA : g.buttonB
                let backBtn    = isNintendoLabelled ? g.buttonB : g.buttonA
                let xBtn       = isNintendoLabelled ? g.buttonX : g.buttonY
                let yBtn       = isNintendoLabelled ? g.buttonY : g.buttonX

                confirmBtn.pressedChangedHandler = { [weak self] _, _, down in if down { self?.emitMappedButton("A", style: style) } }
                backBtn.pressedChangedHandler    = { [weak self] _, _, down in if down { self?.emitMappedButton("B", style: style) } }
                xBtn.pressedChangedHandler       = { [weak self] _, _, down in if down { self?.emitMappedButton("X", style: style) } }
                yBtn.pressedChangedHandler       = { [weak self] _, _, down in if down { self?.emitMappedButton("Y", style: style) } }
                g.dpad.valueChangedHandler = { [weak self] _, x, y in self?.emitDirection(x, y) }
                g.leftThumbstick.valueChangedHandler = { [weak self] _, x, y in self?.emitDirection(x, y, style: style) }
            }

            g.leftShoulder.pressedChangedHandler = { [weak self] _, _, down in if down { self?.emitMappedButton("L", style: isCombinedJC && isSplit ? .joyConL : style) } }
            g.rightShoulder.pressedChangedHandler = { [weak self] _, _, down in if down { self?.emitMappedButton("R", style: isCombinedJC && isSplit ? .joyConR : style) } }
            g.buttonMenu.pressedChangedHandler = { [weak self] _, _, down in if down { self?.emit(.options) } }
        } else {
            // Standalone single Joy-Con (L or R) held sideways via GCControllerLiveInput
            let input = c.input
            input.elementValueDidChangeHandler = { [weak self] state, el in
                guard let self else { return }
                if let dpad = (state.dpads[GCInputLeftThumbstick] ?? state.dpads[GCInputDirectionPad]) {
                    self.emitDirection(dpad.xAxis.value, dpad.yAxis.value, style: style)
                }
                // iOS reports a Joy-Con's buttons by label, so map them straight through — the same
                // identity the game sees (DmGamepad.m pad_live_buttons), not a sideways rotation.
                if el === state.buttons[GCInputButtonA], state.buttons[GCInputButtonA]?.pressedInput.isPressed == true { self.emitMappedButton("A", style: style) }
                if el === state.buttons[GCInputButtonB], state.buttons[GCInputButtonB]?.pressedInput.isPressed == true { self.emitMappedButton("B", style: style) }
                if el === state.buttons[GCInputButtonX], state.buttons[GCInputButtonX]?.pressedInput.isPressed == true { self.emitMappedButton("X", style: style) }
                if el === state.buttons[GCInputButtonY], state.buttons[GCInputButtonY]?.pressedInput.isPressed == true { self.emitMappedButton("Y", style: style) }
                if el === state.buttons[GCInputLeftShoulder], state.buttons[GCInputLeftShoulder]?.pressedInput.isPressed == true { self.emitMappedButton("L", style: style) }
                if el === state.buttons[GCInputRightShoulder], state.buttons[GCInputRightShoulder]?.pressedInput.isPressed == true { self.emitMappedButton("R", style: style) }
                if el === state.buttons[GCInputButtonMenu] || el === state.buttons[GCInputButtonOptions],
                   (state.buttons[GCInputButtonMenu]?.pressedInput.isPressed == true) || (state.buttons[GCInputButtonOptions]?.pressedInput.isPressed == true) { self.emit(.options) }
            }
        }
    }

    private func detach(_ c: GCController) {
        if let g = c.extendedGamepad {
            g.buttonA.pressedChangedHandler = nil
            g.buttonB.pressedChangedHandler = nil
            g.buttonX.pressedChangedHandler = nil
            g.buttonY.pressedChangedHandler = nil
            g.leftShoulder.pressedChangedHandler = nil
            g.rightShoulder.pressedChangedHandler = nil
            g.buttonMenu.pressedChangedHandler = nil
            g.dpad.valueChangedHandler = nil
            g.dpad.up.pressedChangedHandler = nil
            g.dpad.down.pressedChangedHandler = nil
            g.dpad.left.pressedChangedHandler = nil
            g.dpad.right.pressedChangedHandler = nil
            g.leftThumbstick.valueChangedHandler = nil
            g.rightThumbstick.valueChangedHandler = nil
            c.physicalInputProfile.buttons[GCInputButtonHome]?.pressedChangedHandler = nil
            c.physicalInputProfile.buttons[GCInputButtonShare]?.pressedChangedHandler = nil
        } else {
            c.input.elementValueDidChangeHandler = nil
        }
    }
}
