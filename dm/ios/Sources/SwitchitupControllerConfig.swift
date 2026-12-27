// SwitchitupControllerConfig.swift: Per-controller button remapping & stick inversion
// settings overlay. Treats split Joy-Con (L) and Joy-Con (R) as separate controllers,
// persists per controller in UserDefaults, and is 100% usable with a controller or touch.
import SwiftUI
import Combine

struct SwitchControllerConfigOverlay: View {
    let style: SwitchPadStyle
    let controllerName: String
    @ObservedObject var pad: SwitchitupPadNavigator
    let onClose: () -> Void

    @State private var profile: SwitchControllerProfile
    @State private var focusedRow: Int = 0
    @State private var scrollID: String = "crow_0"

    private let totalRows = 14

    init(style: SwitchPadStyle, controllerName: String, pad: SwitchitupPadNavigator, onClose: @escaping () -> Void) {
        self.style = style
        self.controllerName = controllerName
        self.pad = pad
        self.onClose = onClose
        self._profile = State(initialValue: SwitchControllerProfile.load(for: style))
    }

    var body: some View {
        ZStack {
            Color.black.opacity(0.60)
                .ignoresSafeArea()
                .onTapGesture { onClose() }

            VStack(alignment: .leading, spacing: 14) {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(controllerName)
                            .font(.title2.weight(.bold))
                            .foregroundStyle(SwitchTheme.ink)
                        Text("Per-controller stick inversion & button remapping • Saved automatically")
                            .font(.caption)
                            .foregroundStyle(SwitchTheme.muted)
                    }
                    Spacer()
                    Button(action: onClose) {
                        Text("Done (B)")
                            .font(.subheadline.weight(.bold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 16)
                            .padding(.vertical, 8)
                            .background(SwitchTheme.cyan, in: Capsule())
                    }
                    .buttonStyle(.plain)
                }

                Divider()

                ScrollViewReader { proxy in
                    ScrollView {
                        VStack(alignment: .leading, spacing: 10) {
                            Text("Sticks").font(.footnote.weight(.bold)).foregroundStyle(SwitchTheme.muted)
                            toggleRow(0, "Invert Left Stick X", "Flips left/right on the main stick.", $profile.invertLX)
                            toggleRow(1, "Invert Left Stick Y", "Flips up/down on the main stick.", $profile.invertLY)
                            toggleRow(2, "Invert Right Stick X", "Flips left/right on the right stick.", $profile.invertRX)
                            toggleRow(3, "Invert Right Stick Y", "Flips up/down on the right stick.", $profile.invertRY)
                            toggleRow(4, "Swap Left & Right Sticks", "Exchanges the left and right analog sticks.", $profile.swapSticks)

                            Divider().padding(.vertical, 4)
                            Text("Button Remapping (Left / Right or A to cycle)").font(.footnote.weight(.bold)).foregroundStyle(SwitchTheme.muted)
                            remapRow(5, "Button A (Confirm / Right)", $profile.mapA)
                            remapRow(6, "Button B (Back / Bottom)", $profile.mapB)
                            remapRow(7, "Button X (Top)", $profile.mapX)
                            remapRow(8, "Button Y (Left)", $profile.mapY)
                            remapRow(9, "Button L / SL", $profile.mapL)
                            remapRow(10, "Button R / SR", $profile.mapR)
                            remapRow(11, "Button ZL", $profile.mapZL)
                            remapRow(12, "Button ZR", $profile.mapZR)

                            Divider().padding(.vertical, 4)
                            Button {
                                profile = SwitchControllerProfile.resetToDefaults(for: style)
                            } label: {
                                HStack {
                                    Image(systemName: "arrow.counterclockwise")
                                    Text("Reset This Controller to Defaults")
                                        .font(.headline.weight(.bold))
                                    Spacer()
                                }
                                .foregroundStyle(.white)
                                .padding(.horizontal, 16)
                                .padding(.vertical, 12)
                                .background(SwitchTheme.coral, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                                .overlay(
                                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                                        .stroke(focusedRow == 13 ? SwitchTheme.cyan : Color.clear, lineWidth: 3)
                                )
                            }
                            .buttonStyle(.plain)
                            .id("crow_13")
                        }
                        .padding(4)
                    }
                    .onChange(of: scrollID) { _, newID in
                        withAnimation(.easeOut(duration: 0.14)) { proxy.scrollTo(newID, anchor: .center) }
                    }
                }
            }
            .padding(24)
            .frame(maxWidth: 640, maxHeight: 620)
            .background(SwitchTheme.surface, in: RoundedRectangle(cornerRadius: 24, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 24, style: .continuous).stroke(SwitchTheme.border, lineWidth: 1))
            .shadow(color: .black.opacity(0.32), radius: 28, y: 12)
        }
        .onChange(of: profile) { _, newVal in newVal.save(for: style) }
        .onReceive(pad.commands) { cmd in
            switch cmd {
            case .up:
                focusedRow = max(0, focusedRow - 1)
                scrollID = "crow_\(focusedRow)"
            case .down:
                focusedRow = min(totalRows - 1, focusedRow + 1)
                scrollID = "crow_\(focusedRow)"
            case .left:
                adjustRow(focusedRow, delta: -1)
            case .right:
                adjustRow(focusedRow, delta: 1)
            case .confirm:
                adjustRow(focusedRow, delta: 1)
            case .back:
                onClose()
            default:
                break
            }
        }
    }

