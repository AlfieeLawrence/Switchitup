// SwitchitupArtwork.swift: Original vector artwork for Switchitup UI (dock icons,
// Joy-Con L/R, Xbox, PlayStation DualSense, and fallback game tile art — zero Nintendo assets).
import SwiftUI
import UIKit

struct SwitchColorPreset: Identifiable, Hashable {
    let id: String
    let name: String
    let r: CGFloat, g: CGFloat, b: CGFloat
    let deepL: (CGFloat, CGFloat, CGFloat)
    let deepD: (CGFloat, CGFloat, CGFloat)

    var color: Color { Color(red: r, green: g, blue: b) }
    var deepColor: Color {
        Color(UIColor { t in
            let c = t.userInterfaceStyle == .dark ? deepD : deepL
            return UIColor(red: c.0, green: c.1, blue: c.2, alpha: 1)
        })
    }

    static func == (lhs: SwitchColorPreset, rhs: SwitchColorPreset) -> Bool { lhs.id == rhs.id }
    func hash(into hasher: inout Hasher) { hasher.combine(id) }

    static let all: [SwitchColorPreset] = [
        SwitchColorPreset(id: "cyan",     name: "Sky Cyan",      r: 0.055, g: 0.647, b: 0.914, deepL: (0.008, 0.518, 0.780), deepD: (0.220, 0.765, 0.980)),
        SwitchColorPreset(id: "coral",    name: "Coral Red",     r: 0.937, g: 0.267, b: 0.267, deepL: (0.760, 0.160, 0.180), deepD: (0.985, 0.440, 0.440)),
        SwitchColorPreset(id: "mint",     name: "Emerald Mint",  r: 0.063, g: 0.725, b: 0.506, deepL: (0.020, 0.520, 0.360), deepD: (0.240, 0.860, 0.640)),
        SwitchColorPreset(id: "purple",   name: "Violet Purple", r: 0.545, g: 0.361, b: 0.965, deepL: (0.410, 0.220, 0.820), deepD: (0.710, 0.560, 1.000)),
        SwitchColorPreset(id: "amber",    name: "Sunset Amber",  r: 0.961, g: 0.620, b: 0.043, deepL: (0.740, 0.430, 0.000), deepD: (0.990, 0.740, 0.240)),
        SwitchColorPreset(id: "blue",     name: "Royal Blue",    r: 0.231, g: 0.510, b: 0.965, deepL: (0.140, 0.360, 0.820), deepD: (0.420, 0.660, 1.000)),
        SwitchColorPreset(id: "pink",     name: "Berry Pink",    r: 0.925, g: 0.282, b: 0.600, deepL: (0.740, 0.160, 0.460), deepD: (0.980, 0.480, 0.740)),
        SwitchColorPreset(id: "teal",     name: "Ocean Teal",    r: 0.082, g: 0.722, b: 0.651, deepL: (0.030, 0.520, 0.470), deepD: (0.260, 0.850, 0.780)),
        SwitchColorPreset(id: "lime",     name: "Neon Lime",     r: 0.400, g: 0.760, b: 0.180, deepL: (0.270, 0.560, 0.090), deepD: (0.580, 0.900, 0.340)),
        SwitchColorPreset(id: "graphite", name: "Graphite",      r: 0.390, g: 0.455, b: 0.545, deepL: (0.240, 0.290, 0.370), deepD: (0.680, 0.740, 0.820)),
    ]

    static func byID(_ id: String?) -> SwitchColorPreset {
        all.first(where: { $0.id == id }) ?? all[0]
    }
}

final class SwitchUserProfileStore: ObservableObject {
    static let shared = SwitchUserProfileStore()
    @Published var revision: Int = 0

    var activeUserSlot: Int {
        get {
            let saved = UserDefaults.standard.object(forKey: SwitchUserPreferences.activeSlotKey) as? Int ?? 0
            return (saved >= 0 && saved < 8) ? saved : 0
        }
        set {
            let clamped = max(0, min(7, newValue))
            SwitchUserPreferences.migrateSharedColours()
            UserDefaults.standard.set(clamped, forKey: SwitchUserPreferences.activeSlotKey)
            AccountUsers.select(clamped)
            revision &+= 1
        }
    }

