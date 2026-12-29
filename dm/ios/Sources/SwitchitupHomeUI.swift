// SwitchitupHomeUI.swift: Complete Nintendo Switch–inspired UI for Switchitup:
//   - Home Screen Library (horizontal game carousel + pure-icon dock + controller nav)
//   - Streamlined Game Page (art, active profile pills, Play/Resume, Settings link, Amiibo quick-tap)
//   - Dedicated Settings App (per-game scope + plain-English categories, RAM Limiter, Amiibo .bin, Local Play)
//   - Controllers Screen (Joy-Con pair detection, split/rejoin into 2 sideways, Xbox & PlayStation art)
// Designed for <1 GB menu RAM and ZERO CPU/GPU/RAM polling once a game is running.
import SwiftUI
import UIKit
import UniformTypeIdentifiers
import PhotosUI

enum SwitchScreen: Equatable {
    case home
    case game(SwitchGamePackage)
    case settings(titleID: String, category: SwitchSettingsCategory, returnToGame: SwitchGamePackage?)
    case amiibo
    case controllers
}

enum SwitchSettingsCategory: String, CaseIterable, Identifiable {
    case performance = "Performance & Frame Rate"
    case display = "Display & Console Mode"
    case memory = "RAM Limiter & Memory"
    case localPlay = "Local Play & Nearby Switch"
    case controls = "Controllers & Touch"
    case users = "Users & Saves"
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
    @StateObject private var shaderQueue = SwitchShaderQueueMonitor()
    @ObservedObject private var userProfiles = SwitchUserProfileStore.shared
    @State private var iconTargetTitleID: String? = nil
    @State private var showIconSourceChoice = false
    @State private var pickingIconFromPhotos = false
    @State private var pickingIconFromFiles = false

    @State private var screen: SwitchScreen = .home
    @State private var focusedGameIdx: Int = 0
    @State private var focusedDockIdx: Int = -1   // -1 = carousel focused, 0..5 = dock focused
    @State private var memUsedBytes: UInt64 = 0
    @State private var memAvailBytes: UInt64 = 0
    @State private var showImportChoice = false
    @State private var packagePicker = SwitchPackagePickerState()
    @State private var reconnectTargetTitleID: String? = nil
    @State private var pickingReconnectFolder = false
    @State private var moveTargetPkg: SwitchGamePackage? = nil
    @State private var pickingMoveDestination = false
    @State private var confirmTitle: String = ""
    @State private var confirmMessage: String = ""
    @State private var confirmActionLabel: String = "Confirm"
    @State private var confirmDestructive: Bool = false
    @State private var confirmOnAccept: (() -> Void)? = nil
    @State private var showConfirmDialog: Bool = false
    @State private var gameDetailFocusIdx: Int = 0
    @State private var gameDetailScrollTick: Int = 0
    @AppStorage("sw.ui.theme") private var themeMode: String = "light"
    @State private var pickingAmiiboBin = false
    @State private var pickingSavesFolder = false
    @State private var pickingMoveSavesFolder = false
    @State private var movingSaves = false
    @State private var storageBanner: String?
    @State private var showPowerMenu: Bool = false
    @State private var launchError: String?
    @State private var launchErrorPkg: SwitchGamePackage? = nil
    @State private var pickingP12File = false
    @State private var pickingProvisionFile = false
    @State private var pendingP12Data: Data? = nil
    @State private var pendingSignAfterImportPkg: SwitchGamePackage? = nil
    @State private var pendingSignAfterImportRetry = false
    @State private var signerRefreshTick: Int = 0
    @State private var userPickerPkg: SwitchGamePackage?
    @State private var controllersScrollIdx: Int = 0
    @State private var editingPadStyle: SwitchPadStyle? = nil
    @State private var editingPadName: String = ""
    @State private var kbdTitle: String = ""
    @State private var kbdSubtitle: String = ""
    @State private var kbdPlaceholder: String = ""
    @State private var kbdInitial: String = ""
    @State private var kbdSecure = false
    @State private var kbdOnDone: ((String) -> Void)? = nil
    @State private var showMenuKeyboard: Bool = false
    @State private var iconTick: Int = 0   // bumped when the background icon prewarm lands, so tiles re-render with decoded art

    private var pickingPackageFolder: Bool {
        packagePicker.isPresented && packagePicker.request?.purpose == .importToIPad
    }

    private var pickingExternalPackageFolder: Bool {
        packagePicker.isPresented && packagePicker.request?.purpose == .external
    }

    private var otherFolderPickerOpen: Bool {
        pickingReconnectFolder || pickingMoveDestination || pickingP12File || pickingProvisionFile
            || pickingSavesFolder || pickingMoveSavesFolder || pickingAmiiboBin || pickingIconFromFiles
    }

    private var anyFolderPickerOpen: Bool {
        packagePicker.isPresented || otherFolderPickerOpen
    }

