// SwitchitupPadNavigator.swift: Full controller navigation for Switchitup UI (TV & iPad).
// Active ONLY while Switchitup menus are presented; completely detaches all handlers when
// gameplay starts or resumes so ZERO CPU/polling overhead occurs during play.
import Foundation
import GameController
import Combine

enum SwitchPadCommand {
    case up, down, left, right
    case confirm      // A / Cross
    case back         // B / Circle
    case secondaryX   // X / Square (Settings / Split Joy-Con)
    case secondaryY   // Y / Triangle (Controllers / Reset)
    case prevTab      // L1 / LB
    case nextTab      // R1 / RB
    case options      // + / Start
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
        guard now - lastDirTime >= 0.18 else { return }
        if abs(dx) > 0.6 && abs(dx) >= abs(dy) {
            lastDirTime = now
            emit(dx > 0 ? .right : .left)
        } else if abs(dy) > 0.6 {
            lastDirTime = now
            emit(dy > 0 ? .up : .down)
        }
    }

    private func attach(_ c: GCController) {
        guard active else { return }
        if let g = c.extendedGamepad {
            let isNintendo = c.productCategory.lowercased().contains("nintendo") || (c.vendorName ?? "").lowercased().contains("nintendo")
            let confirmBtn = isNintendo ? g.buttonB : g.buttonA
            let backBtn = isNintendo ? g.buttonA : g.buttonB
            let xBtn = isNintendo ? g.buttonY : g.buttonX
            let yBtn = isNintendo ? g.buttonX : g.buttonY

            confirmBtn.pressedChangedHandler = { [weak self] _, _, down in if down { self?.emit(.confirm) } }
            backBtn.pressedChangedHandler = { [weak self] _, _, down in if down { self?.emit(.back) } }
            xBtn.pressedChangedHandler = { [weak self] _, _, down in if down { self?.emit(.secondaryX) } }
            yBtn.pressedChangedHandler = { [weak self] _, _, down in if down { self?.emit(.secondaryY) } }
            g.leftShoulder.pressedChangedHandler = { [weak self] _, _, down in if down { self?.emit(.prevTab) } }
            g.rightShoulder.pressedChangedHandler = { [weak self] _, _, down in if down { self?.emit(.nextTab) } }
            g.buttonMenu.pressedChangedHandler = { [weak self] _, _, down in if down { self?.emit(.options) } }
            g.dpad.valueChangedHandler = { [weak self] _, x, y in self?.emitDirection(x, y) }
            g.leftThumbstick.valueChangedHandler = { [weak self] _, x, y in self?.emitDirection(x, y) }
        }
    }

    private func detach(_ c: GCController) {
        guard let g = c.extendedGamepad else { return }
        g.buttonA.pressedChangedHandler = nil
        g.buttonB.pressedChangedHandler = nil
        g.buttonX.pressedChangedHandler = nil
        g.buttonY.pressedChangedHandler = nil
        g.leftShoulder.pressedChangedHandler = nil
        g.rightShoulder.pressedChangedHandler = nil
        g.buttonMenu.pressedChangedHandler = nil
        g.dpad.valueChangedHandler = nil
        g.leftThumbstick.valueChangedHandler = nil
    }
}
