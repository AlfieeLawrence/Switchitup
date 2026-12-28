// GameMenu.swift: in-game Switchitup sidebar, styled like the Xbox guide.
// A left panel over the game, controller-navigable and scrollable, holding the same actions as the old Quick Menu
// plus optional performance metrics. Built only while open and released when closed.
import UIKit

var gameMenuModel: LauncherModel?

enum GameMenuText: Int, CaseIterable {
    case moreSettings, controllerLayout, tap, fixedSetting, screenshot, touchControls, quitGame

    var english: String {
        switch self {
        case .moreSettings: return "Switchitup Quick Menu"
        case .controllerLayout: return "Controller layout"
        case .tap: return "Tap mode"
        case .fixedSetting: return "Fixed in env.txt"
        case .screenshot: return "Take Screenshot"
        case .touchControls: return "Touch controls"
        case .quitGame: return "Return to Home Menu"
        }
    }

    static func line(_ label: GameMenuText, in payload: String?) -> String {
        let lines = (payload ?? "").replacingOccurrences(of: "\\n", with: "\n").components(separatedBy: "\n")
        guard label.rawValue < lines.count else { return label.english }
        let text = lines[label.rawValue].trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? label.english : text
    }

    var text: String { Self.line(self, in: getenv("DM_GAME_MENU_TEXT").flatMap { String(validatingCString: $0) }) }
}

@_cdecl("dm_game_menu")
public func dmGameMenu() -> UnsafeMutableRawPointer {
    let menu = UIMenu(title: GameMenuText.moreSettings.text, children: [])
    return Unmanaged.passRetained(menu).toOpaque()
}

@_cdecl("dm_show_game_sidebar")
public func dmShowGameSidebar() {
    DispatchQueue.main.async { GameSidebarController.shared.open() }
}

@_cdecl("dm_toggle_game_sidebar")
public func dmToggleGameSidebar() {
    DispatchQueue.main.async { GameSidebarController.shared.toggle() }
}

@_cdecl("dm_game_sidebar_is_open")
public func dmGameSidebarIsOpen() -> Int32 {
    GameSidebarController.shared.isOpen ? 1 : 0
}

private enum SidebarBits {
    static let a: UInt64 = 1 << 0
    static let b: UInt64 = 1 << 1
    static let x: UInt64 = 1 << 2
    static let y: UInt64 = 1 << 3
    static let left: UInt64 = 1 << 12
    static let up: UInt64 = 1 << 13
    static let right: UInt64 = 1 << 14
    static let down: UInt64 = 1 << 15
}

private struct SidebarRow {
    enum Kind { case action, toggle, choice, header }
    var title: String
    var symbol: String
    var kind: Kind
    var on: Bool = false
    var detail: String = ""
    var destructive: Bool = false
    var activate: () -> Void = {}
    var adjust: ((Int) -> Void)?
}

final class GameSidebarController: NSObject {
    static let shared = GameSidebarController()
    private(set) var isOpen = false
    private var panel: GameSidebarView?
    private var blocked = false

    func toggle() {
        if isOpen { close() } else { open() }
    }

    func open() {
        guard !isOpen else { return }
        if sw_overlay_input_depth() > 0 { return }   // preparing shaders, amiibo wheel or another overlay already has the controller
        guard let window = Self.keyWindow() else { return }
        isOpen = true
        if !blocked { sw_overlay_input_push(); blocked = true }
        let view = GameSidebarView(frame: window.bounds)
        view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.onClose = { [weak self] in self?.close() }
        window.addSubview(view)
        panel = view
        view.present()
    }

    func close() {
        guard isOpen else { return }
        isOpen = false
        if blocked { sw_overlay_input_pop(); blocked = false }
        let view = panel
        panel = nil
        view?.stopPolling()
        UIView.animate(withDuration: 0.16, animations: {
            view?.alpha = 0
            view?.slideOut()
        }, completion: { _ in
            view?.removeFromSuperview()
        })
    }