    func userColorPreset(for slot: Int) -> SwitchColorPreset {
        if let id = SwitchUserPreferences.value("avatarColor", slot: slot) {
            return SwitchColorPreset.byID(id)
        }
        let presets = SwitchColorPreset.all
        return presets[abs(slot) % presets.count]
    }

    func setUserColor(_ id: String, for slot: Int) {
        SwitchUserPreferences.set(id, field: "avatarColor", slot: slot)
        revision &+= 1
    }

    func menuColorID(for slot: Int) -> String {
        SwitchUserPreferences.value("menuColor", slot: slot) ?? "follow"
    }

    func menuColorPreset(for slot: Int) -> SwitchColorPreset {
        let id = menuColorID(for: slot)
        if id == "follow" { return userColorPreset(for: slot) }
        return SwitchColorPreset.byID(id)
    }

    func setMenuColor(_ id: String, for slot: Int) {
        SwitchUserPreferences.set(id, field: "menuColor", slot: slot)
        revision &+= 1
    }

    var activeMenuPreset: SwitchColorPreset {
        menuColorPreset(for: activeUserSlot)
    }
}

@_cdecl("sw_user_menu_accent")
public func swUserMenuAccent(_ deep: Int32) -> UInt32 {
    let preset = SwitchUserProfileStore.shared.activeMenuPreset
    let values = deep != 0 ? preset.deepL : (preset.r, preset.g, preset.b)
    let r = UInt32((values.0 * 255).rounded())
    let g = UInt32((values.1 * 255).rounded())
    let b = UInt32((values.2 * 255).rounded())
    return (r << 16) | (g << 8) | b
}

enum SwitchTheme {
    private static func dyn(_ l: (CGFloat, CGFloat, CGFloat), _ d: (CGFloat, CGFloat, CGFloat)) -> Color {
        Color(UIColor { t in
            t.userInterfaceStyle == .dark
                ? UIColor(red: d.0, green: d.1, blue: d.2, alpha: 1)
                : UIColor(red: l.0, green: l.1, blue: l.2, alpha: 1)
        })
    }
    static let bg         = dyn((0.949, 0.957, 0.973), (0.110, 0.118, 0.133))
    static let surface    = dyn((1.000, 1.000, 1.000), (0.165, 0.176, 0.200))
    static let surfaceAlt = dyn((0.910, 0.925, 0.953), (0.215, 0.231, 0.263))
    static let border     = dyn((0.839, 0.863, 0.902), (0.275, 0.294, 0.333))
    static let ink        = dyn((0.094, 0.110, 0.141), (0.953, 0.961, 0.976))
    static let muted      = dyn((0.424, 0.455, 0.510), (0.620, 0.655, 0.718))
    static let baseCyan   = Color(red: 0.055, green: 0.647, blue: 0.914)
    static var cyan: Color { SwitchUserProfileStore.shared.activeMenuPreset.color }
    static var cyanDeep: Color { SwitchUserProfileStore.shared.activeMenuPreset.deepColor }
    static let coral      = Color(red: 0.937, green: 0.267, blue: 0.267)
    static let mint       = Color(red: 0.063, green: 0.725, blue: 0.506)
    static let amber      = Color(red: 0.961, green: 0.620, blue: 0.043)
    static let purple     = Color(red: 0.545, green: 0.361, blue: 0.965)
    static let xboxGreen  = Color(red: 0.086, green: 0.639, blue: 0.290)
    static let psBlue     = Color(red: 0.145, green: 0.388, blue: 0.922)

    static func applyWindowTheme(_ mode: String) {
        let style: UIUserInterfaceStyle
        switch mode {
        case "dark":  style = .dark
        case "light": style = .light
        default:      style = .unspecified
        }
        DispatchQueue.main.async {
            for scene in UIApplication.shared.connectedScenes {
                guard let ws = scene as? UIWindowScene else { continue }
                for win in ws.windows {
                    win.overrideUserInterfaceStyle = style
                    win.rootViewController?.overrideUserInterfaceStyle = style
                }
            }
        }
    }
}

/// Crisp vector controller drawings for Joy-Con (L/R), Joy-Con Pair, Xbox, and PlayStation DualSense.
struct SwitchControllerArt: View {
    let style: SwitchPadStyle

