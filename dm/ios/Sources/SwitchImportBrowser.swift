// SwitchImportBrowser.swift: a Cancel control that stays above the system folder picker
// used to import a .swpkg / .swupd, plus dismissal of that picker.
// The system browser can be moved through with a controller, but it has no controller
// Back action of its own, so Switchitup closes it on B and shows this Cancel button.
import UIKit

enum SwitchImportBrowser {
    private static var overlay: SwitchImportPassWindow?
    private static var onCancel: (() -> Void)?

    static func showCancel(onCancel: @escaping () -> Void) {
        self.onCancel = onCancel
        guard overlay == nil else {
            overlay?.isHidden = false
            return
        }
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        guard let scene = scenes.first(where: { $0.activationState == .foregroundActive }) ?? scenes.first else { return }
        let window = SwitchImportPassWindow(windowScene: scene)
        window.windowLevel = .alert + 1
        window.backgroundColor = .clear
        let host = SwitchImportCancelController()
        host.onCancel = { SwitchImportBrowser.cancel() }
        window.rootViewController = host
        window.isHidden = false
        overlay = window
    }

    static func hideCancel() {
        overlay?.isHidden = true
        overlay = nil
        onCancel = nil
    }

    static func cancel() {
        let done = onCancel
        dismissPresentedPicker()
        hideCancel()
        done?()
    }

    static func dismissPresentedPicker() {
        for scene in UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }) {
            for window in scene.windows where window !== overlay {
                var vc = window.rootViewController
                while let presented = vc?.presentedViewController {
                    if presented is UIDocumentPickerViewController {
                        presented.dismiss(animated: true)
                        return
                    }
                    vc = presented
                }
            }
        }
    }
}

private final class SwitchImportPassWindow: UIWindow {
    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        let hit = super.hitTest(point, with: event)
        if hit == nil || hit == rootViewController?.view { return nil }
        return hit
    }
}

private final class SwitchImportCancelController: UIViewController {
    var onCancel: (() -> Void)?

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .clear
        let button = UIButton(type: .system)
        button.setTitle("Cancel (B)", for: .normal)
        button.titleLabel?.font = .systemFont(ofSize: 20, weight: .bold)
        button.setTitleColor(.white, for: .normal)
        button.backgroundColor = UIColor(white: 0.12, alpha: 0.92)
        button.layer.cornerRadius = 18
        button.layer.borderWidth = 2
        button.layer.borderColor = UIColor.white.withAlphaComponent(0.85).cgColor
        button.contentEdgeInsets = UIEdgeInsets(top: 10, left: 22, bottom: 10, right: 22)
        button.addTarget(self, action: #selector(tapped), for: .touchUpInside)
        button.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(button)
        NSLayoutConstraint.activate([
            button.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 12),
            button.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor, constant: -18),
            button.heightAnchor.constraint(greaterThanOrEqualToConstant: 44),
        ])
    }

    @objc private func tapped() { onCancel?() }
}
