// SwitchitupKeyboard.swift: Lightweight controller + touch on-screen keyboard
// used by both Switchitup menus (Local Play peer IPs, Add User) and in-game text
// entry (front_text_input). Zero overhead when dismissed; never forces the iPadOS keyboard.
import SwiftUI
import UIKit
import Combine

struct SwitchOnScreenKeyboardOverlay: View {
    let title: String
    let subtitle: String
    let placeholder: String
    let maxChars: Int
    let secureEntry: Bool
    @ObservedObject var pad: SwitchitupPadNavigator
    let onCancel: () -> Void
    let onDone: (String) -> Void

    @State private var text: String
    @State private var shifted: Bool = false
    @State private var symbols: Bool = false
    @State private var focusRow: Int = 0
    @State private var focusCol: Int = 0

    init(
        title: String,
        subtitle: String = "",
        placeholder: String = "",
        initialText: String = "",
        maxChars: Int = 128,
        secureEntry: Bool = false,
        pad: SwitchitupPadNavigator,
        onCancel: @escaping () -> Void,
        onDone: @escaping (String) -> Void
    ) {
        self.title = title
        self.subtitle = subtitle
        self.placeholder = placeholder
        self.maxChars = maxChars > 0 ? maxChars : 128
        self.secureEntry = secureEntry
        self.pad = pad
        self.onCancel = onCancel
        self.onDone = onDone
        self._text = State(initialValue: initialText)
    }

    private var rows: [[String]] {
        if symbols {
            return [
                ["1", "2", "3", "4", "5", "6", "7", "8", "9", "0"],
                [".", ",", ":", ";", "-", "_", "/", "@", "#", "!"],
                ["(", ")", "[", "]", "+", "=", "*", "?", "'", "\""],
                ["ABC", "Space", "Clear", "⌫", "Cancel", "Done"]
            ]
        } else if shifted {
            return [
                ["1", "2", "3", "4", "5", "6", "7", "8", "9", "0"],
                ["Q", "W", "E", "R", "T", "Y", "U", "I", "O", "P"],
                ["A", "S", "D", "F", "G", "H", "J", "K", "L", "."],
                ["Z", "X", "C", "V", "B", "N", "M", ",", "-", ":"],
                ["123", "⇧", "Space", "⌫", "Cancel", "Done"]
            ]
        } else {
            return [
                ["1", "2", "3", "4", "5", "6", "7", "8", "9", "0"],
                ["q", "w", "e", "r", "t", "y", "u", "i", "o", "p"],
                ["a", "s", "d", "f", "g", "h", "j", "k", "l", "."],
                ["z", "x", "c", "v", "b", "n", "m", ",", "-", ":"],
                ["123", "⇧", "Space", "⌫", "Cancel", "Done"]
            ]
        }
    }

