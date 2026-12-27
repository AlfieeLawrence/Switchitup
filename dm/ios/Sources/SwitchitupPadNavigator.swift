// SwitchitupPadNavigator.swift: Full controller navigation for Switchitup UI (TV & iPad).
// Maps ALL controllers (Nintendo Joy-Con/Pro, Xbox, PlayStation) to Nintendo's physical layout:
//   A = Right (Confirm), B = Bottom (Back), X = Top, Y = Left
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

    private func emit(_ cmd: SwitchPadCommand) {
        DispatchQueue.main.async { [weak self] in
            guard let self, self.active else { return }
            self.commands.send(cmd)
        }
    }

    private func emitDirection(_ dx: Float, _ dy: Float) {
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

    private func attach(_ c: GCController) {
        guard active else { return }
        let cat = c.productCategory
        let isNintendoLabelled = (cat == "Switch Pro Controller") || cat.contains("Joy-Con")
        let isCombinedJC = cat.contains("Joy-Con (L/R)") || (cat.contains("Joy-Con") && c.extendedGamepad != nil)
        let isSplit = sw_joycon_split_mode_get() != 0

        if let g = c.extendedGamepad {
            // Disable system gestures on Home & Share so iPadOS delivers them to Switchitup when permitted
            if let homeBtn = c.physicalInputProfile.buttons[GCInputButtonHome] {
                homeBtn.preferredSystemGestureState = .disabled
                homeBtn.pressedChangedHandler = { [weak self] _, _, down in if down { self?.emit(.home) } }
            }
            if let shareBtn = c.physicalInputProfile.buttons[GCInputButtonShare] {
                shareBtn.preferredSystemGestureState = .disabled
                shareBtn.pressedChangedHandler = { [weak self] _, _, down in if down { self?.emit(.screenshot) } }
            }

            if isCombinedJC && isSplit {
                // Split combined Joy-Con in menus: Player 1 (Left Joy-Con held sideways 90° CW)
                // Stick rotated 90° CW: sideways_x = +vertical_y, sideways_y = -vertical_x
                g.leftThumbstick.valueChangedHandler = { [weak self] _, x, y in self?.emitDirection(y, -x) }
                // Sideways Left Joy-Con face diamond (D-pad rotated 90° CW): Up->A(Right), Right->B(Bottom), Left->X(Top), Down->Y(Left)
                g.dpad.up.pressedChangedHandler    = { [weak self] _, _, down in if down { self?.emit(.confirm) } }
                g.dpad.right.pressedChangedHandler = { [weak self] _, _, down in if down { self?.emit(.back) } }
                g.dpad.left.pressedChangedHandler  = { [weak self] _, _, down in if down { self?.emit(.secondaryX) } }
                g.dpad.down.pressedChangedHandler  = { [weak self] _, _, down in if down { self?.emit(.secondaryY) } }
                // Also allow Right Joy-Con (P2) sideways 90° CCW to navigate menus
                g.rightThumbstick.valueChangedHandler = { [weak self] _, x, y in self?.emitDirection(-y, x) }
                g.buttonB.pressedChangedHandler = { [weak self] _, _, down in if down { self?.emit(.confirm) } }
                g.buttonY.pressedChangedHandler = { [weak self] _, _, down in if down { self?.emit(.back) } }
                g.buttonA.pressedChangedHandler = { [weak self] _, _, down in if down { self?.emit(.secondaryX) } }
                g.buttonX.pressedChangedHandler = { [weak self] _, _, down in if down { self?.emit(.secondaryY) } }
            } else {
                // Unified Nintendo physical layout (A=Right, B=Bottom, X=Top, Y=Left) for ALL controllers!
                // On Nintendo controllers GameController maps by label (buttonA=Right, buttonB=Bottom, buttonX=Top, buttonY=Left).
                // On Xbox/PlayStation controllers GameController maps buttonB=Right, buttonA=Bottom, buttonY=Top, buttonX=Left.
                let confirmBtn = isNintendoLabelled ? g.buttonA : g.buttonB
                let backBtn    = isNintendoLabelled ? g.buttonB : g.buttonA
                let xBtn       = isNintendoLabelled ? g.buttonX : g.buttonY
                let yBtn       = isNintendoLabelled ? g.buttonY : g.buttonX

                confirmBtn.pressedChangedHandler = { [weak self] _, _, down in if down { self?.emit(.confirm) } }
                backBtn.pressedChangedHandler    = { [weak self] _, _, down in if down { self?.emit(.back) } }
                xBtn.pressedChangedHandler       = { [weak self] _, _, down in if down { self?.emit(.secondaryX) } }
                yBtn.pressedChangedHandler       = { [weak self] _, _, down in if down { self?.emit(.secondaryY) } }
                g.dpad.valueChangedHandler = { [weak self] _, x, y in self?.emitDirection(x, y) }
                g.leftThumbstick.valueChangedHandler = { [weak self] _, x, y in self?.emitDirection(x, y) }
            }

            g.leftShoulder.pressedChangedHandler = { [weak self] _, _, down in if down { self?.emit(.prevTab) } }
            g.rightShoulder.pressedChangedHandler = { [weak self] _, _, down in if down { self?.emit(.nextTab) } }
            g.buttonMenu.pressedChangedHandler = { [weak self] _, _, down in if down { self?.emit(.options) } }
        } else {
            // Standalone single Joy-Con (L or R) held sideways via GCControllerLiveInput
            let input = c.input
            input.elementValueDidChangeHandler = { [weak self] state, el in
                guard let self else { return }
                if let dpad = (state.dpads[GCInputLeftThumbstick] ?? state.dpads[GCInputDirectionPad]) {
                    self.emitDirection(dpad.xAxis.value, dpad.yAxis.value)
                }
                if el === state.buttons[GCInputButtonX], state.buttons[GCInputButtonX]?.pressedInput.isPressed == true { self.emit(.confirm) }
                if el === state.buttons[GCInputButtonA], state.buttons[GCInputButtonA]?.pressedInput.isPressed == true { self.emit(.back) }
                if el === state.buttons[GCInputButtonY], state.buttons[GCInputButtonY]?.pressedInput.isPressed == true { self.emit(.secondaryX) }
                if el === state.buttons[GCInputButtonB], state.buttons[GCInputButtonB]?.pressedInput.isPressed == true { self.emit(.secondaryY) }
                if el === state.buttons[GCInputLeftShoulder], state.buttons[GCInputLeftShoulder]?.pressedInput.isPressed == true { self.emit(.prevTab) }
                if el === state.buttons[GCInputRightShoulder], state.buttons[GCInputRightShoulder]?.pressedInput.isPressed == true { self.emit(.nextTab) }
                if el === state.buttons[GCInputButtonMenu], state.buttons[GCInputButtonMenu]?.pressedInput.isPressed == true { self.emit(.options) }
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
