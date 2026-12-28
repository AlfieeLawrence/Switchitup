// GameMenu.swift: in-game Switchitup sidebar, styled like the Xbox guide.
// A left panel over the game, controller-navigable and scrollable, holding Quick Actions,
// Performance & HUD toggles, Controls, Background Shader Preparation, and Session controls.
// Built only while open and released when closed (zero gameplay overhead).
import UIKit

private func gameMenuAccent(deep: Bool) -> UIColor {
    let rgb = swUserMenuAccent(deep ? 1 : 0)
    let scale: CGFloat = deep ? 0.75 / 255.0 : 1.0 / 255.0
    return UIColor(red: CGFloat((rgb >> 16) & 255) * scale,
                   green: CGFloat((rgb >> 8) & 255) * scale,
                   blue: CGFloat(rgb & 255) * scale, alpha: 1)
}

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
    enum Kind { case action, toggle, choice, header, info }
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
        SwitchDiagnostics.record("In-game sidebar: opening")
        if sw_overlay_input_depth() > 0 { return }   // preparing shaders, amiibo wheel or another overlay already has the controller
        guard let window = Self.keyWindow() else { return }
        isOpen = true
        if !blocked { sw_overlay_input_push(); blocked = true }
        SwitchDiagnostics.record("In-game sidebar: constructing view")
        let view = GameSidebarView(frame: window.bounds)
        SwitchDiagnostics.record("In-game sidebar: view constructed")
        view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.onClose = { [weak self] in self?.close() }
        window.addSubview(view)
        panel = view
        view.present()
        SwitchDiagnostics.record("In-game sidebar: presented")
    }

    func close() {
        guard isOpen else { return }
        isOpen = false
        if blocked { sw_overlay_input_pop(); blocked = false }
        if !sw_game_is_suspended() { sw_gamepad_reattach_listeners() }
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

private final class SidebarRowControl: UIControl {
    private let iconView = UIImageView()
    private let titleLabel = UILabel()
    private let badgeLabel = UILabel()
    private let chevronView = UIImageView()
    private let row: SidebarRow

    init(row: SidebarRow) {
        self.row = row
        super.init(frame: .zero)
        layer.cornerRadius = 10
        layer.borderWidth = 1.5
        layer.borderColor = UIColor.clear.cgColor
        heightAnchor.constraint(greaterThanOrEqualToConstant: 44).isActive = true

        iconView.translatesAutoresizingMaskIntoConstraints = false
        iconView.contentMode = .scaleAspectFit
        iconView.tintColor = row.destructive ? UIColor(red: 1, green: 0.44, blue: 0.44, alpha: 1) : UIColor.white.withAlphaComponent(0.9)
        if !row.symbol.isEmpty {
            let cfg = UIImage.SymbolConfiguration(pointSize: 15, weight: .semibold)
            iconView.image = UIImage(systemName: row.symbol, withConfiguration: cfg)
        }

        titleLabel.translatesAutoresizingMaskIntoConstraints = false
        titleLabel.text = row.title
        titleLabel.font = .systemFont(ofSize: 15, weight: .medium)
        titleLabel.textColor = row.destructive ? UIColor(red: 1, green: 0.48, blue: 0.48, alpha: 1) : .white
        titleLabel.numberOfLines = 1
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        badgeLabel.translatesAutoresizingMaskIntoConstraints = false
        badgeLabel.font = .systemFont(ofSize: 12, weight: .bold)
        badgeLabel.textAlignment = .center
        badgeLabel.layer.cornerRadius = 7
        badgeLabel.layer.masksToBounds = true
        badgeLabel.setContentHuggingPriority(.required, for: .horizontal)
        badgeLabel.setContentCompressionResistancePriority(.required, for: .horizontal)

        chevronView.translatesAutoresizingMaskIntoConstraints = false
        chevronView.contentMode = .scaleAspectFit
        chevronView.tintColor = UIColor.white.withAlphaComponent(0.45)
        let chevCfg = UIImage.SymbolConfiguration(pointSize: 12, weight: .semibold)
        chevronView.image = UIImage(systemName: "chevron.right", withConfiguration: chevCfg)

        addSubview(iconView)
        addSubview(titleLabel)
        addSubview(badgeLabel)
        addSubview(chevronView)

        var constraints: [NSLayoutConstraint] = [
            iconView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            iconView.centerYAnchor.constraint(equalTo: centerYAnchor),
            iconView.widthAnchor.constraint(equalToConstant: 20),
            iconView.heightAnchor.constraint(equalToConstant: 20),
            titleLabel.leadingAnchor.constraint(equalTo: iconView.trailingAnchor, constant: 10),
            titleLabel.centerYAnchor.constraint(equalTo: centerYAnchor),
        ]

        if row.kind == .toggle {
            badgeLabel.text = row.on ? "  On  " : "  Off  "
            badgeLabel.textColor = row.on ? .white : UIColor.white.withAlphaComponent(0.55)
            badgeLabel.backgroundColor = row.on
                ? gameMenuAccent(deep: true)
                : UIColor.white.withAlphaComponent(0.10)
            chevronView.isHidden = true
            constraints += [
                badgeLabel.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
                badgeLabel.centerYAnchor.constraint(equalTo: centerYAnchor),
                badgeLabel.heightAnchor.constraint(equalToConstant: 22),
                titleLabel.trailingAnchor.constraint(lessThanOrEqualTo: badgeLabel.leadingAnchor, constant: -8),
            ]
        } else if row.kind == .choice {
            let hasAdjust = row.adjust != nil
            if !row.detail.isEmpty {
                badgeLabel.text = hasAdjust ? "  ◀ \(row.detail) ▶  " : "  \(row.detail)  "
                badgeLabel.textColor = UIColor.white.withAlphaComponent(0.9)
                badgeLabel.backgroundColor = UIColor.white.withAlphaComponent(0.10)
                badgeLabel.isHidden = false
            } else {
                badgeLabel.isHidden = true
            }
            chevronView.isHidden = hasAdjust
            if hasAdjust {
                constraints += [
                    badgeLabel.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
                    badgeLabel.centerYAnchor.constraint(equalTo: centerYAnchor),
                    badgeLabel.heightAnchor.constraint(equalToConstant: 22),
                    titleLabel.trailingAnchor.constraint(lessThanOrEqualTo: badgeLabel.leadingAnchor, constant: -8),
                ]
            } else if !row.detail.isEmpty {
                constraints += [
                    chevronView.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
                    chevronView.centerYAnchor.constraint(equalTo: centerYAnchor),
                    chevronView.widthAnchor.constraint(equalToConstant: 12),
                    badgeLabel.trailingAnchor.constraint(equalTo: chevronView.leadingAnchor, constant: -6),
                    badgeLabel.centerYAnchor.constraint(equalTo: centerYAnchor),
                    badgeLabel.heightAnchor.constraint(equalToConstant: 22),
                    titleLabel.trailingAnchor.constraint(lessThanOrEqualTo: badgeLabel.leadingAnchor, constant: -8),
                ]
            } else {
                constraints += [
                    chevronView.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
                    chevronView.centerYAnchor.constraint(equalTo: centerYAnchor),
                    chevronView.widthAnchor.constraint(equalToConstant: 12),
                    titleLabel.trailingAnchor.constraint(lessThanOrEqualTo: chevronView.leadingAnchor, constant: -8),
                ]
            }
        } else {
            badgeLabel.isHidden = row.detail.isEmpty
            if !row.detail.isEmpty {
                badgeLabel.text = "  \(row.detail)  "
                badgeLabel.textColor = UIColor.white.withAlphaComponent(0.75)
                badgeLabel.backgroundColor = UIColor.white.withAlphaComponent(0.08)
            }
            chevronView.isHidden = true
            if !row.detail.isEmpty {
                constraints += [
                    badgeLabel.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
                    badgeLabel.centerYAnchor.constraint(equalTo: centerYAnchor),
                    badgeLabel.heightAnchor.constraint(equalToConstant: 22),
                    titleLabel.trailingAnchor.constraint(lessThanOrEqualTo: badgeLabel.leadingAnchor, constant: -8),
                ]
            } else {
                constraints += [
                    titleLabel.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
                ]
            }
        }
        NSLayoutConstraint.activate(constraints)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:)") }

    func setFocused(_ focused: Bool) {
        if focused {
            backgroundColor = row.destructive
                ? UIColor(red: 0.72, green: 0.16, blue: 0.18, alpha: 0.92)
                : gameMenuAccent(deep: true)
            layer.borderColor = UIColor.white.withAlphaComponent(0.45).cgColor
        } else {
            backgroundColor = UIColor.white.withAlphaComponent(0.04)
            layer.borderColor = UIColor.clear.cgColor
        }
    }
}

private final class GameSidebarView: UIView {
    var onClose: (() -> Void)?
    private let dim = UIView()
    private let panel = UIView()
    private let dotCoral = UIView()
    private let dotCyan = UIView()
    private let title = UILabel()
    private let divider = UIView()
    private let scroll = UIScrollView()
    private let stack = UIStackView()
    private let footerDivider = UIView()
    private let hint = UILabel()
    private var rows: [SidebarRow] = []
    private var controls: [SidebarRowControl?] = []
    private var focus = 0
    private var page: Page = .root
    private var timer: Timer?
    private var prev: UInt64 = 0
    private var repeatAt: TimeInterval = 0
    private enum Page { case root, touch, mode, otherShaders, confirmClose }

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        dim.backgroundColor = UIColor.black.withAlphaComponent(0.42)
        dim.frame = bounds
        dim.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        addSubview(dim)
        let tap = UITapGestureRecognizer(target: self, action: #selector(dimTapped))
        dim.addGestureRecognizer(tap)

        panel.backgroundColor = UIColor(red: 0.07, green: 0.08, blue: 0.10, alpha: 0.97)
        panel.layer.shadowColor = UIColor.black.cgColor
        panel.layer.shadowOpacity = 0.55
        panel.layer.shadowRadius = 22
        panel.layer.shadowOffset = CGSize(width: 8, height: 0)
        addSubview(panel)

        dotCoral.backgroundColor = UIColor(red: 0.96, green: 0.34, blue: 0.38, alpha: 1)
        dotCoral.layer.cornerRadius = 5
        panel.addSubview(dotCoral)

        SwitchDiagnostics.record("In-game sidebar: reading user accent")
        dotCyan.backgroundColor = gameMenuAccent(deep: false)
        SwitchDiagnostics.record("In-game sidebar: user accent read")
        dotCyan.layer.cornerRadius = 5
        panel.addSubview(dotCyan)

        title.text = "Switchitup"
        title.textColor = .white
        title.font = .systemFont(ofSize: 21, weight: .bold)
        panel.addSubview(title)

        divider.backgroundColor = UIColor.white.withAlphaComponent(0.10)
        panel.addSubview(divider)

        scroll.showsVerticalScrollIndicator = true
        scroll.alwaysBounceVertical = true
        panel.addSubview(scroll)

        stack.axis = .vertical
        stack.spacing = 5
        stack.alignment = .fill
        scroll.addSubview(stack)

        footerDivider.backgroundColor = UIColor.white.withAlphaComponent(0.10)
        panel.addSubview(footerDivider)

        hint.text = "A  Select     B  Close"
        hint.textColor = UIColor.white.withAlphaComponent(0.65)
        hint.font = .systemFont(ofSize: 12, weight: .semibold)
        panel.addSubview(hint)

        SwitchDiagnostics.record("In-game sidebar: building rows")
        rebuild()
        SwitchDiagnostics.record("In-game sidebar: rows built")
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
        let width = min(360, max(296, bounds.width * 0.35))
        panel.frame = CGRect(x: 0, y: 0, width: width, height: bounds.height)
        let leftPad = max(18, safeAreaInsets.left + 12)
        let top = safeAreaInsets.top + 18
        dotCoral.frame = CGRect(x: leftPad, y: top + 10, width: 10, height: 10)
        dotCyan.frame = CGRect(x: leftPad + 14, y: top + 10, width: 10, height: 10)
        title.frame = CGRect(x: leftPad + 32, y: top, width: width - leftPad - 46, height: 30)
        divider.frame = CGRect(x: leftPad, y: title.frame.maxY + 12, width: width - leftPad - 16, height: 1)
        let bottomY = bounds.height - safeAreaInsets.bottom - 34
        hint.frame = CGRect(x: leftPad, y: bottomY, width: width - leftPad - 16, height: 20)
        footerDivider.frame = CGRect(x: leftPad, y: hint.frame.minY - 10, width: width - leftPad - 16, height: 1)
        scroll.frame = CGRect(x: leftPad - 4, y: divider.frame.maxY + 8, width: width - leftPad - 8, height: footerDivider.frame.minY - divider.frame.maxY - 14)
        stack.frame = CGRect(x: 0, y: 0, width: scroll.bounds.width, height: stack.frame.height)
        stack.layoutIfNeeded()
        let h = stack.systemLayoutSizeFitting(CGSize(width: scroll.bounds.width, height: 0), withHorizontalFittingPriority: .required, verticalFittingPriority: .fittingSizeLevel).height
        stack.frame = CGRect(x: 0, y: 0, width: scroll.bounds.width, height: h)
        scroll.contentSize = CGSize(width: scroll.bounds.width, height: h)
    }

    @objc private func dimTapped() { onClose?() }

    private func hudOn(_ key: String) -> Bool {
        UserDefaults.standard.bool(forKey: key)
    }

    private func setHud(_ key: String, _ on: Bool) {
        UserDefaults.standard.set(on, forKey: key)
        front_ios_metrics_refresh()
    }

    private func isSelectable(_ row: SidebarRow) -> Bool {
        row.kind != .header && row.kind != .info
    }

    private func rebuild() {
        rows.removeAll()
        switch page {
        case .root: buildRoot()
        case .touch: buildTouch()
        case .mode: buildMode()
        case .otherShaders: buildOtherShaders()
        case .confirmClose: buildConfirmClose()
        }
        if focus >= rows.count { focus = max(0, rows.count - 1) }
        while focus < rows.count && !isSelectable(rows[focus]) { focus += 1 }
        renderRows()
    }

    private func updateHint() {
        let backText = page == .root ? "B  Close" : "B  Back"
        if focus < rows.count && rows[focus].adjust != nil {
            hint.text = "◀ ▶  Adjust     \(backText)"
        } else {
            hint.text = "A  Select     \(backText)"
        }
    }

    private func buildRoot() {
        SwitchDiagnostics.record("In-game sidebar: reading amiibo state")
        title.text = "Switchitup"
        var amiibo = ""
        var buf = [CChar](repeating: 0, count: 128)
        if sw_amiibo_active_name(&buf, buf.count) != 0 { amiibo = String(cString: buf) }

        rows.append(SidebarRow(title: "Quick Actions", symbol: "", kind: .header))
        rows.append(SidebarRow(title: GameMenuText.screenshot.text, symbol: "camera", kind: .action, activate: {
            GameSidebarController.shared.closeThen { front_screenshot_take() }
        }))
        rows.append(SidebarRow(title: amiibo.isEmpty ? "Tap Amiibo" : "Amiibo", symbol: "wave.3.right.circle", kind: .choice, detail: amiibo.isEmpty ? "Wheel" : amiibo, activate: {
            GameSidebarController.shared.closeThen { dmShowAmiiboWheel() }
        }))

        SwitchDiagnostics.record("In-game sidebar: building performance controls")
        let docked = (getenv("DM_OPMODE").map { atoi($0) != 0 } ?? false)
        rows.append(SidebarRow(title: "Console Mode", symbol: "tv", kind: .choice, detail: docked ? "Docked" : "Handheld", activate: { [weak self] in
            self?.page = .mode
            self?.focus = 0
            self?.rebuild()
        }))

        rows.append(SidebarRow(title: "Performance & HUD", symbol: "", kind: .header))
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
        rows.append(toggle("Thermal 30 fps Cap", "flame", thermOn) {
            let next = thermOn ? "0" : "1"
            setenv("DM_THERMAL_CAP", next, 1)
            _ = dm_setting_live("DM_THERMAL_CAP", next)
        })
        let muteOn = getenv("DM_AUDIO_MUTE").map { atoi($0) != 0 } ?? false
        rows.append(toggle("Mute Audio", "speaker.slash", muteOn) {
            let next = muteOn ? "0" : "1"
            setenv("DM_AUDIO_MUTE", next, 1)
            _ = dm_setting_live("DM_AUDIO_MUTE", next)
        })

        SwitchDiagnostics.record("In-game sidebar: building controller controls")
        var ctrlRows: [SidebarRow] = []
        if dm_pad_tap_offered() {
            let tapOn = dm_pad_tap()
            ctrlRows.append(toggle(GameMenuText.tap.text, "hand.tap", tapOn) { dm_pad_tap_set(!tapOn) })
        }
        if sw_joycon_pair_state() != 0 {
            let splitOn = sw_joycon_split_mode_get() != 0
            ctrlRows.append(SidebarRow(title: splitOn ? "Rejoin Joy-Con Pair" : "Split Joy-Cons (2P)", symbol: "gamecontroller", kind: .action, activate: {
                sw_joycon_split_mode_set(splitOn ? 0 : 1)
            }))
        }
        if dm_pad_custom_offered() {
            ctrlRows.append(SidebarRow(title: GameMenuText.touchControls.text, symbol: "hand.point.up.left", kind: .choice, activate: { [weak self] in
                self?.page = .touch
                self?.focus = 0
                self?.rebuild()
            }))
        }
        if !ctrlRows.isEmpty {
            rows.append(SidebarRow(title: "Controls", symbol: "", kind: .header))
            rows.append(contentsOf: ctrlRows)
        }

        rows.append(SidebarRow(title: "Shaders & Session", symbol: "", kind: .header))
        SwitchDiagnostics.record("In-game sidebar: reading shader queue")
        let qSnap = SwitchShaderQueue.snapshot()
        SwitchDiagnostics.record("In-game sidebar: shader queue read")
        let qDetail = qSnap.isActive && qSnap.total > 0 ? "\(Int(qSnap.fraction * 100))%" : (qSnap.isActive ? "Active" : "")
        rows.append(SidebarRow(title: "Prepare Another Game's Shaders", symbol: "square.stack.3d.up", kind: .choice, detail: qDetail, activate: { [weak self] in
            self?.page = .otherShaders
            self?.focus = 0
            self?.rebuild()
        }))
        rows.append(SidebarRow(title: GameMenuText.quitGame.text, symbol: "house", kind: .action, activate: {
            GameSidebarController.shared.closeThen { front_ios_return_to_menu() }
        }))
        rows.append(SidebarRow(title: "Close Software…", symbol: "power", kind: .choice, destructive: true, activate: { [weak self] in
            self?.page = .confirmClose
            self?.focus = 0
            self?.rebuild()
        }))
    }

    private func buildConfirmClose() {
        title.text = "Close Software"
        let canRelaunch = sw_can_relaunch_app()
        rows.append(SidebarRow(
            title: canRelaunch
                ? "Saves and shader cache will be saved first, then Switchitup will restart cleanly back to the Home Menu so you can launch this or another game."
                : "Saves and shader cache will be saved first. Switchitup will close cleanly — reopen it to start this or another game fresh.",
            symbol: "",
            kind: .info
        ))
        rows.append(SidebarRow(title: "Return to Home Menu (Keep Suspended)", symbol: "house", kind: .action, activate: {
            GameSidebarController.shared.closeThen { front_ios_return_to_menu() }
        }))
        rows.append(SidebarRow(title: canRelaunch ? "Close Software" : "Save & Close Switchitup", symbol: "power", kind: .action, destructive: true, activate: {
            GameSidebarController.shared.closeThen {
                if canRelaunch { front_ios_close_game() } else { front_ios_quit() }
            }
        }))
        rows.append(SidebarRow(title: "Cancel", symbol: "arrow.uturn.backward", kind: .action, activate: { [weak self] in
            self?.back()
        }))
    }

    private static func manifestName(in dir: URL, fallback: String) -> String {
        let mf = dir.appendingPathComponent("manifest.json")
        guard let data = try? Data(contentsOf: mf),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let name = obj["name"] as? String, !name.isEmpty else {
            return fallback
        }
        return name
    }

    private func buildOtherShaders() {
        title.text = "Prepare Shaders"
        let snap = SwitchShaderQueue.snapshot()
        if snap.isActive {
            let label = snap.gameName.isEmpty ? snap.titleID : snap.gameName
            let stage: String
            switch snap.state {
            case 2: stage = "Paused (low RAM) • \(snap.done) / \(snap.total)"
            case 5: stage = "Scanning…"
            case 6: stage = "Saving archive • \(snap.done) / \(snap.total)"
            default: stage = snap.total > 0 ? "Compiling • \(snap.done) / \(snap.total)" : "Scanning…"
            }
            rows.append(SidebarRow(title: "Currently preparing \(label) (\(stage))", symbol: "", kind: .info))
            rows.append(SidebarRow(title: "Stop Background Preparation", symbol: "stop.circle", kind: .action, destructive: true, activate: { [weak self] in
                SwitchShaderQueue.cancel()
                self?.rebuild()
            }))
        } else if snap.state == 4 && !snap.errorMessage.isEmpty {
            let label = snap.gameName.isEmpty ? snap.titleID : snap.gameName
            rows.append(SidebarRow(title: "Last error (\(label)): \(snap.errorMessage)", symbol: "", kind: .info))
        }

        var active = [CChar](repeating: 0, count: 32)
        _ = sw_active_title_id(&active, active.count)
        let activeID = String(cString: active)
        let fm = FileManager.default
        let docs = fm.urls(for: .documentDirectory, in: .userDomainMask)[0]

        struct TargetGame {
            let id: String
            let name: String
            let storage: String
            let dm: URL
            let msl: URL
            let cache: URL
        }
        var games: [TargetGame] = []
        let gamesRoot = docs.appendingPathComponent("Games", isDirectory: true)
        if let ids = try? fm.contentsOfDirectory(atPath: gamesRoot.path) {
            for id in ids.sorted() where id != activeID {
                let dir = gamesRoot.appendingPathComponent(id, isDirectory: true)
                var isDir: ObjCBool = false
                guard fm.fileExists(atPath: dir.path, isDirectory: &isDir), isDir.boolValue else { continue }
                let name = Self.manifestName(in: dir, fallback: id)
                let dm = dir.appendingPathComponent("dm", isDirectory: true)
                let msl = dir.appendingPathComponent("msl", isDirectory: true)
                let cache = docs.appendingPathComponent("PipelineCache", isDirectory: true).appendingPathComponent(id, isDirectory: true)
                games.append(TargetGame(id: id, name: name, storage: "iPad", dm: dm, msl: msl, cache: cache))
            }
        }
        let reg = docs.appendingPathComponent("external_games.json")
        if let data = try? Data(contentsOf: reg),
           let arr = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] {
            for rec in arr {
                guard let id = rec["titleID"] as? String ?? rec["title_id"] as? String, id != activeID else { continue }
                let extPath = (rec["lastKnownPath"] as? String) ?? ""
                guard !extPath.isEmpty else { continue }
                let extURL = URL(fileURLWithPath: extPath, isDirectory: true)
                let localCacheDir = docs.appendingPathComponent("ExternalCache", isDirectory: true).appendingPathComponent(id, isDirectory: true)
                var dm = localCacheDir.appendingPathComponent("dm", isDirectory: true)
                if !fm.fileExists(atPath: dm.path) { dm = extURL.appendingPathComponent("dm", isDirectory: true) }
                let msl = extURL.appendingPathComponent("msl", isDirectory: true)
                let cacheOnExt = (rec["cacheOnExternalDrive"] as? Bool) ?? false
                let cache = cacheOnExt
                    ? extURL.appendingPathComponent("switchitup_cache", isDirectory: true)
                    : docs.appendingPathComponent("PipelineCache", isDirectory: true).appendingPathComponent(id, isDirectory: true)
                let name = (rec["name"] as? String) ?? Self.manifestName(in: extURL, fallback: id)
                games.append(TargetGame(id: id, name: name, storage: "External", dm: dm, msl: msl, cache: cache))
            }
        }

        rows.append(SidebarRow(title: "Installed Games", symbol: "", kind: .header))
        if games.isEmpty {
            rows.append(SidebarRow(title: "No other installed games found.", symbol: "", kind: .info))
        } else {
            for g in games {
                rows.append(SidebarRow(title: g.name, symbol: "square.stack.3d.up", kind: .action, detail: g.storage, activate: {
                    sw_shader_queue_start_ex(g.id, g.name, g.dm.path, g.msl.path, g.cache.path)
                    front_ios_bg_bar_refresh()
                    GameSidebarController.shared.close()
                }))
            }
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
        controls.removeAll()
        stack.arrangedSubviews.forEach { $0.removeFromSuperview() }
        for (i, row) in rows.enumerated() {
            if row.kind == .header {
                let label = UILabel()
                label.text = row.title.uppercased()
                label.font = .systemFont(ofSize: 11, weight: .bold)
                label.textColor = UIColor.white.withAlphaComponent(0.45)
                let wrap = UIView()
                label.translatesAutoresizingMaskIntoConstraints = false
                wrap.addSubview(label)
                NSLayoutConstraint.activate([
                    label.leadingAnchor.constraint(equalTo: wrap.leadingAnchor, constant: 12),
                    label.trailingAnchor.constraint(equalTo: wrap.trailingAnchor, constant: -8),
                    label.topAnchor.constraint(equalTo: wrap.topAnchor, constant: 10),
                    label.bottomAnchor.constraint(equalTo: wrap.bottomAnchor, constant: -2),
                ])
                stack.addArrangedSubview(wrap)
                controls.append(nil)
                continue
            }
            if row.kind == .info {
                let label = UILabel()
                label.text = row.title
                label.font = .systemFont(ofSize: 13, weight: .regular)
                label.textColor = UIColor.white.withAlphaComponent(0.75)
                label.numberOfLines = 0
                let wrap = UIView()
                wrap.backgroundColor = UIColor.white.withAlphaComponent(0.05)
                wrap.layer.cornerRadius = 10
                label.translatesAutoresizingMaskIntoConstraints = false
                wrap.addSubview(label)
                NSLayoutConstraint.activate([
                    label.leadingAnchor.constraint(equalTo: wrap.leadingAnchor, constant: 12),
                    label.trailingAnchor.constraint(equalTo: wrap.trailingAnchor, constant: -12),
                    label.topAnchor.constraint(equalTo: wrap.topAnchor, constant: 10),
                    label.bottomAnchor.constraint(equalTo: wrap.bottomAnchor, constant: -10),
                ])
                stack.addArrangedSubview(wrap)
                controls.append(nil)
                continue
            }
            let ctrl = SidebarRowControl(row: row)
            ctrl.tag = i
            ctrl.addTarget(self, action: #selector(rowTapped(_:)), for: .touchUpInside)
            stack.addArrangedSubview(ctrl)
            controls.append(ctrl)
        }
        applyFocus()
        setNeedsLayout()
    }

    @objc private func rowTapped(_ sender: SidebarRowControl) {
        focus = sender.tag
        activateFocus()
    }

    private func applyFocus() {
        for (i, ctrl) in controls.enumerated() {
            ctrl?.setFocused(i == focus)
        }
        if focus < controls.count, let c = controls[focus] {
            scroll.scrollRectToVisible(c.convert(c.bounds, to: scroll).insetBy(dx: 0, dy: -8), animated: false)
        }
        updateHint()
    }

    private func move(_ delta: Int) {
        guard !rows.isEmpty else { return }
        var next = focus
        for _ in 0..<rows.count {
            next = (next + delta + rows.count) % rows.count
            if isSelectable(rows[next]) { break }
        }
        focus = next
        applyFocus()
    }

    private func activateFocus() {
        guard focus < rows.count, isSelectable(rows[focus]) else { return }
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