    private var hasModalOverlay: Bool {
        showPowerMenu || userPickerPkg != nil || editingPadStyle != nil || showMenuKeyboard
            || showImportChoice || showIconSourceChoice || showConfirmDialog || library.moveProgress.active || movingSaves || launchError != nil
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
                if let banner = library.statusBanner {
                    HStack {
                        Image(systemName: "info.circle.fill").foregroundStyle(SwitchTheme.cyan)
                        Text(banner).font(.subheadline.weight(.medium))
                            .textSelection(.enabled)
                        Spacer()
                        Button("Dismiss") { library.statusBanner = nil }.font(.footnote.weight(.semibold))
                    }
                    .padding(.horizontal, 16).padding(.vertical, 10)
                    .background(SwitchTheme.surface, in: RoundedRectangle(cornerRadius: 14))
                    .overlay(RoundedRectangle(cornerRadius: 14).stroke(SwitchTheme.border, lineWidth: 1))
                    .padding(.horizontal, 32)
                }
                Group {
                    switch screen {
                    case .home:
                        homeCarouselView
                    case .game(let pkg):
                        gameDetailView(pkg)
                    case .settings(let tid, let cat, let retPkg):
                        settingsAppView(initialTitleID: tid, initialCategory: cat, returnToGame: retPkg)
                    case .amiibo:
                        amiiboAppView
                    case .controllers:
                        controllersView
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                bottomFooterBar
            }
            if shaderQueue.snap.isVisible && !hasModalOverlay {
                VStack {
                    Spacer()
                    SwitchShaderProgressPill(snap: shaderQueue.snap) {
                        if shaderQueue.snap.isActive {
                            SwitchShaderQueue.cancel()
                        } else {
                            SwitchShaderQueue.dismiss()
                        }
                        shaderQueue.refresh()
                    }
                    .padding(.bottom, screen == .home ? 182 : 56)
                }
                .allowsHitTesting(true)
                .transition(.opacity)
            }
            if let pkg = userPickerPkg {
                SwitchUserSelectorOverlay(
                    gameName: pkg.name,
                    pad: pad,
                    onCancel: { userPickerPkg = nil },
                    onStart: { primarySlot in
                        userPickerPkg = nil
                        do { _ = try SwitchSaveLocation.shared.readyURL() }
                        catch {
                            launchError = "Saves are unavailable: \(error.localizedDescription)"
                            return
                        }
                        SwitchUserProfileStore.shared.activeUserSlot = primarySlot
                        guard prepareSaveEnvironment(for: pkg.titleID) else { return }
                        sw_set_selected_user(Int32(primarySlot + 1))
                        launchOrResume(pkg)
                    }
                )
                .transition(.opacity)
            }
            if movingSaves {
                ZStack {
                    Color.black.opacity(0.4).ignoresSafeArea()
                    ProgressView("Copying and verifying saves…")
                        .padding(24)
                        .background(SwitchTheme.surface, in: RoundedRectangle(cornerRadius: 16))
                }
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
                    secureEntry: kbdSecure,
                    pad: pad,
                    onCancel: {
                        showMenuKeyboard = false
                        if kbdSecure { clearPendingSigningImport() }
                        kbdOnDone = nil
                    },
                    onDone: { val in
                        showMenuKeyboard = false
                        kbdOnDone?(val)
                        kbdOnDone = nil
                    }
                )
                .transition(.opacity)
            }
            if showIconSourceChoice, let tid = iconTargetTitleID {
                SwitchIconSourceOverlay(
                    gameName: library.games.first(where: { $0.titleID == tid })?.name ?? tid,
                    hasCustomIcon: library.hasCustomIcon(for: tid),
                    pad: pad,
                    onCancel: { showIconSourceChoice = false },
                    onPickPhotos: {
                        showIconSourceChoice = false
                        pickingIconFromPhotos = true
                    },
                    onPickFiles: {
                        showIconSourceChoice = false
                        pickingIconFromFiles = true
                    },
                    onResetDefault: {
                        showIconSourceChoice = false
                        library.resetCustomIcon(for: tid)
                        if case .game(let oldPkg) = screen,
                           let refreshed = library.games.first(where: { $0.id == oldPkg.id }) {
                            screen = .game(refreshed)
                        }
                    }
                )
                .transition(.opacity)
            }
            if showImportChoice {
                SwitchImportChoiceOverlay(
                    pad: pad,
                    onCancel: { showImportChoice = false },
                    onAddExternal: {
                        showImportChoice = false
                        beginExternalPackagePicker()
                    },
                    onImportInternal: {
                        showImportChoice = false
                        packagePicker.begin(.importToIPad)
                    }
                )
                .transition(.opacity)
            }
            if showConfirmDialog {
                SwitchConfirmOverlay(
                    title: confirmTitle,
                    message: confirmMessage,
                    confirmLabel: confirmActionLabel,
                    isDestructive: confirmDestructive,
                    pad: pad,
                    onCancel: { showConfirmDialog = false },
                    onConfirm: {
                        showConfirmDialog = false
                        confirmOnAccept?()
                    }
                )
                .transition(.opacity)
            }
            if library.moveProgress.active {
                SwitchMoveProgressOverlay(
                    progress: library.moveProgress,
                    pad: pad,
                    onCancel: { library.cancelActiveMove() }
                )
                .transition(.opacity)
            }
            if let errMsg = launchError {
                SwitchLaunchErrorOverlay(
                    message: errMsg,
                    canStageFlekDeck: library.isAppFrameworksWritable,
                    canForceSign: launchErrorPkg != nil && !(launchErrorPkg?.isLegacyEmbedded ?? true),
                    hasCert: sw_signer_has_certificate(),
                    pad: pad,
                    onStageAllForFlekDeck: {
                        let res = library.stageAllGameCodeIntoAppBundle()
                        signerRefreshTick += 1
                        launchError = nil
                        launchErrorPkg = nil
                        let total = res.staged + res.upToDate
                        if res.failed.isEmpty {
                            library.statusBanner = "Staged \(total) game(s) into Switchitup.app/Frameworks! Switch to FlekDeck, long-press Switchitup, and tap Force Sign — FlekDeck will sign Switchitup and all \(total) game(s) together."
                        } else {
                            library.statusBanner = "Staged \(res.staged) game(s); failed: \(res.failed.joined(separator: "; "))"
                        }
                    },
                    onClose: {
                        launchError = nil
                        launchErrorPkg = nil
                    },
                    onForceSignAndRetry: {
                        let target = launchErrorPkg
                        launchError = nil
                        launchErrorPkg = nil
                        if let pkg = target {
                            forceSignGame(pkg, retryLaunch: true)
                        }
                    }
                )
                .transition(.opacity)
            }
        }
        .preferredColorScheme(themeMode == "dark" ? .dark : (themeMode == "light" ? .light : nil))
        .foregroundStyle(SwitchTheme.ink)
        .tint(SwitchTheme.cyan)
        .onAppear {
            let _ = userProfiles.revision
            do {
                _ = try SwitchSaveLocation.shared.readyURL()
                sw_ensure_shared_users_env()
            } catch {
                storageBanner = "Saves are unavailable: \(error.localizedDescription)"
                library.statusBanner = storageBanner
            }
            SwitchTheme.applyWindowTheme(themeMode)
            library.reload()
            amiibo.reload()
            // Icons decode off the main thread; tiles draw fallback art first and swap in when this lands.
            SwitchIconCache.shared.prewarm(library.games.map { $0.iconURL }) { iconTick &+= 1 }
            controllers.startObserving()
            pad.start()
            refreshMemoryOnce()
            shaderQueue.startPolling()
            if activeSuspendedTitleID == nil {
                var tidBuf = [CChar](repeating: 0, count: 64)
                if sw_consume_pending_autolaunch_title_id(&tidBuf, tidBuf.count) != 0 {
                    let targetID = String(cString: tidBuf)
                    if let target = library.games.first(where: { $0.titleID == targetID }) {
                        if let idx = library.games.firstIndex(where: { $0.id == target.id }) {
                            focusedGameIdx = idx
                        }
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                            requestPlayOrResume(target)
                        }
                    }
                }
            }
        }
        .onChange(of: themeMode) { _, newTheme in
            SwitchTheme.applyWindowTheme(newTheme)
        }
        .onDisappear {
            // Zero-overhead guarantee: detach every observer & release cached icons when gameplay runs
            pad.stop()
            controllers.stopObserving()
            shaderQueue.stop()
            SwitchIconCache.shared.clearAll()
        }
        .onReceive(pad.commands) { handlePadCommand($0) }
        .onReceive(NotificationCenter.default.publisher(for: Notification.Name("SwitchitupExternalDriveDisconnected"))) { _ in
            library.reload()
            launchError = "External drive disconnected during gameplay. Your saves have been flushed. Reconnect your USB drive or microSD card reader before launching again."
        }
        .onChange(of: anyFolderPickerOpen) { _, open in
            if open {
                if !packagePicker.isPresented, let request = packagePicker.request {
                    _ = packagePicker.finish(request)
                }
                SwitchImportBrowser.watchBack {
                    cancelPickers()
                }
            } else {
                SwitchImportBrowser.stopWatching()
            }
        }
        .sheet(isPresented: Binding(
            get: { anyFolderPickerOpen },
            set: {
                if !$0 {
                    if packagePicker.request != nil && !otherFolderPickerOpen { packagePicker.dismissPresentation() }
                    else { cancelPickers() }
                }
            }
        )) {
            let packageRequest = packagePicker.isPresented ? packagePicker.request : nil
            SwitchDocumentPickerSheet(
                contentTypes: activePickerContentTypes,
                allowsMultiple: pickingAmiiboBin,
                asCopy: pickingAmiiboBin || pickingP12File || pickingProvisionFile || pickingIconFromFiles,
                onPick: { urls in
                    if let request = packageRequest {
                        guard let purpose = packagePicker.finish(request) else { return }
                        guard !anyFolderPickerOpen else { return }
                        if purpose == .external { SwitchDiagnostics.record("External picker: selection callback") }
                        handlePickedURLs(urls, packagePurpose: purpose)
                    } else {
                        handlePickedURLs(urls)
                    }
                },
                onCancel: {
                    if let request = packageRequest {
                        if packagePicker.finish(request) == .external {
                            SwitchDiagnostics.record("External picker: cancelled")
                            library.statusBanner = "The folder picker was cancelled."
                        }
                    } else {
                        cancelPickers()
                    }
                }
            )
            .ignoresSafeArea()
        }
        .sheet(isPresented: $pickingIconFromPhotos) {
            SwitchPhotoPickerSheet(
                onPickData: { data in
                    pickingIconFromPhotos = false
                    if let tid = iconTargetTitleID {
                        library.setCustomIcon(imageData: data, for: tid)
                        if case .game(let oldPkg) = screen,
                           let refreshed = library.games.first(where: { $0.id == oldPkg.id }) {
                            screen = .game(refreshed)
                        }
                    }
                },
                onCancel: { pickingIconFromPhotos = false }
            )
            .ignoresSafeArea()
        }
    }

    private func refreshMemoryOnce() {
        var u: UInt64 = 0, a: UInt64 = 0
        sw_memory_stats(&u, &a)
        memUsedBytes = u
        memAvailBytes = a
    }

    private func formatMem(_ bytes: UInt64) -> String {
        let mb = Double(bytes) / 1_048_576.0
        if mb >= 1024.0 {
            return String(format: "%.2f GB", mb / 1024.0)
        }
        return String(format: "%.0f MB", mb)
    }

    // MARK: - Top Status Bar

    private func clearAllPickers() {
        packagePicker.dismissPresentation()
        pickingReconnectFolder = false
        pickingMoveDestination = false
        pickingP12File = false
        pickingProvisionFile = false
        pickingSavesFolder = false
        pickingMoveSavesFolder = false
        pickingAmiiboBin = false
        pickingIconFromFiles = false
    }

    private func clearPendingSigningImport() {
        pendingP12Data = nil
        pendingSignAfterImportPkg = nil
        pendingSignAfterImportRetry = false
    }

    private func cancelPickers() {
        if pickingExternalPackageFolder {
            SwitchDiagnostics.record("External picker: dismissed or cancelled before selection")
            library.statusBanner = "The folder picker closed without returning a selection."
        }
        if pickingP12File { clearPendingSigningImport() }
        if let request = packagePicker.request { _ = packagePicker.finish(request) }
        clearAllPickers()
    }

    private func beginExternalPackagePicker() {
        SwitchDiagnostics.record("External picker: opening")
        library.statusBanner = "Select the game folder, then tap Open."
        packagePicker.begin(.external)
    }

    private var activePickerContentTypes: [UTType] {
        if pickingPackageFolder || pickingExternalPackageFolder || pickingReconnectFolder {
            return [.folder]
        }
        if pickingMoveDestination || pickingSavesFolder || pickingMoveSavesFolder {
            return [.folder]
        }
        if pickingIconFromFiles {
            return [.image, .png, .jpeg]
        }
        if pickingP12File {
            return [.pkcs12, .data]
        }
        return [.data]
    }

    private func handlePickedURLs(_ urls: [URL], packagePurpose: SwitchPackagePickerState.Purpose? = nil) {
        let wasPkg = packagePurpose == .importToIPad
        let wasExt = packagePurpose == .external
        let wasReconnect = pickingReconnectFolder
        let wasMove = pickingMoveDestination
        let wasSaves = pickingSavesFolder
        let wasMoveSaves = pickingMoveSavesFolder
        let wasAmiibo = pickingAmiiboBin
        let wasP12 = pickingP12File
        let wasProv = pickingProvisionFile
        let wasIcon = pickingIconFromFiles
        clearAllPickers()

        guard let url = urls.first else {
            if wasP12 { clearPendingSigningImport() }
            if wasExt {
                SwitchDiagnostics.record("External picker: empty selection")
                library.statusBanner = "The folder picker returned an empty selection."
            }
            return
        }
        if wasPkg {
            library.importPackageFolder(from: url)
        } else if wasExt {
            library.linkExternalPackageFolder(from: url)
        } else if wasReconnect, let tid = reconnectTargetTitleID {
            library.reconnectExternalPackage(titleID: tid, pickedURL: url)
            if case .game(let oldPkg) = screen,
               let refreshed = library.games.first(where: { $0.titleID == oldPkg.titleID && $0.storageKind == oldPkg.storageKind }) {
                screen = .game(refreshed)
            }
        } else if wasMove, let targetPkg = moveTargetPkg {
            moveTargetPkg = nil
            library.moveGameToExternal(pkg: targetPkg, destinationParentURL: url) { ok, _ in
                if ok, let refreshed = library.games.first(where: { $0.titleID == targetPkg.titleID && $0.isExternal }) {
                    screen = .game(refreshed)
                }
            }
        } else if wasSaves || wasMoveSaves {
            guard sw_active_title_id(nil, 0) == 0 else {
                storageBanner = "Close the suspended game before changing the saves location."
                return
            }
            if wasMoveSaves {
                movingSaves = true
                DispatchQueue.global(qos: .userInitiated).async {
                    let result = Result { try SwitchSaveLocation.shared.select(url, moving: true) }
                    DispatchQueue.main.async {
                        movingSaves = false
                        switch result {
                        case .success(let n):
                            sw_ensure_shared_users_env()
                            storageBanner = "Copied and verified \(n) save file(s) to \(url.lastPathComponent). The original saves remain as a backup."
                        case .failure(let error):
                            storageBanner = "Saves location unchanged; the destination may contain a partial copy: \(error.localizedDescription)"
                        }
                    }
                }
            } else {
                do {
                    _ = try SwitchSaveLocation.shared.select(url, moving: false)
                    sw_ensure_shared_users_env()
                    storageBanner = "Saves location changed to \(url.lastPathComponent). Existing saves were not moved."
                } catch {
                    storageBanner = "Saves location unchanged: \(error.localizedDescription)"
                }
            }
        } else if wasAmiibo {
            for u in urls { amiibo.importBin(from: u) }
        } else if wasP12 {
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            if let data = try? Data(contentsOf: url) {
                pendingP12Data = data
                kbdTitle = "Signing Certificate Password"
                kbdSubtitle = "Enter the password for \(url.lastPathComponent) (leave blank if none)."
                kbdPlaceholder = "Password"
                kbdInitial = ""
                kbdSecure = true
                kbdOnDone = { pwd in importPendingP12(password: pwd) }
                showMenuKeyboard = true
            } else {
                clearPendingSigningImport()
                storageBanner = "Could not read .p12 file."
            }
        } else if wasProv {
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            var sumBuf = [CChar](repeating: 0, count: 256)
            var errBuf = [CChar](repeating: 0, count: 256)
            let ok = sw_signer_import_provision(url.path, &sumBuf, sumBuf.count, &errBuf, errBuf.count)
            signerRefreshTick += 1
            if ok != 0 {
                storageBanner = "Provisioning profile saved to Keychain: \(String(cString: sumBuf))"
            } else {
                storageBanner = "Could not import provisioning profile: \(String(cString: errBuf))"
            }
        } else if wasIcon, let tid = iconTargetTitleID {
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            if let data = try? Data(contentsOf: url) {
                library.setCustomIcon(imageData: data, for: tid)
                if case .game(let oldPkg) = screen,
                   let refreshed = library.games.first(where: { $0.id == oldPkg.id }) {
                    screen = .game(refreshed)
                }
            } else {
                library.statusBanner = "Could not read selected image file."
            }
        }
    }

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
                Text("App \(formatMem(memUsedBytes)) • Free \(formatMem(memAvailBytes))")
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
        let _ = iconTick   // re-render tiles once the background icon prewarm has filled the cache
        return ZStack(alignment: .bottom) {
        ScrollView(.vertical, showsIndicators: false) {
        VStack(spacing: 16) {
            Color.clear.frame(height: 22)
            // Keep the selected title and tiles near the top so the space under the header is used.
            // The dock stays pinned to the bottom.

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
                        Button {
                            closeSuspendedGame(g)
                        } label: {
                            Text("Close Game")
                                .font(.caption.weight(.bold))
                                .foregroundStyle(SwitchTheme.coral)
                                .padding(.horizontal, 12).padding(.vertical, 5)
                                .background(SwitchTheme.coral.opacity(0.10), in: Capsule())
                                .overlay(Capsule().stroke(SwitchTheme.coral.opacity(0.55), lineWidth: 1))
                        }
                        .buttonStyle(.plain)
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
                        Button { showImportChoice = true } label: {
                            VStack(spacing: 12) {
                                Circle().fill(SwitchTheme.surfaceAlt).frame(width: 60, height: 60)
                                    .overlay(Image(systemName: "plus").font(.system(size: 26, weight: .bold)).foregroundStyle(SwitchTheme.muted))
                                Text("Add / Import Game")
                                    .font(.system(.callout, design: .rounded).weight(.semibold))
                                    .foregroundStyle(SwitchTheme.muted)
                                Text("External Drive or iPad")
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
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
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
                    .opacity(pkg.isExternal && !pkg.isExternalConnected ? 0.55 : 1.0)
            } else {
                SwitchFallbackGameArt(title: pkg.name)
                    .frame(width: 240, height: 240)
                    .opacity(pkg.isExternal && !pkg.isExternalConnected ? 0.55 : 1.0)
            }
            LinearGradient(colors: [.clear, .black.opacity(0.78)], startPoint: .center, endPoint: .bottom)
            if pkg.isExternal {
                VStack {
                    HStack {
                        Label(
                            pkg.isExternalConnected ? (pkg.volumeName ?? "External") : "Disconnected",
                            systemImage: pkg.isExternalConnected ? "externaldrive.fill" : "externaldrive.badge.exclamationmark"
                        )
                        .font(.caption2.weight(.bold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 9).padding(.vertical, 5)
                        .background((pkg.isExternalConnected ? Color.black.opacity(0.72) : SwitchTheme.amber.opacity(0.92)), in: Capsule())
                        Spacer()
                    }
                    Spacer()
                }
                .padding(12)
            }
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
            ("Settings", "gearshape.fill", SwitchTheme.ink, { screen = .settings(titleID: firstTID, category: .performance, returnToGame: nil) }),
            ("Add Game", "plus.circle.fill", SwitchTheme.amber, { showImportChoice = true }),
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

    private enum GameDetailAction: Hashable {
        case playOrResume
        case reconnectExternal
        case openSettings
        case forceSign
        case moveGame
        case toggleExternalCache
        case openAmiibo
        case changeIcon
        case prepareShaders
        case removeFromLibrary
        case closeSoftware
    }

    private func closeSuspendedGame(_ pkg: SwitchGamePackage) {
        guard activeSuspendedTitleID == pkg.titleID else { return }
        let canRelaunch = sw_can_relaunch_app()
        confirmTitle = "Close \(pkg.name)?"
        confirmMessage = canRelaunch
            ? "Saves and shader cache will be saved first, then Switchitup will restart cleanly back to the Home Menu so you can launch this or another game."
            : "Your saves and shader cache will be saved first. Switchitup will close cleanly — reopen it to start this or another game fresh."
        confirmActionLabel = canRelaunch ? "Close Software" : "Save & Close Switchitup"
        confirmDestructive = true
        confirmOnAccept = {
            if canRelaunch { sw_close_active_game() } else { sw_shutdown_app() }
        }
        showConfirmDialog = true
    }

    private func gameDetailActions(for pkg: SwitchGamePackage) -> [GameDetailAction] {
        let isSuspended = (activeSuspendedTitleID == pkg.titleID)
        var list: [GameDetailAction] = [.playOrResume]
        if pkg.isExternal && !pkg.isExternalConnected {
            list.append(.reconnectExternal)
        }
        list.append(.openSettings)
        if !pkg.isLegacyEmbedded {
            list.append(.forceSign)
            list.append(.moveGame)
        }
        if pkg.isExternal {
            list.append(.toggleExternalCache)
        }
        list.append(.openAmiibo)
        list.append(.changeIcon)
        if !pkg.isLegacyEmbedded {
            list.append(.prepareShaders)
        }
        if !pkg.isLegacyEmbedded {
            list.append(.removeFromLibrary)
        }
        if isSuspended {
            list.append(.closeSoftware)
        }
        return list
    }

    private func triggerGameDetailAction(_ action: GameDetailAction, pkg: SwitchGamePackage) {
        let isSuspended = (activeSuspendedTitleID == pkg.titleID)
        switch action {
        case .playOrResume:
            requestPlayOrResume(pkg)
        case .reconnectExternal:
            reconnectTargetTitleID = pkg.titleID
            pickingReconnectFolder = true
        case .openSettings:
            screen = .settings(titleID: pkg.titleID, category: .performance, returnToGame: pkg)
        case .forceSign:
            if library.isAppFrameworksWritable && !sw_signer_has_certificate() {
                do {
                    _ = try library.stageGameCodeIntoAppBundle(pkg)
                    signerRefreshTick += 1
                    library.statusBanner = "Staged \(pkg.name) into Switchitup.app/Frameworks! Switch to FlekDeck, long-press Switchitup, and tap Force Sign."
                } catch {
                    library.statusBanner = "Could not stage game code: \(error.localizedDescription)"
                }
            } else {
                forceSignGame(pkg, retryLaunch: false)
            }
        case .moveGame:
            if isSuspended || activeSuspendedTitleID != nil {
                launchError = "Close the running game first before moving it."
                return
            }
            if pkg.isExternal {
                if !pkg.isExternalConnected {
                    launchError = "Connect your external drive first before moving \(pkg.name) to iPad storage."
                    return
                }
                let extDir = pkg.externalDataURL ?? URL(fileURLWithPath: pkg.lastKnownExternalPath ?? "")
                let needed = SwitchLibraryStore.directoryTotalBytes(extDir, skipTopLevel: ["switchitup_cache"])
                let avail = SwitchLibraryStore.volumeAvailableBytes(at: SwitchLibraryStore.docsURL) ?? 0
                confirmTitle = "Move Game to iPad Storage?"
                confirmMessage = "Copies \(pkg.name) (\(SwitchLibraryStore.formatBytes(needed))) to your iPad (\(SwitchLibraryStore.formatBytes(avail)) free), verifies every file, keeps your saves and pipeline cache intact, and only then removes the external copy."
                confirmActionLabel = "Move to iPad"
                confirmDestructive = false
                confirmOnAccept = {
                    library.moveGameToInternal(pkg: pkg) { ok, _ in
                        if ok, let refreshed = library.games.first(where: { $0.titleID == pkg.titleID && !$0.isExternal }) {
                            screen = .game(refreshed)
                        }
                    }
                }
                showConfirmDialog = true
            } else {
                moveTargetPkg = pkg
                pickingMoveDestination = true
            }
        case .toggleExternalCache:
            library.setExternalCacheOnDrive(titleID: pkg.titleID, enabled: !pkg.cacheOnExternalDrive)
            if let refreshed = library.games.first(where: { $0.id == pkg.id }) {
                screen = .game(refreshed)
            }
        case .prepareShaders:
            SwitchShaderQueue.start(pkg)
            shaderQueue.startPolling()
        case .openAmiibo:
            screen = .amiibo
        case .changeIcon:
            iconTargetTitleID = pkg.titleID
            showIconSourceChoice = true
        case .removeFromLibrary:
            if isSuspended {
                launchError = "Close the running game first before removing it from your library."
                return
            }
            confirmTitle = pkg.isExternal ? "Remove from Library?" : "Remove Internal Game?"
            confirmMessage = pkg.isExternal
                ? "Removes \(pkg.name) from Switchitup's library and clears its small local code copy. No files on your external drive and no saves will be deleted."
                : "Deletes the internal copy of \(pkg.name) from iPad storage. Your saves and settings will be preserved."
            confirmActionLabel = "Remove"
            confirmDestructive = true
            confirmOnAccept = {
                library.removeGameFromLibrary(pkg)
                screen = .home
            }
            showConfirmDialog = true
        case .closeSoftware:
            let canRelaunch = sw_can_relaunch_app()
            confirmTitle = "Close \(pkg.name)?"
            confirmMessage = canRelaunch
                ? "Saves and shader cache will be saved first, then Switchitup will restart cleanly back to the Home Menu so you can launch this or another game."
                : "Your saves and shader cache will be saved first. Switchitup will close cleanly — reopen it to start this or another game fresh."
            confirmActionLabel = canRelaunch ? "Close Software" : "Save & Close Switchitup"
            confirmDestructive = true
            confirmOnAccept = {
                if canRelaunch {
                    sw_close_active_game()
                } else if isSuspended {
                    sw_shutdown_app()
                } else {
                    front_ios_quit()
                }
            }
            showConfirmDialog = true
        }
    }

    private func gameDetailView(_ pkg: SwitchGamePackage) -> some View {
        let currentPkg = library.games.first(where: { $0.id == pkg.id }) ?? pkg
        let prefs = SwitchGamePrefs.load(for: currentPkg.titleID)
        let isSuspended = (activeSuspendedTitleID == currentPkg.titleID)
        let actions = gameDetailActions(for: currentPkg)
        let safeFocus = min(max(0, gameDetailFocusIdx), max(0, actions.count - 1))

        return ScrollViewReader { scrollProxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    Button { screen = .home } label: {
                        Label("Home Menu (B)", systemImage: "chevron.left")
                            .font(.system(.callout, design: .rounded).weight(.semibold))
                            .padding(.horizontal, 16).padding(.vertical, 9)
                            .background(SwitchTheme.surface, in: Capsule())
                            .overlay(Capsule().stroke(SwitchTheme.border, lineWidth: 1))
                    }
                    .buttonStyle(.plain)

                    HStack(alignment: .top, spacing: 36) {
                        VStack(spacing: 16) {
                            gameTileCard(pkg: currentPkg, focused: false)
                            HStack(spacing: 10) {
                                Circle().fill(currentPkg.isExternal && !currentPkg.isExternalConnected ? SwitchTheme.amber : SwitchTheme.mint).frame(width: 10, height: 10)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(currentPkg.storageBadgeText)
                                        .font(.footnote.weight(.bold)).foregroundStyle(SwitchTheme.ink)
                                    Text(currentPkg.isExternal
                                         ? (currentPkg.cacheOnExternalDrive ? "Saves on iPad • Cache on Drive" : "Saves & Cache on iPad")
                                         : "UI suspends & releases RAM while playing")
                                        .font(.caption).foregroundStyle(SwitchTheme.muted)
                                }
                            }
                            .padding(12)
                            .frame(width: 240, alignment: .leading)
                            .background(SwitchTheme.mint.opacity(0.12), in: RoundedRectangle(cornerRadius: 14))
                        }

                        VStack(alignment: .leading, spacing: 14) {
                            Text(currentPkg.name)
                                .font(.system(.largeTitle, design: .rounded).weight(.bold))
                            Text("\(currentPkg.publisher)  •  Ver. \(currentPkg.version)")
                                .font(.callout).foregroundStyle(SwitchTheme.muted)

                            if currentPkg.isExternal && !currentPkg.isExternalConnected {
                                HStack(spacing: 12) {
                                    Image(systemName: "externaldrive.badge.exclamationmark")
                                        .font(.title2).foregroundStyle(SwitchTheme.amber)
                                    VStack(alignment: .leading, spacing: 3) {
                                        Text("External Drive Not Connected")
                                            .font(.subheadline.weight(.bold))
                                        Text("Plug in your USB drive or microSD card reader, then press Play to retry or choose Reconnect External Folder.")
                                            .font(.caption).foregroundStyle(SwitchTheme.muted)
                                    }
                                }
                                .padding(14)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .background(SwitchTheme.amber.opacity(0.14), in: RoundedRectangle(cornerRadius: 14))
                                .overlay(RoundedRectangle(cornerRadius: 14).stroke(SwitchTheme.amber.opacity(0.55), lineWidth: 1))
                            }

                            HStack(spacing: 10) {
                                summaryPill("\(prefs.fpsTarget) fps", tint: SwitchTheme.cyanDeep, bg: SwitchTheme.cyan.opacity(0.15))
                                summaryPill(prefs.opMode == "1" ? "Docked" : "Handheld", tint: SwitchTheme.ink, bg: SwitchTheme.surfaceAlt)
                                summaryPill("\(Int(round(prefs.renderScale * 100)))% Scale", tint: SwitchTheme.ink, bg: SwitchTheme.surfaceAlt)
                                summaryPill(prefs.ramLimitMB > 0 ? String(format: "RAM %.1f GB", Double(prefs.ramLimitMB) / 1024.0) : "RAM Auto",
                                            tint: Color(red: 0.02, green: 0.37, blue: 0.27), bg: SwitchTheme.mint.opacity(0.14))
                            }

                            ForEach(Array(actions.enumerated()), id: \.offset) { idx, action in
                                let focused = (idx == safeFocus)
                                gameDetailButton(action: action, pkg: currentPkg, prefs: prefs, isSuspended: isSuspended, focused: focused)
                                    .id("gd_\(idx)")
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
            .onChange(of: gameDetailScrollTick) { _, _ in
                withAnimation(.easeOut(duration: 0.14)) {
                    scrollProxy.scrollTo("gd_\(min(max(0, gameDetailFocusIdx), max(0, actions.count - 1)))", anchor: .center)
                }
            }
        }
    }

    @ViewBuilder
    private func gameDetailButton(action: GameDetailAction, pkg: SwitchGamePackage, prefs: SwitchGamePrefs, isSuspended: Bool, focused: Bool) -> some View {
        switch action {
        case .playOrResume:
            Button { triggerGameDetailAction(action, pkg: pkg) } label: {
                HStack(spacing: 10) {
                    Image(systemName: pkg.isExternal && !pkg.isExternalConnected ? "arrow.clockwise" : "play.fill")
                        .font(.system(size: 20, weight: .bold))
                    Text(isSuspended ? "Resume Game" : (pkg.isExternal && !pkg.isExternalConnected ? "Retry Launch (Check Drive)" : "Play Game"))
                        .font(.system(.title3, design: .rounded).weight(.bold))
                }
                .foregroundStyle(.white)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 15)
                .background((pkg.isExternal && !pkg.isExternalConnected ? SwitchTheme.amber : SwitchTheme.cyan), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous).stroke(focused ? SwitchTheme.ink : Color.clear, lineWidth: 3))
            }
            .buttonStyle(.plain)

        case .reconnectExternal:
            Button { triggerGameDetailAction(action, pkg: pkg) } label: {
                Label("Reconnect External Folder…", systemImage: "folder.badge.questionmark")
                    .font(.system(.callout, design: .rounded).weight(.bold))
                    .foregroundStyle(.white)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 13)
                    .background(SwitchTheme.amber, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).stroke(focused ? SwitchTheme.ink : Color.clear, lineWidth: 3))
            }
            .buttonStyle(.plain)

        case .openSettings:
            Button { triggerGameDetailAction(action, pkg: pkg) } label: {
                Label("Open Game Settings (Frame Rate, Mode, RAM, Controls)", systemImage: "gearshape.fill")
                    .font(.system(.callout, design: .rounded).weight(.semibold))
                    .foregroundStyle(SwitchTheme.ink)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 13)
                    .background(SwitchTheme.surfaceAlt, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).stroke(focused ? SwitchTheme.cyan : Color.clear, lineWidth: 3))
            }
            .buttonStyle(.plain)

        case .forceSign:
            let dylibPath = pkg.directoryURL.appendingPathComponent("code/game.dylib").path
            let stageStatus = library.bundleCodeStatus(for: pkg)
            let alreadySigned = sw_signer_is_signed_for_current_cert(dylibPath, pkg.titleID)
            let _ = signerRefreshTick
            let isReady = (stageStatus == .bundledUpToDate || alreadySigned)
            Button { triggerGameDetailAction(action, pkg: pkg) } label: {
                HStack(spacing: 10) {
                    Image(systemName: isReady ? "checkmark.seal.fill" : "signature")
                        .foregroundStyle(isReady ? SwitchTheme.mint : SwitchTheme.cyanDeep)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(stageStatus == .bundledUpToDate
                             ? "Game Code Staged in App Bundle ✓"
                             : (stageStatus == .bundledOutdated
                                ? "Update Staged Game Code for FlekDeck"
                                : (library.isAppFrameworksWritable
                                   ? "Stage Game Code for FlekDeck Force Sign"
                                   : (alreadySigned ? "Force Sign Game Code (Signed ✓)" : "Force Sign Game Code (Optional .p12)"))))
                            .font(.subheadline.weight(.semibold)).foregroundStyle(SwitchTheme.ink)
                        Text(stageStatus == .bundledUpToDate
                             ? "In Switchitup.app/Frameworks — Force Sign Switchitup in FlekDeck to sign all games together (press A to re-stage)."
                             : (library.isAppFrameworksWritable
                                ? "Copies only the small code file into Switchitup.app/Frameworks, then Force Sign Switchitup in FlekDeck (no .p12 needed)."
                                : (sw_signer_has_certificate()
                                   ? "Signs local game.dylib with your Keychain certificate."
                                   : "Use Licence Builder in the PC Panel (or import a .p12 in Settings).")))
                            .font(.caption).foregroundStyle(SwitchTheme.muted)
                    }
                    Spacer()
                }
                .padding(13)
                .background(SwitchTheme.surfaceAlt, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).stroke(focused ? SwitchTheme.cyan : Color.clear, lineWidth: 3))
            }
            .buttonStyle(.plain)

        case .moveGame:
            Button { triggerGameDetailAction(action, pkg: pkg) } label: {
                Label(
                    pkg.isExternal ? "Move Game to iPad Storage…" : "Move Game to External Drive…",
                    systemImage: pkg.isExternal ? "ipad.and.arrow.forward" : "externaldrive.badge.plus"
                )
                .font(.system(.callout, design: .rounded).weight(.semibold))
                .foregroundStyle(SwitchTheme.ink)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 13)
                .background(SwitchTheme.surfaceAlt, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).stroke(focused ? SwitchTheme.cyan : Color.clear, lineWidth: 3))
            }
            .buttonStyle(.plain)

        case .toggleExternalCache:
            Button { triggerGameDetailAction(action, pkg: pkg) } label: {
                HStack(spacing: 10) {
                    Image(systemName: "cylinder.split.1x2.fill").foregroundStyle(SwitchTheme.cyanDeep)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Pipeline Cache Location: \(pkg.cacheOnExternalDrive ? "External Drive" : "iPad Storage (Default)")")
                            .font(.subheadline.weight(.semibold)).foregroundStyle(SwitchTheme.ink)
                        Text(pkg.cacheOnExternalDrive
                             ? "Stored in switchitup_cache/ inside the external game folder to save iPad space."
                             : "Stored on your iPad for fastest loading. Press A or tap to store on the external drive.")
                            .font(.caption).foregroundStyle(SwitchTheme.muted)
                    }
                    Spacer()
                    Text("Switch").font(.caption.weight(.bold)).foregroundStyle(SwitchTheme.cyanDeep)
                }
                .padding(13)
                .background(SwitchTheme.bg, in: RoundedRectangle(cornerRadius: 16))
                .overlay(RoundedRectangle(cornerRadius: 16).stroke(focused ? SwitchTheme.cyan : SwitchTheme.border, lineWidth: focused ? 3 : 1))
            }
            .buttonStyle(.plain)

        case .openAmiibo:
            Button { triggerGameDetailAction(action, pkg: pkg) } label: {
                HStack(spacing: 12) {
                    Circle().fill(SwitchTheme.purple).frame(width: 38, height: 38)
                        .overlay(Image(systemName: "wave.3.right").foregroundStyle(.white))
                    VStack(alignment: .leading, spacing: 2) {
                        Text(amiibo.activeTagName.isEmpty ? (prefs.selectedAmiibo.isEmpty ? "No Amiibo Selected" : prefs.selectedAmiibo) : "On Reader: \(amiibo.activeTagName)")
                            .font(.subheadline.weight(.semibold)).foregroundStyle(SwitchTheme.ink)
                        Text("Open Amiibo App — tap before launch or use in-game wheel")
                            .font(.caption).foregroundStyle(SwitchTheme.muted)
                    }
                    Spacer()
                    Image(systemName: "chevron.right").foregroundStyle(SwitchTheme.muted)
                }
                .padding(13)
                .background(SwitchTheme.bg, in: RoundedRectangle(cornerRadius: 16))
                .overlay(RoundedRectangle(cornerRadius: 16).stroke(focused ? SwitchTheme.cyan : SwitchTheme.border, lineWidth: focused ? 3 : 1))
            }
            .buttonStyle(.plain)

        case .changeIcon:
            Button { triggerGameDetailAction(action, pkg: pkg) } label: {
                Label(library.hasCustomIcon(for: pkg.titleID) ? "Change or Reset Game Icon…" : "Set Custom Game Icon…", systemImage: "photo.badge.plus")
                    .font(.system(.callout, design: .rounded).weight(.semibold))
                    .foregroundStyle(SwitchTheme.ink)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 13)
                    .background(SwitchTheme.surface, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).stroke(focused ? SwitchTheme.cyan : SwitchTheme.border, lineWidth: focused ? 3 : 1))
            }
            .buttonStyle(.plain)

        case .prepareShaders:
            Button { triggerGameDetailAction(action, pkg: pkg) } label: {
                Label("Prepare Shaders in Background", systemImage: "square.stack.3d.up")
                    .font(.system(.callout, design: .rounded).weight(.semibold))
                    .foregroundStyle(SwitchTheme.ink)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 13)
                    .background(SwitchTheme.surface, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).stroke(focused ? SwitchTheme.cyan : SwitchTheme.border, lineWidth: focused ? 3 : 1))
            }
            .buttonStyle(.plain)

        case .removeFromLibrary:
            Button { triggerGameDetailAction(action, pkg: pkg) } label: {
                Label(
                    pkg.isExternal ? "Remove from Library (Keeps External Files & Saves)" : "Remove Game from iPad (Keeps Saves)",
                    systemImage: "trash"
                )
                .font(.callout.weight(.semibold))
                .foregroundStyle(SwitchTheme.coral)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 12)
                .background(SwitchTheme.coral.opacity(0.08), in: RoundedRectangle(cornerRadius: 14))
                .overlay(RoundedRectangle(cornerRadius: 14).stroke(focused ? SwitchTheme.coral : SwitchTheme.coral.opacity(0.35), lineWidth: focused ? 3 : 1))
            }
            .buttonStyle(.plain)

        case .closeSoftware:
            Button { triggerGameDetailAction(action, pkg: pkg) } label: {
                Text("Close Game (Keeps Saves)")
                    .font(.callout.weight(.semibold))
                    .foregroundStyle(SwitchTheme.coral)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 12)
                    .background(SwitchTheme.coral.opacity(0.08), in: RoundedRectangle(cornerRadius: 14))
                    .overlay(RoundedRectangle(cornerRadius: 14).stroke(focused ? SwitchTheme.coral : SwitchTheme.coral.opacity(0.4), lineWidth: focused ? 3 : 1))
            }
            .buttonStyle(.plain)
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
            do { _ = try SwitchSaveLocation.shared.readyURL() }
            catch { launchError = "Saves are unavailable: \(error.localizedDescription)"; return }
            launchOrResume(pkg)
            return
        }
        if let activeID = activeSuspendedTitleID, activeID != pkg.titleID {
            let activeName = library.games.first(where: { $0.titleID == activeID })?.name ?? activeID
            let canRelaunch = sw_can_relaunch_app()
            confirmTitle = "Switch to \(pkg.name)?"
            confirmMessage = canRelaunch
                ? "\(activeName) is currently suspended in memory. Save progress, close \(activeName), and launch \(pkg.name)?"
                : "\(activeName) is currently suspended in memory. Save progress and close Switchitup so you can reopen it and launch \(pkg.name)?"
            confirmActionLabel = canRelaunch ? "Save & Switch Game" : "Save & Close Switchitup"
            confirmDestructive = true
            confirmOnAccept = {
                if canRelaunch {
                    sw_set_pending_autolaunch_title_id(pkg.titleID)
                    sw_close_active_game()
                } else {
                    sw_shutdown_app()
                }
            }
            showConfirmDialog = true
            return
        }
        do {
            _ = try SwitchSaveLocation.shared.readyURL()
        } catch {
            launchError = "Saves are unavailable: \(error.localizedDescription)"
            return
        }
        if pkg.isExternal {
            if library.ensureExternalReadyForLaunch(pkg) == nil {
                library.reload()
                launchError = "External drive for \(pkg.name) is not connected. Plug in your USB drive or microSD card reader, then try again or choose Reconnect External Folder."
                return
            }
        }
        guard prepareSaveEnvironment(for: pkg.titleID) else { return }
        userPickerPkg = pkg
    }

    private func prepareSaveEnvironment(for titleID: String) -> Bool {
        var error = [CChar](repeating: 0, count: 1024)
        guard sw_prepare_save_env_for_title(titleID, &error, error.count) != 0 else {
            launchError = "Saves are unavailable: \(String(cString: error))"
            return false
        }
        return true
    }

    private func importPendingP12(password: String) {
        guard let bytes = pendingP12Data else { return }
        pendingP12Data = nil
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("sw_import_\(UUID().uuidString).p12")
        defer { try? FileManager.default.removeItem(at: tmp) }
        do {
            try bytes.write(to: tmp, options: .atomic)
        } catch {
            clearPendingSigningImport()
            storageBanner = "Could not stage .p12 file: \(error.localizedDescription)"
            return
        }
        var sumBuf = [CChar](repeating: 0, count: 256)
        var errBuf = [CChar](repeating: 0, count: 256)
        let ok = sw_signer_import_p12(tmp.path, password, &sumBuf, sumBuf.count, &errBuf, errBuf.count)
        signerRefreshTick += 1
        if ok != 0 {
            let msg = "Signing certificate saved to iOS Keychain: \(String(cString: sumBuf))"
            storageBanner = msg
            library.statusBanner = msg
            if let pkg = pendingSignAfterImportPkg {
                let retry = pendingSignAfterImportRetry
                pendingSignAfterImportPkg = nil
                pendingSignAfterImportRetry = false
                forceSignGame(pkg, retryLaunch: retry)
            }
        } else {
            let err = String(cString: errBuf)
            storageBanner = "Certificate import failed: \(err)"
            launchError = "Certificate import failed: \(err)"
            clearPendingSigningImport()
        }
    }

    private func forceSignGame(_ pkg: SwitchGamePackage, retryLaunch: Bool) {
        if activeSuspendedTitleID == pkg.titleID {
            launchError = "Close the running game first before signing its game code."
            return
        }
        if !sw_signer_has_certificate() {
            pendingSignAfterImportPkg = pkg
            pendingSignAfterImportRetry = retryLaunch
            pickingP12File = true
            return
        }
        let dylibURL: URL
        if pkg.isExternal {
            // Always sign ONLY the local container copy of code/game.dylib (never touch external drive)
            if library.ensureExternalReadyForLaunch(pkg) == nil && !FileManager.default.fileExists(atPath: pkg.directoryURL.appendingPathComponent("code/game.dylib").path) {
                launchError = "External drive is not connected and no local game.dylib copy exists yet. Connect the drive first."
                return
            }
            dylibURL = pkg.directoryURL.appendingPathComponent("code/game.dylib")
        } else {
            dylibURL = pkg.directoryURL.appendingPathComponent("code/game.dylib")
        }
        guard FileManager.default.fileExists(atPath: dylibURL.path) else {
            launchError = "No code/game.dylib found for \(pkg.name)."
            return
        }
        var errBuf = [CChar](repeating: 0, count: 512)
        let ok = sw_signer_sign_dylib(dylibURL.path, pkg.titleID, &errBuf, errBuf.count)
        signerRefreshTick += 1
        if ok != 0 {
            library.statusBanner = "Signed \(pkg.name) (code/game.dylib) with your certificate."
            if retryLaunch {
                launchOrResume(pkg)
            }
        } else {
            launchErrorPkg = pkg
            launchError = "Force Sign failed (original game.dylib preserved): \(String(cString: errBuf))"
        }
    }

    /// Signs the local code/game.dylib with the imported certificate when one is
    /// present and the copy is not already signed for it, so launching a newly
    /// added game does not require a manual Force Sign step. Signing failures are
    /// diagnostic-only: the launch error path still reports the real problem.
    private func autoSignGameCodeIfNeeded(_ pkg: SwitchGamePackage, localDir: URL) {
        guard !pkg.isLegacyEmbedded, sw_signer_has_certificate() else { return }
        let dylib = localDir.appendingPathComponent("code/game.dylib")
        guard FileManager.default.fileExists(atPath: dylib.path),
              !sw_signer_is_signed_for_current_cert(dylib.path, pkg.titleID) else { return }
        var errBuf = [CChar](repeating: 0, count: 512)
        if sw_signer_sign_dylib(dylib.path, pkg.titleID, &errBuf, errBuf.count) != 0 {
            library.statusBanner = "Signed \(pkg.name) game code."
        } else {
            SwitchDiagnostics.record("Auto sign failed for \(pkg.titleID): \(String(cString: errBuf))")
        }
    }

    private func launchOrResume(_ pkg: SwitchGamePackage) {
        let title = pkg.titleID.uppercased()
        let validTitle = title.count == 16 && title.unicodeScalars.allSatisfy {
            CharacterSet(charactersIn: "0123456789ABCDEF").contains($0)
        }
        let diagnosticTitle = validTitle ? title : "invalid-title"
        SwitchDiagnostics.record("Launch requested: \(diagnosticTitle), \(pkg.isExternal ? "external" : "internal")")
        do { _ = try SwitchSaveLocation.shared.readyURL() }
        catch { launchError = "Saves are unavailable: \(error.localizedDescription)"; return }
        library.recordGamePlayed(pkg.titleID)
        let prefs = SwitchGamePrefs.load(for: pkg.titleID)
        prefs.applyToEnvironment(applyNetwork: activeSuspendedTitleID != pkg.titleID)

        if activeSuspendedTitleID == pkg.titleID {
            pad.stop()
            controllers.stopObserving()
            SwitchIconCache.shared.clearAll()
            onResumeGame()
            return
        }
        if pkg.isLegacyEmbedded {
            pad.stop()
            controllers.stopObserving()
            SwitchIconCache.shared.clearAll()
            onLaunchGame()
            return
        }

        let localDir: URL
        let dataDir: URL
        if pkg.isExternal {
            guard let resolved = library.ensureExternalReadyForLaunch(pkg) else {
                library.reload()
                launchError = "External drive for \(pkg.name) is not connected. Plug in your USB drive or microSD card reader and try again."
                return
            }
            localDir = resolved.localDir
            dataDir = resolved.dataDir
        } else {
            localDir = pkg.directoryURL
            dataDir = pkg.directoryURL
        }

        autoSignGameCodeIfNeeded(pkg, localDir: localDir)

        // Release all UI resources before handing control to the game
        pad.stop()
        controllers.stopObserving()
        SwitchIconCache.shared.clearAll()

        var errBuf = [CChar](repeating: 0, count: 512)
        let ok = sw_launch_game_package_ex(
            localDir.path,
            dataDir.path,
            pkg.titleID,
            pkg.isExternal,
            pkg.cacheOnExternalDrive,
            &errBuf,
            errBuf.count
        )
        if ok != 0 {
            SwitchDiagnostics.record("Launch accepted: \(diagnosticTitle)")
            onLaunchGame()
        } else {
            SwitchDiagnostics.record("Launch rejected: \(diagnosticTitle)")
            // Re-attach UI on failure
            pad.start()
            controllers.startObserving()
            launchErrorPkg = pkg
            launchError = String(cString: errBuf)
        }
    }

    // MARK: - Dedicated Settings App (Per-Game Scope, Plain English)

    private func settingsAppView(initialTitleID: String, initialCategory: SwitchSettingsCategory, returnToGame: SwitchGamePackage?) -> some View {
        SwitchSettingsPane(
            library: library,
            games: library.games,
            pad: pad,
            amiibo: amiibo,
            startInDetail: returnToGame != nil,
            memUsedBytes: memUsedBytes,
            memAvailBytes: memAvailBytes,
            selectedTitleID: initialTitleID,
            selectedCategory: initialCategory,
            onBack: {
                if let g = returnToGame {
                    let refreshed = library.games.first(where: { $0.id == g.id }) ?? g
                    screen = .game(refreshed)
                } else {
                    screen = .home
                }
            },
            onPickPackage: { packagePicker.begin(.importToIPad) },
            onAddExternalPackage: { beginExternalPackagePicker() },
            onChooseSavesFolder: {
                if sw_active_title_id(nil, 0) != 0 {
                    storageBanner = "Close the suspended game before changing the saves location."
                } else {
                    pickingSavesFolder = true
                }
            },
            onMoveSavesFolder: {
                if sw_active_title_id(nil, 0) != 0 {
                    storageBanner = "Close the suspended game before changing the saves location."
                } else {
                    pickingMoveSavesFolder = true
                }
            },
            isAppFrameworksWritable: library.isAppFrameworksWritable,
            gamesNeedingBundleStageCount: library.gamesNeedingBundleStageCount,
            onStageAllForFlekDeck: {
                let res = library.stageAllGameCodeIntoAppBundle()
                signerRefreshTick += 1
                let total = res.staged + res.upToDate
                if res.failed.isEmpty {
                    storageBanner = "Staged/verified \(total) game(s) in Switchitup.app/Frameworks! Switch to FlekDeck, long-press Switchitup, and tap Force Sign to sign all games together."
                } else {
                    storageBanner = "Staged \(res.staged) game(s); failed: \(res.failed.joined(separator: "; "))"
                }
            },
            onRefreshAllSignedGames: {
                guard sw_active_title_id(nil, 0) == 0 else {
                    storageBanner = "Close the suspended game before refreshing signatures."
                    return
                }
                guard sw_signer_has_certificate() else {
                    storageBanner = "Import your renewed .p12 certificate first."
                    return
                }
                var ok = 0
                var errs: [String] = []
                for pkg in library.games where !pkg.isLegacyEmbedded {
                    let dylibPath = pkg.directoryURL.appendingPathComponent("code/game.dylib").path
                    guard FileManager.default.fileExists(atPath: dylibPath) else {
                        errs.append("\(pkg.name): no local game code")
                        continue
                    }
                    var errBuf = [CChar](repeating: 0, count: 512)
                    if sw_signer_sign_dylib(dylibPath, pkg.titleID, &errBuf, errBuf.count) != 0 {
                        ok += 1
                    } else {
                        errs.append("\(pkg.name): \(String(cString: errBuf))")
                    }
                }
                signerRefreshTick += 1
                if errs.isEmpty {
                    storageBanner = "Refreshed signatures for \(ok) game(s). Game data, external links, saves & caches were preserved."
                } else {
                    storageBanner = "Refreshed \(ok) game(s); errors: \(errs.joined(separator: "; "))"
                }
            },
            onImportP12: { pickingP12File = true },
            onImportProvision: { pickingProvisionFile = true },
            onClearSigningCert: {
                sw_signer_clear_credentials()
                signerRefreshTick += 1
                storageBanner = "Removed signing certificate and profile from iOS Keychain."
            },
            signerRefreshTick: signerRefreshTick,
            onOpenControllers: { screen = .controllers },
            onOpenKeyboard: { title, sub, placeholder, initial, done in
                kbdTitle = title
                kbdSubtitle = sub
                kbdPlaceholder = placeholder
                kbdInitial = initial
                kbdSecure = false
                kbdOnDone = done
                showMenuKeyboard = true
            },
            isOverlayActive: hasModalOverlay,
            storageBanner: storageBanner
        )
        .id("settings_\(initialTitleID)_\(returnToGame?.id ?? "home")")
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
        if anyFolderPickerOpen {
            if case .back = cmd {
                cancelPickers()
                SwitchImportBrowser.dismissPresentedPicker()
                SwitchImportBrowser.stopWatching()
            }
            return
        }
        if case .home = cmd {
            userPickerPkg = nil
            editingPadStyle = nil
            if showMenuKeyboard && kbdSecure { clearPendingSigningImport() }
            showMenuKeyboard = false
            kbdOnDone = nil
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
                else if focusedGameIdx < library.games.count {
                    gameDetailFocusIdx = 0
                    screen = .game(library.games[focusedGameIdx])
                } else {
                    showImportChoice = true
                }
            case .secondaryY:
                screen = .controllers
            case .options, .secondaryX:
                let pkg = focusedGameIdx < library.games.count ? library.games[focusedGameIdx] : nil
                let tid = pkg?.titleID ?? "global"
                screen = .settings(titleID: tid, category: .performance, returnToGame: nil)
            default: break
            }
        case .game(let pkg):
            let currentPkg = library.games.first(where: { $0.id == pkg.id }) ?? pkg
            let actions = gameDetailActions(for: currentPkg)
            switch cmd {
            case .back: screen = .home
            case .up:
                gameDetailFocusIdx = max(0, gameDetailFocusIdx - 1)
                gameDetailScrollTick += 1
            case .down:
                gameDetailFocusIdx = min(max(0, actions.count - 1), gameDetailFocusIdx + 1)
                gameDetailScrollTick += 1
            case .confirm:
                let idx = min(max(0, gameDetailFocusIdx), max(0, actions.count - 1))
                if idx < actions.count {
                    triggerGameDetailAction(actions[idx], pkg: currentPkg)
                }
            case .secondaryX, .options:
                screen = .settings(titleID: currentPkg.titleID, category: .performance, returnToGame: currentPkg)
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
    @ObservedObject var library: SwitchLibraryStore
    @ObservedObject private var userProfiles = SwitchUserProfileStore.shared
    let games: [SwitchGamePackage]
    @State private var settingsUsers: [AccountUsers.Entry] = []
    @State private var selectedUserSlot: Int = SwitchUserProfileStore.shared.activeUserSlot
    @State private var userSaves: [SwitchUserSaveEntry] = []
    @State private var usersBanner: String? = nil
    @ObservedObject var pad: SwitchitupPadNavigator
    @ObservedObject var amiibo: SwitchAmiiboStore
    let startInDetail: Bool
    @State private var focusInDetail: Bool = false
    @State private var focusedRow: Int = 0
    @State private var scrollTick: Int = 0
    let memUsedBytes: UInt64
    let memAvailBytes: UInt64
    @State var selectedTitleID: String
    @State var selectedCategory: SwitchSettingsCategory
    let onBack: () -> Void
    @AppStorage("sw.ui.theme") private var themeMode: String = "light"
    let onPickPackage: () -> Void
    let onAddExternalPackage: () -> Void
    let onChooseSavesFolder: () -> Void
    let onMoveSavesFolder: () -> Void
    let isAppFrameworksWritable: Bool
    let gamesNeedingBundleStageCount: Int
    let onStageAllForFlekDeck: () -> Void
    let onRefreshAllSignedGames: () -> Void
    let onImportP12: () -> Void
    let onImportProvision: () -> Void
    let onClearSigningCert: () -> Void
    let signerRefreshTick: Int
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
                            scrollTick += 1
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
                            case .users: usersSection
                            case .advanced: advancedSection
                            }
                        }
                        .padding(24)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(SwitchTheme.surface, in: RoundedRectangle(cornerRadius: 22))
                    .overlay(RoundedRectangle(cornerRadius: 22).stroke(focusInDetail ? SwitchTheme.cyan : SwitchTheme.border, lineWidth: focusInDetail ? 2 : 1))
                    .onChange(of: scrollTick) { _, _ in
                        withAnimation(.easeOut(duration: 0.15)) { scrollProxy.scrollTo("srow_\(focusedRow)", anchor: .center) }
                    }
                }
            }
            .padding(.horizontal, 32).padding(.bottom, 12)
        }
        .onAppear {
            prefs = SwitchGamePrefs.load(for: selectedTitleID)
            refreshUsersData()
            if startInDetail {
                focusInDetail = true
                focusedRow = 0
                scrollTick += 1
            }
        }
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
        case .controls: return 13
        case .users: return 6
        case .advanced: return 10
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
                scrollTick += 1
            case .down:
                selectedCategory = cats[(catIdx + 1) % cats.count]
                focusedRow = 0
                scrollTick += 1
            case .right, .confirm:
                focusInDetail = true
                focusedRow = 0
                scrollTick += 1
            case .back:
                onBack()
            default: break
            }
        } else {
            let maxRow = max(0, rowCountForCategory - 1)
            switch cmd {
            case .up:
                focusedRow = max(0, focusedRow - 1)
                scrollTick += 1
            case .down:
                focusedRow = min(maxRow, focusedRow + 1)
                scrollTick += 1
            case .back:
                if startInDetail { onBack() } else { focusInDetail = false }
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
            case 4:
                prefs.touchControlsMode = cycleValue(prefs.touchControlsMode, in: ["auto", "on", "off"], delta: delta)
                return true
            case 6:
                prefs.menuButton = cycleValue(prefs.menuButton, in: ["dim", "fade", "off"], delta: delta)
                return true
            case 9:
                prefs.deadzoneL = cycleValue(prefs.deadzoneL, in: Self.deadzoneOptions.map(\.0), delta: delta)
                return true
            case 10:
                prefs.deadzoneR = cycleValue(prefs.deadzoneR, in: Self.deadzoneOptions.map(\.0), delta: delta)
                return true
            default: return false
            }
        case .users:
            switch focusedRow {
            case 0:
                if !settingsUsers.isEmpty {
                    let curIdx = settingsUsers.firstIndex(where: { $0.slot == selectedUserSlot }) ?? 0
                    let nextIdx = (curIdx + delta + settingsUsers.count) % settingsUsers.count
                    selectedUserSlot = settingsUsers[nextIdx].slot
                    refreshSelectedUserSaves()
                }
                return true
            case 3:
                let ids = SwitchColorPreset.all.map(\.id)
                let next = cycleValue(userProfiles.userColorPreset(for: selectedUserSlot).id, in: ids, delta: delta)
                userProfiles.setUserColor(next, for: selectedUserSlot)
                return true
            case 4:
                let ids = ["follow"] + SwitchColorPreset.all.map(\.id)
                let next = cycleValue(userProfiles.menuColorID(for: selectedUserSlot), in: ids, delta: delta)
                userProfiles.setMenuColor(next, for: selectedUserSlot)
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
            case 4: prefs.touchControlsMode = cycleValue(prefs.touchControlsMode, in: ["auto", "on", "off"], delta: 1)
            case 5: prefs.touchHaptics.toggle()
            case 6: prefs.menuButton = cycleValue(prefs.menuButton, in: ["dim", "fade", "off"], delta: 1)
            case 7: prefs.pressToJoin.toggle()
            case 8: prefs.buttonsByLetter.toggle()
            case 9: prefs.deadzoneL = cycleValue(prefs.deadzoneL, in: Self.deadzoneOptions.map(\.0), delta: 1)
            case 10: prefs.deadzoneR = cycleValue(prefs.deadzoneR, in: Self.deadzoneOptions.map(\.0), delta: 1)
            case 11: prefs.switch2Pads.toggle()
            case 12: prefs.muteAudio.toggle()
            default: break
            }
        case .users:
            switch focusedRow {
            case 0: _ = nudgeFocusedControl(1)
            case 1:
                userProfiles.activeUserSlot = selectedUserSlot
                usersBanner = "Active profile set to \(selectedUserName)."
            case 2:
                promptRenameSelectedUser()
            case 3, 4:
                _ = nudgeFocusedControl(1)
            case 5:
                promptAddNewUser()
            default: break
            }
        case .advanced:
            switch focusedRow {
            case 0: onChooseSavesFolder()
            case 1: onMoveSavesFolder()
            case 2: onAddExternalPackage()
            case 3: onPickPackage()
            case 4: onStageAllForFlekDeck()
            case 5: onImportP12()
            case 6: onRefreshAllSignedGames()
            case 7: onImportProvision()
            case 8: onClearSigningCert()
            case 9: resetToDefaults()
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

            sliderRow(rowIdx: 1, title: "RAM Limiter", valueText: prefs.ramLimitMB == 0 ? "Automatic" : String(format: "%.1f GB", capGB), subtitle: "Soft target, not a hard cap. Restart Switchitup to fully apply changes. Left/Right adjusts; A toggles Automatic.") {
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
            settingRow(title: "Local Network Play (LAN)", rowIdx: 0, subtitle: "Enable before starting the game. Changes require closing and reopening the game.") {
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
                    Text("Switchitup devices use Wi-Fi discovery. For a Switch running ldn_mitm, enter its local IPv4 address here; enter multiple addresses separated by commas.")
                        .font(.caption).foregroundStyle(SwitchTheme.muted)
                }
                .padding(10)
                .background(focusInDetail && focusedRow == 1 ? SwitchTheme.cyan.opacity(0.08) : Color.clear, in: RoundedRectangle(cornerRadius: 12))
                .overlay(focusBox(1))
            }
            .buttonStyle(.plain)
            .id("srow_1")

            VStack(alignment: .leading, spacing: 6) {
                Text("Joining a local session").font(.footnote.weight(.bold))
                Text("Connect both devices to the same local network and allow FlekDeck local network access. Open the game's local play menu to host or join.")
                    .font(.caption).foregroundStyle(SwitchTheme.muted)
                Text("Local Wireless requires a Switch running ldn_mitm; a stock Switch needs a game with its own LAN Play mode. Compatibility varies by game and has not been verified on this iPad.")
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
            settingRow(title: "On-Screen Touch Controls", rowIdx: 4, subtitle: "Auto hides virtual buttons when a controller is connected. Force Always On or Always Off per game.") {
                Picker("On-Screen Controls", selection: $prefs.touchControlsMode) {
                    Text("Auto").tag("auto")
                    Text("Always On").tag("on")
                    Text("Always Off").tag("off")
                }
                .pickerStyle(.segmented)
                .frame(width: 280)
            }
            Divider()
            settingRow(title: "Touch Feedback", rowIdx: 5, subtitle: "Short tactile feedback when pressing virtual on-screen controls.") {
                Toggle("", isOn: $prefs.touchHaptics).labelsHidden()
            }
            Divider()
            settingRow(title: "Menu Button", rowIdx: 6, subtitle: "Appearance of the in-game corner menu button.") {
                Picker("Menu Button", selection: $prefs.menuButton) {
                    Text("Dimmed").tag("dim")
                    Text("Auto-hide").tag("fade")
                    Text("Off").tag("off")
                }
                .pickerStyle(.segmented)
                .frame(width: 260)
            }
            Divider()
            settingRow(title: "Press a Button to Join", rowIdx: 7, subtitle: "Controllers join as the next free player when you press a button.") {
                Toggle("", isOn: $prefs.pressToJoin).labelsHidden()
            }
            Divider()
            settingRow(title: "Buttons by Letter", rowIdx: 8, subtitle: "Map non-Nintendo face buttons by letter instead of Nintendo physical position.") {
                Toggle("", isOn: $prefs.buttonsByLetter).labelsHidden()
            }
            Divider()
            settingRow(title: "Left Stick Dead Zone", rowIdx: 9, subtitle: "Inner dead zone for the left analog stick (Left/Right or A to cycle).") {
                Picker("Left Dead Zone", selection: $prefs.deadzoneL) {
                    ForEach(Self.deadzoneOptions, id: \.0) { opt in
                        Text(opt.1).tag(opt.0)
                    }
                }
                .pickerStyle(.menu)
            }
            Divider()
            settingRow(title: "Right Stick Dead Zone", rowIdx: 10, subtitle: "Inner dead zone for the right analog stick (Left/Right or A to cycle).") {
                Picker("Right Dead Zone", selection: $prefs.deadzoneR) {
                    ForEach(Self.deadzoneOptions, id: \.0) { opt in
                        Text(opt.1).tag(opt.0)
                    }
                }
                .pickerStyle(.menu)
            }
            Divider()
            settingRow(title: "Switch 2 Controllers", rowIdx: 11, subtitle: "Plays Joy-Con 2 and Pro Controller 2 over Bluetooth LE (hold Sync during play).") {
                Toggle("", isOn: $prefs.switch2Pads).labelsHidden()
            }
            Divider()
            settingRow(title: "Mute Sound", rowIdx: 12, subtitle: "Silences game sound without changing iPad system volume.") {
                Toggle("", isOn: $prefs.muteAudio).labelsHidden()
            }
        }
    }

    private var selectedUserName: String {
        settingsUsers.first(where: { $0.slot == selectedUserSlot })?.name ?? "Player"
    }

    private func refreshUsersData() {
        do {
            _ = try SwitchSaveLocation.shared.readyURL()
        } catch {
            settingsUsers = []
            userSaves = []
            usersBanner = "Saves are unavailable: \(error.localizedDescription)"
            return
        }
        sw_ensure_shared_users_env()
        let list = AccountUsers.list().users
        settingsUsers = list
        if !list.contains(where: { $0.slot == selectedUserSlot }) {
            selectedUserSlot = list.first?.slot ?? 0
        }
        refreshSelectedUserSaves()
    }

    private func refreshSelectedUserSaves() {
        let slot = selectedUserSlot
        library.savesForUser(slot: slot) { result in
            guard slot == self.selectedUserSlot else { return }
            switch result {
            case .success(let saves): userSaves = saves
            case .failure(let error):
                userSaves = []
                usersBanner = "Could not read save data: \(error.localizedDescription)"
            }
        }
    }

    private func promptRenameSelectedUser() {
        do { _ = try SwitchSaveLocation.shared.readyURL() }
        catch { usersBanner = "Saves are unavailable: \(error.localizedDescription)"; return }
        let slot = selectedUserSlot
        let current = settingsUsers.first(where: { $0.slot == slot })?.name ?? ""
        onOpenKeyboard(
            "Rename User \(slot + 1)",
            "Enter a nickname (up to 32 characters). Shown in Switchitup and in-game user selectors.",
            "Nickname",
            current
        ) { newName in
            do { _ = try SwitchSaveLocation.shared.readyURL() }
            catch { usersBanner = "Saves are unavailable: \(error.localizedDescription)"; return }
            let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty {
                usersBanner = "Nickname cannot be empty."
                return
            }
            if AccountUsers.rename(slot: slot, name: trimmed) {
                usersBanner = "Renamed User \(slot + 1) to \(trimmed)."
                refreshUsersData()
            } else {
                usersBanner = "Could not rename user (use 1–32 printable characters)."
            }
        }
    }

    private func promptAddNewUser() {
        do { _ = try SwitchSaveLocation.shared.readyURL() }
        catch { usersBanner = "Saves are unavailable: \(error.localizedDescription)"; return }
        guard settingsUsers.count < AccountUsers.maxUsers else {
            usersBanner = "Maximum of 8 users reached."
            return
        }
        onOpenKeyboard(
            "Create New User",
            "Enter a nickname for the new profile. Each user gets their own saves in every game.",
            "Nickname",
            ""
        ) { newName in
            do { _ = try SwitchSaveLocation.shared.readyURL() }
            catch { usersBanner = "Saves are unavailable: \(error.localizedDescription)"; return }
            let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
            if let slot = AccountUsers.addUser(name: trimmed.isEmpty ? nil : trimmed) {
                selectedUserSlot = slot
                usersBanner = "Created \(AccountUsers.nickname(slot: slot)) (User \(slot + 1))."
                refreshUsersData()
            } else {
                usersBanner = "Could not create user."
            }
        }
    }

    private var usersSection: some View {
        let uColor = userProfiles.userColorPreset(for: selectedUserSlot)
        let mColorID = userProfiles.menuColorID(for: selectedUserSlot)
        let mPreset = userProfiles.menuColorPreset(for: selectedUserSlot)
        let isActiveProfile = (userProfiles.activeUserSlot == selectedUserSlot)

        return VStack(alignment: .leading, spacing: 16) {
            if let banner = usersBanner {
                Text(banner)
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(SwitchTheme.cyanDeep)
                    .padding(12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(SwitchTheme.cyan.opacity(0.10), in: RoundedRectangle(cornerRadius: 12))
            }

            // Row 0: Select User Strip
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text("Profiles (\(settingsUsers.count)/\(AccountUsers.maxUsers))")
                        .font(.headline)
                    Spacer()
                    Text("Left/Right or tap to switch")
                        .font(.caption).foregroundStyle(SwitchTheme.muted)
                }
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 12) {
                        ForEach(settingsUsers) { u in
                            let sel = (u.slot == selectedUserSlot)
                            let uc = userProfiles.userColorPreset(for: u.slot).color
                            Button {
                                selectedUserSlot = u.slot
                                refreshSelectedUserSaves()
                            } label: {
                                HStack(spacing: 10) {
                                    Circle().fill(uc).frame(width: 34, height: 34)
                                        .overlay(Text(String(u.name.prefix(1)).uppercased()).font(.subheadline.weight(.bold)).foregroundStyle(.white))
                                    VStack(alignment: .leading, spacing: 1) {
                                        Text(u.name).font(.subheadline.weight(.bold)).foregroundStyle(SwitchTheme.ink).lineLimit(1)
                                        Text(userProfiles.activeUserSlot == u.slot ? "Active • User \(u.number)" : "User \(u.number)")
                                            .font(.caption2).foregroundStyle(SwitchTheme.muted)
                                    }
                                }
                                .padding(.horizontal, 12).padding(.vertical, 8)
                                .background(sel ? uc.opacity(0.16) : SwitchTheme.bg, in: RoundedRectangle(cornerRadius: 14))
                                .overlay(RoundedRectangle(cornerRadius: 14).stroke(sel ? uc : SwitchTheme.border, lineWidth: sel ? 2.5 : 1))
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }
            .padding(12)
            .background(SwitchTheme.surfaceAlt.opacity(0.45), in: RoundedRectangle(cornerRadius: 16))
            .overlay(RoundedRectangle(cornerRadius: 16).stroke(focusInDetail && focusedRow == 0 ? SwitchTheme.cyan : Color.clear, lineWidth: 2.5))
            .id("srow_0")

            // Row 1: Set as Active Profile (applies this user's menu colour & default P1)
            settingRow(title: "Active Console Profile", rowIdx: 1, subtitle: isActiveProfile ? "This user's menu colour is currently active across Switchitup." : "Make \(selectedUserName) the active profile and apply their menu colour.") {
                Button(isActiveProfile ? "Active" : "Set Active") {
                    userProfiles.activeUserSlot = selectedUserSlot
                    usersBanner = "Active profile set to \(selectedUserName)."
                }
                .font(.footnote.weight(.bold))
                .foregroundStyle(isActiveProfile ? SwitchTheme.mint : .white)
                .padding(.horizontal, 14).padding(.vertical, 8)
                .background(isActiveProfile ? SwitchTheme.mint.opacity(0.15) : SwitchTheme.cyan, in: Capsule())
                .buttonStyle(.plain)
            }
            Divider()

            // Row 2: Rename User
            settingRow(title: "Rename User", rowIdx: 2, subtitle: "Current name: \(selectedUserName) (User \(selectedUserSlot + 1)). Synced to in-game user selectors.") {
                Button("Rename…") { promptRenameSelectedUser() }
                    .font(.footnote.weight(.bold)).foregroundStyle(.white)
                    .padding(.horizontal, 14).padding(.vertical, 8)
                    .background(SwitchTheme.cyan, in: Capsule())
                    .buttonStyle(.plain)
            }
            Divider()

            // Row 3: User Avatar Colour
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("User Colour").font(.headline)
                        Text("Avatar & badge colour for \(selectedUserName): \(uColor.name) (Left/Right or tap)")
                            .font(.caption).foregroundStyle(SwitchTheme.muted)
                    }
                    Spacer()
                    Circle().fill(uColor.color).frame(width: 26, height: 26)
                }
                HStack(spacing: 10) {
                    ForEach(SwitchColorPreset.all) { preset in
                        let picked = (preset.id == uColor.id)
                        Button {
                            userProfiles.setUserColor(preset.id, for: selectedUserSlot)
                        } label: {
                            Circle().fill(preset.color).frame(width: 28, height: 28)
                                .overlay(Circle().stroke(picked ? SwitchTheme.ink : Color.clear, lineWidth: 3).padding(-3))
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            .padding(10)
            .background(focusInDetail && focusedRow == 3 ? SwitchTheme.cyan.opacity(0.10) : Color.clear, in: RoundedRectangle(cornerRadius: 12))
            .overlay(RoundedRectangle(cornerRadius: 12).stroke(focusInDetail && focusedRow == 3 ? SwitchTheme.cyan : Color.clear, lineWidth: 2))
            .id("srow_3")
            Divider()

            // Row 4: Menu Accent Colour
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Menu Accent Colour").font(.headline)
                        Text("UI theme accent for \(selectedUserName): \(mColorID == "follow" ? "Follow User Colour (\(mPreset.name))" : mPreset.name)")
                            .font(.caption).foregroundStyle(SwitchTheme.muted)
                    }
                    Spacer()
                    Button(mColorID == "follow" ? "Following User" : "Follow User") {
                        userProfiles.setMenuColor("follow", for: selectedUserSlot)
                    }
                    .font(.caption.weight(.bold))
                    .foregroundStyle(mColorID == "follow" ? .white : SwitchTheme.ink)
                    .padding(.horizontal, 10).padding(.vertical, 5)
                    .background(mColorID == "follow" ? mPreset.color : SwitchTheme.surfaceAlt, in: Capsule())
                    .buttonStyle(.plain)
                }
                HStack(spacing: 10) {
                    ForEach(SwitchColorPreset.all) { preset in
                        let picked = (mColorID == preset.id)
                        Button {
                            userProfiles.setMenuColor(preset.id, for: selectedUserSlot)
                        } label: {
                            Circle().fill(preset.color).frame(width: 28, height: 28)
                                .overlay(Circle().stroke(picked ? SwitchTheme.ink : Color.clear, lineWidth: 3).padding(-3))
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            .padding(10)
            .background(focusInDetail && focusedRow == 4 ? SwitchTheme.cyan.opacity(0.10) : Color.clear, in: RoundedRectangle(cornerRadius: 12))
            .overlay(RoundedRectangle(cornerRadius: 12).stroke(focusInDetail && focusedRow == 4 ? SwitchTheme.cyan : Color.clear, lineWidth: 2))
            .id("srow_4")
            Divider()

            // Row 5: Add / Remove User
            HStack(spacing: 12) {
                Button { promptAddNewUser() } label: {
                    Label("Add New User", systemImage: "person.badge.plus")
                        .font(.subheadline.weight(.bold)).foregroundStyle(.white)
                        .padding(.horizontal, 16).padding(.vertical, 10)
                        .background(settingsUsers.count < AccountUsers.maxUsers ? SwitchTheme.cyan : SwitchTheme.muted, in: Capsule())
                }
                .disabled(settingsUsers.count >= AccountUsers.maxUsers)
                .buttonStyle(.plain)

                if selectedUserSlot > 0 {
                    Button {
                        let name = selectedUserName
                        if AccountUsers.deleteUser(slot: selectedUserSlot) {
                            SwitchUserPreferences.clear(slot: selectedUserSlot)
                            if userProfiles.activeUserSlot == selectedUserSlot {
                                userProfiles.activeUserSlot = 0
                            }
                            selectedUserSlot = 0
                            usersBanner = "Removed \(name) from the users list (save files kept on disk)."
                            refreshUsersData()
                        }
                    } label: {
                        Label("Remove User \(selectedUserSlot + 1)", systemImage: "person.badge.minus")
                            .font(.subheadline.weight(.bold)).foregroundStyle(SwitchTheme.coral)
                            .padding(.horizontal, 16).padding(.vertical, 10)
                            .background(SwitchTheme.coral.opacity(0.12), in: Capsule())
                    }
                    .buttonStyle(.plain)
                }
                Spacer()
            }
            .padding(8)
            .background(focusInDetail && focusedRow == 5 ? SwitchTheme.cyan.opacity(0.10) : Color.clear, in: RoundedRectangle(cornerRadius: 12))
            .overlay(RoundedRectangle(cornerRadius: 12).stroke(focusInDetail && focusedRow == 5 ? SwitchTheme.cyan : Color.clear, lineWidth: 2))
            .id("srow_5")
            Divider()

            // Selected User's Saves List
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text("\(selectedUserName)'s Save Data").font(.headline)
                    Spacer()
                    Text("\(userSaves.count) save folder(s)")
                        .font(.caption.weight(.semibold)).foregroundStyle(SwitchTheme.muted)
                }
                if userSaves.isEmpty {
                    Text("No save data found yet for \(selectedUserName). Saves created when playing as P1 or P2 will appear here.")
                        .font(.caption).foregroundStyle(SwitchTheme.muted)
                        .padding(12)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(SwitchTheme.bg, in: RoundedRectangle(cornerRadius: 12))
                } else {
                    ForEach(userSaves) { entry in
                        HStack(spacing: 12) {
                            if let img = SwitchIconCache.shared.image(at: entry.iconURL, maxPixelSize: 128) {
                                Image(uiImage: img).resizable().scaledToFill()
                                    .frame(width: 44, height: 44).clipShape(RoundedRectangle(cornerRadius: 10))
                            } else {
                                RoundedRectangle(cornerRadius: 10).fill(uColor.color.opacity(0.2))
                                    .frame(width: 44, height: 44)
                                    .overlay(Image(systemName: "externaldrive.fill").foregroundStyle(uColor.color))
                            }
                            VStack(alignment: .leading, spacing: 2) {
                                Text(entry.gameName).font(.subheadline.weight(.bold)).lineLimit(1)
                                Text("\(entry.shared ? "Shared device save • " : "")\(entry.pending ? "Work copy (may be unsaved) • " : "")\(SwitchLibraryStore.formatBytes(entry.sizeBytes)) • \(entry.fileCount) file(s) • \(entry.folderName)")
                                    .font(.caption).foregroundStyle(SwitchTheme.muted).lineLimit(1)
                            }
                            Spacer()
                            if let mod = entry.modifiedDate {
                                Text(mod, style: .date)
                                    .font(.caption2).foregroundStyle(SwitchTheme.muted)
                            }
                        }
                        .padding(10)
                        .background(SwitchTheme.bg, in: RoundedRectangle(cornerRadius: 12))
                    }
                }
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
                Text("Folder layout: Games/<TitleID>/ (internal packages), ExternalCache/<TitleID>/ (small local code for external games), PipelineCache/<TitleID>/ (separate per-game shader caches), Saves/<TitleID>/ (per-game & per-user saves — preserved across moves and updates).")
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

            Text("Choose changes the location without moving saves. Safe Move copies and checks every file into an empty folder, then uses it for future saves. The original remains as a backup.")
                .font(.caption).foregroundStyle(SwitchTheme.muted)

            Divider()

            Button(action: onAddExternalPackage) {
                HStack {
                    Label("Add Game from External Drive (USB / SSD / microSD)", systemImage: "externaldrive.badge.plus")
                        .font(.subheadline.weight(.bold))
                        .foregroundStyle(.white)
                    Spacer()
                }
                .padding(.horizontal, 18).padding(.vertical, 12)
                .background(SwitchTheme.cyanDeep, in: RoundedRectangle(cornerRadius: 12))
                .overlay(RoundedRectangle(cornerRadius: 12).stroke(focusInDetail && focusedRow == 2 ? SwitchTheme.ink : Color.clear, lineWidth: 3))
            }
            .buttonStyle(.plain)
            .id("srow_2")

            Button(action: onPickPackage) {
                HStack {
                    Label("Import Full Copy or Update (.swpkg / .swupd)", systemImage: "tray.and.arrow.down.fill")
                        .font(.subheadline.weight(.bold))
                        .foregroundStyle(.white)
                    Spacer()
                }
                .padding(.horizontal, 18).padding(.vertical, 12)
                .background(SwitchTheme.mint, in: RoundedRectangle(cornerRadius: 12))
                .overlay(RoundedRectangle(cornerRadius: 12).stroke(focusInDetail && focusedRow == 3 ? SwitchTheme.cyan : Color.clear, lineWidth: 3))
            }
            .buttonStyle(.plain)
            .id("srow_3")

            Divider()

            VStack(alignment: .leading, spacing: 6) {
                let _ = signerRefreshTick
                let missingCount = gamesNeedingBundleStageCount
                Text("FlekDeck / LiveContainer Signing (No Certificate Needed)").font(.headline)
                Text(isAppFrameworksWritable
                     ? (missingCount == 0
                        ? "All installed games' small code files are staged in Switchitup.app/Frameworks. Force Sign Switchitup in FlekDeck to sign Switchitup and all games together."
                        : "\(missingCount) installed game(s) need staging in Switchitup.app/Frameworks (e.g. after an app update or new game). Press below, then Force Sign Switchitup in FlekDeck.")
                     : "Direct install detected (read-only app bundle). Use Licence Builder in the Windows PC Panel or optional .p12 signing below.")
                    .font(.caption).foregroundStyle(missingCount > 0 ? SwitchTheme.amber : SwitchTheme.muted)
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(SwitchTheme.bg, in: RoundedRectangle(cornerRadius: 14))

            Button(action: onStageAllForFlekDeck) {
                HStack {
                    let missingCount = gamesNeedingBundleStageCount
                    Label(missingCount > 0
                          ? "Restore / Stage All Game Code for FlekDeck (\(missingCount) pending)"
                          : "Re-Stage All Installed Games for FlekDeck Force Sign",
                          systemImage: "arrow.triangle.2.circlepath")
                        .font(.subheadline.weight(.bold)).foregroundStyle(.white)
                    Spacer()
                }
                .padding(.horizontal, 18).padding(.vertical, 12)
                .background(SwitchTheme.cyan, in: RoundedRectangle(cornerRadius: 12))
                .overlay(RoundedRectangle(cornerRadius: 12).stroke(focusInDetail && focusedRow == 4 ? SwitchTheme.ink : Color.clear, lineWidth: 3))
            }
            .buttonStyle(.plain)
            .id("srow_4")

            Divider()

            VStack(alignment: .leading, spacing: 6) {
                let _ = signerRefreshTick
                let certSummary: String = {
                    var buf = [CChar](repeating: 0, count: 256)
                    sw_signer_cert_summary(&buf, buf.count)
                    let str = String(cString: buf)
                    return str.isEmpty ? "Optional: import your own .p12 if you have a personal signing certificate (e.g. direct installs)" : str
                }()
                let teamWarn: String? = {
                    var buf = [CChar](repeating: 0, count: 512)
                    return sw_signer_team_mismatch_warning(&buf, buf.count) ? String(cString: buf) : nil
                }()
                Text("Optional: Personal Signing Certificate (.p12)").font(.headline)
                Text(certSummary).font(.caption).foregroundStyle(sw_signer_has_certificate() ? SwitchTheme.mint : SwitchTheme.muted)
                if let tw = teamWarn {
                    Text("⚠️ \(tw)").font(.caption).foregroundStyle(SwitchTheme.amber)
                }
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(SwitchTheme.bg, in: RoundedRectangle(cornerRadius: 14))

            Button(action: onImportP12) {
                HStack {
                    Label("Import / Renew Signing Certificate (.p12)…", systemImage: "key.fill")
                        .font(.subheadline.weight(.bold)).foregroundStyle(SwitchTheme.ink)
                    Spacer()
                }
                .padding(.horizontal, 18).padding(.vertical, 12)
                .background(SwitchTheme.surfaceAlt, in: RoundedRectangle(cornerRadius: 12))
                .overlay(RoundedRectangle(cornerRadius: 12).stroke(focusInDetail && focusedRow == 5 ? SwitchTheme.cyan : SwitchTheme.border, lineWidth: focusInDetail && focusedRow == 5 ? 3 : 1))
            }
            .buttonStyle(.plain)
            .id("srow_5")

            Button(action: onRefreshAllSignedGames) {
                HStack {
                    Label("Refresh All Signed Games (Re-sign Code Only)", systemImage: "arrow.clockwise.circle.fill")
                        .font(.subheadline.weight(.bold)).foregroundStyle(.white)
                    Spacer()
                }
                .padding(.horizontal, 18).padding(.vertical, 12)
                .background(sw_signer_has_certificate() ? SwitchTheme.cyan : SwitchTheme.muted.opacity(0.4), in: RoundedRectangle(cornerRadius: 12))
                .overlay(RoundedRectangle(cornerRadius: 12).stroke(focusInDetail && focusedRow == 6 ? SwitchTheme.ink : Color.clear, lineWidth: 3))
            }
            .buttonStyle(.plain)
            .id("srow_6")

            Button(action: onImportProvision) {
                HStack {
                    Label("Import Provisioning Profile (.mobileprovision, Optional)…", systemImage: "doc.badge.gearshape")
                        .font(.subheadline.weight(.bold)).foregroundStyle(SwitchTheme.ink)
                    Spacer()
                }
                .padding(.horizontal, 18).padding(.vertical, 12)
                .background(SwitchTheme.surfaceAlt, in: RoundedRectangle(cornerRadius: 12))
                .overlay(RoundedRectangle(cornerRadius: 12).stroke(focusInDetail && focusedRow == 7 ? SwitchTheme.cyan : SwitchTheme.border, lineWidth: focusInDetail && focusedRow == 7 ? 3 : 1))
            }
            .buttonStyle(.plain)
            .id("srow_7")

            Button(action: onClearSigningCert) {
                HStack {
                    Label("Remove Stored Signing Certificate", systemImage: "trash")
                        .font(.subheadline.weight(.bold)).foregroundStyle(SwitchTheme.coral)
                    Spacer()
                }
                .padding(.horizontal, 18).padding(.vertical, 12)
                .background(SwitchTheme.coral.opacity(0.10), in: RoundedRectangle(cornerRadius: 12))
                .overlay(RoundedRectangle(cornerRadius: 12).stroke(focusInDetail && focusedRow == 8 ? SwitchTheme.coral : SwitchTheme.coral.opacity(0.35), lineWidth: focusInDetail && focusedRow == 8 ? 3 : 1))
            }
            .buttonStyle(.plain)
            .id("srow_8")

            Divider()

            Button(action: resetToDefaults) {
                HStack {
                    Label("Reset Game Settings to Tested Defaults", systemImage: "arrow.counterclockwise")
                        .font(.subheadline.weight(.bold))
                        .foregroundStyle(.white)
                    Spacer()
                }
                .padding(.horizontal, 18).padding(.vertical, 12)
                .background(SwitchTheme.coral, in: RoundedRectangle(cornerRadius: 12))
                .overlay(RoundedRectangle(cornerRadius: 12).stroke(focusInDetail && focusedRow == 9 ? SwitchTheme.cyan : Color.clear, lineWidth: 3))
            }
            .buttonStyle(.plain)
            .id("srow_9")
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

// MARK: - Nintendo Switch-Style User Selector Overlay

private struct SwitchUserSelectorOverlay: View {
    let gameName: String
    @ObservedObject var pad: SwitchitupPadNavigator
    let onCancel: () -> Void
    let onStart: (_ slot: Int) -> Void
    var eligibleMask: UInt32? = nil
    var openMask: UInt32 = 0
    var allowCreate: Bool = true
    var allowGuest: Bool = false
    var gameRequested: Bool = false

    @State private var users: [AccountUsers.Entry] = []
    @State private var selectedIdx: Int = 0
    @State private var focusedAvatarIdx: Int = 0
    @State private var focusSection: Int = 0        // 0 = Users row, 1 = Action buttons
    @State private var focusedActionBtn: Int = 1    // 0 = Back, 1 = Start Software
    @State private var scrollTick: Int = 0
    @State private var addingUser: Bool = false
    @State private var newUserName: String = ""
    @State private var userError: String?

    private var canAddUser: Bool { allowCreate && (gameRequested || users.count < AccountUsers.maxUsers) }
    private var guestIndex: Int { users.count }
    private var addIndex: Int { users.count + (allowGuest ? 1 : 0) }
    private var maxAvatarIdx: Int { max(0, users.count + (allowGuest ? 1 : 0) + (canAddUser ? 1 : 0) - 1) }

    var body: some View {
        ZStack {
            Color.black.opacity(0.55).ignoresSafeArea()
                .onTapGesture { onCancel() }

            VStack(spacing: 20) {
                HStack {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Select a User")
                            .font(.system(.title2, design: .rounded).weight(.bold))
                        Text("\(gameName)  •  D-Pad: Navigate  •  A: Select  •  B: Back")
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

                ScrollViewReader { scrollProxy in
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 18) {
                            ForEach(Array(users.enumerated()), id: \.offset) { idx, user in
                                let isSelected = (idx == selectedIdx)
                                let isFocused = (focusSection == 0 && idx == focusedAvatarIdx)
                                Button {
                                    focusSection = 0
                                    focusedAvatarIdx = idx
                                    selectedIdx = idx
                                } label: {
                                    VStack(spacing: 10) {
                                        ZStack(alignment: .topTrailing) {
                                            Circle()
                                                .fill(SwitchUserProfileStore.shared.userColorPreset(for: user.slot).color)
                                                .frame(width: 82, height: 82)
                                                .overlay(
                                                    Text(String(user.name.prefix(1)).uppercased())
                                                        .font(.system(size: 34, weight: .bold, design: .rounded))
                                                        .foregroundStyle(.white)
                                                )
                                                .overlay(
                                                    Circle().stroke(isFocused ? SwitchTheme.cyan : (isSelected ? SwitchTheme.cyanDeep : Color.clear), lineWidth: isFocused ? 5 : 3)
                                                        .padding(-5)
                                                )
                                            if openMask & (UInt32(1) << user.slot) != 0 {
                                                Text("In use")
                                                    .font(.caption2.weight(.heavy))
                                                    .foregroundStyle(.white)
                                                    .padding(.horizontal, 6).padding(.vertical, 2)
                                                    .background(SwitchTheme.cyanDeep, in: Capsule())
                                            }
                                        }
                                        Text(user.name)
                                            .font(.subheadline.weight(.bold))
                                            .foregroundStyle(SwitchTheme.ink)
                                            .lineLimit(1)
                                            .frame(width: 96)
                                    }
                                    .padding(12)
                                    .background(isFocused ? SwitchTheme.cyan.opacity(0.14) : (isSelected ? SwitchTheme.cyan.opacity(0.07) : SwitchTheme.surfaceAlt), in: RoundedRectangle(cornerRadius: 18))
                                    .overlay(RoundedRectangle(cornerRadius: 18).stroke(isFocused ? SwitchTheme.cyan : Color.clear, lineWidth: 2))
                                }
                                .buttonStyle(.plain)
                                .id("user_\(idx)")
                            }

                            if allowGuest {
                                let guestFocused = (focusSection == 0 && focusedAvatarIdx == guestIndex)
                                Button {
                                    focusedAvatarIdx = guestIndex
                                    onStart(-3)
                                } label: {
                                    VStack(spacing: 10) {
                                        Circle().fill(SwitchTheme.surfaceAlt).frame(width: 82, height: 82)
                                            .overlay(Image(systemName: "person.fill.questionmark").font(.system(size: 28)).foregroundStyle(SwitchTheme.muted))
                                            .overlay(Circle().stroke(guestFocused ? SwitchTheme.cyan : Color.clear, lineWidth: 4).padding(-4))
                                        Text("Guest / Skip").font(.subheadline.weight(.semibold)).foregroundStyle(SwitchTheme.ink)
                                    }
                                    .padding(12)
                                }
                                .buttonStyle(.plain)
                                .id("user_\(guestIndex)")
                            }

                            if canAddUser {
                                let addFocused = (focusSection == 0 && focusedAvatarIdx == addIndex)
                                Button {
                                    focusSection = 0
                                    focusedAvatarIdx = addIndex
                                    if gameRequested { onStart(-2) } else { addingUser = true }
                                } label: {
                                    VStack(spacing: 10) {
                                        Circle()
                                            .fill(SwitchTheme.surfaceAlt)
                                            .frame(width: 82, height: 82)
                                            .overlay(Image(systemName: "plus").font(.system(size: 28, weight: .bold)).foregroundStyle(addFocused ? SwitchTheme.cyanDeep : SwitchTheme.muted))
                                            .overlay(Circle().stroke(addFocused ? SwitchTheme.cyan : Color.clear, lineWidth: 4).padding(-4))
                                        Text("Add User")
                                            .font(.subheadline.weight(.semibold))
                                            .foregroundStyle(addFocused ? SwitchTheme.cyanDeep : SwitchTheme.muted)
                                    }
                                    .padding(12)
                                    .background(addFocused ? SwitchTheme.cyan.opacity(0.12) : SwitchTheme.bg, in: RoundedRectangle(cornerRadius: 18))
                                    .overlay(RoundedRectangle(cornerRadius: 18).stroke(addFocused ? SwitchTheme.cyan : Color.clear, lineWidth: 2))
                                }
                                .buttonStyle(.plain)
                                .id("user_\(addIndex)")
                            }
                        }
                        .padding(.horizontal, 6)
                        .padding(.vertical, 6)
                    }
                    .onChange(of: scrollTick) { _, _ in
                        withAnimation(.easeOut(duration: 0.16)) {
                            scrollProxy.scrollTo("user_\(focusedAvatarIdx)", anchor: .center)
                        }
                    }
                }

                if let err = userError {
                    Text(err).font(.caption.weight(.semibold)).foregroundStyle(SwitchTheme.coral)
                }

                HStack(spacing: 14) {
                    let backFocused = (focusSection == 1 && focusedActionBtn == 0)
                    let startFocused = (focusSection == 1 && focusedActionBtn == 1)
                    Button(action: onCancel) {
                        Text("Back (B)")
                            .font(.headline)
                            .foregroundStyle(SwitchTheme.ink)
                            .padding(.horizontal, 22).padding(.vertical, 13)
                            .background(SwitchTheme.surfaceAlt, in: Capsule())
                            .overlay(Capsule().stroke(backFocused ? SwitchTheme.cyan : Color.clear, lineWidth: 3))
                    }
                    .buttonStyle(.plain)

                    Spacer()

                    Button { startSelected() } label: {
                        HStack(spacing: 10) {
                            Image(systemName: "play.fill")
                            Text(gameRequested ? "Select User (A)" : "Start Software (A)")
                        }
                        .font(.headline.weight(.bold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 28).padding(.vertical, 13)
                        .background(SwitchTheme.cyan, in: Capsule())
                        .overlay(Capsule().stroke(startFocused ? SwitchTheme.ink : Color.clear, lineWidth: 3))
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(28)
            .frame(maxWidth: 700)
            .background(SwitchTheme.surface, in: RoundedRectangle(cornerRadius: 28, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 28, style: .continuous).stroke(SwitchTheme.border, lineWidth: 1))
            .shadow(color: .black.opacity(0.25), radius: 30, y: 12)
        }
        .overlay {
            if addingUser {
                SwitchOnScreenKeyboardOverlay(
                    title: "Create New User",
                    subtitle: "Choose a nickname for this local Switch profile (max 32 characters).",
                    placeholder: "Player nickname",
                    initialText: newUserName,
                    maxChars: 32,
                    pad: pad,
                    onCancel: { addingUser = false },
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
            case .back:
                onCancel()
            case .up:
                focusSection = 0
            case .down:
                focusSection = 1
            case .left:
                if focusSection == 0 {
                    focusedAvatarIdx = max(0, focusedAvatarIdx - 1)
                    if focusedAvatarIdx < users.count { selectedIdx = focusedAvatarIdx }
                    scrollTick += 1
                } else {
                    focusedActionBtn = 0
                }
            case .right:
                if focusSection == 0 {
                    focusedAvatarIdx = min(maxAvatarIdx, focusedAvatarIdx + 1)
                    if focusedAvatarIdx < users.count { selectedIdx = focusedAvatarIdx }
                    scrollTick += 1
                } else {
                    focusedActionBtn = 1
                }
            case .secondaryY:
                if canAddUser {
                    if gameRequested { onStart(-2) } else { addingUser = true }
                }
            case .confirm:
                if focusSection == 0 {
                    if focusedAvatarIdx == addIndex && canAddUser {
                        if gameRequested { onStart(-2) } else { addingUser = true }
                    } else if focusedAvatarIdx == guestIndex && allowGuest {
                        onStart(-3)
                    } else {
                        selectedIdx = min(focusedAvatarIdx, max(0, users.count - 1))
                        startSelected()
                    }
                } else {
                    if focusedActionBtn == 0 { onCancel() } else { startSelected() }
                }
            default: break
            }
        }
    }

    private func startSelected() {
        if focusSection == 1 && allowGuest && focusedAvatarIdx == guestIndex { onStart(-3); return }
        if focusSection == 1 && canAddUser && focusedAvatarIdx == addIndex {
            if gameRequested { onStart(-2) } else { addingUser = true }
            return
        }
        guard let user = users[safe: selectedIdx] else { return }
        onStart(user.slot)
    }

    private func reloadUsers() {
        let allUsers = AccountUsers.list().users
        let eligible = SwitchUserSelection.eligibleSlots(allUsers.map(\.slot), mask: eligibleMask)
        users = allUsers.filter { eligible.contains($0.slot) }
        if gameRequested { selectedIdx = SwitchUserSelection.preferredIndex(eligible, opened: openMask) }
        if selectedIdx >= users.count { selectedIdx = 0 }
        focusedAvatarIdx = selectedIdx
        scrollTick += 1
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
            focusedAvatarIdx = selectedIdx
            scrollTick += 1
        } else {
            userError = "Could not create user (max 8 users, valid UTF-8 name)."
        }
    }
}

private weak var activeGameUserSelector: UIViewController?

private struct InGameUserSelector: View {
    let eligibleMask: UInt32
    let openMask: UInt32
    let allowCreate: Bool
    let allowGuest: Bool
    let finish: (Int) -> Void
    @StateObject private var pad = SwitchitupPadNavigator()

    var body: some View {
        SwitchUserSelectorOverlay(gameName: "Choose who will play", pad: pad,
                                  onCancel: { finish(-1) }, onStart: finish,
                                  eligibleMask: eligibleMask, openMask: openMask,
                                  allowCreate: allowCreate, allowGuest: allowGuest, gameRequested: true)
            .onAppear {
                sw_overlay_input_push()
                pad.start()
            }
            .onDisappear {
                pad.stop()
                sw_overlay_input_pop()
                if !sw_game_is_suspended() { sw_gamepad_reattach_listeners() }
                finish(-1)
            }
    }
}

@_cdecl("sw_present_in_game_user_selector")
public func swPresentInGameUserSelector(
    _ eligibleMask: UInt32, _ openMask: UInt32, _ allowCreate: Int32, _ allowGuest: Int32,
    _ context: UnsafeMutableRawPointer?,
    _ done: (@convention(c) (UnsafeMutableRawPointer?, Int32) -> Void)?
) {
    DispatchQueue.main.async {
        guard activeGameUserSelector == nil else { done?(context, -1); return }
        func present(_ retries: Int) {
            guard activeGameUserSelector == nil else { done?(context, -1); return }
            guard let window = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene })
                .flatMap({ $0.windows }).first(where: { $0.isKeyWindow }),
                  var presenter = window.rootViewController else { done?(context, -1); return }
            while let next = presenter.presentedViewController { presenter = next }
            if presenter.isBeingPresented || presenter.isBeingDismissed {
                guard retries > 0 else { done?(context, -1); return }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { present(retries - 1) }
                return
            }
            var completed = false
            let finish: (Int) -> Void = { result in
                guard !completed else { return }
                completed = true
                guard let host = activeGameUserSelector else { done?(context, Int32(result)); return }
                guard host.presentingViewController != nil else {
                    activeGameUserSelector = nil
                    done?(context, Int32(result))
                    return
                }
                host.dismiss(animated: true) {
                    activeGameUserSelector = nil
                    done?(context, Int32(result))
                }
            }
            let host = UIHostingController(rootView: InGameUserSelector(
                eligibleMask: eligibleMask, openMask: openMask,
                allowCreate: allowCreate != 0, allowGuest: allowGuest != 0, finish: finish))
            host.modalPresentationStyle = .overFullScreen
            host.view.backgroundColor = .clear
            host.isModalInPresentation = true
            activeGameUserSelector = host
            presenter.present(host, animated: true)
            if host.presentingViewController == nil {
                completed = true
                activeGameUserSelector = nil
                fputs("[RED] user selector: iOS refused presentation\n", stderr)
                done?(context, -1)
            }
        }
        present(4)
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


// MARK: - Add Game Source Choice Overlay (External Drive vs Full Copy)

private struct SwitchImportChoiceOverlay: View {
    @ObservedObject var pad: SwitchitupPadNavigator
    let onCancel: () -> Void
    let onAddExternal: () -> Void
    let onImportInternal: () -> Void

    @State private var focusedIdx: Int = 0

    var body: some View {
        ZStack {
            Color.black.opacity(0.55).ignoresSafeArea().onTapGesture { onCancel() }
            VStack(spacing: 16) {
                Text("Add a Converted Game (.swpkg)")
                    .font(.system(.title2, design: .rounded).weight(.bold))
                Text("Play directly from a USB drive, SSD, or microSD card reader, or copy the package onto your iPad.\nIn Files, tap the .swpkg folder to enter it, then tap Open at the top right to select the whole folder.")
                    .font(.subheadline).foregroundStyle(SwitchTheme.muted).multilineTextAlignment(.center)

                Button(action: onAddExternal) {
                    HStack(spacing: 14) {
                        Image(systemName: "externaldrive.fill").font(.title2).foregroundStyle(.white)
                            .frame(width: 44, height: 44).background(SwitchTheme.cyanDeep, in: Circle())
                        VStack(alignment: .leading, spacing: 3) {
                            Text("Play from External Drive (In Place)").font(.headline).foregroundStyle(SwitchTheme.ink)
                            Text("Reads large romfs.img & shaders directly from USB/microSD. Copies only small game code to iPad.")
                                .font(.caption).foregroundStyle(SwitchTheme.muted)
                        }
                        Spacer()
                    }
                    .padding(14)
                    .background(focusedIdx == 0 ? SwitchTheme.cyan.opacity(0.12) : SwitchTheme.surfaceAlt, in: RoundedRectangle(cornerRadius: 16))
                    .overlay(RoundedRectangle(cornerRadius: 16).stroke(focusedIdx == 0 ? SwitchTheme.cyan : SwitchTheme.border, lineWidth: focusedIdx == 0 ? 3 : 1))
                }
                .buttonStyle(.plain)

                Button(action: onImportInternal) {
                    HStack(spacing: 14) {
                        Image(systemName: "tray.and.arrow.down.fill").font(.title2).foregroundStyle(.white)
                            .frame(width: 44, height: 44).background(SwitchTheme.mint, in: Circle())
                        VStack(alignment: .leading, spacing: 3) {
                            Text("Import to iPad Storage (Full Copy / .swupd)").font(.headline).foregroundStyle(SwitchTheme.ink)
                            Text("Copies the full .swpkg package onto your iPad, or applies an update/DLC (.swupd).")
                                .font(.caption).foregroundStyle(SwitchTheme.muted)
                        }
                        Spacer()
                    }
                    .padding(14)
                    .background(focusedIdx == 1 ? SwitchTheme.cyan.opacity(0.12) : SwitchTheme.surfaceAlt, in: RoundedRectangle(cornerRadius: 16))
                    .overlay(RoundedRectangle(cornerRadius: 16).stroke(focusedIdx == 1 ? SwitchTheme.cyan : SwitchTheme.border, lineWidth: focusedIdx == 1 ? 3 : 1))
                }
                .buttonStyle(.plain)

                Button(action: onCancel) {
                    Text("Cancel (B)")
                        .font(.headline).foregroundStyle(SwitchTheme.ink)
                        .frame(maxWidth: .infinity).padding(.vertical, 12)
                        .background(SwitchTheme.bg, in: Capsule())
                        .overlay(Capsule().stroke(focusedIdx == 2 ? SwitchTheme.cyan : SwitchTheme.border, lineWidth: focusedIdx == 2 ? 3 : 1))
                }
                .buttonStyle(.plain)
            }
            .padding(28)
            .frame(maxWidth: 560)
            .background(SwitchTheme.surface, in: RoundedRectangle(cornerRadius: 26, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 26, style: .continuous).stroke(SwitchTheme.border, lineWidth: 1))
            .shadow(color: .black.opacity(0.25), radius: 28, y: 12)
        }
        .onReceive(pad.commands) { cmd in
            switch cmd {
            case .back: onCancel()
            case .up: focusedIdx = max(0, focusedIdx - 1)
            case .down: focusedIdx = min(2, focusedIdx + 1)
            case .confirm:
                if focusedIdx == 0 { onAddExternal() }
                else if focusedIdx == 1 { onImportInternal() }
                else { onCancel() }
            default: break
            }
        }
    }
}

// MARK: - Generic Controller-Navigable Confirmation Overlay

private struct SwitchConfirmOverlay: View {
    let title: String
    let message: String
    let confirmLabel: String
    let isDestructive: Bool
    @ObservedObject var pad: SwitchitupPadNavigator
    let onCancel: () -> Void
    let onConfirm: () -> Void

    @State private var focusedBtn: Int = 0

    var body: some View {
        ZStack {
            Color.black.opacity(0.55).ignoresSafeArea().onTapGesture { onCancel() }
            VStack(spacing: 18) {
                Text(title).font(.system(.title2, design: .rounded).weight(.bold))
                Text(message).font(.subheadline).foregroundStyle(SwitchTheme.muted).multilineTextAlignment(.center)
                HStack(spacing: 14) {
                    Button(action: onCancel) {
                        Text("Cancel (B)")
                            .font(.headline).foregroundStyle(SwitchTheme.ink)
                            .frame(maxWidth: .infinity).padding(.vertical, 13)
                            .background(SwitchTheme.surfaceAlt, in: Capsule())
                            .overlay(Capsule().stroke(focusedBtn == 0 ? SwitchTheme.cyan : Color.clear, lineWidth: 3))
                    }
                    .buttonStyle(.plain)

                    Button(action: onConfirm) {
                        Text(confirmLabel)
                            .font(.headline.weight(.bold)).foregroundStyle(.white)
                            .frame(maxWidth: .infinity).padding(.vertical, 13)
                            .background(isDestructive ? SwitchTheme.coral : SwitchTheme.cyan, in: Capsule())
                            .overlay(Capsule().stroke(focusedBtn == 1 ? SwitchTheme.ink : Color.clear, lineWidth: 3))
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(28)
            .frame(maxWidth: 520)
            .background(SwitchTheme.surface, in: RoundedRectangle(cornerRadius: 26, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 26, style: .continuous).stroke(SwitchTheme.border, lineWidth: 1))
            .shadow(color: .black.opacity(0.25), radius: 28, y: 12)
        }
        .onReceive(pad.commands) { cmd in
            switch cmd {
            case .back: onCancel()
            case .left, .up: focusedBtn = 0
            case .right, .down: focusedBtn = 1
            case .confirm: if focusedBtn == 0 { onCancel() } else { onConfirm() }
            default: break
            }
        }
    }
}

// MARK: - Safe Game Move Progress Overlay (with Cancel on B)

private struct SwitchMoveProgressOverlay: View {
    let progress: SwitchGameMoveProgress
    @ObservedObject var pad: SwitchitupPadNavigator
    let onCancel: () -> Void

    var body: some View {
        ZStack {
            Color.black.opacity(0.65).ignoresSafeArea()
            VStack(spacing: 16) {
                Text(progress.directionLabel)
                    .font(.system(.title2, design: .rounded).weight(.bold))
                Text(progress.gameName)
                    .font(.headline).foregroundStyle(SwitchTheme.cyanDeep)
                ProgressView(value: progress.fraction)
                    .tint(SwitchTheme.cyan)
                    .scaleEffect(y: 1.8)
                    .padding(.vertical, 4)
                HStack {
                    Text(progress.phase).font(.subheadline.weight(.semibold))
                    Spacer()
                    if progress.totalBytes > 0 {
                        Text("\(SwitchLibraryStore.formatBytes(progress.bytesCopied)) / \(SwitchLibraryStore.formatBytes(progress.totalBytes)) (\(Int(round(progress.fraction * 100)))%)")
                            .font(.caption.monospacedDigit()).foregroundStyle(SwitchTheme.muted)
                    }
                }
                if !progress.currentFile.isEmpty {
                    Text(progress.currentFile)
                        .font(.caption.monospaced()).foregroundStyle(SwitchTheme.muted)
                        .lineLimit(1).truncationMode(.middle)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                Text("Keep your external drive connected. If anything fails or you cancel, your original game, saves, and pipeline cache stay untouched.")
                    .font(.caption).foregroundStyle(SwitchTheme.muted).multilineTextAlignment(.center)
                Button(action: onCancel) {
                    Text(progress.canCancel ? "Cancel Move (B)" : "Finishing…")
                        .font(.headline).foregroundStyle(.white)
                        .frame(maxWidth: .infinity).padding(.vertical, 12)
                        .background(progress.canCancel ? SwitchTheme.coral : SwitchTheme.muted, in: Capsule())
                        .overlay(Capsule().stroke(progress.canCancel ? SwitchTheme.ink : Color.clear, lineWidth: 2))
                }
                .disabled(!progress.canCancel)
                .buttonStyle(.plain)
            }
            .padding(28)
            .frame(maxWidth: 540)
            .background(SwitchTheme.surface, in: RoundedRectangle(cornerRadius: 26, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 26, style: .continuous).stroke(SwitchTheme.border, lineWidth: 1))
            .shadow(color: .black.opacity(0.25), radius: 28, y: 12)
        }
        .onReceive(pad.commands) { cmd in
            if progress.canCancel && (cmd == .back || cmd == .confirm) {
                onCancel()
            }
        }
    }
}


// MARK: - Controller-Navigable Launch Error Overlay (with Force Sign & Retry)

private struct SwitchLaunchErrorOverlay: View {
    let message: String
    let canStageFlekDeck: Bool
    let canForceSign: Bool
    let hasCert: Bool
    @ObservedObject var pad: SwitchitupPadNavigator
    let onStageAllForFlekDeck: () -> Void
    let onClose: () -> Void
    let onForceSignAndRetry: () -> Void

    @State private var focusedBtn: Int = 0
    private var actions: [String] {
        var list: [String] = []
        if canStageFlekDeck { list.append("stage") }
        if canForceSign { list.append("sign") }
        list.append("close")
        return list
    }

    var body: some View {
        ZStack {
            Color.black.opacity(0.6).ignoresSafeArea().onTapGesture { onClose() }
            VStack(spacing: 14) {
                HStack(spacing: 10) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.title2).foregroundStyle(SwitchTheme.amber)
                    Text("Could Not Launch Game")
                        .font(.system(.title2, design: .rounded).weight(.bold))
                }
                Text(message)
                    .font(.subheadline).foregroundStyle(SwitchTheme.muted)
                    .multilineTextAlignment(.center)
                if canStageFlekDeck {
                    Text("FlekDeck steps: 1) Press 'Stage All Games' below  •  2) Switch to FlekDeck, long-press Switchitup & tap Force Sign  •  3) Relaunch Switchitup.")
                        .font(.caption.weight(.medium)).foregroundStyle(SwitchTheme.cyanDeep)
                        .multilineTextAlignment(.center)
                }
                VStack(spacing: 10) {
                    ForEach(Array(actions.enumerated()), id: \.offset) { idx, act in
                        if act == "stage" {
                            Button(action: onStageAllForFlekDeck) {
                                Label("Stage All Games for FlekDeck Force Sign (No .p12)", systemImage: "checkmark.shield.fill")
                                    .font(.headline.weight(.bold)).foregroundStyle(.white)
                                    .frame(maxWidth: .infinity).padding(.vertical, 12)
                                    .background(SwitchTheme.cyan, in: Capsule())
                                    .overlay(Capsule().stroke(focusedBtn == idx ? SwitchTheme.ink : Color.clear, lineWidth: 3))
                            }
                            .buttonStyle(.plain)
                        } else if act == "sign" {
                            Button(action: onForceSignAndRetry) {
                                Label(hasCert ? "Optional: Force Sign with .p12 & Retry" : "Optional: Import .p12 & Sign", systemImage: "signature")
                                    .font(.subheadline.weight(.semibold)).foregroundStyle(SwitchTheme.ink)
                                    .frame(maxWidth: .infinity).padding(.vertical, 11)
                                    .background(SwitchTheme.surfaceAlt, in: Capsule())
                                    .overlay(Capsule().stroke(focusedBtn == idx ? SwitchTheme.cyan : Color.clear, lineWidth: 3))
                            }
                            .buttonStyle(.plain)
                        } else {
                            Button(action: onClose) {
                                Text("Close (B)")
                                    .font(.subheadline.weight(.semibold)).foregroundStyle(SwitchTheme.ink)
                                    .frame(maxWidth: .infinity).padding(.vertical, 11)
                                    .background(SwitchTheme.surfaceAlt, in: Capsule())
                                    .overlay(Capsule().stroke(focusedBtn == idx ? SwitchTheme.cyan : Color.clear, lineWidth: 3))
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }
            .padding(26)
            .frame(maxWidth: 560)
            .background(SwitchTheme.surface, in: RoundedRectangle(cornerRadius: 26, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 26, style: .continuous).stroke(SwitchTheme.border, lineWidth: 1))
            .shadow(color: .black.opacity(0.25), radius: 28, y: 12)
        }
        .onReceive(pad.commands) { cmd in
            let maxIdx = max(0, actions.count - 1)
            switch cmd {
            case .back: onClose()
            case .left, .up: focusedBtn = max(0, focusedBtn - 1)
            case .right, .down: focusedBtn = min(maxIdx, focusedBtn + 1)
            case .confirm:
                let act = actions[min(focusedBtn, maxIdx)]
                if act == "stage" { onStageAllForFlekDeck() }
                else if act == "sign" { onForceSignAndRetry() }
                else { onClose() }
            default: break
            }
        }
    }
}


// MARK: - System Document Picker

private struct SwitchDocumentPickerSheet: UIViewControllerRepresentable {
    let contentTypes: [UTType]
    let allowsMultiple: Bool
    let asCopy: Bool
    let onPick: ([URL]) -> Void
    let onCancel: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(onPick: onPick, onCancel: onCancel) }

    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let vc = UIDocumentPickerViewController(forOpeningContentTypes: contentTypes, asCopy: asCopy)
        vc.allowsMultipleSelection = allowsMultiple
        vc.shouldShowFileExtensions = true
        vc.delegate = context.coordinator
        return vc
    }

    func updateUIViewController(_ uiViewController: UIDocumentPickerViewController, context: Context) {}

    final class Coordinator: NSObject, UIDocumentPickerDelegate {
        let onPick: ([URL]) -> Void
        let onCancel: () -> Void
        init(onPick: @escaping ([URL]) -> Void, onCancel: @escaping () -> Void) {
            self.onPick = onPick
            self.onCancel = onCancel
        }
        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
            onPick(urls)
        }
        func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
            onCancel()
        }
    }
}

// MARK: - Photo Library Picker for Custom Game Icons

private struct SwitchPhotoPickerSheet: UIViewControllerRepresentable {
    let onPickData: (Data) -> Void
    let onCancel: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(onPickData: onPickData, onCancel: onCancel) }

    func makeUIViewController(context: Context) -> PHPickerViewController {
        var cfg = PHPickerConfiguration()
        cfg.filter = .images
        cfg.selectionLimit = 1
        let vc = PHPickerViewController(configuration: cfg)
        vc.delegate = context.coordinator
        return vc
    }

    func updateUIViewController(_ uiViewController: PHPickerViewController, context: Context) {}

    final class Coordinator: NSObject, PHPickerViewControllerDelegate {
        let onPickData: (Data) -> Void
        let onCancel: () -> Void
        init(onPickData: @escaping (Data) -> Void, onCancel: @escaping () -> Void) {
            self.onPickData = onPickData
            self.onCancel = onCancel
        }
        func picker(_ picker: PHPickerViewController, didFinishPicking results: [PHPickerResult]) {
            guard let item = results.first?.itemProvider else {
                onCancel()
                return
            }
            if item.canLoadObject(ofClass: UIImage.self) {
                item.loadObject(ofClass: UIImage.self) { obj, _ in
                    DispatchQueue.main.async {
                        if let img = obj as? UIImage, let data = img.pngData() ?? img.jpegData(compressionQuality: 0.92) {
                            self.onPickData(data)
                        } else {
                            self.onCancel()
                        }
                    }
                }
            } else {
                onCancel()
            }
        }
    }
}

// MARK: - Custom Game Icon Source Choice Overlay

private struct SwitchIconSourceOverlay: View {
    let gameName: String
    let hasCustomIcon: Bool
    @ObservedObject var pad: SwitchitupPadNavigator
    let onCancel: () -> Void
    let onPickPhotos: () -> Void
    let onPickFiles: () -> Void
    let onResetDefault: () -> Void

    @State private var focusedIdx: Int = 0
    private var maxIdx: Int { hasCustomIcon ? 3 : 2 }

    var body: some View {
        ZStack {
            Color.black.opacity(0.55).ignoresSafeArea().onTapGesture { onCancel() }
            VStack(spacing: 14) {
                Text("Custom Game Icon")
                    .font(.system(.title2, design: .rounded).weight(.bold))
                Text("Choose a custom image for \(gameName). Stored locally on your iPad (works for external drives too).")
                    .font(.subheadline).foregroundStyle(SwitchTheme.muted).multilineTextAlignment(.center)

                Button(action: onPickPhotos) {
                    Label("Choose from Photos Library", systemImage: "photo.on.rectangle")
                        .font(.headline).foregroundStyle(.white)
                        .frame(maxWidth: .infinity).padding(.vertical, 13)
                        .background(SwitchTheme.cyan, in: Capsule())
                        .overlay(Capsule().stroke(focusedIdx == 0 ? SwitchTheme.ink : Color.clear, lineWidth: 3))
                }
                .buttonStyle(.plain)

                Button(action: onPickFiles) {
                    Label("Choose from Files (PNG / JPG)", systemImage: "folder.fill")
                        .font(.headline).foregroundStyle(SwitchTheme.ink)
                        .frame(maxWidth: .infinity).padding(.vertical, 13)
                        .background(SwitchTheme.surfaceAlt, in: Capsule())
                        .overlay(Capsule().stroke(focusedIdx == 1 ? SwitchTheme.cyan : SwitchTheme.border, lineWidth: focusedIdx == 1 ? 3 : 1))
                }
                .buttonStyle(.plain)

                if hasCustomIcon {
                    Button(action: onResetDefault) {
                        Label("Reset to Default Icon", systemImage: "arrow.uturn.backward")
                            .font(.headline).foregroundStyle(SwitchTheme.coral)
                            .frame(maxWidth: .infinity).padding(.vertical, 12)
                            .background(SwitchTheme.coral.opacity(0.12), in: Capsule())
                            .overlay(Capsule().stroke(focusedIdx == 2 ? SwitchTheme.coral : Color.clear, lineWidth: 3))
                    }
                    .buttonStyle(.plain)
                }

                Button(action: onCancel) {
                    Text("Cancel (B)")
                        .font(.subheadline.weight(.semibold)).foregroundStyle(SwitchTheme.ink)
                        .frame(maxWidth: .infinity).padding(.vertical, 11)
                        .background(SwitchTheme.bg, in: Capsule())
                        .overlay(Capsule().stroke(focusedIdx == maxIdx ? SwitchTheme.cyan : SwitchTheme.border, lineWidth: focusedIdx == maxIdx ? 3 : 1))
                }
                .buttonStyle(.plain)
            }
            .padding(26)
            .frame(maxWidth: 500)
            .background(SwitchTheme.surface, in: RoundedRectangle(cornerRadius: 26, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 26, style: .continuous).stroke(SwitchTheme.border, lineWidth: 1))
            .shadow(color: .black.opacity(0.25), radius: 28, y: 12)
        }
        .onReceive(pad.commands) { cmd in
            switch cmd {
            case .up, .left: focusedIdx = max(0, focusedIdx - 1)
            case .down, .right: focusedIdx = min(maxIdx, focusedIdx + 1)
            case .back: onCancel()
            case .confirm:
                if focusedIdx == 0 { onPickPhotos() }
                else if focusedIdx == 1 { onPickFiles() }
                else if hasCustomIcon && focusedIdx == 2 { onResetDefault() }
                else { onCancel() }
            default: break
            }
        }
    }
}