    var body: some View {
        Canvas { ctx, size in
            let cx = size.width / 2, cy = size.height / 2
            switch style {
            case .joyConL:
                drawJoyCon(ctx: &ctx, cx: cx, cy: cy, color: SwitchTheme.cyan)
            case .joyConR:
                drawJoyCon(ctx: &ctx, cx: cx, cy: cy, color: SwitchTheme.coral)
            case .joyConPair:
                drawJoyConPair(ctx: &ctx, cx: cx, cy: cy)
            case .xbox:
                drawXbox(ctx: &ctx, cx: cx, cy: cy)
            case .playstation:
                drawPlayStation(ctx: &ctx, cx: cx, cy: cy)
            case .pro, .generic:
                drawGeneric(ctx: &ctx, cx: cx, cy: cy)
            }
        }
        .frame(height: 110)
    }

    private func drawJoyCon(ctx: inout GraphicsContext, cx: CGFloat, cy: CGFloat, color: Color) {
        let body = Path(roundedRect: CGRect(x: cx - 72, y: cy - 28, width: 144, height: 56), cornerRadius: 26)
        ctx.fill(body, with: .color(color))
        // SL / SR rail bumps
        ctx.fill(Path(roundedRect: CGRect(x: cx - 44, y: cy - 32, width: 26, height: 5), cornerRadius: 2), with: .color(SwitchTheme.ink))
        ctx.fill(Path(roundedRect: CGRect(x: cx + 18, y: cy - 32, width: 26, height: 5), cornerRadius: 2), with: .color(SwitchTheme.ink))
        // Stick
        ctx.fill(Path(ellipseIn: CGRect(x: cx - 50, y: cy - 12, width: 24, height: 24)), with: .color(SwitchTheme.ink))
        // 4 face buttons
        for (dx, dy) in [(32.0, -12.0), (32.0, 12.0), (20.0, 0.0), (44.0, 0.0)] {
            ctx.fill(Path(ellipseIn: CGRect(x: cx + dx - 5, y: cy + dy - 5, width: 10, height: 10)), with: .color(.white))
        }
    }

    private func drawJoyConPair(ctx: inout GraphicsContext, cx: CGFloat, cy: CGFloat) {
        ctx.fill(Path(roundedRect: CGRect(x: cx - 44, y: cy - 42, width: 38, height: 84), cornerRadius: 16), with: .color(SwitchTheme.cyan))
        ctx.fill(Path(roundedRect: CGRect(x: cx + 6, y: cy - 42, width: 38, height: 84), cornerRadius: 16), with: .color(SwitchTheme.coral))
        ctx.fill(Path(ellipseIn: CGRect(x: cx - 33, y: cy - 26, width: 16, height: 16)), with: .color(SwitchTheme.ink))
        ctx.fill(Path(ellipseIn: CGRect(x: cx + 17, y: cy + 8, width: 16, height: 16)), with: .color(SwitchTheme.ink))
    }

    private func drawXbox(ctx: inout GraphicsContext, cx: CGFloat, cy: CGFloat) {
        let body = Color(red: 0.165, green: 0.188, blue: 0.227)
        ctx.fill(Path(ellipseIn: CGRect(x: cx - 72, y: cy - 28, width: 52, height: 68)), with: .color(body))
        ctx.fill(Path(ellipseIn: CGRect(x: cx + 20, y: cy - 28, width: 52, height: 68)), with: .color(body))
        ctx.fill(Path(roundedRect: CGRect(x: cx - 60, y: cy - 34, width: 120, height: 48), cornerRadius: 22), with: .color(body))
        // Green guide circle
        ctx.fill(Path(ellipseIn: CGRect(x: cx - 8, y: cy - 27, width: 16, height: 16)), with: .color(SwitchTheme.xboxGreen))
        // Asymmetric sticks
        ctx.fill(Path(ellipseIn: CGRect(x: cx - 48, y: cy - 21, width: 20, height: 20)), with: .color(SwitchTheme.ink))
        ctx.fill(Path(ellipseIn: CGRect(x: cx + 8, y: cy - 2, width: 20, height: 20)), with: .color(SwitchTheme.ink))
        // Colored ABXY
        let pts: [(CGFloat, CGFloat, Color)] = [(38, -22, SwitchTheme.amber), (38, -4, SwitchTheme.xboxGreen), (29, -13, SwitchTheme.psBlue), (47, -13, SwitchTheme.coral)]
        for (dx, dy, c) in pts {
            ctx.fill(Path(ellipseIn: CGRect(x: cx + dx - 4, y: cy + dy - 4, width: 8, height: 8)), with: .color(c))
        }
    }

