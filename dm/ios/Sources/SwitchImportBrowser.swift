// SwitchImportBrowser.swift: controller Back for the system file browser used to import a .swpkg / .swupd.
// The browser is a system document picker. It can be moved through with a controller, but it has no
// controller Back action, and while it is presented the Home Menu's own controller handlers may not run
// (the presenting SwiftUI view can disappear, which stops the menu navigator). So this watcher polls the
// controller state itself and treats B exactly like tapping the picker's close button.
import UIKit

enum SwitchImportBrowser {
    private static var timer: Timer?
    private static var onCancel: (() -> Void)?
    private static var backWasDown = false
    private static var openedAt: TimeInterval = 0

    static func watchBack(onCancel: @escaping () -> Void) {
        self.onCancel = onCancel
        openedAt = ProcessInfo.processInfo.systemUptime
        // Ignore a B that is already held when the browser opens.
        backWasDown = (sw_ui_pad_state(nil, nil) & (1 << 1)) != 0
        guard timer == nil else { return }
        let t = Timer(timeInterval: 0.05, repeats: true) { _ in poll() }
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    static func stopWatching() {
        timer?.invalidate()
        timer = nil
        onCancel = nil
    }

    private static func poll() {
        guard pickerIsPresented() else { return }
        let down = (sw_ui_pad_state(nil, nil) & (1 << 1)) != 0
        if down && !backWasDown {
            backWasDown = true
            cancel()
            return
        }
        backWasDown = down
    }

    static func cancel() {
        let done = onCancel
        dismissPresentedPicker()
        stopWatching()
        done?()
    }

    private static func isPicker(_ vc: UIViewController) -> Bool {
        if vc is UIDocumentPickerViewController { return true }
        let name = String(describing: type(of: vc))
        return name.contains("DocumentPicker") || name.contains("DocumentBrowser")
    }

    private static func presentedPicker() -> UIViewController? {
        for scene in UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }) {
            for window in scene.windows {
                var vc = window.rootViewController
                var top: UIViewController?
                while let presented = vc?.presentedViewController {
                    if isPicker(presented) { return presented }
                    top = presented
                    vc = presented
                }
                // SwiftUI can present the browser inside a wrapper whose class name is not public.
                if let top, openedAt > 0, top.presentingViewController != nil { return top }
            }
        }
        return nil
    }

    private static func pickerIsPresented() -> Bool { presentedPicker() != nil }

    static func dismissPresentedPicker() {
        guard let picker = presentedPicker() else { return }
        // Dismiss from the presenter, the same way the picker's own close button ends it.
        if let presenter = picker.presentingViewController {
            presenter.dismiss(animated: true)
        } else {
            picker.dismiss(animated: true)
        }
    }
}
