// Launcher.swift: Bridges front_ios.m dm_show_launcher() to SwitchitupRootView,
// ensuring the SwiftUI UIHostingController is COMPLETELY dismissed and deallocated
// the moment gameplay starts or resumes (zero CPU/GPU/RAM wrapper overhead during play).
import SwiftUI
import UIKit

private var launcherHostRef: UIViewController?

@_cdecl("dm_show_launcher")
public func dmShowLauncher(_ vcPtr: UnsafeMutableRawPointer, _ done: @escaping @convention(c) () -> Void) -> Bool {
    if let env = getenv("DM_LAUNCHER"), String(cString: env) == "0" { return false }
    let parent = Unmanaged<UIViewController>.fromOpaque(vcPtr).takeUnretainedValue()

    // Load gameMenuModel if a single-game launcher.json is present (for legacy compatibility)
    if gameMenuModel == nil {
        let base = getenv("DM_APP_DM").map { URL(fileURLWithPath: String(cString: $0)) }
            ?? Bundle.main.resourceURL?.appendingPathComponent("dm")
        if let jsonURL = base?.appendingPathComponent("launcher.json"),
           let data = try? Data(contentsOf: jsonURL),
           let file = try? JSONDecoder().decode(SettingsFile.self, from: data) {
            gameMenuModel = LauncherModel(settings: file.settings, fixed: [], fromLaunch: [], ignoreSaved: false)
        }
    }

    let teardownAndContinue: (@escaping () -> Void) -> Void = { callback in
        SwitchIconCache.shared.clearAll()
        if let host = launcherHostRef {
            launcherHostRef = nil
            host.dismiss(animated: false) { callback() }
        } else {
            callback()
        }
    }

    let root = SwitchitupRootView(
        onLaunchGame: { teardownAndContinue { done() } },
        onResumeGame: { teardownAndContinue { front_ios_resume_game() } }
    )
    let host = UIHostingController(rootView: root)
    host.modalPresentationStyle = .fullScreen
    launcherHostRef = host
    parent.present(host, animated: false)
    return true
}