    func closeThen(_ work: @escaping () -> Void) {
        close()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.18, execute: work)
    }

    private static func keyWindow() -> UIWindow? {
        for scene in UIApplication.shared.connectedScenes {
            guard let ws = scene as? UIWindowScene else { continue }
            if let key = ws.windows.first(where: { $0.isKeyWindow }) { return key }
        }
        return nil
    }
}

private final class GameSidebarView: UIView {
    var onClose: (() -> Void)?
    private let dim = UIView()
    private let panel = UIView()
    private let title = UILabel()
    private let scroll = UIScrollView()
    private let stack = UIStackView()
    private let hint = UILabel()
    private var rows: [SidebarRow] = []
    private var buttons: [UIButton] = []
    private var focus = 0
    private var page: Page = .root
    private var timer: Timer?
    private var prev: UInt64 = 0
    private var repeatAt: TimeInterval = 0
    private enum Page { case root, touch, mode, otherShaders }

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        dim.backgroundColor = UIColor.black.withAlphaComponent(0.38)
        dim.frame = bounds
        dim.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        addSubview(dim)
        let tap = UITapGestureRecognizer(target: self, action: #selector(dimTapped))
        dim.addGestureRecognizer(tap)

        panel.backgroundColor = UIColor(red: 0.07, green: 0.08, blue: 0.09, alpha: 0.96)
        panel.layer.cornerRadius = 0
        panel.layer.shadowColor = UIColor.black.cgColor
        panel.layer.shadowOpacity = 0.45
        panel.layer.shadowRadius = 18
        panel.layer.shadowOffset = CGSize(width: 6, height: 0)
        addSubview(panel)

        title.text = "Switchitup"
        title.textColor = .white
        title.font = .systemFont(ofSize: 22, weight: .bold)
        panel.addSubview(title)

        scroll.showsVerticalScrollIndicator = true
        scroll.alwaysBounceVertical = true
        panel.addSubview(scroll)

        stack.axis = .vertical
        stack.spacing = 4
        stack.alignment = .fill
        scroll.addSubview(stack)

        hint.text = "A  Select     B  Back"
        hint.textColor = UIColor.white.withAlphaComponent(0.62)
        hint.font = .systemFont(ofSize: 12, weight: .medium)
        panel.addSubview(hint)

        rebuild()
        timer = Timer(timeInterval: 0.05, repeats: true) { [weak self] _ in self?.poll() }
        if let timer { RunLoop.main.add(timer, forMode: .common) }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:)") }

    func stopPolling() {
        timer?.invalidate()
        timer = nil
    }

    func present() {
        layoutPanel()
        panel.transform = CGAffineTransform(translationX: -panel.bounds.width, y: 0)
        alpha = 0
        UIView.animate(withDuration: 0.18, delay: 0, options: [.curveEaseOut]) {
            self.alpha = 1
            self.panel.transform = .identity
        }
    }

    func slideOut() {
        panel.transform = CGAffineTransform(translationX: -panel.bounds.width, y: 0)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        layoutPanel()
    }

    private func layoutPanel() {
        let width = min(340, max(280, bounds.width * 0.34))
        panel.frame = CGRect(x: 0, y: 0, width: width, height: bounds.height)
        let top = safeAreaInsets.top + 18
        title.frame = CGRect(x: 22, y: top, width: width - 40, height: 30)
        hint.frame = CGRect(x: 22, y: bounds.height - safeAreaInsets.bottom - 34, width: width - 40, height: 20)
        scroll.frame = CGRect(x: 10, y: title.frame.maxY + 12, width: width - 16, height: hint.frame.minY - title.frame.maxY - 20)
        stack.frame = CGRect(x: 0, y: 0, width: scroll.bounds.width, height: stack.frame.height)
        stack.layoutIfNeeded()
        let h = stack.systemLayoutSizeFitting(CGSize(width: scroll.bounds.width, height: 0), withHorizontalFittingPriority: .required, verticalFittingPriority: .fittingSizeLevel).height
        stack.frame = CGRect(x: 0, y: 0, width: scroll.bounds.width, height: h)
        scroll.contentSize = CGSize(width: scroll.bounds.width, height: h)
    }

