import Foundation
import SwiftUI

struct SwitchShaderQueueSnapshot: Equatable {
    var titleID: String = ""
    var gameName: String = ""
    var errorMessage: String = ""
    var done: Int = 0
    var total: Int = 0
    var compiled: Int = 0
    var state: Int32 = 0   // 0 idle, 1 compiling, 2 paused for memory, 3 done, 4 failed, 5 scanning, 6 saving archive

    var isVisible: Bool { state == 1 || state == 2 || state == 3 || state == 4 || state == 5 || state == 6 }
    var isActive: Bool { state == 1 || state == 2 || state == 5 || state == 6 }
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
        let compiled = Int(sw_shader_queue_compiled())
        return SwitchShaderQueueSnapshot(
            titleID: String(cString: tid),
            gameName: String(cString: name),
            errorMessage: String(cString: err),
            done: done,
            total: total,
            compiled: compiled,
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

    private static let numFmt: NumberFormatter = {
        let f = NumberFormatter()
        f.numberStyle = .decimal
        return f
    }()

    private func fmt(_ n: Int) -> String {
        Self.numFmt.string(from: NSNumber(value: n)) ?? "\(n)"
    }

    private var accentColor: Color {
        switch snap.state {
        case 2: return SwitchTheme.amber
        case 4: return SwitchTheme.coral
        default: return Color(red: 0.06, green: 0.72, blue: 0.42)
        }
    }

    private var iconName: String {
        switch snap.state {
        case 2: return "pause.circle.fill"
        case 3: return "checkmark.circle.fill"
        case 4: return "exclamationmark.triangle.fill"
        case 6: return "externaldrive.fill"
        default: return "square.stack.3d.up.fill"
        }
    }

    private var headerTitle: String {
        let label = snap.gameName.isEmpty ? snap.titleID : snap.gameName
        switch snap.state {
        case 4: return "Failed: \(label)"
        case 3: return "\(label) • Shaders ready"
        default: return label
        }
    }

    private var percentText: String {
        if snap.state == 3 { return "100%" }
        guard snap.isActive, snap.total > 0 else { return "" }
        let pct = snap.fraction * 100.0
        if snap.total >= 1000 && pct < 10.0 {
            return String(format: "%.1f%%", pct)
        }
        return "\(Int(pct))%"
    }

    private var stageDetail: String {
        let counts = snap.total > 0 ? "\(fmt(snap.done)) / \(fmt(snap.total))" : ""
        let built = snap.compiled > 0 ? " (\(fmt(snap.compiled)) new)" : ""
        switch snap.state {
        case 5:
            return snap.total > 0 ? "Scanning existing cache • \(fmt(snap.total)) pairs" : "Scanning shader list…"
        case 1:
            return snap.total > 0 ? "Compiling • \(counts)\(built)" : "Compiling shaders…"
        case 6:
            return snap.total > 0 ? "Saving archive • \(counts)\(built)" : "Saving shader archive…"
        case 2:
            return snap.total > 0 ? "Paused (low RAM) • \(counts)" : "Paused (low RAM)"
        case 3:
            if snap.total > 0 {
                return snap.compiled > 0
                    ? "All \(fmt(snap.total)) pairs ready (\(fmt(snap.compiled)) compiled)"
                    : "All \(fmt(snap.total)) pairs already cached"
            }
            return "Pipeline cache up to date"
        case 4:
            return snap.errorMessage.isEmpty ? "Could not prepare shaders." : snap.errorMessage
        default:
            return ""
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 8) {
                Image(systemName: iconName)
                    .font(.caption.weight(.bold))
                    .foregroundStyle(accentColor)
                Text(headerTitle)
                    .font(.system(size: 12, weight: .bold, design: .rounded))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                Spacer(minLength: 4)
                if !percentText.isEmpty {
                    Text(percentText)
                        .font(.system(size: 11, weight: .bold, design: .monospaced))
                        .foregroundStyle(.white.opacity(0.9))
                }
                Button(action: onCancelOrDismiss) {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 14))
                        .foregroundStyle(.white.opacity(0.65))
                }
                .buttonStyle(.plain)
                .accessibilityLabel(snap.isActive ? "Stop shader preparation" : "Dismiss")
            }

            if !stageDetail.isEmpty {
                Text(stageDetail)
                    .font(.system(size: 11, weight: .medium, design: .rounded))
                    .foregroundStyle(snap.state == 4 ? Color(red: 1.0, green: 0.72, blue: 0.72) : Color.white.opacity(0.76))
                    .monospacedDigit()
                    .lineLimit(snap.state == 4 ? 2 : 1)
            }

            if snap.state != 4 {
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
        .frame(width: 344)
        .background(Color(red: 0.08, green: 0.09, blue: 0.11).opacity(0.93), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(Color.white.opacity(0.14), lineWidth: 1))
        .shadow(color: .black.opacity(0.32), radius: 12, y: 4)
    }
}
