import Foundation
import SwiftUI

struct SwitchShaderQueueSnapshot: Equatable {
    var titleID: String = ""
    var gameName: String = ""
    var errorMessage: String = ""
    var done: Int = 0
    var total: Int = 0
    var state: Int32 = 0   // 0 idle, 1 running, 2 paused for memory, 3 done, 4 failed

    var isVisible: Bool { state == 1 || state == 2 || state == 3 || state == 4 }
    var isActive: Bool { state == 1 || state == 2 }
    var fraction: Double {
        guard total > 0 else { return 0 }
        return min(1.0, max(0.0, Double(done) / Double(total)))
    }
}

enum SwitchShaderQueue {
    static func start(_ pkg: SwitchGamePackage) {
        let localDir = pkg.directoryURL
        let dataDir = pkg.isExternal ? (pkg.externalDataURL ?? pkg.directoryURL) : pkg.directoryURL
        let fm = FileManager.default
        var dmDir = localDir.appendingPathComponent("dm", isDirectory: true)
        if !fm.fileExists(atPath: dmDir.path) {
            dmDir = dataDir.appendingPathComponent("dm", isDirectory: true)
        }
        var mslDir = dataDir.appendingPathComponent("msl", isDirectory: true)
        if !fm.fileExists(atPath: mslDir.path) {
            mslDir = localDir.appendingPathComponent("msl", isDirectory: true)
        }
        let docs = fm.urls(for: .documentDirectory, in: .userDomainMask)[0]
        var cacheDir = docs.appendingPathComponent("PipelineCache", isDirectory: true).appendingPathComponent(pkg.titleID, isDirectory: true)
        if pkg.isExternal && pkg.cacheOnExternalDrive, let ext = pkg.externalDataURL {
            cacheDir = ext.appendingPathComponent("switchitup_cache", isDirectory: true)
        }
        sw_shader_queue_start_ex(pkg.titleID, pkg.name, dmDir.path, mslDir.path, cacheDir.path)
    }

    static func cancel() {
        sw_shader_queue_cancel()
    }

    static func dismiss() {
        sw_shader_queue_dismiss()
    }

    static func snapshot() -> SwitchShaderQueueSnapshot {
        var tid = [CChar](repeating: 0, count: 32)
        var name = [CChar](repeating: 0, count: 160)
        var err = [CChar](repeating: 0, count: 384)
        var done: Int = 0
        var total: Int = 0
        var state: Int32 = 0
        _ = sw_shader_queue_status(&tid, tid.count, &name, name.count, &err, err.count, &done, &total, &state)
        return SwitchShaderQueueSnapshot(
            titleID: String(cString: tid),
            gameName: String(cString: name),
            errorMessage: String(cString: err),
            done: done,
            total: total,
            state: state
        )
    }
}

/// Lightweight poller active ONLY while the SwiftUI menu is on screen and a background shader job is running.
final class SwitchShaderQueueMonitor: ObservableObject {
    @Published var snap: SwitchShaderQueueSnapshot = SwitchShaderQueue.snapshot()
    private var timer: Timer?

    func refresh() {
        let next = SwitchShaderQueue.snapshot()
        if next != snap { snap = next }
        if next.isActive {
            ensureTimer()
        } else {
            stop()
        }
    }

    func startPolling() {
        refresh()
        if snap.isActive { ensureTimer() }
    }

    func stop() {
        timer?.invalidate()
        timer = nil
    }

    private func ensureTimer() {
        guard timer == nil else { return }
        let t = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in
            self?.refresh()
        }
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    deinit { stop() }
}

/// Unified bottom-centre shader progress bar used on the Home / Game screens (matching the in-game pill).
struct SwitchShaderProgressPill: View {
    let snap: SwitchShaderQueueSnapshot
    let onCancelOrDismiss: () -> Void

    private var accentColor: Color {
        switch snap.state {
        case 2: return SwitchTheme.amber
        case 4: return SwitchTheme.coral
        default: return Color(red: 0.06, green: 0.72, blue: 0.42)
        }
    }

    private var titleText: String {
        let label = snap.gameName.isEmpty ? snap.titleID : snap.gameName
        switch snap.state {
        case 1:
            if snap.total > 0 {
                return "(label) • (snap.done) / (snap.total)"
            }
            return "Scanning (label)…"
        case 2:
            return "(label) • Paused (low RAM)"
        case 3:
            return "(label) • Shaders ready"
        case 4:
            return "Failed: (label)"
        default:
            return ""
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Image(systemName: snap.state == 4 ? "exclamationmark.triangle.fill" : (snap.state == 3 ? "checkmark.circle.fill" : "square.stack.3d.up.fill"))
                    .font(.caption.weight(.bold))
                    .foregroundStyle(accentColor)
                Text(titleText)
                    .font(.system(size: 12, weight: .semibold, design: .rounded))
                    .foregroundStyle(.white)
                    .monospacedDigit()
                    .lineLimit(1)
                Spacer(minLength: 4)
                if snap.isActive && snap.total > 0 {
                    Text("(Int(snap.fraction * 100))%")
                        .font(.system(size: 11, weight: .bold, design: .monospaced))
                        .foregroundStyle(.white.opacity(0.85))
                }
                Button(action: onCancelOrDismiss) {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 14))
                        .foregroundStyle(.white.opacity(0.65))
                }
                .buttonStyle(.plain)
                .accessibilityLabel(snap.isActive ? "Stop shader preparation" : "Dismiss")
            }

            if snap.state == 4 && !snap.errorMessage.isEmpty {
                Text(snap.errorMessage)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(Color(red: 1.0, green: 0.72, blue: 0.72))
                    .lineLimit(2)
            } else {
                GeometryReader { geo in
                    ZStack(alignment: .leading) {
                        Capsule().fill(Color.white.opacity(0.18))
                        Capsule()
                            .fill(accentColor)
                            .frame(width: max(4, geo.size.width * (snap.state == 3 ? 1.0 : snap.fraction)))
                    }
                }
                .frame(height: 5)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .frame(width: 310)
        .background(Color(red: 0.08, green: 0.09, blue: 0.11).opacity(0.92), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(Color.white.opacity(0.14), lineWidth: 1))
        .shadow(color: .black.opacity(0.32), radius: 12, y: 4)
    }
}
