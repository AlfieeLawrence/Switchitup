// SwitchitupHomeUI.swift: Complete Nintendo Switch–inspired UI for Switchitup:
//   - Home Screen Library (horizontal game carousel + pure-icon dock + controller nav)
//   - Streamlined Game Page (art, active profile pills, Play/Resume, Settings link, Amiibo quick-tap)
//   - Dedicated Settings App (per-game scope + plain-English categories, RAM Limiter, Amiibo .bin, Local Play)
//   - Controllers Screen (Joy-Con pair detection, split/rejoin into 2 sideways, Xbox & PlayStation art)
// Designed for <1 GB menu RAM and ZERO CPU/GPU/RAM polling once a game is running.
import SwiftUI
import UIKit
import UniformTypeIdentifiers

enum SwitchScreen: Equatable {
    case home
    case game(SwitchGamePackage)
    case settings(titleID: String, category: SwitchSettingsCategory)
    case controllers
}

enum SwitchSettingsCategory: String, CaseIterable, Identifiable {
    case performance = "Performance & Frame Rate"
    case display = "Display & Console Mode"
    case memory = "RAM Limiter & Memory"
    case amiibo = "Amiibo Emulator"
    case localPlay = "Local Play & Nearby Switch"
    case controls = "Controllers & Touch"
    case advanced = "Cloud Saves & Storage"
    var id: String { rawValue }
}

struct SwitchitupRootView: View {
    let onLaunchGame: () -> Void
    let onResumeGame: () -> Void

    @StateObject private var library = SwitchLibraryStore()
    @StateObject private var amiibo = SwitchAmiiboStore()
    @StateObject private var controllers = SwitchControllerStore()
    @StateObject private var pad = SwitchitupPadNavigator()

    @State private var screen: SwitchScreen = .home
    @State private var focusedGameIdx: Int = 0
    @State private var focusedDockIdx: Int = -1   // -1 = carousel focused, 0..5 = dock focused
    @State private var memUsedBytes: UInt64 = 0
    @State private var memAvailBytes: UInt64 = 0
    @State private var pickingPackageFolder = false
    @State private var pickingAmiiboBin = false
    @State private var launchError: String?

    private var activeSuspendedTitleID: String? {
        guard sw_game_is_suspended() else { return nil }
        var buf = [CChar](repeating: 0, count: 64)
        return sw_active_title_id(&buf, buf.count) != 0 ? String(cString: buf) : nil
    }

