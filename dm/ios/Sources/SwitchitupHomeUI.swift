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
    case amiibo
    case controllers
}

enum SwitchSettingsCategory: String, CaseIterable, Identifiable {
    case performance = "Performance & Frame Rate"
    case display = "Display & Console Mode"
    case memory = "RAM Limiter & Memory"
    case localPlay = "Local Play & Nearby Switch"
    case controls = "Controllers & Touch"
    case advanced = "Saves & Storage Location"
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
    @AppStorage("sw.ui.theme") private var themeMode: String = "light"
    @State private var pickingAmiiboBin = false
    @State private var pickingSavesFolder = false
    @State private var pickingMoveSavesFolder = false
    @State private var storageBanner: String?
    @State private var showPowerMenu: Bool = false
    @State private var launchError: String?
    @State private var userPickerPkg: SwitchGamePackage?
    @State private var controllersScrollIdx: Int = 0
    @State private var editingPadStyle: SwitchPadStyle? = nil
    @State private var editingPadName: String = ""
    @State private var kbdTitle: String = ""
    @State private var kbdSubtitle: String = ""
    @State private var kbdPlaceholder: String = ""
    @State private var kbdInitial: String = ""
    @State private var kbdOnDone: ((String) -> Void)? = nil
    @State private var showMenuKeyboard: Bool = false

