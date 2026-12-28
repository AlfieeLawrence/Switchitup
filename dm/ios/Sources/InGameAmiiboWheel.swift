// InGameAmiiboWheel.swift: Lightweight, on-demand radial wheel for tapping preloaded
// .bin amiibo while a game is running. Created when opened from the in-game menu and
// completely dismissed & deallocated immediately after tapping or closing (zero gameplay overhead).
import SwiftUI
import UIKit
import Combine

private weak var activeWheelVC: UIViewController?

@_cdecl("dm_show_amiibo_wheel")
public func dmShowAmiiboWheel() {
    DispatchQueue.main.async {
        guard activeWheelVC == nil else { return }
        guard let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first,
              let root = scene.windows.first(where: { $0.isKeyWindow })?.rootViewController else { return }
        let presenter = root.presentedViewController ?? root
        let dismiss: () -> Void = {
            activeWheelVC?.dismiss(animated: true) { activeWheelVC = nil }
        }
        let host = UIHostingController(rootView: InGameAmiiboRadialView(onDismiss: dismiss))
        host.modalPresentationStyle = .overFullScreen
        host.modalTransitionStyle = .crossDissolve
        host.view.backgroundColor = .clear
        activeWheelVC = host
        presenter.present(host, animated: true)
    }
}

private struct InGameAmiiboRadialView: View {
    let onDismiss: () -> Void
    @StateObject private var store = SwitchAmiiboStore()
    @StateObject private var pad = SwitchitupPadNavigator()
    @State private var selectedIndex: Int = 0
    @State private var feedback: String = ""

    private var visibleFiles: [SwitchAmiiboFile] { Array(store.files.prefix(8)) }

    var body: some View {
        ZStack {
            Color.black.opacity(0.55)
                .ignoresSafeArea()
                .onTapGesture { close() }

            VStack(spacing: 20) {
                Text("Virtual Amiibo Wheel")
                    .font(.system(.title2, design: .rounded).weight(.bold))
                    .foregroundStyle(.white)

                if visibleFiles.isEmpty {
                    VStack(spacing: 12) {
                        Image(systemName: "wave.3.right.circle.fill")
                            .font(.system(size: 48))
                            .foregroundStyle(SwitchTheme.purple)
                        Text("No .bin Amiibo Preloaded")
                            .font(.headline).foregroundStyle(.white)
                        Text("Import your dumped .bin files in Settings > Amiibo Emulator from the Home Menu.")
                            .font(.subheadline).foregroundStyle(.white.opacity(0.8))
                            .multilineTextAlignment(.center)
                            .frame(maxWidth: 340)
                    }
                    .padding(28)
                    .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 24, style: .continuous))
                } else {
                    ZStack {
                        // Outer radial ring
                        Circle()
                            .stroke(Color.white.opacity(0.18), lineWidth: 2)
                            .frame(width: 340, height: 340)

                        // Center hub: active selection & tap button
                        VStack(spacing: 6) {
                            Image(systemName: "wave.3.right.circle.fill")
                                .font(.system(size: 30))
                                .foregroundStyle(SwitchTheme.purple)
                            Text(visibleFiles[min(selectedIndex, visibleFiles.count - 1)].displayName)
                                .font(.system(.subheadline, design: .rounded).weight(.bold))
                                .foregroundStyle(.white)
                                .lineLimit(2)
                                .multilineTextAlignment(.center)
                                .frame(width: 126)
                            Text("Tap (A)")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(SwitchTheme.cyan)
                        }
                        .frame(width: 146, height: 146)
                        .background(Color(red: 0.10, green: 0.12, blue: 0.16).opacity(0.95), in: Circle())
                        .overlay(Circle().stroke(SwitchTheme.cyan, lineWidth: 3))
                        .onTapGesture { tapSelected() }

                        // Radial slices around the ring
                        ForEach(Array(visibleFiles.enumerated()), id: \.offset) { idx, file in
                            let angle = (Double(idx) / Double(max(visibleFiles.count, 1))) * 2.0 * .pi - .pi / 2.0
                            let radius: CGFloat = 152
                            let x = CGFloat(cos(angle)) * radius
                            let y = CGFloat(sin(angle)) * radius
                            let isSel = idx == selectedIndex
                            Button {
                                selectedIndex = idx
                                tapSelected()
                            } label: {
                                VStack(spacing: 4) {
                                    Image(systemName: "person.crop.circle.fill")
                                        .font(.system(size: 22))
                                    Text(file.displayName)
                                        .font(.system(size: 11, weight: .semibold, design: .rounded))
                                        .lineLimit(1)
                                        .frame(width: 76)
                                }
                                .foregroundStyle(isSel ? .white : .white.opacity(0.85))
                                .frame(width: 86, height: 64)
                                .background(
                                    (isSel ? SwitchTheme.purple : Color(red: 0.14, green: 0.16, blue: 0.22).opacity(0.92)),
                                    in: RoundedRectangle(cornerRadius: 16, style: .continuous)
                                )
                                .overlay(
                                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                                        .stroke(isSel ? SwitchTheme.cyan : Color.white.opacity(0.18), lineWidth: isSel ? 3 : 1)
                                )
                                .scaleEffect(isSel ? 1.08 : 1.0)
                            }
                            .buttonStyle(.plain)
                            .offset(x: x, y: y)
                        }
                    }
                    .frame(width: 430, height: 410)
                }

                if !store.activeTagName.isEmpty {
                    HStack(spacing: 12) {
                        Text("On Reader: \(store.activeTagName)")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.white)
                        Button("Remove Tag") {
                            store.removeActive()
                            feedback = "Tag lifted from reader"
                        }
                        .buttonStyle(.bordered)
                        .tint(.red)
                    }
                }

                if !feedback.isEmpty {
                    Text(feedback)
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(SwitchTheme.mint)
                }

                Button("Close (B)") { close() }
                    .font(.system(.callout, design: .rounded).weight(.semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 24).padding(.vertical, 10)
                    .background(Color.white.opacity(0.16), in: Capsule())
            }
            .padding(24)
        }
        .onAppear {
            store.reload()
            sw_overlay_input_push()
            pad.start()
        }
        .onDisappear {
            pad.stop()
            sw_overlay_input_pop()
            sw_gamepad_reattach_listeners()
        }
        .onReceive(pad.commands) { cmd in
            guard !visibleFiles.isEmpty else {
                if case .back = cmd { close() }
                return
            }
            switch cmd {
            case .right, .down, .nextTab:
                selectedIndex = (selectedIndex + 1) % visibleFiles.count
            case .left, .up, .prevTab:
                selectedIndex = (selectedIndex - 1 + visibleFiles.count) % visibleFiles.count
            case .confirm:
                tapSelected()
            case .back:
                close()
            default:
                break
            }
        }
    }

    private func tapSelected() {
        guard !visibleFiles.isEmpty else { return }
        let file = visibleFiles[min(selectedIndex, visibleFiles.count - 1)]
        if store.tap(file) {
            feedback = "Tapped \(file.displayName)"
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) { close() }
        } else {
            feedback = store.note
        }
    }

    private func close() {
        pad.stop()
        onDismiss()
    }
}