    var body: some View {
        ZStack {
            SwitchTheme.bg.ignoresSafeArea()
            VStack(spacing: 0) {
                topStatusBar
                Group {
                    switch screen {
                    case .home:
                        homeCarouselView
                    case .game(let pkg):
                        gameDetailView(pkg)
                    case .settings(let tid, let cat):
                        settingsAppView(initialTitleID: tid, initialCategory: cat)
                    case .controllers:
                        controllersView
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                bottomFooterBar
            }
        }
        .foregroundStyle(SwitchTheme.ink)
        .onAppear {
            library.reload()
            amiibo.reload()
            controllers.startObserving()
            pad.start()
            refreshMemoryOnce()
        }
        .onDisappear {
            // Zero-overhead guarantee: detach every observer & release cached icons when gameplay runs
            pad.stop()
            controllers.stopObserving()
            SwitchIconCache.shared.clearAll()
        }
        .onReceive(pad.commands) { handlePadCommand($0) }
        .fileImporter(isPresented: $pickingPackageFolder, allowedContentTypes: [.folder], allowsMultipleSelection: false) { res in
            if case .success(let urls) = res, let url = urls.first {
                library.importPackageFolder(from: url)
            }
        }
        .fileImporter(isPresented: $pickingAmiiboBin, allowedContentTypes: [.data], allowsMultipleSelection: true) { res in
            if case .success(let urls) = res {
                for u in urls { amiibo.importBin(from: u) }
            }
        }
        .alert("Could Not Launch Game", isPresented: Binding(get: { launchError != nil }, set: { if !$0 { launchError = nil } })) {
            Button("OK", role: .cancel) { launchError = nil }
        } message: {
            Text(launchError ?? "")
        }
    }

    private func refreshMemoryOnce() {
        var u: UInt64 = 0, a: UInt64 = 0
        sw_memory_stats(&u, &a)
        memUsedBytes = u
        memAvailBytes = a
    }

    private func gb(_ bytes: UInt64) -> String {
        String(format: "%.2f GB", Double(bytes) / 1_073_741_824.0)
    }

    // MARK: - Top Status Bar

    private var topStatusBar: some View {
        HStack(spacing: 14) {
            HStack(spacing: 10) {
                Circle().fill(SwitchTheme.cyan).frame(width: 32, height: 32)
                    .overlay(Image(systemName: "person.fill").font(.system(size: 16)).foregroundStyle(.white))
                Text("Player").font(.system(.headline, design: .rounded).weight(.semibold))
            }
            .padding(.horizontal, 12).padding(.vertical, 6)
            .background(SwitchTheme.surface, in: Capsule())
            .overlay(Capsule().stroke(SwitchTheme.border, lineWidth: 1))

            HStack(spacing: 6) {
                Circle().fill(SwitchTheme.coral).frame(width: 10, height: 10)
                Circle().fill(SwitchTheme.cyan).frame(width: 10, height: 10)
                Text("Switchitup").font(.system(.subheadline, design: .rounded).weight(.bold))
            }
            .padding(.horizontal, 12).padding(.vertical, 7)
            .background(SwitchTheme.surfaceAlt, in: Capsule())

            Spacer()

            // Live RAM pill (updated on screen transitions — zero background polling during play)
            HStack(spacing: 8) {
                Circle().fill(SwitchTheme.mint).frame(width: 9, height: 9)
                Text("RAM \(gb(memUsedBytes)) • Free \(gb(memAvailBytes))")
                    .font(.system(.footnote, design: .rounded).weight(.semibold))
                    .lineLimit(1)
            }
            .padding(.horizontal, 14).padding(.vertical, 8)
            .background(SwitchTheme.surface, in: Capsule())
            .overlay(Capsule().stroke(SwitchTheme.border, lineWidth: 1))

            Text(Date(), style: .time)
                .font(.system(.headline, design: .rounded).weight(.semibold))
                .monospacedDigit()
        }
        .padding(.horizontal, 28).padding(.top, 18).padding(.bottom, 12)
    }

    // MARK: - Home Screen Library (Carousel + Pure-Icon Dock)

    private var homeCarouselView: some View {
        VStack(spacing: 22) {
            if let banner = library.statusBanner {
                HStack {
                    Image(systemName: "checkmark.circle.fill").foregroundStyle(SwitchTheme.mint)
                    Text(banner).font(.subheadline.weight(.medium))
                    Spacer()
                    Button("Dismiss") { library.statusBanner = nil }.font(.footnote.weight(.semibold))
                }
                .padding(.horizontal, 16).padding(.vertical, 10)
                .background(SwitchTheme.surface, in: RoundedRectangle(cornerRadius: 14))
                .overlay(RoundedRectangle(cornerRadius: 14).stroke(SwitchTheme.border, lineWidth: 1))
                .padding(.horizontal, 32)
            }

            Spacer(minLength: 4)

            // Focused title header
            HStack(spacing: 12) {
                if focusedGameIdx < library.games.count {
                    let g = library.games[focusedGameIdx]
                    Text(g.name)
                        .font(.system(.title, design: .rounded).weight(.bold))
                        .foregroundStyle(SwitchTheme.cyanDeep)
                        .lineLimit(1)
                    if activeSuspendedTitleID == g.titleID {
                        Text("SUSPENDED")
                            .font(.caption.weight(.bold))
                            .foregroundStyle(SwitchTheme.cyanDeep)
                            .padding(.horizontal, 10).padding(.vertical, 4)
                            .background(SwitchTheme.cyan.opacity(0.15), in: Capsule())
                            .overlay(Capsule().stroke(SwitchTheme.cyan, lineWidth: 1))
                    }
                } else {
                    Text("Import Game or Update Package (.swpkg / .swupd)")
                        .font(.system(.title2, design: .rounded).weight(.bold))
                        .foregroundStyle(SwitchTheme.muted)
                }
                Spacer()
            }
            .padding(.horizontal, 44)

            // Horizontal Game Carousel (controller-scrollable)
            ScrollViewReader { proxy in
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 24) {
                        ForEach(Array(library.games.enumerated()), id: \.offset) { idx, pkg in
                            let isFocused = (focusedDockIdx == -1 && focusedGameIdx == idx)
                            Button {
                                focusedGameIdx = idx
                                focusedDockIdx = -1
                                screen = .game(pkg)
                            } label: {
                                gameTileCard(pkg: pkg, focused: isFocused)
                            }
                            .buttonStyle(.plain)
                            .id("game_\(idx)")
                        }

                        // Import Game / Update tile
                        let importIdx = library.games.count
                        let importFocused = (focusedDockIdx == -1 && focusedGameIdx == importIdx)
                        Button { pickingPackageFolder = true } label: {
                            VStack(spacing: 12) {
                                Circle().fill(SwitchTheme.surfaceAlt).frame(width: 60, height: 60)
                                    .overlay(Image(systemName: "plus").font(.system(size: 26, weight: .bold)).foregroundStyle(SwitchTheme.muted))
                                Text("Import Game / Update")
                                    .font(.system(.callout, design: .rounded).weight(.semibold))
                                    .foregroundStyle(SwitchTheme.muted)
                                Text(".swpkg or .swupd")
                                    .font(.caption)
                                    .foregroundStyle(SwitchTheme.muted.opacity(0.8))
                            }
                            .frame(width: 240, height: 240)
                            .background(SwitchTheme.surface, in: RoundedRectangle(cornerRadius: 24, style: .continuous))
                            .overlay(RoundedRectangle(cornerRadius: 24, style: .continuous)
                                .stroke(importFocused ? SwitchTheme.cyan : SwitchTheme.border, lineWidth: importFocused ? 5 : 1.5))
                        }
                        .buttonStyle(.plain)
                        .id("game_\(importIdx)")
                    }
                    .padding(.horizontal, 44)
                    .padding(.vertical, 12)
                }
                .onChange(of: focusedGameIdx) { _, newIdx in
                    withAnimation(.easeOut(duration: 0.18)) { proxy.scrollTo("game_\(newIdx)", anchor: .center) }
                }
            }

            // Floating Switch-style Dock — PURE ICONS inside circles (zero abbreviated text!)
            dockBar
            Spacer(minLength: 8)
        }
    }