    var body: some View {
        ZStack {
            Color.black.opacity(0.62)
                .ignoresSafeArea()
                .onTapGesture { onCancel() }

            VStack(spacing: 14) {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(title.isEmpty ? "Enter Text" : title)
                            .font(.title3.weight(.bold))
                            .foregroundStyle(SwitchTheme.ink)
                        if !subtitle.isEmpty {
                            Text(subtitle)
                                .font(.caption)
                                .foregroundStyle(SwitchTheme.muted)
                        }
                    }
                    Spacer()
                    Text("\(text.count)/\(maxChars)")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(SwitchTheme.muted)
                }

                // Passwords also support the system keyboard for characters outside the controller grid.
                HStack {
                    if secureEntry {
                        SecureField(placeholder, text: $text)
                            .textContentType(.password)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .accessibilityLabel(title)
                            .onSubmit { onDone(text) }
                    } else {
                        Text(text.isEmpty ? (placeholder.isEmpty ? "Use controller or touch to type…" : placeholder) : text + "│")
                            .font(.system(.title3, design: .monospaced).weight(.semibold))
                            .foregroundStyle(text.isEmpty ? SwitchTheme.muted : SwitchTheme.ink)
                            .lineLimit(1)
                    }
                    Spacer()
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
                .background(SwitchTheme.bg, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).stroke(SwitchTheme.cyan, lineWidth: 2))

                // Keyboard grid
                let grid = rows
                VStack(spacing: 8) {
                    ForEach(Array(grid.enumerated()), id: \.offset) { rIdx, row in
                        HStack(spacing: 6) {
                            ForEach(Array(row.enumerated()), id: \.offset) { cIdx, key in
                                let focused = (focusRow == rIdx && focusCol == cIdx)
                                let isAction = (rIdx == grid.count - 1)
                                let isDone = (key == "Done")
                                let isCancel = (key == "Cancel")
                                Button {
                                    focusRow = rIdx
                                    focusCol = cIdx
                                    pressKey(key)
                                } label: {
                                    Text(key)
                                        .font(.system(isAction ? .subheadline : .headline, design: .rounded).weight(.bold))
                                        .foregroundStyle(isDone || isCancel ? .white : SwitchTheme.ink)
                                        .frame(maxWidth: .infinity)
                                        .frame(height: 44)
                                        .background(
                                            isDone ? SwitchTheme.cyan :
                                            isCancel ? SwitchTheme.coral :
                                            (key == "⇧" && shifted ? SwitchTheme.cyan.opacity(0.28) : SwitchTheme.surfaceAlt),
                                            in: RoundedRectangle(cornerRadius: 10, style: .continuous)
                                        )
                                        .overlay(
                                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                                .stroke(focused ? SwitchTheme.cyan : SwitchTheme.border, lineWidth: focused ? 3 : 1)
                                        )
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                }

                HStack(spacing: 16) {
                    Text("A: Type  •  B: Delete  •  X: Space  •  Y: Shift  •  +: Done")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(SwitchTheme.muted)
                    Spacer()
                }
            }
            .padding(22)
            .frame(maxWidth: 680)
            .background(SwitchTheme.surface, in: RoundedRectangle(cornerRadius: 24, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 24, style: .continuous).stroke(SwitchTheme.border, lineWidth: 1))
            .shadow(color: .black.opacity(0.32), radius: 28, y: 12)
        }
        .onReceive(pad.commands) { cmd in
            let grid = rows
            switch cmd {
            case .up:
                focusRow = (focusRow - 1 + grid.count) % grid.count
                focusCol = min(focusCol, grid[focusRow].count - 1)
            case .down:
                focusRow = (focusRow + 1) % grid.count
                focusCol = min(focusCol, grid[focusRow].count - 1)
            case .left:
                let cnt = grid[focusRow].count
                focusCol = (focusCol - 1 + cnt) % cnt
            case .right:
                let cnt = grid[focusRow].count
                focusCol = (focusCol + 1) % cnt
            case .confirm:
                if focusRow < grid.count && focusCol < grid[focusRow].count {
                    pressKey(grid[focusRow][focusCol])
                }
            case .back:
                if !text.isEmpty {
                    text.removeLast()
                } else {
                    onCancel()
                }
            case .secondaryX:
                appendChar(" ")
            case .secondaryY:
                shifted.toggle()
            case .prevTab:
                symbols.toggle()
                clampFocus()
            case .nextTab:
                if !text.isEmpty { text.removeLast() }
            case .options:
                onDone(text)
            default:
                break
            }
        }
    }

    private func clampFocus() {
        let grid = rows
        focusRow = min(focusRow, grid.count - 1)
        focusCol = min(focusCol, grid[focusRow].count - 1)
    }

    private func appendChar(_ s: String) {
        if text.count < maxChars { text.append(s) }
    }

    private func pressKey(_ key: String) {
        switch key {
        case "123":
            symbols = true
            clampFocus()
        case "ABC":
            symbols = false
            clampFocus()
        case "⇧":
            shifted.toggle()
        case "Space":
            appendChar(" ")
        case "Clear":
            text = ""
        case "⌫":
            if !text.isEmpty { text.removeLast() }
        case "Cancel":
            onCancel()
        case "Done":
            onDone(text)
        default:
            appendChar(key)
        }
    }
}

// MARK: - In-Game Software Keyboard Bridge (called from front_ios.m front_text_input)

private weak var activeKeyboardVC: UIViewController?

private struct InGameKeyboardContainer: View {
    let title: String
    let subtitle: String
    let placeholder: String
    let initialText: String
    let maxChars: Int
    let onFinish: (String?) -> Void

    @StateObject private var pad = SwitchitupPadNavigator()

    var body: some View {
        SwitchOnScreenKeyboardOverlay(
            title: title,
            subtitle: subtitle,
            placeholder: placeholder,
            initialText: initialText,
            maxChars: maxChars,
            pad: pad,
            onCancel: { finish(nil) },
            onDone: { finish($0) }
        )
        .onAppear {
            sw_set_keyboard_active(1)
            pad.start()
        }
        .onDisappear {
            pad.stop()
            sw_set_keyboard_active(0)
            sw_gamepad_reattach_listeners()
        }
    }

    private func finish(_ result: String?) {
        pad.stop()
        sw_set_keyboard_active(0)
        sw_gamepad_reattach_listeners()
        onFinish(result)
    }
}

@_cdecl("sw_present_in_game_keyboard")
public func swPresentInGameKeyboard(
    _ titlePtr: UnsafePointer<CChar>?,
    _ subPtr: UnsafePointer<CChar>?,
    _ guidePtr: UnsafePointer<CChar>?,
    _ initialPtr: UnsafePointer<CChar>?,
    _ maxChars: Int32,
    _ outBuf: UnsafeMutablePointer<CChar>?,
    _ outCap: Int32,
    _ ctx: UnsafeMutableRawPointer?,
    _ doneCb: (@convention(c) (UnsafeMutableRawPointer?, Int32) -> Void)?
) {
    let title = titlePtr.map { String(cString: $0) } ?? ""
    let sub = subPtr.map { String(cString: $0) } ?? ""
    let guide = guidePtr.map { String(cString: $0) } ?? ""
    let initial = initialPtr.map { String(cString: $0) } ?? ""
    let subtitle = [sub, guide].filter { !$0.isEmpty }.joined(separator: " • ")

    DispatchQueue.main.async {
        guard activeKeyboardVC == nil else {
            doneCb?(ctx, 0)
            return
        }
        guard let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first,
              let root = scene.windows.first(where: { $0.isKeyWindow })?.rootViewController else {
            doneCb?(ctx, 0)
            return
        }
        let presenter = root.presentedViewController ?? root
        var completed = false
        let finish: (String?) -> Void = { result in
            guard !completed else { return }
            completed = true
            if let r = result, let outBuf, outCap > 0 {
                let bytes = Array(r.utf8)
                let n = min(bytes.count, Int(outCap) - 1)
                for i in 0..<n { outBuf[i] = CChar(bitPattern: bytes[i]) }
                outBuf[n] = 0
            }
            activeKeyboardVC?.dismiss(animated: true) {
                activeKeyboardVC = nil
                doneCb?(ctx, result != nil ? 1 : 0)
            }
        }
        let host = UIHostingController(rootView: InGameKeyboardContainer(
            title: title,
            subtitle: subtitle,
            placeholder: guide,
            initialText: initial,
            maxChars: Int(maxChars),
            onFinish: finish
        ))
        host.modalPresentationStyle = .overFullScreen
        host.modalTransitionStyle = .crossDissolve
        host.view.backgroundColor = .clear
        activeKeyboardVC = host
        presenter.present(host, animated: true)
    }
}