    private var hasModalOverlay: Bool {
        showPowerMenu || userPickerPkg != nil || editingPadStyle != nil || showMenuKeyboard
    }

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
                    case .amiibo:
                        amiiboAppView
                    case .controllers:
                        controllersView
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                bottomFooterBar
            }
            if let pkg = userPickerPkg {
                SwitchUserSelectorOverlay(
                    pkg: pkg,
                    pad: pad,
                    onCancel: { userPickerPkg = nil },
                    onStart: { primarySlot, coopSlot in
                        userPickerPkg = nil
                        sw_prepare_save_env_for_title(pkg.titleID)
                        sw_set_selected_users(Int32(primarySlot + 1), Int32(coopSlot >= 0 ? coopSlot + 1 : 0))
                        launchOrResume(pkg)
                    }
                )
                .transition(.opacity)
            }
            if showPowerMenu {
                SwitchPowerMenuOverlay(
                    pad: pad,
                    hasRunningGame: activeSuspendedTitleID != nil,
                    onCancel: { showPowerMenu = false },
                    onShutdown: {
                        showPowerMenu = false
                        sw_shutdown_app()
                    }
                )
                .transition(.opacity)
            }
            if let style = editingPadStyle {
                SwitchControllerConfigOverlay(
                    style: style,
                    controllerName: editingPadName,
                    pad: pad,
                    onClose: { editingPadStyle = nil }
                )
                .transition(.opacity)
            }
            if showMenuKeyboard {
                SwitchOnScreenKeyboardOverlay(
                    title: kbdTitle,
                    subtitle: kbdSubtitle,
                    placeholder: kbdPlaceholder,
                    initialText: kbdInitial,
                    maxChars: 128,
                    pad: pad,
                    onCancel: { showMenuKeyboard = false },
                    onDone: { val in
                        showMenuKeyboard = false
                        kbdOnDone?(val)
                    }
                )
                .transition(.opacity)
            }
        }
        .preferredColorScheme(themeMode == "dark" ? .dark : (themeMode == "light" ? .light : nil))
        .foregroundStyle(SwitchTheme.ink)
        .onAppear {
            SwitchTheme.applyWindowTheme(themeMode)
            library.reload()
            amiibo.reload()
            controllers.startObserving()
            pad.start()
            refreshMemoryOnce()
        }
        .onChange(of: themeMode) { _, newTheme in
            SwitchTheme.applyWindowTheme(newTheme)
        }
        .onDisappear {
            // Zero-overhead guarantee: detach every observer & release cached icons when gameplay runs
            pad.stop()
            controllers.stopObserving()
            SwitchIconCache.shared.clearAll()
        }
        .onReceive(pad.commands) { handlePadCommand($0) }
        .onChange(of: pickingPackageFolder) { _, open in
            if open {
                SwitchImportBrowser.showCancel { pickingPackageFolder = false }
            } else {
                SwitchImportBrowser.hideCancel()
            }
        }
        .fileImporter(isPresented: $pickingPackageFolder, allowedContentTypes: [.folder], allowsMultipleSelection: false) { res in
            if case .success(let urls) = res, let url = urls.first {
                library.importPackageFolder(from: url)
            }
        }
        .fileImporter(isPresented: $pickingSavesFolder, allowedContentTypes: [.folder], allowsMultipleSelection: false) { res in
            if case .success(let urls) = res, let url = urls.first {
                _ = url.startAccessingSecurityScopedResource()
                sw_set_saves_root(url.path)
                storageBanner = "Saves location updated to: \(url.lastPathComponent)"
            }
        }
        .fileImporter(isPresented: $pickingMoveSavesFolder, allowedContentTypes: [.folder], allowsMultipleSelection: false) { res in
            if case .success(let urls) = res, let url = urls.first {
                _ = url.startAccessingSecurityScopedResource()
                do {
                    let src = SwitchLibraryStore.activeSavesRootURL
                    let count = try library.safeMoveDirectory(from: src, to: url)
                    sw_set_saves_root(url.path)
                    storageBanner = "Safely moved & verified \(count) save file(s) to \(url.lastPathComponent)."
                } catch {
                    storageBanner = "Safe move aborted (original saves untouched): \(error.localizedDescription)"
                }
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
        ZStack(alignment: .bottom) {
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

            // Reserve room so the carousel does not sit under the dock pinned to the bottom.
            Color.clear.frame(height: 118)
        }
        // Pin the pill dock to the bottom of the home area, just above the footer.
        // A spacer under the dock previously shared leftover height and kept it higher.
        dockBar
            .padding(.bottom, 2)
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
        let isDark = (themeMode == "dark")
        return [
            ("Amiibo", "wave.3.right.circle.fill", SwitchTheme.purple, { screen = .amiibo }),
            ("Controllers", "gamecontroller.fill", SwitchTheme.cyan, { screen = .controllers }),
            ("Settings", "gearshape.fill", SwitchTheme.ink, { screen = .settings(titleID: firstTID, category: .performance) }),
            ("Import", "plus.circle.fill", SwitchTheme.amber, { pickingPackageFolder = true }),
            (isDark ? "Light" : "Dark", isDark ? "sun.max.fill" : "moon.fill", isDark ? SwitchTheme.amber : SwitchTheme.psBlue, { themeMode = isDark ? "light" : "dark" }),
            ("Power", "power", SwitchTheme.coral, { showPowerMenu = true }),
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
                                .fill(SwitchTheme.surfaceAlt)
                                .frame(width: 58, height: 58)
                            Image(systemName: item.symbol)
                                .font(.system(size: 24, weight: .semibold))
                                .foregroundStyle(item.color)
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
                        Button { requestPlayOrResume(pkg) } label: {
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
                            Button("Open Amiibo App") { screen = .amiibo }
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

    private func requestPlayOrResume(_ pkg: SwitchGamePackage) {
        if activeSuspendedTitleID == pkg.titleID {
            launchOrResume(pkg)
            return
        }
        sw_prepare_save_env_for_title(pkg.titleID)
        userPickerPkg = pkg
    }

    private func launchOrResume(_ pkg: SwitchGamePackage) {
        library.recordGamePlayed(pkg.titleID)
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
            pad: pad,
            amiibo: amiibo,
            memUsedBytes: memUsedBytes,
            memAvailBytes: memAvailBytes,
            selectedTitleID: initialTitleID,
            selectedCategory: initialCategory,
            onBack: { screen = .home },
            onPickPackage: { pickingPackageFolder = true },
            onChooseSavesFolder: { pickingSavesFolder = true },
            onMoveSavesFolder: { pickingMoveSavesFolder = true },
            onOpenControllers: { screen = .controllers },
            onOpenKeyboard: { title, sub, placeholder, initial, done in
                kbdTitle = title
                kbdSubtitle = sub
                kbdPlaceholder = placeholder
                kbdInitial = initial
                kbdOnDone = done
                showMenuKeyboard = true
            },
            isOverlayActive: hasModalOverlay,
            storageBanner: storageBanner
        )
    }

    // MARK: - Dedicated Amiibo App (Standalone Manager for Preloaded & Imported .bin Files)

    private var amiiboAppView: some View {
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
                    Text("Amiibo").font(.system(.title, design: .rounded).weight(.bold)).padding(.leading, 8)
                    Spacer()
                    Button { pickingAmiiboBin = true } label: {
                        Label("Import .bin…", systemImage: "plus.circle.fill")
                            .font(.subheadline.weight(.bold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 18).padding(.vertical, 10)
                            .background(SwitchTheme.purple, in: Capsule())
                    }
                    .buttonStyle(.plain)
                }

                HStack(spacing: 16) {
                    Circle().fill(SwitchTheme.purple.opacity(0.16)).frame(width: 54, height: 54)
                        .overlay(Image(systemName: "wave.3.right.circle.fill").font(.system(size: 28)).foregroundStyle(SwitchTheme.purple))
                    VStack(alignment: .leading, spacing: 4) {
                        Text(amiibo.activeTagName.isEmpty ? "Virtual NFC Reader Ready" : "Preloaded on Reader: \(amiibo.activeTagName)")
                            .font(.headline.weight(.bold))
                        Text(amiibo.note.isEmpty ? "Tap any .bin amiibo below to preload it before launch or scan it mid-game from the Quick Menu." : amiibo.note)
                            .font(.caption).foregroundStyle(SwitchTheme.muted)
                    }
                    Spacer()
                    if !amiibo.activeTagName.isEmpty {
                        Button("Remove Tag") { amiibo.removeActive() }
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(SwitchTheme.coral)
                            .padding(.horizontal, 14).padding(.vertical, 8)
                            .background(SwitchTheme.coral.opacity(0.10), in: Capsule())
                    }
                }
                .padding(18)
                .background(SwitchTheme.surface, in: RoundedRectangle(cornerRadius: 20))
                .overlay(RoundedRectangle(cornerRadius: 20).stroke(SwitchTheme.purple.opacity(0.35), lineWidth: 1.5))

                if amiibo.files.isEmpty {
                    VStack(spacing: 12) {
                        Image(systemName: "tray").font(.system(size: 36)).foregroundStyle(SwitchTheme.muted)
                        Text("No Amiibo .bin Files Yet").font(.headline)
                        Text("Tap 'Import .bin…' to add your own legally dumped NTAG215 .bin files. They are stored in Documents/amiibo/.")
                            .font(.subheadline).foregroundStyle(SwitchTheme.muted).multilineTextAlignment(.center)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(36)
                    .background(SwitchTheme.surface, in: RoundedRectangle(cornerRadius: 22))
                    .overlay(RoundedRectangle(cornerRadius: 22).stroke(SwitchTheme.border, lineWidth: 1))
                } else {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 250), spacing: 14)], spacing: 14) {
                        ForEach(amiibo.files) { f in
                            let isPreloaded = (amiibo.activeTagName == f.displayName)
                            VStack(alignment: .leading, spacing: 10) {
                                HStack {
                                    Circle().fill(SwitchTheme.purple.opacity(0.18)).frame(width: 40, height: 40)
                                        .overlay(Image(systemName: "person.crop.circle.fill").font(.system(size: 22)).foregroundStyle(SwitchTheme.purple))
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(f.displayName).font(.subheadline.weight(.bold)).lineLimit(1)
                                        Text("UID \(f.uidHex)").font(.caption2.monospaced()).foregroundStyle(SwitchTheme.muted)
                                    }
                                    Spacer()
                                }
                                HStack(spacing: 8) {
                                    Button(isPreloaded ? "Preloaded ✓" : "Preload / Tap") { _ = amiibo.tap(f) }
                                        .font(.caption.weight(.bold))
                                        .foregroundStyle(.white)
                                        .padding(.horizontal, 14).padding(.vertical, 8)
                                        .background(isPreloaded ? SwitchTheme.mint : SwitchTheme.purple, in: Capsule())
                                    Spacer()
                                    Button { try? FileManager.default.removeItem(at: f.url); amiibo.reload() } label: {
                                        Image(systemName: "trash").font(.caption.weight(.bold)).foregroundStyle(SwitchTheme.coral)
                                            .padding(8).background(SwitchTheme.coral.opacity(0.10), in: Circle())
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                            .padding(16)
                            .background(SwitchTheme.surface, in: RoundedRectangle(cornerRadius: 18))
                            .overlay(RoundedRectangle(cornerRadius: 18).stroke(isPreloaded ? SwitchTheme.purple : SwitchTheme.border, lineWidth: isPreloaded ? 2 : 1))
                        }
                    }
                }
            }
            .padding(.horizontal, 36).padding(.vertical, 14)
        }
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
                        Button { controllers.toggleSplit(); pad.reattachAll() } label: {
                            Text(controllers.isSplit ? "Rejoin as 1 Pair (X)" : "Split into 2 Sideways (X)")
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

                Text("Select any controller (A or tap) to remap buttons & invert sticks individually. Split Joy-Cons are configured separately.")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(SwitchTheme.muted)

                // 4-Slot Grid with Joy-Con, Xbox & PlayStation Illustrations
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 220), spacing: 18)], spacing: 18) {
                    ForEach(Array(controllers.slots.enumerated()), id: \.element.id) { idx, slot in
                        let isFocused = (controllersScrollIdx == idx)
                        Button {
                            controllersScrollIdx = idx
                            if slot.connected {
                                editingPadStyle = slot.style
                                editingPadName = "Player \(slot.playerNumber) — \(slot.name)"
                            }
                        } label: {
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
                                    Spacer()
                                    if slot.connected {
                                        Image(systemName: "slider.horizontal.3")
                                            .font(.caption.weight(.bold))
                                            .foregroundStyle(SwitchTheme.cyanDeep)
                                    }
                                }
                                SwitchControllerArt(style: slot.style)
                                Text(slot.name).font(.subheadline.weight(.bold)).lineLimit(1)
                                Text(slot.connected ? "Connected • Press A to Remap / Invert" : "Not Connected")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(slot.connected ? SwitchTheme.cyanDeep : SwitchTheme.muted)
                                Text(slot.batteryPct.map { "Battery \($0)% • \(slot.detail)" } ?? slot.detail)
                                    .font(.caption).foregroundStyle(SwitchTheme.muted).lineLimit(2)
                            }
                            .padding(18)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(isFocused ? SwitchTheme.cyan.opacity(0.08) : SwitchTheme.surface, in: RoundedRectangle(cornerRadius: 20))
                            .overlay(
                                RoundedRectangle(cornerRadius: 20)
                                    .stroke(isFocused ? SwitchTheme.cyan : (slot.connected ? SwitchTheme.cyan.opacity(0.45) : SwitchTheme.border), lineWidth: isFocused ? 3 : 1)
                            )
                        }
                        .buttonStyle(.plain)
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
                .overlay(Text(btn).font(.caption2.weight(.bold)).foregroundStyle(SwitchTheme.bg))
            Text(label).font(.footnote.weight(.semibold))
        }
    }

    // MARK: - Full Controller Navigation Handler

    private func handlePadCommand(_ cmd: SwitchPadCommand) {
        if case .screenshot = cmd {
            front_screenshot_take()
            return
        }
        if pickingPackageFolder {
            if case .back = cmd {
                pickingPackageFolder = false
                SwitchImportBrowser.dismissPresentedPicker()
                SwitchImportBrowser.hideCancel()
            }
            return
        }
        if case .home = cmd {
            userPickerPkg = nil
            editingPadStyle = nil
            showMenuKeyboard = false
            showPowerMenu = false
            screen = .home
            return
        }
        if hasModalOverlay { return }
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
            case .confirm: requestPlayOrResume(pkg)
            case .secondaryX, .options: screen = .settings(titleID: pkg.titleID, category: .performance)
            case .secondaryY: screen = .controllers
            default: break
            }
        case .amiibo:
            if case .back = cmd { screen = .home }
            else if case .secondaryY = cmd { pickingAmiiboBin = true }
            else if case .confirm = cmd, let first = amiibo.files.first { _ = amiibo.tap(first) }
        case .controllers:
            switch cmd {
            case .back: screen = .home
            case .up, .left: controllersScrollIdx = max(0, controllersScrollIdx - 1)
            case .down, .right: controllersScrollIdx = min(max(0, controllers.slots.count - 1), controllersScrollIdx + 1)
            case .secondaryX:
                if controllers.pairState != 0 {
                    controllers.toggleSplit()
                    pad.reattachAll()
                }
            case .confirm:
                if controllersScrollIdx < controllers.slots.count {
                    let slot = controllers.slots[controllersScrollIdx]
                    if slot.connected {
                        editingPadStyle = slot.style
                        editingPadName = "Player \(slot.playerNumber) — \(slot.name)"
                    } else if controllers.pairState != 0 {
                        controllers.toggleSplit()
                        pad.reattachAll()
                    }
                }
            default: break
            }
        case .settings:
            break
        }
    }
}

// MARK: - Dedicated Split-Pane Settings App