    private func gameTileCard(pkg: SwitchGamePackage, focused: Bool) -> some View {
        ZStack(alignment: .bottomLeading) {
            if let uiImg = SwitchIconCache.shared.image(at: pkg.iconURL, maxPixelSize: 384) {
                Image(uiImage: uiImg)
                    .resizable()
                    .interpolation(.high)
                    .scaledToFill()
                    .frame(width: 240, height: 240)
                    .clipped()
            } else {
                SwitchFallbackGameArt(title: pkg.name)
                    .frame(width: 240, height: 240)
            }
            LinearGradient(colors: [.clear, .black.opacity(0.78)], startPoint: .center, endPoint: .bottom)
            VStack(alignment: .leading, spacing: 2) {
                Text(pkg.name)
                    .font(.system(.headline, design: .rounded).weight(.bold))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                Text("Ver. \(pkg.version)")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.white.opacity(0.85))
            }
            .padding(14)
        }
        .frame(width: 240, height: 240)
        .clipShape(RoundedRectangle(cornerRadius: 24, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 24, style: .continuous)
                .stroke(focused ? SwitchTheme.cyan : SwitchTheme.border.opacity(0.6), lineWidth: focused ? 5 : 1)
        )
        .shadow(color: .black.opacity(focused ? 0.18 : 0.08), radius: focused ? 16 : 8, y: focused ? 8 : 4)
        .scaleEffect(focused ? 1.03 : 1.0)
    }

    private var dockItems: [(label: String, symbol: String, color: Color, action: () -> Void)] {
        let firstTID = library.games.first?.titleID ?? "GLOBAL"
        return [
            ("Library", "square.grid.2x2.fill", SwitchTheme.coral, { screen = .home; focusedDockIdx = -1 }),
            ("Amiibo", "wave.3.right.circle.fill", SwitchTheme.purple, { screen = .settings(titleID: firstTID, category: .amiibo) }),
            ("Controllers", "gamecontroller.fill", SwitchTheme.cyan, { screen = .controllers }),
            ("RAM Monitor", "memorychip.fill", SwitchTheme.mint, { screen = .settings(titleID: firstTID, category: .memory) }),
            ("Settings", "gearshape.fill", SwitchTheme.ink, { screen = .settings(titleID: firstTID, category: .performance) }),
            ("Import", "plus.circle.fill", SwitchTheme.amber, { pickingPackageFolder = true }),
        ]
    }

    private var dockBar: some View {
        HStack(spacing: 22) {
            ForEach(Array(dockItems.enumerated()), id: \.offset) { idx, item in
                let isFocused = (focusedDockIdx == idx)
                Button(action: item.action) {
                    VStack(spacing: 6) {
                        ZStack {
                            Circle()
                                .fill(idx == 0 ? item.color : SwitchTheme.surfaceAlt)
                                .frame(width: 58, height: 58)
                            Image(systemName: item.symbol)
                                .font(.system(size: 24, weight: .semibold))
                                .foregroundStyle(idx == 0 ? .white : item.color)
                        }
                        .overlay(Circle().stroke(SwitchTheme.cyan, lineWidth: isFocused ? 4 : 0).padding(-4))
                        Text(item.label)
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(isFocused ? SwitchTheme.cyanDeep : SwitchTheme.muted)
                    }
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 30).padding(.vertical, 16)
        .background(SwitchTheme.surface, in: Capsule())
        .overlay(Capsule().stroke(SwitchTheme.border, lineWidth: 1))
        .shadow(color: .black.opacity(0.08), radius: 14, y: 6)
    }

    // MARK: - Streamlined Game Page (links to Per-Game Settings App)

    private func gameDetailView(_ pkg: SwitchGamePackage) -> some View {
        let prefs = SwitchGamePrefs.load(for: pkg.titleID)
        let isSuspended = (activeSuspendedTitleID == pkg.titleID)
        return ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                Button { screen = .home } label: {
                    Label("Home Menu", systemImage: "chevron.left")
                        .font(.system(.callout, design: .rounded).weight(.semibold))
                        .padding(.horizontal, 16).padding(.vertical, 9)
                        .background(SwitchTheme.surface, in: Capsule())
                        .overlay(Capsule().stroke(SwitchTheme.border, lineWidth: 1))
                }
                .buttonStyle(.plain)

                HStack(alignment: .top, spacing: 36) {
                    VStack(spacing: 16) {
                        gameTileCard(pkg: pkg, focused: false)
                        HStack(spacing: 10) {
                            Circle().fill(SwitchTheme.mint).frame(width: 10, height: 10)
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Full-Power Gameplay Mode")
                                    .font(.footnote.weight(.bold)).foregroundStyle(Color(red: 0.02, green: 0.37, blue: 0.27))
                                Text("UI suspends & releases RAM while playing")
                                    .font(.caption).foregroundStyle(Color(red: 0.02, green: 0.47, blue: 0.34))
                            }
                        }
                        .padding(12)
                        .frame(width: 240, alignment: .leading)
                        .background(SwitchTheme.mint.opacity(0.12), in: RoundedRectangle(cornerRadius: 14))
                    }

                    VStack(alignment: .leading, spacing: 16) {
                        Text(pkg.name)
                            .font(.system(.largeTitle, design: .rounded).weight(.bold))
                        Text("\(pkg.publisher)  •  Ver. \(pkg.version)")
                            .font(.callout).foregroundStyle(SwitchTheme.muted)

                        // Read-only active profile summary pills
                        HStack(spacing: 10) {
                            summaryPill("\(prefs.fpsTarget) fps", tint: SwitchTheme.cyanDeep, bg: SwitchTheme.cyan.opacity(0.15))
                            summaryPill(prefs.opMode == "1" ? "Docked" : "Handheld", tint: SwitchTheme.ink, bg: SwitchTheme.surfaceAlt)
                            summaryPill("\(Int(round(prefs.renderScale * 100)))% Scale", tint: SwitchTheme.ink, bg: SwitchTheme.surfaceAlt)
                            summaryPill(prefs.ramLimitMB > 0 ? String(format: "RAM %.1f GB", Double(prefs.ramLimitMB) / 1024.0) : "RAM Auto",
                                        tint: Color(red: 0.02, green: 0.37, blue: 0.27), bg: SwitchTheme.mint.opacity(0.14))
                        }

                        // Primary Play / Resume button
                        Button { launchOrResume(pkg) } label: {
                            HStack(spacing: 10) {
                                Image(systemName: "play.fill").font(.system(size: 20, weight: .bold))
                                Text(isSuspended ? "Resume Game" : "Play Game")
                                    .font(.system(.title3, design: .rounded).weight(.bold))
                            }
                            .foregroundStyle(.white)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 16)
                            .background(SwitchTheme.cyan, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                        }
                        .buttonStyle(.plain)

                        // Open Dedicated Per-Game Settings App
                        Button { screen = .settings(titleID: pkg.titleID, category: .performance) } label: {
                            Label("Open Game Settings (Frame Rate, Mode, RAM, Amiibo)", systemImage: "gearshape.fill")
                                .font(.system(.callout, design: .rounded).weight(.semibold))
                                .foregroundStyle(SwitchTheme.ink)
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 14)
                                .background(SwitchTheme.surfaceAlt, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                        }
                        .buttonStyle(.plain)

                        // Compact Amiibo Quick-Tap
                        HStack(spacing: 12) {
                            Circle().fill(SwitchTheme.purple).frame(width: 40, height: 40)
                                .overlay(Image(systemName: "wave.3.right").foregroundStyle(.white))
                            VStack(alignment: .leading, spacing: 2) {
                                Text(amiibo.activeTagName.isEmpty ? (prefs.selectedAmiibo.isEmpty ? "No Amiibo Selected" : prefs.selectedAmiibo) : "On Reader: \(amiibo.activeTagName)")
                                    .font(.subheadline.weight(.semibold))
                                Text("Tap before launch or use the in-game radial wheel")
                                    .font(.caption).foregroundStyle(SwitchTheme.muted)
                            }
                            Spacer()
                            Button("Select .bin") { screen = .settings(titleID: pkg.titleID, category: .amiibo) }
                                .font(.footnote.weight(.bold))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 14).padding(.vertical, 9)
                                .background(SwitchTheme.purple, in: RoundedRectangle(cornerRadius: 12))
                                .buttonStyle(.plain)
                        }
                        .padding(14)
                        .background(SwitchTheme.bg, in: RoundedRectangle(cornerRadius: 16))
                        .overlay(RoundedRectangle(cornerRadius: 16).stroke(SwitchTheme.border, lineWidth: 1))

                        if isSuspended {
                            Button { front_ios_quit() } label: {
                                Text("Close Software (Flush Saves & Exit)")
                                    .font(.callout.weight(.semibold))
                                    .foregroundStyle(SwitchTheme.coral)
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 12)
                                    .background(SwitchTheme.coral.opacity(0.08), in: RoundedRectangle(cornerRadius: 14))
                                    .overlay(RoundedRectangle(cornerRadius: 14).stroke(SwitchTheme.coral.opacity(0.4), lineWidth: 1))
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(28)
                .background(SwitchTheme.surface, in: RoundedRectangle(cornerRadius: 28, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 28, style: .continuous).stroke(SwitchTheme.border, lineWidth: 1))
            }
            .padding(.horizontal, 36).padding(.vertical, 14)
        }
    }

    private func summaryPill(_ text: String, tint: Color, bg: Color) -> some View {
        Text(text)
            .font(.footnote.weight(.semibold))
            .foregroundStyle(tint)
            .padding(.horizontal, 12).padding(.vertical, 6)
            .background(bg, in: Capsule())
    }

    private func launchOrResume(_ pkg: SwitchGamePackage) {
        let prefs = SwitchGamePrefs.load(for: pkg.titleID)
        prefs.applyToEnvironment()

        // Release all UI resources before handing control to the game
        pad.stop()
        controllers.stopObserving()
        SwitchIconCache.shared.clearAll()

        if activeSuspendedTitleID == pkg.titleID {
            onResumeGame()
            return
        }
        if pkg.isLegacyEmbedded {
            onLaunchGame()
            return
        }
        var errBuf = [CChar](repeating: 0, count: 512)
        let ok = sw_launch_game_package(pkg.directoryURL.path, pkg.titleID, &errBuf, errBuf.count)
        if ok != 0 {
            onLaunchGame()
        } else {
            // Re-attach UI on failure
            pad.start()
            controllers.startObserving()
            launchError = String(cString: errBuf)
        }
    }

    // MARK: - Dedicated Settings App (Per-Game Scope, Plain English)

    private func settingsAppView(initialTitleID: String, initialCategory: SwitchSettingsCategory) -> some View {
        SwitchSettingsPane(
            games: library.games,
            amiibo: amiibo,
            memUsedBytes: memUsedBytes,
            memAvailBytes: memAvailBytes,
            selectedTitleID: initialTitleID,
            selectedCategory: initialCategory,
            onBack: { screen = .home },
            onPickAmiibo: { pickingAmiiboBin = true },
            onPickPackage: { pickingPackageFolder = true }
        )
    }

    // MARK: - Controllers Screen (Joy-Con Split/Rejoin + Xbox & PlayStation Art)

    private var controllersView: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                HStack {
                    Button { screen = .home } label: {
                        Label("Home", systemImage: "chevron.left")
                            .font(.system(.callout, design: .rounded).weight(.semibold))
                            .padding(.horizontal, 16).padding(.vertical, 9)
                            .background(SwitchTheme.surface, in: Capsule())
                            .overlay(Capsule().stroke(SwitchTheme.border, lineWidth: 1))
                    }
                    .buttonStyle(.plain)
                    Text("Controllers").font(.system(.title, design: .rounded).weight(.bold)).padding(.leading, 8)
                    Spacer()
                }

                // Consistent Joy-Con Pair / Split banner
                HStack(spacing: 18) {
                    VStack(alignment: .leading, spacing: 6) {
                        if controllers.pairState == 0 {
                            Text("No Joy-Con Pair Detected")
                                .font(.system(.title3, design: .rounded).weight(.bold))
                            Text("Pair two Joy-Cons over Bluetooth in iPad Settings to split them into 2 sideways controllers for local multiplayer.")
                                .font(.subheadline).foregroundStyle(SwitchTheme.muted)
                        } else if controllers.isSplit {
                            Text("Joy-Con Split Mode Active — 2 Separate Sideways Controllers")
                                .font(.system(.title3, design: .rounded).weight(.bold))
                            Text("Joy-Con (L) is Player 1 and Joy-Con (R) is Player 2 for local 2-player multiplayer (e.g. Mario Kart).")
                                .font(.subheadline).foregroundStyle(SwitchTheme.muted)
                        } else {
                            Text("Joy-Con (L) + Joy-Con (R) Joined as 1 Dual Controller")
                                .font(.system(.title3, design: .rounded).weight(.bold))
                            Text("Tap Split into 2 Sideways to turn your Joy-Con pair into two separate horizontal controllers.")
                                .font(.subheadline).foregroundStyle(SwitchTheme.muted)
                        }
                        if controllers.pairState == 2 {
                            Text("iPadOS note: iPadOS combined your Joy-Cons at the system level. Software split works immediately; for physical SL/SR rail buttons, disable Combine Joy-Cons in iPad Settings > General > Game Controller.")
                                .font(.caption.weight(.semibold)).foregroundStyle(SwitchTheme.amber)
                        }
                    }
                    Spacer()
                    if controllers.pairState != 0 {
                        Button { controllers.toggleSplit() } label: {
                            Text(controllers.isSplit ? "Rejoin as 1 Pair" : "Split into 2 Sideways")
                                .font(.system(.callout, design: .rounded).weight(.bold))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 22).padding(.vertical, 14)
                                .background(SwitchTheme.cyan, in: RoundedRectangle(cornerRadius: 16))
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(22)
                .background(SwitchTheme.surface, in: RoundedRectangle(cornerRadius: 22))
                .overlay(RoundedRectangle(cornerRadius: 22).stroke(SwitchTheme.cyan, lineWidth: 2))

                // 4-Slot Grid with Joy-Con, Xbox & PlayStation Illustrations
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 220), spacing: 18)], spacing: 18) {
                    ForEach(controllers.slots) { slot in
                        VStack(alignment: .leading, spacing: 10) {
                            HStack(spacing: 6) {
                                ForEach(0..<4, id: \.self) { dot in
                                    Circle()
                                        .fill(slot.connected && dot < slot.playerNumber ? SwitchTheme.mint : SwitchTheme.surfaceAlt)
                                        .frame(width: 8, height: 8)
                                }
                                Text("Player \(slot.playerNumber)")
                                    .font(.headline.weight(.bold))
                                    .padding(.leading, 6)
                            }
                            SwitchControllerArt(style: slot.style)
                            Text(slot.name).font(.subheadline.weight(.bold)).lineLimit(1)
                            Text(slot.connected ? "Connected • Bluetooth" : "Not Connected")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(slot.connected ? SwitchTheme.cyanDeep : SwitchTheme.muted)
                            Text(slot.batteryPct.map { "Battery \($0)% • \(slot.detail)" } ?? slot.detail)
                                .font(.caption).foregroundStyle(SwitchTheme.muted).lineLimit(2)
                        }
                        .padding(18)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(SwitchTheme.surface, in: RoundedRectangle(cornerRadius: 20))
                        .overlay(RoundedRectangle(cornerRadius: 20).stroke(slot.connected ? SwitchTheme.cyan : SwitchTheme.border, lineWidth: slot.connected ? 2 : 1))
                    }
                }
            }
            .padding(.horizontal, 36).padding(.vertical, 14)
        }
    }

    // MARK: - Bottom Controller Footer Bar

    private var bottomFooterBar: some View {
        HStack {
            HStack(spacing: 8) {
                RoundedRectangle(cornerRadius: 4).fill(SwitchTheme.cyan).frame(width: 10, height: 22)
                RoundedRectangle(cornerRadius: 4).fill(SwitchTheme.coral).frame(width: 10, height: 22)
                let connCount = controllers.slots.filter { $0.connected }.count
                Text(connCount == 0 ? "Touch Controls" : "\(connCount) \(connCount == 1 ? "Controller" : "Controllers") Connected")
                    .font(.footnote.weight(.medium)).foregroundStyle(SwitchTheme.muted)
            }
            Spacer()
            HStack(spacing: 18) {
                footerHint("B", "Back")
                footerHint("Y", "Controllers")
                footerHint("A", "Select")
            }
        }
        .padding(.horizontal, 32).padding(.vertical, 12)
        .overlay(alignment: .top) { Divider() }
    }

    private func footerHint(_ btn: String, _ label: String) -> some View {
        HStack(spacing: 6) {
            Circle().fill(SwitchTheme.ink).frame(width: 22, height: 22)
                .overlay(Text(btn).font(.caption2.weight(.bold)).foregroundStyle(.white))
            Text(label).font(.footnote.weight(.semibold))
        }
    }

    // MARK: - Full Controller Navigation Handler

    private func handlePadCommand(_ cmd: SwitchPadCommand) {
        switch screen {
        case .home:
            let totalTiles = library.games.count + 1
            switch cmd {
            case .down:
                if focusedDockIdx == -1 { focusedDockIdx = 0 }
            case .up:
                if focusedDockIdx != -1 { focusedDockIdx = -1 }
            case .right:
                if focusedDockIdx == -1 { focusedGameIdx = min(focusedGameIdx + 1, max(totalTiles - 1, 0)) }
                else { focusedDockIdx = (focusedDockIdx + 1) % dockItems.count }
            case .left:
                if focusedDockIdx == -1 { focusedGameIdx = max(focusedGameIdx - 1, 0) }
                else { focusedDockIdx = (focusedDockIdx - 1 + dockItems.count) % dockItems.count }
            case .confirm:
                if focusedDockIdx >= 0 { dockItems[focusedDockIdx].action() }
                else if focusedGameIdx < library.games.count { screen = .game(library.games[focusedGameIdx]) }
                else { pickingPackageFolder = true }
            case .secondaryY:
                screen = .controllers
            case .options, .secondaryX:
                let tid = focusedGameIdx < library.games.count ? library.games[focusedGameIdx].titleID : "GLOBAL"
                screen = .settings(titleID: tid, category: .performance)
            default: break
            }
        case .game(let pkg):
            switch cmd {
            case .back: screen = .home
            case .confirm: launchOrResume(pkg)
            case .secondaryX, .options: screen = .settings(titleID: pkg.titleID, category: .performance)
            case .secondaryY: screen = .controllers
            default: break
            }
        case .controllers:
            switch cmd {
            case .back: screen = .home
            case .secondaryX, .confirm: if controllers.pairState != 0 { controllers.toggleSplit() }
            default: break
            }
        case .settings:
            if case .back = cmd { screen = .home }
        }
    }
}