    @objc private func dimTapped() { onClose?() }

    private func envOn(_ name: String, defaultOn: Bool) -> Bool {
        guard let v = getenv(name) else { return defaultOn }
        let s = String(cString: v)
        if s == "off" || s == "0" { return false }
        return true
    }

    private func hudOn(_ key: String) -> Bool {
        UserDefaults.standard.bool(forKey: key)
    }

    private func setHud(_ key: String, _ on: Bool) {
        UserDefaults.standard.set(on, forKey: key)
        front_ios_metrics_refresh()
    }

    private func rebuild() {
        rows.removeAll()
        switch page {
        case .root: buildRoot()
        case .touch: buildTouch()
        case .mode: buildMode()
        case .otherShaders: buildOtherShaders()
        }
        if focus >= rows.count { focus = max(0, rows.count - 1) }
        while focus < rows.count && rows[focus].kind == .header { focus += 1 }
        renderRows()
    }

    private func buildRoot() {
        title.text = "Switchitup"
        var amiibo = ""
        var buf = [CChar](repeating: 0, count: 128)
        if sw_amiibo_active_name(&buf, buf.count) != 0 { amiibo = String(cString: buf) }
        rows.append(SidebarRow(title: GameMenuText.screenshot.text, symbol: "camera", kind: .action, activate: {
            GameSidebarController.shared.closeThen { front_screenshot_take() }
        }))
        rows.append(SidebarRow(title: amiibo.isEmpty ? "Tap Amiibo (Radial Wheel)…" : "Amiibo: \(amiibo)", symbol: "wave.3.right.circle", kind: .action, activate: {
            GameSidebarController.shared.closeThen { dmShowAmiiboWheel() }
        }))

        let docked = (getenv("DM_OPMODE").map { atoi($0) != 0 } ?? false)
        rows.append(SidebarRow(title: "Console Mode", symbol: "tv", kind: .choice, detail: docked ? "Docked" : "Handheld", activate: { [weak self] in
            self?.page = .mode
            self?.focus = 0
            self?.rebuild()
        }))

        rows.append(SidebarRow(title: "Performance", symbol: "", kind: .header))
        let fpsOn = getenv("DM_SHOW_FPS").map { atoi($0) != 0 } ?? false
        rows.append(toggle("Frame-Rate Counter", "speedometer", fpsOn) {
            let next = fpsOn ? "0" : "1"
            setenv("DM_SHOW_FPS", next, 1)
            _ = dm_setting_live("DM_SHOW_FPS", next)
        })
        rows.append(toggle("RAM Usage", "memorychip", hudOn("sw.hud.ram")) { [weak self] in
            self?.setHud("sw.hud.ram", !(self?.hudOn("sw.hud.ram") ?? false))
        })
        rows.append(toggle("CPU Usage", "cpu", hudOn("sw.hud.cpu")) { [weak self] in
            self?.setHud("sw.hud.cpu", !(self?.hudOn("sw.hud.cpu") ?? false))
        })
        rows.append(toggle("Thermal State", "thermometer.medium", hudOn("sw.hud.thermal")) { [weak self] in
            self?.setHud("sw.hud.thermal", !(self?.hudOn("sw.hud.thermal") ?? false))
        })
        let holdOn = getenv("DM_FPS_HOLD").map { String(cString: $0) != "off" } ?? true
        rows.append(toggle("Hold Frames When Late", "rectangle.on.rectangle", holdOn) {
            let next = holdOn ? "off" : "on"
            setenv("DM_FPS_HOLD", next, 1)
            _ = dm_setting_live("DM_FPS_HOLD", next)
        })
        let thermOn = getenv("DM_THERMAL_CAP").map { String(cString: $0) != "0" } ?? true
        rows.append(toggle("Thermal 30 fps Cap", "thermometer.sun", thermOn) {
            let next = thermOn ? "0" : "1"
            setenv("DM_THERMAL_CAP", next, 1)
            _ = dm_setting_live("DM_THERMAL_CAP", next)
        })
        let muteOn = getenv("DM_AUDIO_MUTE").map { atoi($0) != 0 } ?? false
        rows.append(toggle("Mute Sound", "speaker.slash", muteOn) {
            let next = muteOn ? "0" : "1"
            setenv("DM_AUDIO_MUTE", next, 1)
            _ = dm_setting_live("DM_AUDIO_MUTE", next)
        })

        var controls: [SidebarRow] = []
        if dm_pad_tap_offered() {
            let tapOn = dm_pad_tap()
            controls.append(toggle(GameMenuText.tap.text, "hand.tap", tapOn) { dm_pad_tap_set(!tapOn) })
        }
        if sw_joycon_pair_state() != 0 {
            let splitOn = sw_joycon_split_mode_get() != 0
            controls.append(SidebarRow(title: splitOn ? "Rejoin Joy-Con Pair" : "Split Joy-Cons (2P Sideways)", symbol: "gamecontroller", kind: .action, activate: {
                sw_joycon_split_mode_set(splitOn ? 0 : 1)
            }))
        }
        if dm_pad_custom_offered() {
            controls.append(SidebarRow(title: GameMenuText.touchControls.text, symbol: "hand.point.up.left", kind: .choice, detail: "", activate: { [weak self] in
                self?.page = .touch
                self?.focus = 0
                self?.rebuild()
            }))
        }
        if !controls.isEmpty {
            rows.append(SidebarRow(title: "Controls", symbol: "", kind: .header))
            rows.append(contentsOf: controls)
        }

        rows.append(SidebarRow(title: "Prepare Another Game's Shaders…", symbol: "square.stack.3d.up", kind: .choice, activate: { [weak self] in
            self?.page = .otherShaders
            self?.focus = 0
            self?.rebuild()
        }))
        rows.append(SidebarRow(title: GameMenuText.quitGame.text, symbol: "house", kind: .action, activate: {
            GameSidebarController.shared.closeThen { front_ios_return_to_menu() }
        }))
        rows.append(SidebarRow(title: "Close Software", symbol: "power", kind: .action, destructive: true, activate: {
            GameSidebarController.shared.closeThen { front_ios_quit() }
        }))
    }