private struct SwitchSettingsPane: View {
    let games: [SwitchGamePackage]
    @ObservedObject var pad: SwitchitupPadNavigator
    @ObservedObject var amiibo: SwitchAmiiboStore
    @State private var focusInDetail: Bool = false
    @State private var focusedRow: Int = 0
    @State private var scrollAnchorID: String = "srow_0"
    let memUsedBytes: UInt64
    let memAvailBytes: UInt64
    @State var selectedTitleID: String
    @State var selectedCategory: SwitchSettingsCategory
    let onBack: () -> Void
    @AppStorage("sw.ui.theme") private var themeMode: String = "light"
    let onPickPackage: () -> Void
    let onChooseSavesFolder: () -> Void
    let onMoveSavesFolder: () -> Void
    let onOpenControllers: () -> Void
    let onOpenKeyboard: (_ title: String, _ subtitle: String, _ placeholder: String, _ initial: String, _ onDone: @escaping (String) -> Void) -> Void
    let isOverlayActive: Bool
    let storageBanner: String?

    @State private var prefs: SwitchGamePrefs = SwitchGamePrefs()

    private static let deadzoneOptions: [(String, String)] = [
        ("default", "Default"), ("0", "Off"), ("5", "5%"), ("10", "10%"), ("15", "15%"),
        ("20", "20%"), ("25", "25%"), ("30", "30%"), ("40", "40%"), ("50", "50%")
    ]
    private static let shaderLimitOptions: [(String, String)] = [
        ("0", "No limit"), ("3000", "3,000"), ("6000", "6,000"),
        ("12000", "12,000"), ("20000", "20,000"), ("30000", "30,000")
    ]
    private static let languageOptions: [(String, String)] = [
        ("en-US", "English (US)"), ("en-GB", "English (UK)"), ("ja", "Japanese"),
        ("fr", "French"), ("de", "German"), ("es", "Spanish"), ("it", "Italian"),
        ("nl", "Dutch"), ("pt", "Portuguese"), ("ru", "Russian"), ("ko", "Korean"),
        ("zh-Hans", "Chinese (Simplified)"), ("zh-Hant", "Chinese (Traditional)")
    ]

    private var selectedGameName: String {
        games.first(where: { $0.titleID == selectedTitleID })?.name ?? "Global Defaults"
    }