// MARK: - Dedicated Split-Pane Settings App

private struct SwitchSettingsPane: View {
    let games: [SwitchGamePackage]
    @ObservedObject var amiibo: SwitchAmiiboStore
    let memUsedBytes: UInt64
    let memAvailBytes: UInt64
    @State var selectedTitleID: String
    @State var selectedCategory: SwitchSettingsCategory
    let onBack: () -> Void
    let onPickAmiibo: () -> Void
    let onPickPackage: () -> Void

    @State private var prefs: SwitchGamePrefs = SwitchGamePrefs()

    private var selectedGameName: String {
        games.first(where: { $0.titleID == selectedTitleID })?.name ?? "Global Defaults"
    }

    private var maxSafeRamGB: Double {
        let totalGB = Double(memUsedBytes + memAvailBytes) / 1_073_741_824.0
        return max(4.0, min(14.0, floor((totalGB - 0.5) * 2.0) / 2.0))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Button(action: onBack) {
                    Label("Home", systemImage: "chevron.left")
                        .font(.system(.callout, design: .rounded).weight(.semibold))
                        .padding(.horizontal, 16).padding(.vertical, 9)
                        .background(SwitchTheme.surface, in: Capsule())
                        .overlay(Capsule().stroke(SwitchTheme.border, lineWidth: 1))
                }
                .buttonStyle(.plain)
                Text("Settings").font(.system(.title, design: .rounded).weight(.bold)).padding(.leading, 8)
                Spacer()
                Button("Reset to Tested Defaults") {
                    prefs = SwitchGamePrefs()
                    prefs.save(for: selectedTitleID)
                }
                .font(.footnote.weight(.semibold))
                .foregroundStyle(SwitchTheme.coral)
            }
            .padding(.horizontal, 32)