    private func buildOtherShaders() {
        title.text = "Prepare Shaders"
        var active = [CChar](repeating: 0, count: 32)
        _ = sw_active_title_id(&active, active.count)
        let activeID = String(cString: active)
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        var games: [(String, String, URL, URL)] = []
        let gamesRoot = docs.appendingPathComponent("Games", isDirectory: true)
        if let ids = try? FileManager.default.contentsOfDirectory(atPath: gamesRoot.path) {
            for id in ids.sorted() where id != activeID {
                let dir = gamesRoot.appendingPathComponent(id, isDirectory: true)
                let msl = dir.appendingPathComponent("msl", isDirectory: true)
                let cache = docs.appendingPathComponent("PipelineCache", isDirectory: true).appendingPathComponent(id, isDirectory: true)
                games.append((id, id, msl, cache))
            }
        }
        let reg = docs.appendingPathComponent("external_games.json")
        if let data = try? Data(contentsOf: reg),
           let arr = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] {
            for rec in arr {
                guard let id = rec["titleID"] as? String ?? rec["title_id"] as? String, id != activeID else { continue }
                let path = (rec["lastKnownPath"] as? String) ?? ""
                guard !path.isEmpty else { continue }
                let msl = URL(fileURLWithPath: path, isDirectory: true).appendingPathComponent("msl", isDirectory: true)
                let cache = docs.appendingPathComponent("PipelineCache", isDirectory: true).appendingPathComponent(id, isDirectory: true)
                let name = (rec["name"] as? String) ?? id
                games.append((id, name, msl, cache))
            }
        }
        if games.isEmpty {
            rows.append(SidebarRow(title: "No other installed games", symbol: "tray", kind: .action, activate: {}))
        }
        for g in games {
            rows.append(SidebarRow(title: g.1, symbol: "square.stack.3d.up", kind: .action, activate: {
                sw_shader_queue_start(g.0, g.2.path, g.3.path)
            }))
        }
        var tid = [CChar](repeating: 0, count: 32)
        var done: Int = 0, total: Int = 0
        var state: Int32 = 0
        _ = sw_shader_queue_progress(&tid, tid.count, &done, &total, &state)
        if state == 1 || state == 2 || state == 3 {
            let label = state == 2 ? "Paused, memory low" : (state == 3 ? "Finished" : "Preparing")
            rows.append(SidebarRow(title: "\(label): \(done) of \(total)", symbol: "chart.bar", kind: .action, activate: { [weak self] in self?.rebuild() }))
        }
    }

    private func buildMode() {
        title.text = "Console Mode"
        let docked = (getenv("DM_OPMODE").map { atoi($0) != 0 } ?? false)
        rows.append(SidebarRow(title: "Handheld", symbol: "ipad", kind: .toggle, on: !docked, activate: { [weak self] in
            setenv("DM_OPMODE", "0", 1)
            _ = dm_setting_live("DM_OPMODE", "0")
            self?.rebuild()
        }))
        rows.append(SidebarRow(title: "Docked", symbol: "tv", kind: .toggle, on: docked, activate: { [weak self] in
            setenv("DM_OPMODE", "1", 1)
            _ = dm_setting_live("DM_OPMODE", "1")
            self?.rebuild()
        }))
    }

    private func buildTouch() {
        title.text = GameMenuText.touchControls.text
        let swapOn = dm_pad_swap_face()
        rows.append(toggle("Swap A/B and X/Y", "arrow.left.arrow.right", swapOn) { dm_pad_swap_face_set(!swapOn) })
        let scale = dm_pad_scale()
        rows.append(SidebarRow(title: "Button Size", symbol: "plus.magnifyingglass", kind: .choice, detail: "\(scale)%", activate: { [weak self] in
            self?.cycleScale(1)
        }, adjust: { [weak self] dir in self?.cycleScale(dir) }))
        let op = dm_pad_opacity()
        rows.append(SidebarRow(title: "Opacity", symbol: "circle.lefthalf.filled", kind: .choice, detail: "\(op)%", activate: { [weak self] in
            self?.cycleOpacity(1)
        }, adjust: { [weak self] dir in self?.cycleOpacity(dir) }))
    }

    private func cycleScale(_ dir: Int) {
        let opts = [80, 100, 120]
        let cur = dm_pad_scale()
        let i = opts.firstIndex(of: Int(cur)) ?? 1
        let n = opts[(i + dir + opts.count) % opts.count]
        dm_pad_scale_set(Int32(n))
        rebuild()
    }

    private func cycleOpacity(_ dir: Int) {
        let opts = [25, 50, 75, 100]
        let cur = dm_pad_opacity()
        let i = opts.firstIndex(of: Int(cur)) ?? 1
        let n = opts[(i + dir + opts.count) % opts.count]
        dm_pad_opacity_set(Int32(n))
        rebuild()
    }

    private func toggle(_ title: String, _ symbol: String, _ on: Bool, _ change: @escaping () -> Void) -> SidebarRow {
        SidebarRow(title: title, symbol: symbol, kind: .toggle, on: on, activate: { [weak self] in
            change()
            self?.rebuild()
        })
    }

    private func renderRows() {
        buttons.forEach { $0.removeFromSuperview() }
        buttons.removeAll()
        stack.arrangedSubviews.forEach { $0.removeFromSuperview() }
        for (i, row) in rows.enumerated() {
            if row.kind == .header {
                let label = UILabel()
                label.text = row.title.uppercased()
                label.font = .systemFont(ofSize: 11, weight: .semibold)
                label.textColor = UIColor.white.withAlphaComponent(0.45)
                let wrap = UIView()
                label.translatesAutoresizingMaskIntoConstraints = false
                wrap.addSubview(label)
                NSLayoutConstraint.activate([
                    label.leadingAnchor.constraint(equalTo: wrap.leadingAnchor, constant: 14),
                    label.trailingAnchor.constraint(equalTo: wrap.trailingAnchor, constant: -8),
                    label.topAnchor.constraint(equalTo: wrap.topAnchor, constant: 10),
                    label.bottomAnchor.constraint(equalTo: wrap.bottomAnchor, constant: -2),
                ])
                stack.addArrangedSubview(wrap)
                buttons.append(UIButton())
                continue
            }
            let b = UIButton(type: .custom)
            b.tag = i
            b.contentHorizontalAlignment = .left
            b.layer.cornerRadius = 8
            b.addTarget(self, action: #selector(rowTapped(_:)), for: .touchUpInside)
            var config = UIButton.Configuration.plain()
            config.image = row.symbol.isEmpty ? nil : UIImage(systemName: row.symbol)
            config.imagePadding = 10
            config.contentInsets = NSDirectionalEdgeInsets(top: 10, leading: 12, bottom: 10, trailing: 12)
            config.baseForegroundColor = row.destructive ? UIColor(red: 1, green: 0.42, blue: 0.42, alpha: 1) : .white
            var text = row.title
            if row.kind == .toggle { text += row.on ? "   On" : "   Off" }
            else if !row.detail.isEmpty { text += "   \(row.detail)" }
            config.title = text
            config.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { incoming in
                var out = incoming
                out.font = .systemFont(ofSize: 16, weight: .medium)
                return out
            }
            b.configuration = config
            b.heightAnchor.constraint(greaterThanOrEqualToConstant: 44).isActive = true
            stack.addArrangedSubview(b)
            buttons.append(b)
        }
        applyFocus()
        setNeedsLayout()
    }

    @objc private func rowTapped(_ sender: UIButton) {
        focus = sender.tag
        activateFocus()
    }

    private func applyFocus() {
        for (i, b) in buttons.enumerated() {
            guard i < rows.count, rows[i].kind != .header else { continue }
            let selected = i == focus
            b.backgroundColor = selected ? UIColor(red: 0.06, green: 0.48, blue: 0.28, alpha: 1) : .clear
        }
        if focus < buttons.count {
            let b = buttons[focus]
            scroll.scrollRectToVisible(b.convert(b.bounds, to: scroll).insetBy(dx: 0, dy: -8), animated: false)
        }
    }

    private func move(_ delta: Int) {
        guard !rows.isEmpty else { return }
        var next = focus
        for _ in 0..<rows.count {
            next = (next + delta + rows.count) % rows.count
            if rows[next].kind != .header { break }
        }
        focus = next
        applyFocus()
    }

    private func activateFocus() {
        guard focus < rows.count, rows[focus].kind != .header else { return }
        rows[focus].activate()
    }

    private func back() {
        if page != .root {
            page = .root
            focus = 0
            rebuild()
        } else {
            onClose?()
        }
    }

    private func poll() {
        var lx: Float = 0
        var ly: Float = 0
        let state = sw_ui_pad_state(&lx, &ly)
        let now = ProcessInfo.processInfo.systemUptime
        let pressed = state & ~prev
        let heldDir = state & (SidebarBits.up | SidebarBits.down)
        if pressed & SidebarBits.down != 0 || (heldDir & SidebarBits.down != 0 && now >= repeatAt && prev & SidebarBits.down != 0) {
            move(1)
            repeatAt = now + (pressed & SidebarBits.down != 0 ? 0.32 : 0.12)
        } else if pressed & SidebarBits.up != 0 || (heldDir & SidebarBits.up != 0 && now >= repeatAt && prev & SidebarBits.up != 0) {
            move(-1)
            repeatAt = now + (pressed & SidebarBits.up != 0 ? 0.32 : 0.12)
        }
        if pressed & SidebarBits.left != 0, focus < rows.count { rows[focus].adjust?(-1) }
        if pressed & SidebarBits.right != 0, focus < rows.count { rows[focus].adjust?(1) }
        if pressed & SidebarBits.a != 0 { activateFocus() }
        if pressed & SidebarBits.b != 0 { back() }
        prev = state
    }
}