    private var allScopeIDs: [String] {
        ["global"] + games.map { $0.titleID }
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
                    resetToDefaults()
                }
                .font(.footnote.weight(.semibold))
                .foregroundStyle(SwitchTheme.coral)
                .padding(.horizontal, 14).padding(.vertical, 8)
                .background(SwitchTheme.surface, in: Capsule())
                .overlay(Capsule().stroke(SwitchTheme.border, lineWidth: 1))
            }
            .padding(.horizontal, 32).padding(.top, 6)

            // Per-Game Scope Bar (L1 / R1 cycles game scope with controller)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 10) {
                    Text("Game Scope (L/R):").font(.caption.weight(.bold)).foregroundStyle(SwitchTheme.muted)
                    Button { switchScope(to: "global") } label: {
                        Text("Global Defaults")
                            .font(.footnote.weight(.bold))
                            .foregroundStyle(selectedTitleID == "global" ? .white : SwitchTheme.ink)
                            .padding(.horizontal, 14).padding(.vertical, 7)
                            .background(selectedTitleID == "global" ? SwitchTheme.cyan : SwitchTheme.surface, in: Capsule())
                            .overlay(Capsule().stroke(SwitchTheme.border, lineWidth: selectedTitleID == "global" ? 0 : 1))
                    }
                    .buttonStyle(.plain)

                    ForEach(games) { g in
                        Button { switchScope(to: g.titleID) } label: {
                            Text(g.name)
                                .font(.footnote.weight(.bold))
                                .foregroundStyle(selectedTitleID == g.titleID ? .white : SwitchTheme.ink)
                                .padding(.horizontal, 14).padding(.vertical, 7)
                                .background(selectedTitleID == g.titleID ? SwitchTheme.cyan : SwitchTheme.surface, in: Capsule())
                                .overlay(Capsule().stroke(SwitchTheme.border, lineWidth: selectedTitleID == g.titleID ? 0 : 1))
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 32)
            }

            // Split-Pane: Categories Left + Controls Right
            HStack(alignment: .top, spacing: 20) {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(SwitchSettingsCategory.allCases) { cat in
                        Button {
                            selectedCategory = cat
                            focusedRow = 0
                            scrollAnchorID = "srow_0"
                        } label: {
                            HStack {
                                RoundedRectangle(cornerRadius: 2)
                                    .fill(selectedCategory == cat ? SwitchTheme.cyan : Color.clear)
                                    .frame(width: 4, height: 22)
                                Text(cat.rawValue)
                                    .font(.system(.subheadline, design: .rounded).weight(selectedCategory == cat ? .bold : .medium))
                                    .foregroundStyle(selectedCategory == cat ? SwitchTheme.cyanDeep : SwitchTheme.ink)
                                Spacer()
                            }
                            .padding(.horizontal, 12).padding(.vertical, 11)
                            .background(selectedCategory == cat ? SwitchTheme.cyan.opacity(focusInDetail ? 0.08 : 0.16) : Color.clear, in: RoundedRectangle(cornerRadius: 12))
                        }
                        .buttonStyle(.plain)
                    }
                    Spacer()
                }
                .frame(width: 260)
                .padding(12)
                .background(SwitchTheme.surface, in: RoundedRectangle(cornerRadius: 22))
                .overlay(RoundedRectangle(cornerRadius: 22).stroke(focusInDetail ? SwitchTheme.border : SwitchTheme.cyan, lineWidth: focusInDetail ? 1 : 2))

                ScrollViewReader { scrollProxy in
                    ScrollView {
                        VStack(alignment: .leading, spacing: 14) {
                            Text(selectedCategory.rawValue)
                                .font(.system(.title2, design: .rounded).weight(.bold))
                            Text("Per-game settings for \(selectedGameName)  •  Use Up/Down, Left/Right, and A")
                                .font(.footnote).foregroundStyle(SwitchTheme.muted)
                            Divider()

                            switch selectedCategory {
                            case .performance: performanceSection
                            case .display: displaySection
                            case .memory: memorySection
                            case .localPlay: localPlaySection
                            case .controls: controlsSection
                            case .advanced: advancedSection
                            }
                        }
                        .padding(24)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(SwitchTheme.surface, in: RoundedRectangle(cornerRadius: 22))
                    .overlay(RoundedRectangle(cornerRadius: 22).stroke(focusInDetail ? SwitchTheme.cyan : SwitchTheme.border, lineWidth: focusInDetail ? 2 : 1))
                    .onChange(of: scrollAnchorID) { _, newID in
                        withAnimation(.easeOut(duration: 0.15)) { scrollProxy.scrollTo(newID, anchor: .center) }
                    }
                }
            }
            .padding(.horizontal, 32).padding(.bottom, 12)
        }
        .onAppear { prefs = SwitchGamePrefs.load(for: selectedTitleID) }
        .onChange(of: prefs) { _, newVal in newVal.save(for: selectedTitleID) }
        .onReceive(pad.commands) { cmd in
            guard !isOverlayActive else { return }
            handleSettingsPad(cmd)
        }
    }

    private func resetToDefaults() {
        prefs = SwitchGamePrefs.testedDefaults()
        prefs.save(for: selectedTitleID)
    }

    private var rowCountForCategory: Int {
        switch selectedCategory {
        case .performance: return 13
        case .display: return 13
        case .memory: return 2
        case .localPlay: return 2
        case .controls: return 12
        case .advanced: return 4
        }
    }

    private func handleSettingsPad(_ cmd: SwitchPadCommand) {
        if case .prevTab = cmd {
            let scopes = allScopeIDs
            let idx = scopes.firstIndex(of: selectedTitleID) ?? 0
            switchScope(to: scopes[(idx - 1 + scopes.count) % scopes.count])
            return
        }
        if case .nextTab = cmd {
            let scopes = allScopeIDs
            let idx = scopes.firstIndex(of: selectedTitleID) ?? 0
            switchScope(to: scopes[(idx + 1) % scopes.count])
            return
        }

        let cats = SwitchSettingsCategory.allCases
        let catIdx = cats.firstIndex(of: selectedCategory) ?? 0
        if !focusInDetail {
            switch cmd {
            case .up:
                selectedCategory = cats[(catIdx - 1 + cats.count) % cats.count]
                focusedRow = 0
                scrollAnchorID = "srow_0"
            case .down:
                selectedCategory = cats[(catIdx + 1) % cats.count]
                focusedRow = 0
                scrollAnchorID = "srow_0"
            case .right, .confirm:
                focusInDetail = true
                focusedRow = 0
                scrollAnchorID = "srow_0"
            case .back:
                onBack()
            default: break
            }
        } else {
            let maxRow = max(0, rowCountForCategory - 1)
            switch cmd {
            case .up:
                focusedRow = max(0, focusedRow - 1)
                scrollAnchorID = "srow_\(focusedRow)"
            case .down:
                focusedRow = min(maxRow, focusedRow + 1)
                scrollAnchorID = "srow_\(focusedRow)"
            case .back:
                focusInDetail = false
            case .left:
                if !nudgeFocusedControl(-1) { focusInDetail = false }
            case .right:
                _ = nudgeFocusedControl(1)
            case .confirm:
                activateFocusedSetting()
            default: break
            }
        }
    }

    private func cycleValue(_ current: String, in opts: [String], delta: Int) -> String {
        let i = opts.firstIndex(of: current) ?? 0
        return opts[(i + delta + opts.count) % opts.count]
    }

    private func nudgeFocusedControl(_ delta: Int) -> Bool {
        switch selectedCategory {
        case .performance:
            switch focusedRow {
            case 0: prefs.fpsTarget = cycleValue(prefs.fpsTarget, in: ["30", "40", "60"], delta: delta); return true
            case 9: prefs.startupShaderLimit = cycleValue(prefs.startupShaderLimit, in: Self.shaderLimitOptions.map(\.0), delta: delta); return true
            default: return false
            }
        case .display:
            switch focusedRow {
            case 0: themeMode = cycleValue(themeMode, in: ["light", "dark", "system"], delta: delta); return true
            case 1: prefs.opMode = cycleValue(prefs.opMode, in: ["0", "1"], delta: delta); return true
            case 2: prefs.dockedRes = cycleValue(prefs.dockedRes, in: ["auto", "720", "1080", "1440", "2160"], delta: delta); return true
            case 3:
                let next = max(0.50, min(1.00, ((prefs.renderScale * 20).rounded() + Double(delta)) / 20.0))
                prefs.renderScale = next
                return true
            case 4: prefs.presentUpscale = cycleValue(prefs.presentUpscale, in: ["off", "metalfx"], delta: delta); return true
            case 5: prefs.gameUpscaler = cycleValue(prefs.gameUpscaler, in: ["game", "metalfx"], delta: delta); return true
            case 6: prefs.hdrMode = cycleValue(prefs.hdrMode, in: ["0", "1", "2"], delta: delta); return true
            case 7: prefs.rotation = cycleValue(prefs.rotation, in: ["auto", "landscape", "portrait"], delta: delta); return true
            case 9:
                prefs.viewportScale = max(0.60, min(1.00, ((prefs.viewportScale * 20).rounded() + Double(delta)) / 20.0))
                return true
            case 10:
                prefs.viewportX = max(-1.00, min(1.00, ((prefs.viewportX * 4).rounded() + Double(delta)) / 4.0))
                return true
            case 11:
                prefs.viewportY = max(-1.00, min(1.00, ((prefs.viewportY * 4).rounded() + Double(delta)) / 4.0))
                return true
            case 12:
                prefs.gameLanguage = cycleValue(prefs.gameLanguage, in: Self.languageOptions.map(\.0), delta: delta)
                return true
            default: return false
            }
        case .memory:
            if focusedRow == 1 {
                let cur = prefs.ramLimitMB == 0 ? 6144 : prefs.ramLimitMB
                let next = cur + delta * 512
                prefs.ramLimitMB = next < 2048 ? 0 : min(Int(maxSafeRamGB * 1024), next)
                return true
            }
            return false
        case .controls:
            switch focusedRow {
            case 2:
                prefs.rumbleGain = max(0.0, min(16.0, ((prefs.rumbleGain * 2).rounded() + Double(delta)) / 2.0))
                return true
            case 3:
                prefs.rumbleMin = max(0.0, min(0.90, ((prefs.rumbleMin * 20).rounded() + Double(delta)) / 20.0))
                return true
            case 5:
                prefs.menuButton = cycleValue(prefs.menuButton, in: ["dim", "fade", "off"], delta: delta)
                return true
            case 8:
                prefs.deadzoneL = cycleValue(prefs.deadzoneL, in: Self.deadzoneOptions.map(\.0), delta: delta)
                return true
            case 9:
                prefs.deadzoneR = cycleValue(prefs.deadzoneR, in: Self.deadzoneOptions.map(\.0), delta: delta)
                return true
            default: return false
            }
        default:
            return false
        }
    }

    private func activateFocusedSetting() {
        switch selectedCategory {
        case .performance:
            switch focusedRow {
            case 0: prefs.fpsTarget = cycleValue(prefs.fpsTarget, in: ["30", "40", "60"], delta: 1)
            case 1: prefs.frameGen.toggle()
            case 2: prefs.holdFramesWhenLate.toggle()
            case 3: prefs.thermalCap.toggle()
            case 4: prefs.dynamicResolution.toggle()
            case 5: prefs.showFPS.toggle()
            case 6: prefs.frameBuffering.toggle()
            case 7: prefs.metal4Pipelines.toggle()
            case 8: prefs.pipelinePrebuild.toggle()
            case 9: prefs.startupShaderLimit = cycleValue(prefs.startupShaderLimit, in: Self.shaderLimitOptions.map(\.0), delta: 1)
            case 10: prefs.encodeThread.toggle()
            case 11: prefs.performanceHUD.toggle()
            case 12: resetToDefaults()
            default: break
            }
        case .display:
            switch focusedRow {
            case 0: themeMode = cycleValue(themeMode, in: ["light", "dark", "system"], delta: 1)
            case 1: prefs.opMode = (prefs.opMode == "0") ? "1" : "0"
            case 2: prefs.dockedRes = cycleValue(prefs.dockedRes, in: ["auto", "720", "1080", "1440", "2160"], delta: 1)
            case 3: _ = nudgeFocusedControl(1)
            case 4: prefs.presentUpscale = (prefs.presentUpscale == "off") ? "metalfx" : "off"
            case 5: prefs.gameUpscaler = (prefs.gameUpscaler == "game") ? "metalfx" : "game"
            case 6: prefs.hdrMode = cycleValue(prefs.hdrMode, in: ["0", "1", "2"], delta: 1)
            case 7: prefs.rotation = cycleValue(prefs.rotation, in: ["auto", "landscape", "portrait"], delta: 1)
            case 8: prefs.customViewport.toggle()
            case 9, 10, 11: _ = nudgeFocusedControl(1)
            case 12: prefs.gameLanguage = cycleValue(prefs.gameLanguage, in: Self.languageOptions.map(\.0), delta: 1)
            default: break
            }
        case .memory:
            if focusedRow == 1 { prefs.ramLimitMB = (prefs.ramLimitMB == 0) ? 6144 : 0 }
        case .localPlay:
            switch focusedRow {
            case 0: prefs.lanPlay.toggle()
            case 1:
                onOpenKeyboard(
                    "Manual Peer IP Addresses",
                    "Enter comma-separated local IP addresses (e.g. 192.168.1.42).",
                    "e.g. 192.168.1.42",
                    prefs.lanPeers
                ) { newVal in
                    prefs.lanPeers = newVal
                }
            default: break
            }
        case .controls:
            switch focusedRow {
            case 0: onOpenControllers()
            case 1: prefs.rumble.toggle()
            case 2, 3: _ = nudgeFocusedControl(1)
            case 4: prefs.touchHaptics.toggle()
            case 5: prefs.menuButton = cycleValue(prefs.menuButton, in: ["dim", "fade", "off"], delta: 1)
            case 6: prefs.pressToJoin.toggle()
            case 7: prefs.buttonsByLetter.toggle()
            case 8: prefs.deadzoneL = cycleValue(prefs.deadzoneL, in: Self.deadzoneOptions.map(\.0), delta: 1)
            case 9: prefs.deadzoneR = cycleValue(prefs.deadzoneR, in: Self.deadzoneOptions.map(\.0), delta: 1)
            case 10: prefs.switch2Pads.toggle()
            case 11: prefs.muteAudio.toggle()
            default: break
            }
        case .advanced:
            switch focusedRow {
            case 0: onChooseSavesFolder()
            case 1: onMoveSavesFolder()
            case 2: onPickPackage()
            case 3: resetToDefaults()
            default: break
            }
        }
    }

    private func switchScope(to tid: String) {
        selectedTitleID = tid
        prefs = SwitchGamePrefs.load(for: tid)
    }

    // MARK: - Settings Sections (every interactive row has sequential rowIdx 0..N-1)

    private var performanceSection: some View {
        let maxHz = front_screen_max_fps()
        let fpsSub = maxHz >= 120
            ? "40 fps uses 120 Hz ProMotion (every 3rd refresh) for smooth pacing without dropping to 30 fps."
            : "Your display is \(maxHz) Hz; 40 fps is smoothest on 120 Hz ProMotion (games without 40 fps support fall back to 30 fps)."
        return VStack(alignment: .leading, spacing: 14) {
            settingRow(title: "Target Frame Rate", rowIdx: 0, subtitle: fpsSub) {
                Picker("Frame Rate", selection: $prefs.fpsTarget) {
                    Text("30 fps").tag("30")
                    Text("40 fps").tag("40")
                    Text("60 fps").tag("60")
                }
                .pickerStyle(.segmented)
                .frame(width: 240)
            }
            Divider()
            settingRow(title: "Frame Generation", rowIdx: 1, subtitle: "Shows 60 fps while drawing 30 fps by synthesizing intermediate frames (active when Target Frame Rate is 30 fps).") {
                Toggle("", isOn: $prefs.frameGen).labelsHidden()
            }
            Divider()
            settingRow(title: "Hold Frames When Late", rowIdx: 2, subtitle: "Turn off to prevent iPadOS from downclocking the GPU and locking 60 fps games to 30 fps.") {
                Toggle("", isOn: $prefs.holdFramesWhenLate).labelsHidden()
            }
            Divider()
            settingRow(title: "Thermal Frame Cap", rowIdx: 3, subtitle: "Holds 30 fps while the iPad is hot. Turn off to keep pushing 60 fps.") {
                Toggle("", isOn: $prefs.thermalCap).labelsHidden()
            }
            Divider()
            settingRow(title: "Dynamic Resolution", rowIdx: 4, subtitle: "Lets the game lower its resolution under heavy scenes to hold your target frame rate.") {
                Toggle("", isOn: $prefs.dynamicResolution).labelsHidden()
            }
            Divider()
            settingRow(title: "Frame-Rate Counter", rowIdx: 5, subtitle: "Shows live frames per second in the corner during gameplay.") {
                Toggle("", isOn: $prefs.showFPS).labelsHidden()
            }
            Divider()
            settingRow(title: "Frame Buffering", rowIdx: 6, subtitle: "Enables swapchain snapshots (up to one frame more display latency).") {
                Toggle("", isOn: $prefs.frameBuffering).labelsHidden()
            }
            Divider()
            settingRow(title: "Metal 4 Pipelines", rowIdx: 7, subtitle: "Keeps a compiled Metal 4 pipeline archive; uses more memory for smoother play.") {
                Toggle("", isOn: $prefs.metal4Pipelines).labelsHidden()
            }
            Divider()
            settingRow(title: "Pipeline Prebuild", rowIdx: 8, subtitle: "Prebuilds Metal 4 pipelines on first start to reduce in-game shader stutter.") {
                Toggle("", isOn: $prefs.pipelinePrebuild).labelsHidden()
            }
            Divider()
            settingRow(title: "Startup Shader Limit", rowIdx: 9, subtitle: "Caps how many shaders prepare before the first frame. Lower values save startup time and memory.") {
                Picker("Startup Shader Limit", selection: $prefs.startupShaderLimit) {
                    ForEach(Self.shaderLimitOptions, id: \.0) { opt in
                        Text(opt.1).tag(opt.0)
                    }
                }
                .pickerStyle(.menu)
            }
            Divider()
            settingRow(title: "Encode Thread", rowIdx: 10, subtitle: "Runs GPU command encoding on a dedicated background thread.") {
                Toggle("", isOn: $prefs.encodeThread).labelsHidden()
            }
            Divider()
            settingRow(title: "Performance HUD", rowIdx: 11, subtitle: "Displays Apple's Metal Performance HUD overlay during gameplay.") {
                Toggle("", isOn: $prefs.performanceHUD).labelsHidden()
            }
            Divider()
            Button(action: resetToDefaults) {
                Label("Reset to Tested Defaults", systemImage: "arrow.counterclockwise")
                    .font(.subheadline.weight(.bold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 18).padding(.vertical, 11)
                    .background(SwitchTheme.coral, in: Capsule())
                    .overlay(Capsule().stroke(focusInDetail && focusedRow == 12 ? SwitchTheme.cyan : Color.clear, lineWidth: 3))
            }
            .buttonStyle(.plain)
            .id("srow_12")
        }
    }

    private var displaySection: some View {
        VStack(alignment: .leading, spacing: 14) {
            settingRow(title: "Menu Appearance (Theme)", rowIdx: 0, subtitle: "Switch between Basic White (Light), Basic Black (Dark), or iPadOS System appearance.") {
                Picker("Theme", selection: $themeMode) {
                    Text("Light").tag("light")
                    Text("Dark").tag("dark")
                    Text("System").tag("system")
                }
                .pickerStyle(.segmented)
                .frame(width: 240)
            }
            Divider()
            settingRow(title: "Console Mode", rowIdx: 1, subtitle: "Handheld runs lighter shaders and resolutions; Docked enables higher TV detail.") {
                Picker("Mode", selection: $prefs.opMode) {
                    Text("Handheld").tag("0")
                    Text("Docked").tag("1")
                }
                .pickerStyle(.segmented)
                .frame(width: 220)
            }
            Divider()
            settingRow(title: "Docked TV Resolution", rowIdx: 2, subtitle: "Automatic caps the built-in iPad screen at 1080p to avoid 1440p/4K docked stuttering.") {
                Picker("TV Resolution", selection: $prefs.dockedRes) {
                    Text("Auto").tag("auto")
                    Text("720p").tag("720")
                    Text("1080p").tag("1080")
                    Text("1440p").tag("1440")
                    Text("4K").tag("2160")
                }
                .pickerStyle(.segmented)
                .frame(width: 320)
            }
            Divider()
            sliderRow(rowIdx: 3, title: "Render Scale", valueText: "\(Int(round(prefs.renderScale * 100)))%", subtitle: "Lower render scale reduces GPU load and heat while keeping menus sharp.") {
                Slider(value: $prefs.renderScale, in: 0.50...1.00, step: 0.05).tint(SwitchTheme.cyan)
            }
            Divider()
            settingRow(title: "Upscaling", rowIdx: 4, subtitle: "Choose Standard or MetalFX presentation upscaling (MetalFX uses more GPU time).") {
                Picker("Upscaling", selection: $prefs.presentUpscale) {
                    Text("Standard").tag("off")
                    Text("MetalFX").tag("metalfx")
                }
                .pickerStyle(.segmented)
                .frame(width: 220)
            }
            Divider()
            settingRow(title: "Game's Upscaler", rowIdx: 5, subtitle: "Use the game's built-in upscaler or override with MetalFX.") {
                Picker("Game's Upscaler", selection: $prefs.gameUpscaler) {
                    Text("Game's own").tag("game")
                    Text("MetalFX").tag("metalfx")
                }
                .pickerStyle(.segmented)
                .frame(width: 220)
            }
            Divider()
            settingRow(title: "HDR", rowIdx: 6, subtitle: "Brighter picture on an HDR (EDR) screen. Uses more power.") {
                Picker("HDR", selection: $prefs.hdrMode) {
                    Text("Off").tag("0")
                    Text("BT.2446").tag("1")
                    Text("Game's HDR").tag("2")
                }
                .pickerStyle(.segmented)
                .frame(width: 280)
            }
            Divider()
            settingRow(title: "Rotation", rowIdx: 7, subtitle: "Lock game orientation or let iPadOS rotate automatically.") {
                Picker("Rotation", selection: $prefs.rotation) {
                    Text("Automatic").tag("auto")
                    Text("Landscape").tag("landscape")
                    Text("Portrait").tag("portrait")
                }
                .pickerStyle(.segmented)
                .frame(width: 280)
            }
            Divider()
            settingRow(title: "Custom Viewport", rowIdx: 8, subtitle: "Sizes and moves the landscape picture while keeping its shape and touch controls in place.") {
                Toggle("", isOn: $prefs.customViewport).labelsHidden()
            }
            Divider()
            sliderRow(rowIdx: 9, title: "Picture Size (Custom Viewport)", valueText: "\(Int(round(prefs.viewportScale * 100)))%", subtitle: "Relative to Fit, in landscape (when Custom Viewport is On).") {
                Slider(value: $prefs.viewportScale, in: 0.60...1.00, step: 0.05).tint(SwitchTheme.cyan)
            }
            Divider()
            sliderRow(rowIdx: 10, title: "Horizontal Position", valueText: String(format: "%+.0f%%", prefs.viewportX * 100), subtitle: "Negative moves left; positive moves right.") {
                Slider(value: $prefs.viewportX, in: -1.00...1.00, step: 0.25).tint(SwitchTheme.cyan)
            }
            Divider()
            sliderRow(rowIdx: 11, title: "Vertical Position", valueText: String(format: "%+.0f%%", prefs.viewportY * 100), subtitle: "Negative moves up; positive moves down.") {
                Slider(value: $prefs.viewportY, in: -1.00...1.00, step: 0.25).tint(SwitchTheme.cyan)
            }
            Divider()
            settingRow(title: "Game Language", rowIdx: 12, subtitle: "Language reported to the game (Left/Right or A to cycle).") {
                Picker("Language", selection: $prefs.gameLanguage) {
                    ForEach(Self.languageOptions, id: \.0) { opt in
                        Text(opt.1).tag(opt.0)
                    }
                }
                .pickerStyle(.menu)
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
            .padding(8)
            .background(focusInDetail && focusedRow == 0 ? SwitchTheme.cyan.opacity(0.08) : Color.clear, in: RoundedRectangle(cornerRadius: 12))
            .overlay(focusBox(0))
            .id("srow_0")

            Divider()

            sliderRow(rowIdx: 1, title: "RAM Limiter", valueText: prefs.ramLimitMB == 0 ? "Automatic" : String(format: "%.1f GB", capGB), subtitle: "Soft memory budget respecting your iPad's available memory. Left/Right adjusts; A toggles Automatic.") {
                Slider(
                    value: Binding(
                        get: { prefs.ramLimitMB == 0 ? 0.0 : Double(prefs.ramLimitMB) / 1024.0 },
                        set: { v in prefs.ramLimitMB = v < 2.0 ? 0 : Int(round(v * 2.0) * 512.0) }
                    ),
                    in: 0.0...maxSafeRamGB,
                    step: 0.5
                )
                .tint(SwitchTheme.cyan)
            }
        }
    }

    private var localPlaySection: some View {
        VStack(alignment: .leading, spacing: 16) {
            settingRow(title: "Local Network Play (LAN)", rowIdx: 0, subtitle: "Enables same-room Wi-Fi multiplayer with other Switchitup devices, official Switch LAN Play modes, or a Switch running ldn_mitm.") {
                Toggle("", isOn: $prefs.lanPlay).labelsHidden()
            }
            Divider()
            // Controller-navigable text entry button: NEVER auto-opens the iPadOS system keyboard!
            Button {
                onOpenKeyboard(
                    "Manual Peer IP Addresses",
                    "Enter comma-separated local IP addresses (e.g. 192.168.1.42).",
                    "e.g. 192.168.1.42",
                    prefs.lanPeers
                ) { newVal in
                    prefs.lanPeers = newVal
                }
            } label: {
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text("Manual Peer IP Addresses (Optional)").font(.headline).foregroundStyle(SwitchTheme.ink)
                        Spacer()
                        Label("Edit (A)", systemImage: "keyboard")
                            .font(.caption.weight(.bold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 12).padding(.vertical, 6)
                            .background(SwitchTheme.cyan, in: Capsule())
                    }
                    HStack {
                        Text(prefs.lanPeers.isEmpty ? "Tap or press A to open in-app keyboard (e.g. 192.168.1.42)" : prefs.lanPeers)
                            .font(.system(.subheadline, design: .monospaced))
                            .foregroundStyle(prefs.lanPeers.isEmpty ? SwitchTheme.muted : SwitchTheme.ink)
                            .lineLimit(1)
                        Spacer()
                    }
                    .padding(.horizontal, 12).padding(.vertical, 10)
                    .background(SwitchTheme.bg, in: RoundedRectangle(cornerRadius: 10))
                    .overlay(RoundedRectangle(cornerRadius: 10).stroke(SwitchTheme.border, lineWidth: 1))
                    Text("Same-room Wi-Fi devices are discovered automatically. Enter a Switch or iPad's local IP here if automatic discovery is blocked by your router.")
                        .font(.caption).foregroundStyle(SwitchTheme.muted)
                }
                .padding(10)
                .background(focusInDetail && focusedRow == 1 ? SwitchTheme.cyan.opacity(0.08) : Color.clear, in: RoundedRectangle(cornerRadius: 12))
                .overlay(focusBox(1))
            }
            .buttonStyle(.plain)
            .id("srow_1")

            VStack(alignment: .leading, spacing: 6) {
                Text("Nearby Nintendo Switch Compatibility Note").font(.footnote.weight(.bold))
                Text("• Stock Nintendo Switch: works for games with built-in LAN Play mode (e.g. Mario Kart 8 Deluxe LAN mode) over the same Wi-Fi.")
                    .font(.caption).foregroundStyle(SwitchTheme.muted)
                Text("• Modded Switch (CFW + ldn_mitm): interoperates directly over UDP/TCP port 11452 for Local Wireless games.")
                    .font(.caption).foregroundStyle(SwitchTheme.muted)
            }
            .padding(14)
            .background(SwitchTheme.bg, in: RoundedRectangle(cornerRadius: 14))
        }
    }

    private var controlsSection: some View {
        VStack(alignment: .leading, spacing: 14) {
            Button(action: onOpenControllers) {
                HStack {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Individual Controller Remapping & Stick Inversion")
                            .font(.headline).foregroundStyle(SwitchTheme.ink)
                        Text("Configure buttons and invert sticks per controller (split Joy-Cons are configured separately).")
                            .font(.caption).foregroundStyle(SwitchTheme.muted)
                    }
                    Spacer()
                    Label("Open (A)", systemImage: "gamecontroller.fill")
                        .font(.caption.weight(.bold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 14).padding(.vertical, 8)
                        .background(SwitchTheme.cyan, in: Capsule())
                }
                .padding(10)
                .background(focusInDetail && focusedRow == 0 ? SwitchTheme.cyan.opacity(0.08) : SwitchTheme.surfaceAlt.opacity(0.4), in: RoundedRectangle(cornerRadius: 12))
                .overlay(focusBox(0))
            }
            .buttonStyle(.plain)
            .id("srow_0")

            Divider()
            settingRow(title: "Game Rumble", rowIdx: 1, subtitle: "Vibration feedback on Joy-Con, Xbox, and PlayStation controllers.") {
                Toggle("", isOn: $prefs.rumble).labelsHidden()
            }
            Divider()
            sliderRow(rowIdx: 2, title: "Rumble Strength", valueText: "\(Int(round(prefs.rumbleGain * 100))) %", subtitle: "Scales controller vibration intensity (default 100%).") {
                Slider(value: $prefs.rumbleGain, in: 0.0...16.0, step: 0.5).tint(SwitchTheme.cyan)
            }
            Divider()
            sliderRow(rowIdx: 3, title: "Rumble Cutoff", valueText: "\(Int(round(prefs.rumbleMin * 100))) %", subtitle: "Ignores very light vibration below this threshold.") {
                Slider(value: $prefs.rumbleMin, in: 0.0...0.90, step: 0.05).tint(SwitchTheme.cyan)
            }
            Divider()
            settingRow(title: "Touch Feedback", rowIdx: 4, subtitle: "Short tactile feedback when pressing virtual on-screen controls.") {
                Toggle("", isOn: $prefs.touchHaptics).labelsHidden()
            }
            Divider()
            settingRow(title: "Menu Button", rowIdx: 5, subtitle: "Appearance of the in-game corner menu button.") {
                Picker("Menu Button", selection: $prefs.menuButton) {
                    Text("Dimmed").tag("dim")
                    Text("Auto-hide").tag("fade")
                    Text("Off").tag("off")
                }
                .pickerStyle(.segmented)
                .frame(width: 260)
            }
            Divider()
            settingRow(title: "Press a Button to Join", rowIdx: 6, subtitle: "Controllers join as the next free player when you press a button.") {
                Toggle("", isOn: $prefs.pressToJoin).labelsHidden()
            }
            Divider()
            settingRow(title: "Buttons by Letter", rowIdx: 7, subtitle: "Map non-Nintendo face buttons by letter instead of Nintendo physical position.") {
                Toggle("", isOn: $prefs.buttonsByLetter).labelsHidden()
            }
            Divider()
            settingRow(title: "Left Stick Dead Zone", rowIdx: 8, subtitle: "Inner dead zone for the left analog stick (Left/Right or A to cycle).") {
                Picker("Left Dead Zone", selection: $prefs.deadzoneL) {
                    ForEach(Self.deadzoneOptions, id: \.0) { opt in
                        Text(opt.1).tag(opt.0)
                    }
                }
                .pickerStyle(.menu)
            }
            Divider()
            settingRow(title: "Right Stick Dead Zone", rowIdx: 9, subtitle: "Inner dead zone for the right analog stick (Left/Right or A to cycle).") {
                Picker("Right Dead Zone", selection: $prefs.deadzoneR) {
                    ForEach(Self.deadzoneOptions, id: \.0) { opt in
                        Text(opt.1).tag(opt.0)
                    }
                }
                .pickerStyle(.menu)
            }
            Divider()
            settingRow(title: "Switch 2 Controllers", rowIdx: 10, subtitle: "Plays Joy-Con 2 and Pro Controller 2 over Bluetooth LE (hold Sync during play).") {
                Toggle("", isOn: $prefs.switch2Pads).labelsHidden()
            }
            Divider()
            settingRow(title: "Mute Sound", rowIdx: 11, subtitle: "Silences game sound without changing iPad system volume.") {
                Toggle("", isOn: $prefs.muteAudio).labelsHidden()
            }
        }
    }

    private var advancedSection: some View {
        VStack(alignment: .leading, spacing: 16) {
            if let banner = storageBanner {
                Text(banner)
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(SwitchTheme.cyanDeep)
                    .padding(12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(SwitchTheme.cyan.opacity(0.10), in: RoundedRectangle(cornerRadius: 12))
            }

            VStack(alignment: .leading, spacing: 6) {
                Text("Active Saves Location").font(.headline)
                Text(SwitchLibraryStore.activeSavesRootURL.path)
                    .font(.caption.monospaced())
                    .foregroundStyle(SwitchTheme.muted)
                    .textSelection(.enabled)
                Text("Folder layout: Games/<TitleID>/ (game packages), Updates/<TitleID>/ (updates & DLC), Saves/<TitleID>/ (per-game & per-user saves — kept separate so updates/reinstalls never lose saves).")
                    .font(.caption).foregroundStyle(SwitchTheme.muted)
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(SwitchTheme.bg, in: RoundedRectangle(cornerRadius: 14))

            Button(action: onChooseSavesFolder) {
                HStack {
                    Label("Choose Saves Folder…", systemImage: "folder.badge.gearshape")
                        .font(.subheadline.weight(.bold))
                        .foregroundStyle(.white)
                    Spacer()
                }
                .padding(.horizontal, 16).padding(.vertical, 12)
                .background(SwitchTheme.cyan, in: RoundedRectangle(cornerRadius: 12))
                .overlay(RoundedRectangle(cornerRadius: 12).stroke(focusInDetail && focusedRow == 0 ? SwitchTheme.ink : Color.clear, lineWidth: 3))
            }
            .buttonStyle(.plain)
            .id("srow_0")

            Button(action: onMoveSavesFolder) {
                HStack {
                    Label("Safely Move Saves…", systemImage: "arrow.right.doc.on.clipboard")
                        .font(.subheadline.weight(.bold))
                        .foregroundStyle(SwitchTheme.ink)
                    Spacer()
                }
                .padding(.horizontal, 16).padding(.vertical, 12)
                .background(SwitchTheme.surfaceAlt, in: RoundedRectangle(cornerRadius: 12))
                .overlay(RoundedRectangle(cornerRadius: 12).stroke(focusInDetail && focusedRow == 1 ? SwitchTheme.cyan : SwitchTheme.border, lineWidth: focusInDetail && focusedRow == 1 ? 3 : 1))
            }
            .buttonStyle(.plain)
            .id("srow_1")

            Text("Safe Move copies every save file to the new folder, verifies exact file sizes match, and only removes the original copy once 100% verified.")
                .font(.caption).foregroundStyle(SwitchTheme.muted)

            Divider()

            Button(action: onPickPackage) {
                HStack {
                    Label("Import Game or Update Package (.swpkg / .swupd)", systemImage: "tray.and.arrow.down.fill")
                        .font(.subheadline.weight(.bold))
                        .foregroundStyle(.white)
                    Spacer()
                }
                .padding(.horizontal, 18).padding(.vertical, 12)
                .background(SwitchTheme.mint, in: RoundedRectangle(cornerRadius: 12))
                .overlay(RoundedRectangle(cornerRadius: 12).stroke(focusInDetail && focusedRow == 2 ? SwitchTheme.cyan : Color.clear, lineWidth: 3))
            }
            .buttonStyle(.plain)
            .id("srow_2")

            Button(action: resetToDefaults) {
                HStack {
                    Label("Reset Game Settings to Tested Defaults", systemImage: "arrow.counterclockwise")
                        .font(.subheadline.weight(.bold))
                        .foregroundStyle(.white)
                    Spacer()
                }
                .padding(.horizontal, 18).padding(.vertical, 12)
                .background(SwitchTheme.coral, in: RoundedRectangle(cornerRadius: 12))
                .overlay(RoundedRectangle(cornerRadius: 12).stroke(focusInDetail && focusedRow == 3 ? SwitchTheme.cyan : Color.clear, lineWidth: 3))
            }
            .buttonStyle(.plain)
            .id("srow_3")
        }
    }

    private func focusBox(_ rowIdx: Int) -> some View {
        RoundedRectangle(cornerRadius: 12)
            .stroke(focusInDetail && focusedRow == rowIdx ? SwitchTheme.cyan : Color.clear, lineWidth: 2)
    }

    private func sliderRow<Control: View>(rowIdx: Int, title: String, valueText: String, subtitle: String, @ViewBuilder control: () -> Control) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(title).font(.headline)
                Spacer()
                Text(valueText).font(.headline.monospacedDigit()).foregroundStyle(SwitchTheme.cyanDeep)
            }
            control()
            Text(subtitle).font(.caption).foregroundStyle(SwitchTheme.muted)
        }
        .padding(8)
        .background(focusInDetail && focusedRow == rowIdx ? SwitchTheme.cyan.opacity(0.08) : Color.clear, in: RoundedRectangle(cornerRadius: 12))
        .overlay(focusBox(rowIdx))
        .id("srow_\(rowIdx)")
    }

    private func settingRow<Control: View>(title: String, rowIdx: Int = -1, subtitle: String, @ViewBuilder control: () -> Control) -> some View {
        HStack(alignment: .center, spacing: 16) {
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(.headline)
                Text(subtitle).font(.caption).foregroundStyle(SwitchTheme.muted)
            }
            Spacer()
            control()
        }
        .padding(rowIdx >= 0 ? 8 : 0)
        .background(focusInDetail && focusedRow == rowIdx ? SwitchTheme.cyan.opacity(0.08) : Color.clear, in: RoundedRectangle(cornerRadius: 12))
        .overlay(focusBox(rowIdx))
        .id(rowIdx >= 0 ? "srow_\(rowIdx)" : title)
    }
}

