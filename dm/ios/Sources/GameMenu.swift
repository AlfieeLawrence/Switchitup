// GameMenu.swift: Clean, concise in-game menu with ZERO clipped/overflowing text,
// In-Game Amiibo Radial Wheel access, live performance toggles (Hold Frames, Thermal Cap),
// and clean Return to Home Menu (front_ios_return_to_menu) without crashing!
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
    let menu = UIMenu(title: GameMenuText.moreSettings.text, children: [UIDeferredMenuElement.uncached { done in done(gameMenuItems()) }])
    return Unmanaged.passRetained(menu).toOpaque()
}

private func gameMenuItems() -> [UIMenuElement] {
    var items: [UIMenuElement] = []

    // 1. Screenshot + Amiibo Radial Wheel
    var activeAmiibo = ""
    var buf = [CChar](repeating: 0, count: 128)
    if sw_amiibo_active_name(&buf, buf.count) != 0 { activeAmiibo = String(cString: buf) }
    let amiiboAction = UIAction(
        title: activeAmiibo.isEmpty ? "Tap Amiibo (Radial Wheel)…" : "Amiibo: (activeAmiibo)",
        image: UIImage(systemName: "wave.3.right.circle")
    ) { _ in
        dmShowAmiiboWheel()
    }
    let shot = UIAction(title: GameMenuText.screenshot.text, image: UIImage(systemName: "camera")) { _ in
        front_screenshot_take()
    }
    items.append(UIMenu(options: .displayInline, children: [shot, amiiboAction]))

    // 2. Live Performance & Display Controls (no overflowing subtitles!)
    let dockedOn = (getenv("DM_OPMODE").map { atoi($0) != 0 } ?? false)
    let modeMenu = UIMenu(title: "Console Mode", image: UIImage(systemName: "tv"), children: [
        UIAction(title: "Handheld", state: dockedOn ? .off : .on) { _ in setenv("DM_OPMODE", "0", 1); _ = dm_setting_live("DM_OPMODE", "0") },
        UIAction(title: "Docked", state: dockedOn ? .on : .off) { _ in setenv("DM_OPMODE", "1", 1); _ = dm_setting_live("DM_OPMODE", "1") },
    ])
    let fpsOn = (getenv("DM_SHOW_FPS").map { atoi($0) != 0 } ?? false)
    let fpsToggle = UIAction(title: "Frame-Rate Counter", state: fpsOn ? .on : .off) { _ in
        let next = fpsOn ? "0" : "1"; setenv("DM_SHOW_FPS", next, 1); _ = dm_setting_live("DM_SHOW_FPS", next)
    }
    let holdOn = (getenv("DM_FPS_HOLD").map { String(cString: $0) != "off" } ?? true)
    let holdToggle = UIAction(title: "Hold Frames When Late", state: holdOn ? .on : .off) { _ in
        let next = holdOn ? "off" : "on"; setenv("DM_FPS_HOLD", next, 1); _ = dm_setting_live("DM_FPS_HOLD", next)
    }
    let thermOn = (getenv("DM_THERMAL_CAP").map { String(cString: $0) != "0" } ?? true)
    let thermToggle = UIAction(title: "Thermal 30 fps Cap", state: thermOn ? .on : .off) { _ in
        let next = thermOn ? "0" : "1"; setenv("DM_THERMAL_CAP", next, 1); _ = dm_setting_live("DM_THERMAL_CAP", next)
    }
    let muteOn = (getenv("DM_AUDIO_MUTE").map { atoi($0) != 0 } ?? false)
    let muteToggle = UIAction(title: "Mute Sound", state: muteOn ? .on : .off) { _ in
        let next = muteOn ? "0" : "1"; setenv("DM_AUDIO_MUTE", next, 1); _ = dm_setting_live("DM_AUDIO_MUTE", next)
    }
    items.append(UIMenu(options: .displayInline, children: [modeMenu, fpsToggle, holdToggle, thermToggle, muteToggle]))

    // 3. Controls (Tap / Joy-Con Split / Touch Feedback / Rumble)
    var controls: [UIMenuElement] = []
    if dm_pad_tap_offered() {
        let tapOn = dm_pad_tap()
        controls.append(UIAction(title: GameMenuText.tap.text, state: tapOn ? .on : .off) { _ in dm_pad_tap_set(!tapOn) })
    }
    if sw_joycon_pair_state() != 0 {
        let splitOn = sw_joycon_split_mode_get() != 0
        controls.append(UIAction(title: splitOn ? "Rejoin Joy-Con Pair" : "Split Joy-Cons (2P Sideways)", image: UIImage(systemName: "gamecontroller")) { _ in
            sw_joycon_split_mode_set(splitOn ? 0 : 1)
        })
    }
    if dm_pad_custom_offered() { controls.append(touchControlsMenu()) }
    if !controls.isEmpty { items.append(UIMenu(options: .displayInline, children: controls)) }

    // 4. Clean Return to Home Menu (NO crash!) + Close Software
    let home = UIAction(title: GameMenuText.quitGame.text, image: UIImage(systemName: "house")) { _ in
        front_ios_return_to_menu()
    }
    let close = UIAction(title: "Close Software", image: UIImage(systemName: "power"), attributes: .destructive) { _ in
        front_ios_quit()
    }
    items.append(UIMenu(options: .displayInline, children: [home, close]))
    return items
}

private func touchControlsMenu() -> UIMenu {
    let swapOn = dm_pad_swap_face()
    let swap = UIAction(title: "Swap A/B and X/Y", state: swapOn ? .on : .off) { _ in dm_pad_swap_face_set(!swapOn) }
    let scale = dm_pad_scale()
    let sizeMenu = UIMenu(title: "Button Size", children: [80, 100, 120].map { p in
        UIAction(title: "(p)%", state: scale == p ? .on : .off) { _ in dm_pad_scale_set(p) }
    })
    let op = dm_pad_opacity()
    let opMenu = UIMenu(title: "Opacity", children: [25, 50, 75, 100].map { p in
        UIAction(title: "(p)%", state: op == p ? .on : .off) { _ in dm_pad_opacity_set(p) }
    })
    return UIMenu(title: GameMenuText.touchControls.text, children: [swap, sizeMenu, opMenu])
}