            HStack(alignment: .top, spacing: 20) {
                // Left sidebar: Per-Game Profile Picker + Categories
                VStack(alignment: .leading, spacing: 8) {
                    Text("GAME PROFILE").font(.caption2.weight(.bold)).foregroundStyle(SwitchTheme.muted).padding(.horizontal, 8)
                    Menu {
                        ForEach(games) { g in
                            Button(g.name) { switchScope(to: g.titleID) }
                        }
                        Button("Global Defaults") { switchScope(to: "GLOBAL") }
                    } label: {
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(selectedGameName).font(.subheadline.weight(.bold)).foregroundStyle(SwitchTheme.cyanDeep).lineLimit(1)
                                Text("Tap to switch game").font(.caption2).foregroundStyle(SwitchTheme.muted)
                            }
                            Spacer()
                            Image(systemName: "chevron.up.chevron.down").font(.caption).foregroundStyle(SwitchTheme.cyanDeep)
                        }
                        .padding(12)
                        .background(SwitchTheme.cyan.opacity(0.12), in: RoundedRectangle(cornerRadius: 12))
                        .overlay(RoundedRectangle(cornerRadius: 12).stroke(SwitchTheme.cyan, lineWidth: 1.5))
                    }

                    Divider().padding(.vertical, 4)