// MARK: - Nintendo Switch-Style User Selector Overlay (with Create/Manage & Co-op Player 2)

private struct SwitchUserSelectorOverlay: View {
    let pkg: SwitchGamePackage
    @ObservedObject var pad: SwitchitupPadNavigator
    let onCancel: () -> Void
    let onStart: (_ primarySlot: Int, _ coopSlot: Int) -> Void

    @State private var users: [AccountUsers.Entry] = []
    @State private var selectedIdx: Int = 0
    @State private var coopEnabled: Bool = false
    @State private var coopSlot: Int = -1
    @State private var addingUser: Bool = false
    @State private var newUserName: String = ""
    @State private var userError: String?

    private let avatarColors: [Color] = [
        SwitchTheme.cyan, SwitchTheme.coral, SwitchTheme.mint, SwitchTheme.purple,
        Color(red: 0.96, green: 0.62, blue: 0.04), Color(red: 0.23, green: 0.51, blue: 0.96),
        Color(red: 0.92, green: 0.28, blue: 0.60), Color(red: 0.10, green: 0.72, blue: 0.65),
    ]

    var body: some View {
        ZStack {
            Color.black.opacity(0.55).ignoresSafeArea()
                .onTapGesture { onCancel() }

            VStack(spacing: 22) {
                HStack {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Select a User")
                            .font(.system(.title2, design: .rounded).weight(.bold))
                        Text(pkg.name)
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(SwitchTheme.muted)
                    }
                    Spacer()
                    Button(action: onCancel) {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 26))
                            .foregroundStyle(SwitchTheme.muted)
                    }
                    .buttonStyle(.plain)
                }

                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 18) {
                        ForEach(Array(users.enumerated()), id: \.offset) { idx, user in
                            let isSelected = (idx == selectedIdx)
                            let isCoop = (coopEnabled && user.slot == coopSlot)
                            Button {
                                selectedIdx = idx
                                if coopSlot == user.slot { coopSlot = -1 }
                            } label: {
                                VStack(spacing: 10) {
                                    ZStack(alignment: .topTrailing) {
                                        Circle()
                                            .fill(avatarColors[user.slot % avatarColors.count])
                                            .frame(width: 82, height: 82)
                                            .overlay(
                                                Text(String(user.name.prefix(1)).uppercased())
                                                    .font(.system(size: 34, weight: .bold, design: .rounded))
                                                    .foregroundStyle(.white)
                                            )
                                            .overlay(
                                                Circle().stroke(isSelected ? SwitchTheme.cyan : (isCoop ? SwitchTheme.coral : Color.clear), lineWidth: 4)
                                                    .padding(-5)
                                            )
                                        if isSelected {
                                            Text("P1")
                                                .font(.caption2.weight(.heavy))
                                                .foregroundStyle(.white)
                                                .padding(.horizontal, 6).padding(.vertical, 2)
                                                .background(SwitchTheme.cyanDeep, in: Capsule())
                                        } else if isCoop {
                                            Text("P2")
                                                .font(.caption2.weight(.heavy))
                                                .foregroundStyle(.white)
                                                .padding(.horizontal, 6).padding(.vertical, 2)
                                                .background(SwitchTheme.coral, in: Capsule())
                                        }
                                    }
                                    Text(user.name)
                                        .font(.subheadline.weight(.bold))
                                        .foregroundStyle(SwitchTheme.ink)
                                        .lineLimit(1)
                                        .frame(width: 96)
                                }
                                .padding(12)
                                .background(isSelected ? SwitchTheme.cyan.opacity(0.10) : SwitchTheme.surfaceAlt, in: RoundedRectangle(cornerRadius: 18))
                            }
                            .buttonStyle(.plain)
                        }

                        if users.count < AccountUsers.maxUsers {
                            Button { addingUser = true } label: {
                                VStack(spacing: 10) {
                                    Circle()
                                        .fill(SwitchTheme.surfaceAlt)
                                        .frame(width: 82, height: 82)
                                        .overlay(Image(systemName: "plus").font(.system(size: 28, weight: .bold)).foregroundStyle(SwitchTheme.muted))
                                    Text("Add User")
                                        .font(.subheadline.weight(.semibold))
                                        .foregroundStyle(SwitchTheme.muted)
                                }
                                .padding(12)
                                .background(SwitchTheme.bg, in: RoundedRectangle(cornerRadius: 18))
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.vertical, 6)
                }

                if users.count > 1 {
                    HStack(spacing: 12) {
                        Toggle(isOn: $coopEnabled) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Co-op: Select Second User (Player 2)")
                                    .font(.subheadline.weight(.bold))
                                Text("Passes a second local profile for co-op saves and unlocks.")
                                    .font(.caption).foregroundStyle(SwitchTheme.muted)
                            }
                        }
                        .tint(SwitchTheme.coral)
                        if coopEnabled {
                            Picker("Player 2", selection: $coopSlot) {
                                ForEach(users.filter { $0.slot != (users[safe: selectedIdx]?.slot ?? 0) }) { u in
                                    Text(u.name).tag(u.slot)
                                }
                            }
                            .pickerStyle(.menu)
                        }
                    }
                    .padding(14)
                    .background(SwitchTheme.bg, in: RoundedRectangle(cornerRadius: 14))
                    .onChange(of: coopEnabled) { _, on in
                        if on && coopSlot < 0 {
                            coopSlot = users.first(where: { $0.slot != (users[safe: selectedIdx]?.slot ?? 0) })?.slot ?? -1
                        }
                    }
                }

                if addingUser {
                    Text("Use the on-screen keyboard to enter a new user nickname.")
                        .font(.caption).foregroundStyle(SwitchTheme.cyanDeep)
                }
                if let err = userError {
                    Text(err).font(.caption.weight(.semibold)).foregroundStyle(SwitchTheme.coral)
                }

                HStack(spacing: 14) {
                    Button(action: onCancel) {
                        Text("Back (B)")
                            .font(.headline)
                            .foregroundStyle(SwitchTheme.ink)
                            .padding(.horizontal, 22).padding(.vertical, 13)
                            .background(SwitchTheme.surfaceAlt, in: Capsule())
                    }
                    .buttonStyle(.plain)

                    Spacer()

                    Button {
                        let p1 = users[safe: selectedIdx]?.slot ?? 0
                        let p2 = (coopEnabled && coopSlot != p1) ? coopSlot : -1
                        onStart(p1, p2)
                    } label: {
                        HStack(spacing: 10) {
                            Image(systemName: "play.fill")
                            Text("Start Software (A)")
                        }
                        .font(.headline.weight(.bold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 28).padding(.vertical, 13)
                        .background(SwitchTheme.cyan, in: Capsule())
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(28)
            .frame(maxWidth: 680)
            .background(SwitchTheme.surface, in: RoundedRectangle(cornerRadius: 28, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 28, style: .continuous).stroke(SwitchTheme.border, lineWidth: 1))
            .shadow(color: .black.opacity(0.25), radius: 30, y: 12)
        }
        .overlay {
            if addingUser {
                SwitchOnScreenKeyboardOverlay(
                    title: "Add New User",
                    subtitle: "Enter a local profile nickname (max 32 characters).",
                    placeholder: "Player nickname",
                    initialText: newUserName,
                    maxChars: 32,
                    pad: pad,
                    onCancel: { addingUser = false; newUserName = ""; userError = nil },
                    onDone: { entered in
                        newUserName = entered
                        createUser()
                    }
                )
            }
        }
        .onAppear { reloadUsers() }
        .onReceive(pad.commands) { cmd in
            guard !addingUser else { return }
            switch cmd {
            case .left:
                selectedIdx = max(0, selectedIdx - 1)
            case .right:
                selectedIdx = min(max(0, users.count - 1), selectedIdx + 1)
            case .secondaryX:
                if users.count > 1 { coopEnabled.toggle() }
            case .secondaryY:
                if users.count < AccountUsers.maxUsers { addingUser = true }
            case .back:
                onCancel()
            case .confirm:
                let p1 = users[safe: selectedIdx]?.slot ?? 0
                let p2 = (coopEnabled && coopSlot != p1) ? coopSlot : -1
                onStart(p1, p2)
            default: break
            }
        }
    }

    private func reloadUsers() {
        users = AccountUsers.list().users
        if selectedIdx >= users.count { selectedIdx = 0 }
    }

    private func createUser() {
        let trimmed = newUserName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { userError = "Enter a nickname."; return }
        if AccountUsers.addUser(name: trimmed) != nil {
            newUserName = ""
            addingUser = false
            userError = nil
            reloadUsers()
            selectedIdx = max(0, users.count - 1)
        } else {
            userError = "Could not create user (max 8 users, valid UTF-8 name)."
        }
    }
}