    private func toggleRow(_ idx: Int, _ title: String, _ sub: String, _ binding: Binding<Bool>) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.subheadline.weight(.bold)).foregroundStyle(SwitchTheme.ink)
                Text(sub).font(.caption).foregroundStyle(SwitchTheme.muted)
            }
            Spacer()
            Toggle("", isOn: binding).labelsHidden()
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(focusedRow == idx ? SwitchTheme.cyan.opacity(0.10) : SwitchTheme.surfaceAlt.opacity(0.45), in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(focusedRow == idx ? SwitchTheme.cyan : Color.clear, lineWidth: 2))
        .id("crow_\(idx)")
        .onTapGesture { focusedRow = idx; binding.wrappedValue.toggle() }
    }

    private func remapRow(_ idx: Int, _ title: String, _ binding: Binding<String>) -> some View {
        HStack {
            Text(title).font(.subheadline.weight(.bold)).foregroundStyle(SwitchTheme.ink)
            Spacer()
            HStack(spacing: 10) {
                Button { cycle(binding, delta: -1) } label: {
                    Image(systemName: "chevron.left")
                        .font(.caption.weight(.bold))
                        .padding(6)
                        .background(SwitchTheme.surface, in: Circle())
                }
                .buttonStyle(.plain)
                Text(binding.wrappedValue)
                    .font(.headline.monospaced().weight(.bold))
                    .foregroundStyle(SwitchTheme.cyanDeep)
                    .frame(minWidth: 36)
                Button { cycle(binding, delta: 1) } label: {
                    Image(systemName: "chevron.right")
                        .font(.caption.weight(.bold))
                        .padding(6)
                        .background(SwitchTheme.surface, in: Circle())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(focusedRow == idx ? SwitchTheme.cyan.opacity(0.10) : SwitchTheme.surfaceAlt.opacity(0.45), in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(focusedRow == idx ? SwitchTheme.cyan : Color.clear, lineWidth: 2))
        .id("crow_\(idx)")
    }

    private func cycle(_ binding: Binding<String>, delta: Int) {
        let choices = SwitchControllerProfile.buttonChoices
        let cur = choices.firstIndex(of: binding.wrappedValue) ?? 0
        binding.wrappedValue = choices[(cur + delta + choices.count) % choices.count]
    }

    private func adjustRow(_ row: Int, delta: Int) {
        switch row {
        case 0: profile.invertLX.toggle()
        case 1: profile.invertLY.toggle()
        case 2: profile.invertRX.toggle()
        case 3: profile.invertRY.toggle()
        case 4: profile.swapSticks.toggle()
        case 5: cycle($profile.mapA, delta: delta)
        case 6: cycle($profile.mapB, delta: delta)
        case 7: cycle($profile.mapX, delta: delta)
        case 8: cycle($profile.mapY, delta: delta)
        case 9: cycle($profile.mapL, delta: delta)
        case 10: cycle($profile.mapR, delta: delta)
        case 11: cycle($profile.mapZL, delta: delta)
        case 12: cycle($profile.mapZR, delta: delta)
        case 13: profile = SwitchControllerProfile.resetToDefaults(for: style)
        default: break
        }
    }
}