                    ForEach(SwitchSettingsCategory.allCases) { cat in
                        let active = (selectedCategory == cat)
                        Button { selectedCategory = cat } label: {
                            Text(cat.rawValue)
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(active ? .white : SwitchTheme.ink)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.horizontal, 14).padding(.vertical, 11)
                                .background(active ? SwitchTheme.cyan : Color.clear, in: RoundedRectangle(cornerRadius: 12))
                        }
                        .buttonStyle(.plain)
                    }
                    Spacer()
                }
                .padding(14)
                .frame(width: 260)
                .background(SwitchTheme.surface, in: RoundedRectangle(cornerRadius: 22))
                .overlay(RoundedRectangle(cornerRadius: 22).stroke(SwitchTheme.border, lineWidth: 1))

                // Right settings detail pane
                ScrollView {
                    VStack(alignment: .leading, spacing: 18) {
                        Text(selectedCategory.rawValue)
                            .font(.system(.title2, design: .rounded).weight(.bold))
                        Text("Per-game settings for \(selectedGameName)")
                            .font(.footnote).foregroundStyle(SwitchTheme.muted)
                        Divider()

                        switch selectedCategory {
                        case .performance: performanceSection
                        case .display: displaySection
                        case .memory: memorySection
                        case .amiibo: amiiboSection
                        case .localPlay: localPlaySection
                        case .controls: controlsSection
                        case .advanced: advancedSection
                        }
                    }
                    .padding(24)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(SwitchTheme.surface, in: RoundedRectangle(cornerRadius: 22))
                .overlay(RoundedRectangle(cornerRadius: 22).stroke(SwitchTheme.border, lineWidth: 1))
            }
            .padding(.horizontal, 32).padding(.bottom, 12)
        }
        .onAppear { prefs = SwitchGamePrefs.load(for: selectedTitleID) }
        .onChange(of: prefs) { _, newVal in newVal.save(for: selectedTitleID) }
    }

    private func switchScope(to tid: String) {
        selectedTitleID = tid
        prefs = SwitchGamePrefs.load(for: tid)
    }

    private var performanceSection: some View {
        VStack(alignment: .leading, spacing: 18) {
            settingRow(title: "Target Frame Rate", subtitle: "40 fps uses 120 Hz ProMotion for smooth pacing without dropping to 30 fps.") {
                Picker("Frame Rate", selection: $prefs.fpsTarget) {
                    Text("30 fps").tag("30")
                    if front_screen_max_fps() >= 120 || prefs.fpsTarget == "40" {
                        Text("40 fps").tag("40")
                    }
                    Text("60 fps").tag("60")
                }
                .pickerStyle(.segmented)
                .frame(width: 240)
            }
            Divider()
            settingRow(title: "Hold Frames When Late", subtitle: "Turn off to prevent iPadOS from downclocking the GPU and locking 60 fps games to 30 fps.") {
                Toggle("", isOn: $prefs.holdFramesWhenLate).labelsHidden()
            }
            Divider()
            settingRow(title: "Thermal Frame Cap", subtitle: "Holds 30 fps while the iPad is hot. Turn off to keep pushing 60 fps.") {
                Toggle("", isOn: $prefs.thermalCap).labelsHidden()
            }
            Divider()
            settingRow(title: "Dynamic Resolution", subtitle: "Lets the game gently scale resolution under heavy scenes to hold your target frame rate.") {
                Toggle("", isOn: $prefs.dynamicResolution).labelsHidden()
            }
            Divider()
            settingRow(title: "Frame-Rate Counter", subtitle: "Shows live frames per second in the corner during gameplay.") {
                Toggle("", isOn: $prefs.showFPS).labelsHidden()
            }
        }
    }

    private var displaySection: some View {
        VStack(alignment: .leading, spacing: 18) {
            settingRow(title: "Console Mode", subtitle: "Handheld runs lighter shaders and resolutions; Docked enables higher TV detail.") {
                Picker("Mode", selection: $prefs.opMode) {
                    Text("Handheld").tag("0")
                    Text("Docked").tag("1")
                }
                .pickerStyle(.segmented)
                .frame(width: 220)
            }
            Divider()
            settingRow(title: "Docked TV Resolution", subtitle: "Automatic caps the built-in iPad screen at 1080p to eliminate 1440p/4K docked stuttering.") {
                Picker("TV Resolution", selection: $prefs.dockedRes) {
                    Text("Auto (1080p)").tag("auto")
                    Text("720p").tag("720")
                    Text("1080p").tag("1080")
                    Text("1440p").tag("1440")
                    Text("4K").tag("2160")
                }
                .pickerStyle(.segmented)
                .frame(width: 340)
            }
            Divider()
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("Render Scale").font(.headline)
                    Spacer()
                    Text("\(Int(round(prefs.renderScale * 100)))%").font(.headline.monospacedDigit()).foregroundStyle(SwitchTheme.cyanDeep)
                }
                Slider(value: $prefs.renderScale, in: 0.50...1.00, step: 0.05)
                    .tint(SwitchTheme.cyan)
                Text("Lower render scale reduces GPU load and heat while keeping menus sharp.")
                    .font(.caption).foregroundStyle(SwitchTheme.muted)
            }
        }
    }

    private var memorySection: some View {
        let totalGB = Double(memUsedBytes + memAvailBytes) / 1_073_741_824.0
        let usedGB = Double(memUsedBytes) / 1_073_741_824.0
        let capGB = prefs.ramLimitMB > 0 ? Double(prefs.ramLimitMB) / 1024.0 : 0.0
        return VStack(alignment: .leading, spacing: 18) {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text("Live Memory Usage").font(.headline)
                    Spacer()
                    Text(String(format: "%.2f GB used  •  %.2f GB available", usedGB, Double(memAvailBytes) / 1_073_741_824.0))
                        .font(.subheadline.weight(.semibold)).foregroundStyle(SwitchTheme.cyanDeep)
                }
                GeometryReader { geo in
                    ZStack(alignment: .leading) {
                        Capsule().fill(SwitchTheme.surfaceAlt)
                        if capGB > 0 && totalGB > 0 {
                            Capsule().fill(SwitchTheme.cyan.opacity(0.35))
                                .frame(width: geo.size.width * min(1.0, capGB / totalGB))
                        }
                        if totalGB > 0 {
                            Capsule().fill(SwitchTheme.mint)
                                .frame(width: max(12, geo.size.width * min(1.0, usedGB / totalGB)))
                        }
                    }
                }
                .frame(height: 16)
            }
            Divider()
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("RAM Limiter").font(.headline)
                    Spacer()
                    Text(prefs.ramLimitMB == 0 ? "Automatic" : String(format: "%.1f GB", capGB))
                        .font(.headline.monospacedDigit()).foregroundStyle(SwitchTheme.cyanDeep)
                }
                Slider(
                    value: Binding(
                        get: { prefs.ramLimitMB == 0 ? 0.0 : Double(prefs.ramLimitMB) / 1024.0 },
                        set: { v in prefs.ramLimitMB = v < 2.0 ? 0 : Int(round(v * 2.0) * 512.0) }
                    ),
                    in: 0.0...maxSafeRamGB,
                    step: 0.5
                )
                .tint(SwitchTheme.cyan)
                Text("Sets a soft memory budget respecting your iPad's available memory. Caps shader prewarming and automatically uses sparse file-backed guest memory before iPadOS memory limits are hit.")
                    .font(.caption).foregroundStyle(SwitchTheme.muted)
            }
        }
    }

    private var amiiboSection: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Dumped Amiibo Library (.bin)").font(.headline)
                    Text("Select your own NTAG215 .bin dumps. Preloaded amiibo also appear in the in-game radial wheel.")
                        .font(.caption).foregroundStyle(SwitchTheme.muted)
                }
                Spacer()
                Button(action: onPickAmiibo) {
                    Label("Select .bin…", systemImage: "plus")
                        .font(.subheadline.weight(.bold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 16).padding(.vertical, 10)
                        .background(SwitchTheme.purple, in: RoundedRectangle(cornerRadius: 12))
                }
                .buttonStyle(.plain)
            }

            if !amiibo.note.isEmpty {
                Text(amiibo.note).font(.footnote.weight(.medium)).foregroundStyle(SwitchTheme.purple)
            }

            if amiibo.files.isEmpty {
                Text("No .bin files imported yet. Tap 'Select .bin…' to choose your dumped amiibo files.")
                    .font(.subheadline).foregroundStyle(SwitchTheme.muted)
                    .padding(16)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(SwitchTheme.bg, in: RoundedRectangle(cornerRadius: 14))
            } else {
                ForEach(amiibo.files) { f in
                    let isSelected = (prefs.selectedAmiibo == f.filename)
                    HStack(spacing: 12) {
                        Image(systemName: "wave.3.right.circle.fill")
                            .font(.title2).foregroundStyle(SwitchTheme.purple)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(f.displayName).font(.subheadline.weight(.bold))
                            Text("UID \(f.uidHex)").font(.caption.monospaced()).foregroundStyle(SwitchTheme.muted)
                        }
                        Spacer()
                        Button(isSelected ? "Selected" : "Use") {
                            prefs.selectedAmiibo = f.filename
                        }
                        .buttonStyle(.bordered)
                        .tint(isSelected ? SwitchTheme.mint : SwitchTheme.cyan)
                        Button("Tap Now") { _ = amiibo.tap(f) }
                            .buttonStyle(.borderedProminent)
                            .tint(SwitchTheme.purple)
                    }
                    .padding(12)
                    .background(SwitchTheme.bg, in: RoundedRectangle(cornerRadius: 14))
                }
            }
        }
    }

    private var localPlaySection: some View {
        VStack(alignment: .leading, spacing: 16) {
            settingRow(title: "Local Network Play (LAN)", subtitle: "Enables same-room Wi-Fi multiplayer with other Switchitup devices, official Switch LAN Play modes, or a Switch running ldn_mitm.") {
                Toggle("", isOn: $prefs.lanPlay).labelsHidden()
            }
            Divider()
            VStack(alignment: .leading, spacing: 8) {
                Text("Manual Peer IP Addresses (Optional)").font(.headline)
                TextField("e.g. 192.168.1.42", text: $prefs.lanPeers)
                    .textFieldStyle(.roundedBorder)
                Text("Same-room Wi-Fi devices are discovered automatically. Enter a Switch or iPad's local IP here if automatic discovery is blocked by your router.")
                    .font(.caption).foregroundStyle(SwitchTheme.muted)
            }
            VStack(alignment: .leading, spacing: 6) {
                Text("Nearby Nintendo Switch Compatibility Note").font(.footnote.weight(.bold))
                Text("• Stock Nintendo Switch: works for games with built-in LAN Play mode (e.g. Mario Kart 8 Deluxe LAN mode) over the same Wi-Fi. Standard Switch Local Wireless uses a proprietary Nintendo radio protocol that iPadOS does not expose.")
                    .font(.caption).foregroundStyle(SwitchTheme.muted)
                Text("• Modded Switch (CFW + ldn_mitm): interoperates directly over UDP/TCP port 11452 for Local Wireless games (Pokémon battles/trades, Mario Kart Wireless Play).")
                    .font(.caption).foregroundStyle(SwitchTheme.muted)
            }
            .padding(14)
            .background(SwitchTheme.bg, in: RoundedRectangle(cornerRadius: 14))
        }
    }

    private var controlsSection: some View {
        VStack(alignment: .leading, spacing: 18) {
            settingRow(title: "Controller Vibration", subtitle: "Rumble feedback on Joy-Con, Xbox, and PlayStation controllers.") {
                Toggle("", isOn: $prefs.rumble).labelsHidden()
            }
            Divider()
            settingRow(title: "Touch Button Haptics", subtitle: "Short tactile feedback when pressing virtual on-screen controls.") {
                Toggle("", isOn: $prefs.touchHaptics).labelsHidden()
            }
            Divider()
            settingRow(title: "Mute Game Audio", subtitle: "Silences game sound without changing iPad system volume.") {
                Toggle("", isOn: $prefs.muteAudio).labelsHidden()
            }
        }
    }

    private var advancedSection: some View {
        VStack(alignment: .leading, spacing: 16) {
            settingRow(title: "Import Game Update or DLC", subtitle: "Select a .swupd update/DLC folder converted on your PC. Preserves all existing saves and settings.") {
                Button("Import Update…", action: onPickPackage)
                    .buttonStyle(.borderedProminent)
                    .tint(SwitchTheme.cyan)
            }
            Divider()
            Text("Saves are stored per game under Files > On My iPad > Switchitup > Saves/<TitleID>/ (existing Ocarina of Time saves in Documents/save/ are preserved automatically).")
                .font(.caption).foregroundStyle(SwitchTheme.muted)
        }
    }

    private func settingRow<Control: View>(title: String, subtitle: String, @ViewBuilder control: () -> Control) -> some View {
        HStack(alignment: .center, spacing: 16) {
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(.headline)
                Text(subtitle).font(.caption).foregroundStyle(SwitchTheme.muted)
            }
            Spacer()
            control()
        }
    }
}