private extension Array {
    subscript(safe idx: Int) -> Element? { indices.contains(idx) ? self[idx] : nil }
}


// MARK: - Switch-Style Controller-Navigable Power Menu Overlay

private struct SwitchPowerMenuOverlay: View {
    @ObservedObject var pad: SwitchitupPadNavigator
    let hasRunningGame: Bool
    let onCancel: () -> Void
    let onShutdown: () -> Void

    @State private var focusedBtn: Int = 1   // 0 = Cancel, 1 = Shut Down

    var body: some View {
        ZStack {
            Color.black.opacity(0.60).ignoresSafeArea()
                .onTapGesture { onCancel() }

            VStack(spacing: 20) {
                Circle().fill(SwitchTheme.coral.opacity(0.16)).frame(width: 64, height: 64)
                    .overlay(Image(systemName: "power").font(.system(size: 30, weight: .bold)).foregroundStyle(SwitchTheme.coral))
                Text("Power Options")
                    .font(.system(.title2, design: .rounded).weight(.bold))
                Text(hasRunningGame
                     ? "Switchitup will flush saves, cleanly stop the running game, and close the app."
                     : "Close Switchitup and return to FlekDeck / iPadOS.")
                    .font(.subheadline)
                    .foregroundStyle(SwitchTheme.muted)
                    .multilineTextAlignment(.center)

                HStack(spacing: 14) {
                    Button(action: onCancel) {
                        Text("Cancel (B)")
                            .font(.headline)
                            .foregroundStyle(SwitchTheme.ink)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 13)
                            .background(SwitchTheme.surfaceAlt, in: Capsule())
                            .overlay(Capsule().stroke(focusedBtn == 0 ? SwitchTheme.cyan : Color.clear, lineWidth: 3))
                    }
                    .buttonStyle(.plain)

                    Button(action: onShutdown) {
                        Text("Shut Down (A)")
                            .font(.headline.weight(.bold))
                            .foregroundStyle(.white)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 13)
                            .background(SwitchTheme.coral, in: Capsule())
                            .overlay(Capsule().stroke(focusedBtn == 1 ? SwitchTheme.cyan : Color.clear, lineWidth: 3))
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(28)
            .frame(maxWidth: 440)
            .background(SwitchTheme.surface, in: RoundedRectangle(cornerRadius: 28, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 28, style: .continuous).stroke(SwitchTheme.border, lineWidth: 1))
            .shadow(color: .black.opacity(0.28), radius: 28, y: 12)
        }
        .onReceive(pad.commands) { cmd in
            switch cmd {
            case .left: focusedBtn = 0
            case .right: focusedBtn = 1
            case .back: onCancel()
            case .confirm:
                if focusedBtn == 1 { onShutdown() } else { onCancel() }
            default: break
            }
        }
    }
}