    private func drawPlayStation(ctx: inout GraphicsContext, cx: CGFloat, cy: CGFloat) {
        let shell = Color(red: 0.925, green: 0.941, blue: 0.969)
        let trim = Color(red: 0.118, green: 0.161, blue: 0.231)
        ctx.fill(Path(ellipseIn: CGRect(x: cx - 72, y: cy - 26, width: 46, height: 68)), with: .color(shell))
        ctx.fill(Path(ellipseIn: CGRect(x: cx + 26, y: cy - 26, width: 46, height: 68)), with: .color(shell))
        ctx.fill(Path(roundedRect: CGRect(x: cx - 60, y: cy - 32, width: 120, height: 46), cornerRadius: 20), with: .color(shell))
        ctx.fill(Path(roundedRect: CGRect(x: cx - 32, y: cy - 4, width: 64, height: 24), cornerRadius: 10), with: .color(trim))
        // Touchpad with blue outline
        let tp = Path(roundedRect: CGRect(x: cx - 22, y: cy - 29, width: 44, height: 20), cornerRadius: 5)
        ctx.fill(tp, with: .color(.white))
        ctx.stroke(tp, with: .color(SwitchTheme.psBlue), lineWidth: 1.5)
        // Symmetric bottom sticks
        ctx.fill(Path(ellipseIn: CGRect(x: cx - 26, y: cy - 1, width: 18, height: 18)), with: .color(SwitchTheme.ink))
        ctx.fill(Path(ellipseIn: CGRect(x: cx + 8, y: cy - 1, width: 18, height: 18)), with: .color(SwitchTheme.ink))
        // Geometric face buttons
        for (dx, dy, c) in [(44.0, -20.0, SwitchTheme.mint), (44.0, -6.0, SwitchTheme.psBlue), (37.0, -13.0, SwitchTheme.purple), (51.0, -13.0, SwitchTheme.coral)] {
            ctx.stroke(Path(ellipseIn: CGRect(x: cx + dx - 3.5, y: cy + dy - 3.5, width: 7, height: 7)), with: .color(c), lineWidth: 1.5)
        }
    }

    private func drawGeneric(ctx: inout GraphicsContext, cx: CGFloat, cy: CGFloat) {
        let p = Path(roundedRect: CGRect(x: cx - 58, y: cy - 30, width: 116, height: 60), cornerRadius: 22)
        ctx.fill(p, with: .color(SwitchTheme.surfaceAlt))
        ctx.stroke(p, with: .color(SwitchTheme.border), lineWidth: 2)
        ctx.fill(Path(ellipseIn: CGRect(x: cx - 34, y: cy - 10, width: 20, height: 20)), with: .color(SwitchTheme.border))
        ctx.fill(Path(ellipseIn: CGRect(x: cx + 14, y: cy - 10, width: 20, height: 20)), with: .color(SwitchTheme.border))
    }
}

/// Original stylized fallback tile artwork when a package has no extracted icon.png.
struct SwitchFallbackGameArt: View {
    let title: String
    var body: some View {
        ZStack {
            LinearGradient(colors: [Color(red: 0.08, green: 0.24, blue: 0.32), Color(red: 0.05, green: 0.11, blue: 0.18)],
                           startPoint: .topLeading, endPoint: .bottomTrailing)
            VStack(spacing: 12) {
                Image(systemName: "gamecontroller.fill")
                    .font(.system(size: 48, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.85))
                Text(title)
                    .font(.system(.headline, design: .rounded).weight(.bold))
                    .foregroundStyle(.white)
                    .multilineTextAlignment(.center)
                    .lineLimit(2)
                    .padding(.horizontal, 14)
            }
        }
    }
}
