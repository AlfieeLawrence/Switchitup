// SwitchitupModels.swift: Lightweight library, icon cache (<16 MB), per-game settings,
// virtual amiibo store, and controller inventory. Designed for <1 GB menu RAM and ZERO
// background work during gameplay (all observers/caches release on game launch/resume).
import Foundation
import SwiftUI
import UIKit
import ImageIO
import GameController
import Combine

// MARK: - Bounded Downsampled Icon Cache (keeps menu RAM low)

final class SwitchIconCache {
    static let shared = SwitchIconCache()
    private let cache: NSCache<NSString, UIImage> = {
        let c = NSCache<NSString, UIImage>()
        c.countLimit = 16
        c.totalCostLimit = 16 * 1024 * 1024   // 16 MB hard cap
        return c
    }()

    func image(at url: URL?, maxPixelSize: CGFloat = 384) -> UIImage? {
        guard let url else { return nil }
        let key = "\(url.path)#\(Int(maxPixelSize))" as NSString
        if let hit = cache.object(forKey: key) { return hit }
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        let opts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
        ]
        guard let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary) else { return nil }
        let img = UIImage(cgImage: cg)
        let cost = cg.bytesPerRow * cg.height
        cache.setObject(img, forKey: key, cost: cost)
        return img
    }

    /// Decodes icons on a background queue so game tiles never wait on ImageIO inside layout.
    /// The cache is thread-safe; call `done` on the main queue when every icon is in (or failed).
    func prewarm(_ urls: [URL?], maxPixelSize: CGFloat = 384, done: @escaping () -> Void) {
        let list = urls.compactMap { $0 }
        guard !list.isEmpty else { DispatchQueue.main.async { done() }; return }
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            for u in list { _ = self?.image(at: u, maxPixelSize: maxPixelSize) }
            DispatchQueue.main.async { done() }
        }
    }

    func invalidate(url: URL?) {
        guard let url else { return }
        for sz in [128, 256, 384, 512] {
            cache.removeObject(forKey: "\(url.path)#\(sz)" as NSString)
        }
    }
    func clearAll() { cache.removeAllObjects() }
}

// MARK: - Game Package (.swpkg) & Update (.swupd) Models

struct SwitchGameManifest: Codable {
    let title_id: String
    let name: String
    let publisher: String?
    let version: String?
    let icon: String?
    let romfs_marker: String?
    let modules: [String]?
}

struct SwitchUpdateManifest: Codable {
    let title_id: String
    let version: String
    let kind: String?   // "update" or "dlc"
    let notes: String?
}

enum SwitchBundleCodeStatus: Equatable {
    case bundledUpToDate
    case bundledOutdated
    case missingFromBundle
    case noLocalCode
}

enum SwitchGameStorageKind: String, Codable, Hashable {
    case internalStorage = "internal"
    case externalDrive = "external"
    case legacyEmbedded = "embedded"
}

struct SwitchExternalGameRecord: Codable, Hashable {
    let titleID: String
    var name: String
    var publisher: String
    var version: String
    var iconFileName: String?
    var bookmarkBase64: String
    var lastKnownPath: String
    var volumeName: String
    var cacheOnExternalDrive: Bool
    var addedAt: Double
}

struct SwitchGamePackage: Identifiable, Hashable {
    let titleID: String
    let name: String
    let publisher: String
    let version: String
    let directoryURL: URL              // Internal: Documents/Games/<TID>; External: Documents/ExternalCache/<TID>
    let externalDataURL: URL?          // Resolved external .swpkg URL when connected
    let lastKnownExternalPath: String?
    let volumeName: String?
    let storageKind: SwitchGameStorageKind
    let isExternalConnected: Bool
    let cacheOnExternalDrive: Bool
    let iconURL: URL?
    let hasDylib: Bool
    let hasRomFS: Bool
    let isLegacyEmbedded: Bool

    var id: String { "\(storageKind.rawValue):\(titleID)" }
    var isExternal: Bool { storageKind == .externalDrive }
    var storageBadgeText: String {
        switch storageKind {
        case .internalStorage: return "iPad Storage"
        case .legacyEmbedded: return "Bundled"
        case .externalDrive:
            let vol = (volumeName?.isEmpty == false) ? volumeName! : "External Drive"
            return isExternalConnected ? vol : "\(vol) (Disconnected)"
        }
    }
}

final class SwitchMoveCancelToken: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    func cancel() { lock.lock(); cancelled = true; lock.unlock() }
    var isCancelled: Bool { lock.lock(); defer { lock.unlock() }; return cancelled }
}

struct SwitchGameMoveProgress: Equatable {
    var active: Bool = false
    var gameName: String = ""
    var directionLabel: String = ""
    var phase: String = ""
    var currentFile: String = ""
    var bytesCopied: Int64 = 0
    var totalBytes: Int64 = 0
    var canCancel: Bool = true

    var fraction: Double {
        guard totalBytes > 0 else { return 0 }
        return min(1.0, max(0.0, Double(bytesCopied) / Double(totalBytes)))
    }
}

struct SwitchUserSaveEntry: Identifiable, Hashable {
    var id: String { directoryURL.path }
    let titleID: String
    let folderName: String
    let gameName: String
    let iconURL: URL?
    let directoryURL: URL
    let shared: Bool
    let pending: Bool
    let sizeBytes: Int64
    let fileCount: Int
    let modifiedDate: Date?
}

final class SwitchSaveLocation {
    static let shared = SwitchSaveLocation()
    private let bookmarkKey = "sw.saves.bookmarks"
    private var openedURL: URL?

    private func checkDirectory(_ url: URL) throws {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory), isDirectory.boolValue else {
            throw NSError(domain: "SwitchitupSaves", code: 1, userInfo: [
                NSLocalizedDescriptionKey: "The selected saves folder is unavailable. Reconnect it or choose another folder."
            ])
        }
        _ = try FileManager.default.contentsOfDirectory(atPath: url.path)
        guard FileManager.default.isWritableFile(atPath: url.path) else {
            throw NSError(domain: "SwitchitupSaves", code: 1, userInfo: [
                NSLocalizedDescriptionKey: "The selected saves folder is read-only."
            ])
        }
    }

    func readyURL() throws -> URL {
        let defaults = UserDefaults.standard
        guard let path = defaults.string(forKey: "sw.saves.root"), !path.isEmpty else {
            let url = SwitchLibraryStore.defaultSavesRootURL
            try checkDirectory(url)
            return url
        }
        if let openedURL {
            do {
                try checkDirectory(openedURL)
                return openedURL
            } catch {
                if sw_active_title_id(nil, 0) != 0 { throw error }
                openedURL.stopAccessingSecurityScopedResource()
                self.openedURL = nil
            }
        }
        var url = URL(fileURLWithPath: path, isDirectory: true)
        var bookmarks = defaults.dictionary(forKey: bookmarkKey) as? [String: Data] ?? [:]
        if let data = bookmarks[path] {
            var stale = false
            url = try URL(resolvingBookmarkData: data, options: [], relativeTo: nil, bookmarkDataIsStale: &stale)
            let scoped = url.startAccessingSecurityScopedResource()
            do {
                try checkDirectory(url)
                let fresh = stale
                    ? try url.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil)
                    : data
                bookmarks[url.path] = fresh
                defaults.set(bookmarks, forKey: bookmarkKey)
                sw_set_saves_root(url.path)
                if scoped { openedURL = url }
                return url
            } catch {
                if scoped { url.stopAccessingSecurityScopedResource() }
                throw error
            }
        }
        try checkDirectory(url)
        return url
    }

    func select(_ url: URL, moving: Bool) throws -> Int {
        let scoped = url.startAccessingSecurityScopedResource()
        var keepScope = false
        defer { if scoped && !keepScope { url.stopAccessingSecurityScopedResource() } }
        try checkDirectory(url)
        let bookmark = try url.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil)
        var count = 0
        if moving {
            let source = try readyURL()
            var legacy: [(URL, String)] = []
            let defaults = UserDefaults.standard
            let docs = SwitchLibraryStore.docsURL
            let old = docs.appendingPathComponent("save", isDirectory: true)
            let tid = "0400486024DEC000"
            if defaults.string(forKey: "sw.saves.root") == nil,
               FileManager.default.fileExists(atPath: old.path),
               !FileManager.default.fileExists(atPath: source.appendingPathComponent(tid).path) {
                for item in try FileManager.default.contentsOfDirectory(at: docs, includingPropertiesForKeys: nil) {
                    let name = item.lastPathComponent
                    if name == "save" || name.hasPrefix("save_") || name.hasPrefix("save-") || name.hasPrefix("save.") {
                        legacy.append((item, tid + name.dropFirst(4)))
                    }
                }
            }
            count = try SwitchSaveTransfer.copy(from: source, to: url, legacy: legacy)
        }
        var bookmarks = UserDefaults.standard.dictionary(forKey: bookmarkKey) as? [String: Data] ?? [:]
        bookmarks[url.path] = bookmark
        UserDefaults.standard.set(bookmarks, forKey: bookmarkKey)
        sw_set_saves_root(url.path)
        if let old = openedURL { old.stopAccessingSecurityScopedResource() }
        openedURL = scoped ? url : nil
        keepScope = scoped
        return count
    }
}

final class SwitchLibraryStore: ObservableObject {
    @Published var games: [SwitchGamePackage] = []
    @Published var statusBanner: String?
    @Published var moveProgress: SwitchGameMoveProgress = SwitchGameMoveProgress()

    // Retain security-scoped URLs for external drives so kernel access stays active across gameplay.
    private var activeExternalScopes: [String: URL] = [:]
    private var activeMoveCancel: SwitchMoveCancelToken?

    static var docsURL: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!
    }
    static var gamesRootURL: URL {
        docsURL.appendingPathComponent("Games", isDirectory: true)
    }
    static var externalCacheRootURL: URL {
        docsURL.appendingPathComponent("ExternalCache", isDirectory: true)
    }
    static var externalRegistryURL: URL {
        docsURL.appendingPathComponent("external_games.json")
    }
    static var pipelineCacheRootURL: URL {
        docsURL.appendingPathComponent("PipelineCache", isDirectory: true)
    }
    static var updatesRootURL: URL {
        let u = docsURL.appendingPathComponent("Updates", isDirectory: true)
        try? FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
        return u
    }
    static var defaultSavesRootURL: URL {
        let u = docsURL.appendingPathComponent("Saves", isDirectory: true)
        try? FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
        return u
    }
    static var activeSavesRootURL: URL {
        if let custom = UserDefaults.standard.string(forKey: "sw.saves.root"), !custom.isEmpty {
            return URL(fileURLWithPath: custom, isDirectory: true)
        }
        return defaultSavesRootURL
    }

    func recordGamePlayed(_ titleID: String) {
        var map = (UserDefaults.standard.dictionary(forKey: "sw.lastPlayed") as? [String: Double]) ?? [:]
        map[titleID] = Date().timeIntervalSince1970
        UserDefaults.standard.set(map, forKey: "sw.lastPlayed")
        sortByRecentlyPlayed()
    }

    private func sortByRecentlyPlayed() {
        let map = (UserDefaults.standard.dictionary(forKey: "sw.lastPlayed") as? [String: Double]) ?? [:]
        games.sort { a, b in
            let ta = map[a.titleID] ?? 0
            let tb = map[b.titleID] ?? 0
            if ta != tb { return ta > tb }
            if a.name != b.name { return a.name.localizedCaseInsensitiveCompare(b.name) == .orderedAscending }
            return a.storageKind.rawValue < b.storageKind.rawValue
        }
    }

    // MARK: - External Registry & Security-Scoped Bookmarks

    private func loadExternalRecords() -> [SwitchExternalGameRecord] {
        guard let data = try? Data(contentsOf: Self.externalRegistryURL),
              let list = try? JSONDecoder().decode([SwitchExternalGameRecord].self, from: data) else {
            return []
        }
        return list
    }

    private func saveExternalRecords(_ records: [SwitchExternalGameRecord]) {
        if let data = try? JSONEncoder().encode(records) {
            try? data.write(to: Self.externalRegistryURL, options: .atomic)
        }
    }

    private func loadExternalRecordsChecked() throws -> [SwitchExternalGameRecord] {
        guard FileManager.default.fileExists(atPath: Self.externalRegistryURL.path) else { return [] }
        return try JSONDecoder().decode([SwitchExternalGameRecord].self, from: Data(contentsOf: Self.externalRegistryURL))
    }

    private func saveExternalRecordsChecked(_ records: [SwitchExternalGameRecord]) throws {
        try JSONEncoder().encode(records).write(to: Self.externalRegistryURL, options: .atomic)
    }

    private static func volumeDisplayName(for url: URL) -> String {
        if let vals = try? url.resourceValues(forKeys: [.volumeNameKey]),
           let name = vals.volumeName, !name.isEmpty {
            return name
        }
        let comps = url.pathComponents
        if let idx = comps.firstIndex(of: "com.apple.filesystems.userfsd"), idx + 1 < comps.count {
            return comps[idx + 1]
        }
        return "External Drive"
    }

    private static func createBookmarkBase64(for url: URL) -> String? {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        guard let data = try? url.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil) else {
            return nil
        }
        return data.base64EncodedString()
    }

    private func resolveExternalURL(for record: inout SwitchExternalGameRecord, keepOpen: Bool) -> (url: URL?, bookmarkUpdated: Bool) {
        let fm = FileManager.default
        var bookmarkUpdated = false

        // 1. Reuse already-open security-scoped URL if still mounted & readable
        if let existing = activeExternalScopes[record.titleID], fm.fileExists(atPath: existing.path) {
            return (existing, false)
        }

        // 2. Fallback first when just listing (keepOpen false): check lastKnownPath directly (helpful if
        // FlekDeck/LiveContainer re-signed). Checked before the bookmark because resolving a security-scoped
        // bookmark is a synchronous IPC that made every library reload stall the main thread while external
        // games were listed. Launch (keepOpen true) still resolves the bookmark first so the returned URL
        // carries the security scope the kernel needs during gameplay.
        if !keepOpen && !record.lastKnownPath.isEmpty && fm.fileExists(atPath: record.lastKnownPath) {
            return (URL(fileURLWithPath: record.lastKnownPath, isDirectory: true), false)
        }

        // 3. Resolve persisted security-scoped bookmark
        if let data = Data(base64Encoded: record.bookmarkBase64), !data.isEmpty {
            var isStale = false
            if let resolved = try? URL(resolvingBookmarkData: data, options: [], relativeTo: nil, bookmarkDataIsStale: &isStale) {
                let opened = resolved.startAccessingSecurityScopedResource()
                if fm.fileExists(atPath: resolved.path) {
                    if isStale, let fresh = try? resolved.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil) {
                        record.bookmarkBase64 = fresh.base64EncodedString()
                        record.lastKnownPath = resolved.path
                        record.volumeName = Self.volumeDisplayName(for: resolved)
                        bookmarkUpdated = true
                    }
                    if keepOpen && opened {
                        activeExternalScopes[record.titleID] = resolved
                    } else if opened {
                        resolved.stopAccessingSecurityScopedResource()
                    }
                    return (resolved, bookmarkUpdated)
                } else if opened {
                    resolved.stopAccessingSecurityScopedResource()
                }
            }
        }

        // 4. Fallback for launch when the bookmark is missing or stale: check lastKnownPath directly.
        if !record.lastKnownPath.isEmpty && fm.fileExists(atPath: record.lastKnownPath) {
            return (URL(fileURLWithPath: record.lastKnownPath, isDirectory: true), false)
        }
        return (nil, false)
    }

    private static func folderHasRomFS(_ dir: URL) -> Bool {
        let fm = FileManager.default
        return fm.fileExists(atPath: dir.appendingPathComponent("romfs.img").path)
            || fm.fileExists(atPath: dir.appendingPathComponent("RomFS.img").path)
            || fm.fileExists(atPath: dir.appendingPathComponent("romfs").path)
    }

    /// Copies ONLY the small required local files (code/game.dylib, manifest.json, icon, dm/ metadata)
    /// into Documents/ExternalCache/<TitleID>/. Large romfs.img and msl/ stay on the external drive.
    private static func syncSmallLocalFiles(from externalDir: URL, to localCacheDir: URL, iconName: String?) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: localCacheDir, withIntermediateDirectories: true)

        func copyFileIfChanged(src: URL, dst: URL) throws {
            guard fm.fileExists(atPath: src.path) else { return }
            if fm.fileExists(atPath: dst.path),
               let sa = try? fm.attributesOfItem(atPath: src.path),
               let da = try? fm.attributesOfItem(atPath: dst.path),
               let ss = sa[.size] as? NSNumber, let ds = da[.size] as? NSNumber, ss == ds,
               let sm = sa[.modificationDate] as? Date, let dm = da[.modificationDate] as? Date,
               abs(sm.timeIntervalSince(dm)) < 2.0 {
                return
            }
            try fm.createDirectory(at: dst.deletingLastPathComponent(), withIntermediateDirectories: true)
            if fm.fileExists(atPath: dst.path) { try fm.removeItem(at: dst) }
            try fm.copyItem(at: src, to: dst)
        }

        // manifest.json
        try copyFileIfChanged(src: externalDir.appendingPathComponent("manifest.json"),
                              dst: localCacheDir.appendingPathComponent("manifest.json"))
        // icon
        let iconFile = (iconName?.isEmpty == false) ? iconName! : "icon.png"
        try copyFileIfChanged(src: externalDir.appendingPathComponent(iconFile),
                              dst: localCacheDir.appendingPathComponent(iconFile))
        // code/game.dylib (must be inside app container for dlopen on iPadOS / FlekDeck)
        try copyFileIfChanged(src: externalDir.appendingPathComponent("code/game.dylib"),
                              dst: localCacheDir.appendingPathComponent("code/game.dylib"))
        // dm/ small metadata (game_profile.tsv, shader_map.tsv, shader_pairs.tsv, pso_manifest.tsv.gz, control.nacp)
        let srcDm = externalDir.appendingPathComponent("dm", isDirectory: true)
        if fm.fileExists(atPath: srcDm.path),
           let items = try? fm.contentsOfDirectory(at: srcDm, includingPropertiesForKeys: [.isDirectoryKey]) {
            let dstDm = localCacheDir.appendingPathComponent("dm", isDirectory: true)
            try fm.createDirectory(at: dstDm, withIntermediateDirectories: true)
            for item in items {
                let vals = try? item.resourceValues(forKeys: [.isDirectoryKey])
                if vals?.isDirectory != true {
                    try copyFileIfChanged(src: item, dst: dstDm.appendingPathComponent(item.lastPathComponent))
                }
            }
        }
    }

    // MARK: - Reload Library (Internal + External)

    func reload() {
        let fm = FileManager.default
        try? fm.createDirectory(at: Self.gamesRootURL, withIntermediateDirectories: true)
        try? fm.createDirectory(at: Self.externalCacheRootURL, withIntermediateDirectories: true)
        var found: [SwitchGamePackage] = []

        // 1. Internal packages in Documents/Games/<TitleID>/
        if let entries = try? fm.contentsOfDirectory(at: Self.gamesRootURL, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]) {
            for dir in entries.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
                if dir.lastPathComponent.hasSuffix(".swmove_tmp") { continue }
                var isDir: ObjCBool = false
                guard fm.fileExists(atPath: dir.path, isDirectory: &isDir), isDir.boolValue else { continue }
                if let pkg = parseInternalPackage(at: dir) { found.append(pkg) }
            }
        }

        // 2. External packages from Documents/external_games.json (always listed, even when drive is unplugged)
        var records = loadExternalRecords()
        var recordsDirty = false
        for i in records.indices {
            let res = resolveExternalURL(for: &records[i], keepOpen: false)
            if res.bookmarkUpdated { recordsDirty = true }
            let extURL = res.url
            let scoped = extURL?.startAccessingSecurityScopedResource() ?? false
            defer { if scoped { extURL?.stopAccessingSecurityScopedResource() } }
            let connected = (extURL != nil) && Self.folderHasRomFS(extURL!)
            let localDir = Self.externalCacheRootURL.appendingPathComponent(records[i].titleID, isDirectory: true)
            let iconName = records[i].iconFileName ?? "icon.png"
            let localIcon = localDir.appendingPathComponent(iconName)
            let extIcon = extURL?.appendingPathComponent(iconName)
            let customIcon = Self.customIconURL(for: records[i].titleID)
            let iconURL: URL? = fm.fileExists(atPath: customIcon.path) ? customIcon : (fm.fileExists(atPath: localIcon.path) ? localIcon : ((extIcon != nil && fm.fileExists(atPath: extIcon!.path)) ? extIcon : nil))
            let dylibLocal = localDir.appendingPathComponent("code/game.dylib")
            let fwDylib = Bundle.main.privateFrameworksURL?.appendingPathComponent("swgame_\(records[i].titleID).dylib")
            let hasDylib = fm.fileExists(atPath: dylibLocal.path)
                || (extURL.map { fm.fileExists(atPath: $0.appendingPathComponent("code/game.dylib").path) } ?? false)
                || (fwDylib.map { fm.fileExists(atPath: $0.path) } ?? false)

            found.append(SwitchGamePackage(
                titleID: records[i].titleID,
                name: records[i].name,
                publisher: records[i].publisher,
                version: records[i].version,
                directoryURL: localDir,
                externalDataURL: extURL,
                lastKnownExternalPath: records[i].lastKnownPath,
                volumeName: records[i].volumeName,
                storageKind: .externalDrive,
                isExternalConnected: connected,
                cacheOnExternalDrive: records[i].cacheOnExternalDrive,
                iconURL: iconURL,
                hasDylib: hasDylib,
                hasRomFS: connected,
                isLegacyEmbedded: false
            ))
        }
        if recordsDirty { saveExternalRecords(records) }

        // 3. Backward compatibility: single-game embedded build
        if !sw_is_universal_app(), found.isEmpty {
            let name = (Bundle.main.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String) ?? "Game"
            let ver = (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String) ?? "1.0"
            let pub = LauncherPublisher.read() ?? "Nintendo"
            let bundledIcon = Bundle.main.resourceURL?.appendingPathComponent("dm/game_icon.png")
            let iconURL = (bundledIcon != nil && fm.fileExists(atPath: bundledIcon!.path)) ? bundledIcon : nil
            found.append(SwitchGamePackage(
                titleID: "EMBEDDED",
                name: name,
                publisher: pub,
                version: ver,
                directoryURL: Bundle.main.bundleURL,
                externalDataURL: nil,
                lastKnownExternalPath: nil,
                volumeName: nil,
                storageKind: .legacyEmbedded,
                isExternalConnected: true,
                cacheOnExternalDrive: false,
                iconURL: iconURL,
                hasDylib: true,
                hasRomFS: true,
                isLegacyEmbedded: true
            ))
        }

        self.games = found
        sortByRecentlyPlayed()
    }

    private func parseInternalPackage(at dir: URL) -> SwitchGamePackage? {
        let fm = FileManager.default
        let manifestURL = dir.appendingPathComponent("manifest.json")
        guard let data = try? Data(contentsOf: manifestURL),
              let m = try? JSONDecoder().decode(SwitchGameManifest.self, from: data) else {
            return nil
        }
        let iconName = m.icon ?? "icon.png"
        let customIcon = Self.customIconURL(for: m.title_id)
        let iconCandidate = dir.appendingPathComponent(iconName)
        let iconURL = fm.fileExists(atPath: customIcon.path) ? customIcon : (fm.fileExists(atPath: iconCandidate.path) ? iconCandidate : nil)
        let dylibURL = dir.appendingPathComponent("code/game.dylib")
        let fwDylib = Bundle.main.privateFrameworksURL?.appendingPathComponent("swgame_\(m.title_id).dylib")
        let hasDylib = fm.fileExists(atPath: dylibURL.path) || (fwDylib.map { fm.fileExists(atPath: $0.path) } ?? false)
        let hasRomFS = Self.folderHasRomFS(dir)
            || fm.fileExists(atPath: Self.docsURL.appendingPathComponent("romfs.img").path)
        return SwitchGamePackage(
            titleID: m.title_id,
            name: m.name,
            publisher: m.publisher ?? "Nintendo",
            version: m.version ?? "1.0.0",
            directoryURL: dir,
            externalDataURL: nil,
            lastKnownExternalPath: nil,
            volumeName: nil,
            storageKind: .internalStorage,
            isExternalConnected: true,
            cacheOnExternalDrive: false,
            iconURL: iconURL,
            hasDylib: hasDylib,
            hasRomFS: hasRomFS,
            isLegacyEmbedded: false
        )
    }

    // MARK: - Add External Game (In-Place) & Reconnect & Launch Prep

    // MARK: - Custom Game Icons (Local iPad Storage — Works for Internal & Read-Only External Games)

    static var customIconsRootURL: URL {
        docsURL.appendingPathComponent("CustomIcons", isDirectory: true)
    }

    static func customIconURL(for titleID: String) -> URL {
        customIconsRootURL.appendingPathComponent("\(titleID.uppercased()).png")
    }

    func hasCustomIcon(for titleID: String) -> Bool {
        FileManager.default.fileExists(atPath: Self.customIconURL(for: titleID).path)
    }

    @discardableResult
    func setCustomIcon(imageData: Data, for titleID: String) -> Bool {
        guard let img = UIImage(data: imageData) else {
            statusBanner = "Selected file is not a supported image (use PNG, JPG, or HEIC)."
            return false
        }
        // Center-crop to square and downsample to 512x512 PNG to keep menu RAM low.
        let side = min(img.size.width, img.size.height)
        let outSide: CGFloat = min(512, max(128, side))
        let format = UIGraphicsImageRendererFormat.default()
        format.scale = 1.0
        format.opaque = false
        let rendered = UIGraphicsImageRenderer(size: CGSize(width: outSide, height: outSide), format: format).image { _ in
            let scale = outSide / max(1, side)
            let drawW = img.size.width * scale
            let drawH = img.size.height * scale
            let originX = (outSide - drawW) / 2.0
            let originY = (outSide - drawH) / 2.0
            img.draw(in: CGRect(x: originX, y: originY, width: drawW, height: drawH))
        }
        guard let png = rendered.pngData() else { return false }
        let fm = FileManager.default
        try? fm.createDirectory(at: Self.customIconsRootURL, withIntermediateDirectories: true)
        let dst = Self.customIconURL(for: titleID)
        do {
            try png.write(to: dst, options: .atomic)
            SwitchIconCache.shared.invalidate(url: dst)
            SwitchIconCache.shared.clearAll()
            statusBanner = "Updated custom icon for \(games.first(where: { $0.titleID.caseInsensitiveCompare(titleID) == .orderedSame })?.name ?? titleID)."
            reload()
            return true
        } catch {
            statusBanner = "Could not save custom icon: \(error.localizedDescription)"
            return false
        }
    }

    func resetCustomIcon(for titleID: String) {
        let dst = Self.customIconURL(for: titleID)
        try? FileManager.default.removeItem(at: dst)
        SwitchIconCache.shared.invalidate(url: dst)
        SwitchIconCache.shared.clearAll()
        statusBanner = "Restored default game icon."
        reload()
    }

    // MARK: - Per-User Save Inspector

    /// The inventory scan walks every save folder recursively — too slow for the main
    /// thread when a game has thousands of save files, so it runs on a background queue
    /// and delivers on the main queue.
    func savesForUser(slot: Int, completion: @escaping (Result<[SwitchUserSaveEntry], Error>) -> Void) {
        let gamesSnapshot = games
        let includeLegacy = UserDefaults.standard.string(forKey: "sw.saves.root")?.isEmpty != false
        DispatchQueue.global(qos: .userInitiated).async {
            var active = [CChar](repeating: 0, count: 64)
            let activeID = sw_active_title_id(&active, active.count) != 0 ? String(cString: active) : nil
            let result: Result<[SwitchUserSaveEntry], Error>
            do {
                let entries = try SwitchSaveInventory.scan(root: Self.activeSavesRootURL, documents: Self.docsURL,
                                                           includeLegacy: includeLegacy, slot: slot, activeTitleID: activeID)
                let out = entries.map { entry in
                    let matched = gamesSnapshot.first(where: { $0.titleID.caseInsensitiveCompare(entry.titleID) == .orderedSame })
                    return SwitchUserSaveEntry(titleID: entry.titleID, folderName: entry.url.lastPathComponent,
                                               gameName: matched?.name ?? entry.titleID, iconURL: matched?.iconURL,
                                               directoryURL: entry.url, shared: entry.shared, pending: entry.pending,
                                               sizeBytes: entry.sizeBytes, fileCount: entry.fileCount,
                                               modifiedDate: entry.modifiedDate)
                }.sorted { ($0.modifiedDate ?? .distantPast) > ($1.modifiedDate ?? .distantPast) }
                result = .success(out)
            } catch {
                result = .failure(error)
            }
            DispatchQueue.main.async { completion(result) }
        }
    }

    func linkExternalPackageFolder(from pickedURL: URL) {
        SwitchDiagnostics.record("External link: started")
        let scoped = pickedURL.startAccessingSecurityScopedResource()
        SwitchDiagnostics.record(scoped ? "External link: security scope granted" : "External link: security scope not granted")
        defer { if scoped { pickedURL.stopAccessingSecurityScopedResource() } }
        let pkgURL = pickedURL

        let manURL = pkgURL.appendingPathComponent("manifest.json")
        let data: Data
        do {
            SwitchDiagnostics.record("External link: reading manifest")
            data = try Data(contentsOf: manURL)
        } catch {
            SwitchDiagnostics.record("External link: manifest read failed", error: error)
            statusBanner = "Could not read the selected folder's manifest.json: \(SwitchDiagnostics.errorDescription(error))"
            return
        }
        let man: SwitchGameManifest
        do {
            man = try JSONDecoder().decode(SwitchGameManifest.self, from: data)
        } catch {
            SwitchDiagnostics.record("External link: manifest decode failed", error: error)
            let detail: String
            if let decoding = error as? DecodingError {
                detail = String(describing: decoding)
            } else {
                detail = SwitchDiagnostics.errorDescription(error)
            }
            statusBanner = "The selected folder's manifest.json is invalid: \(detail)"
            return
        }
        SwitchDiagnostics.record("External link: checking game data")
        guard Self.folderHasRomFS(pkgURL) else {
            do {
                _ = try FileManager.default.contentsOfDirectory(at: pkgURL, includingPropertiesForKeys: nil)
                SwitchDiagnostics.record("External link: game data missing")
                statusBanner = "Selected external folder is missing romfs.img, RomFS.img or romfs/."
            } catch {
                SwitchDiagnostics.record("External link: folder listing failed", error: error)
                statusBanner = "Could not inspect the selected folder: \(SwitchDiagnostics.errorDescription(error))"
            }
            return
        }
        let bookmarkB64: String
        var records: [SwitchExternalGameRecord]
        do {
            SwitchDiagnostics.record("External link: creating bookmark")
            bookmarkB64 = try pkgURL.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil).base64EncodedString()
        } catch {
            SwitchDiagnostics.record("External link: bookmark failed", error: error)
            statusBanner = "Could not save access to the selected game folder: \(SwitchDiagnostics.errorDescription(error))"
            return
        }
        do {
            SwitchDiagnostics.record("External link: loading registry")
            records = try loadExternalRecordsChecked()
        } catch {
            SwitchDiagnostics.record("External link: registry read failed", error: error)
            statusBanner = "Could not read the external-game list: \(SwitchDiagnostics.errorDescription(error))"
            return
        }
        let localDir = Self.externalCacheRootURL.appendingPathComponent(man.title_id, isDirectory: true)
        do {
            SwitchDiagnostics.record("External link: caching game metadata and code")
            try Self.syncSmallLocalFiles(from: pkgURL, to: localDir, iconName: man.icon)
        } catch {
            SwitchDiagnostics.record("External link: local cache failed", error: error)
            statusBanner = "Could not cache local game code: \(SwitchDiagnostics.errorDescription(error))"
            return
        }

        let existingCachePref = records.first(where: { $0.titleID == man.title_id })?.cacheOnExternalDrive ?? false
        records.removeAll(where: { $0.titleID == man.title_id })
        let vol = Self.volumeDisplayName(for: pkgURL)
        records.append(SwitchExternalGameRecord(
            titleID: man.title_id,
            name: man.name,
            publisher: man.publisher ?? "Nintendo",
            version: man.version ?? "1.0.0",
            iconFileName: man.icon,
            bookmarkBase64: bookmarkB64,
            lastKnownPath: pkgURL.path,
            volumeName: vol,
            cacheOnExternalDrive: existingCachePref,
            addedAt: Date().timeIntervalSince1970
        ))
        SwitchDiagnostics.record("External link: saving registry")
        do { try saveExternalRecordsChecked(records) }
        catch {
            SwitchDiagnostics.record("External link: registry write failed", error: error)
            statusBanner = "Could not save the external game entry: \(SwitchDiagnostics.errorDescription(error))"
            return
        }

        SwitchDiagnostics.record("External link: registry saved")
        let hasInternal = FileManager.default.fileExists(atPath: Self.gamesRootURL.appendingPathComponent(man.title_id).path)
        let extra = hasInternal ? " (Your internal copy and saves were kept.)" : " (RomFS & shaders read directly from \(vol).)"
        statusBanner = "Added \(man.name) from external drive\(extra)"
        reload()
        SwitchDiagnostics.record("External link: library reloaded")
        if let linked = games.first(where: { $0.isExternal && $0.titleID.caseInsensitiveCompare(man.title_id) == .orderedSame }) {
            stageAutomaticallyIfMissing(linked)
        }
    }

    func reconnectExternalPackage(titleID: String, pickedURL: URL) {
        let scoped = pickedURL.startAccessingSecurityScopedResource()
        defer { if scoped { pickedURL.stopAccessingSecurityScopedResource() } }

        let manURL = pickedURL.appendingPathComponent("manifest.json")
        guard let data = try? Data(contentsOf: manURL),
              let man = try? JSONDecoder().decode(SwitchGameManifest.self, from: data) else {
            statusBanner = "Selected folder is not a valid .swpkg (missing manifest.json)."
            return
        }
        guard man.title_id.caseInsensitiveCompare(titleID) == .orderedSame else {
            statusBanner = "That folder is for \(man.name) (\(man.title_id)), not \(titleID)."
            return
        }
        guard Self.folderHasRomFS(pickedURL) else {
            statusBanner = "Selected folder is missing romfs.img or romfs/."
            return
        }
        let bookmarkB64 = (try? pickedURL.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil).base64EncodedString()) ?? ""
        let localDir = Self.externalCacheRootURL.appendingPathComponent(man.title_id, isDirectory: true)
        try? Self.syncSmallLocalFiles(from: pickedURL, to: localDir, iconName: man.icon)

        if let old = activeExternalScopes.removeValue(forKey: titleID) {
            old.stopAccessingSecurityScopedResource()
        }

        var records = loadExternalRecords()
        if let idx = records.firstIndex(where: { $0.titleID == titleID }) {
            records[idx].name = man.name
            records[idx].publisher = man.publisher ?? records[idx].publisher
            records[idx].version = man.version ?? records[idx].version
            records[idx].iconFileName = man.icon
            records[idx].bookmarkBase64 = bookmarkB64
            records[idx].lastKnownPath = pickedURL.path
            records[idx].volumeName = Self.volumeDisplayName(for: pickedURL)
            saveExternalRecords(records)
        }
        statusBanner = "Reconnected \(man.name) on \(Self.volumeDisplayName(for: pickedURL))."
        reload()
    }

    func setExternalCacheOnDrive(titleID: String, enabled: Bool) {
        var records = loadExternalRecords()
        if let idx = records.firstIndex(where: { $0.titleID == titleID }) {
            records[idx].cacheOnExternalDrive = enabled
            saveExternalRecords(records)
            statusBanner = enabled
                ? "Pipeline cache for \(records[idx].name) will be stored on the external drive."
                : "Pipeline cache for \(records[idx].name) will be stored on iPad internal storage."
            reload()
        }
    }

    /// Resolves & opens the security-scoped external folder for launch and refreshes local game.dylib/dm/ if updated on the drive.
    func ensureExternalReadyForLaunch(_ pkg: SwitchGamePackage) -> (localDir: URL, dataDir: URL)? {
        guard pkg.isExternal else { return (pkg.directoryURL, pkg.directoryURL) }
        var records = loadExternalRecords()
        guard let idx = records.firstIndex(where: { $0.titleID == pkg.titleID }) else { return nil }
        let res = resolveExternalURL(for: &records[idx], keepOpen: true)
        if res.bookmarkUpdated { saveExternalRecords(records) }
        guard let dataDir = res.url, Self.folderHasRomFS(dataDir) else {
            return nil
        }
        let localDir = Self.externalCacheRootURL.appendingPathComponent(pkg.titleID, isDirectory: true)
        try? Self.syncSmallLocalFiles(from: dataDir, to: localDir, iconName: records[idx].iconFileName)
        return (localDir, dataDir)
    }

    // MARK: - FlekDeck / LiveContainer Frameworks/ Staging (No Certificate Required)

    var isAppFrameworksWritable: Bool {
        guard let fw = Bundle.main.privateFrameworksURL else { return false }
        let fm = FileManager.default
        if fm.fileExists(atPath: fw.path) { return fm.isWritableFile(atPath: fw.path) }
        return fm.isWritableFile(atPath: Bundle.main.bundleURL.path)
    }

    func bundledFrameworkURL(forTitleID titleID: String) -> URL? {
        guard let fw = Bundle.main.privateFrameworksURL else { return nil }
        return fw.appendingPathComponent("swgame_\(titleID.uppercased()).dylib")
    }

    private func localDylibFingerprint(at url: URL) -> String? {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path) else { return nil }
        let sz = (attrs[.size] as? NSNumber)?.int64Value ?? 0
        let mt = (attrs[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        return "\(sz):\(Int64(mt))"
    }

    func bundleCodeStatus(for pkg: SwitchGamePackage) -> SwitchBundleCodeStatus {
        guard !pkg.isLegacyEmbedded else { return .bundledUpToDate }
        let localDylib = pkg.directoryURL.appendingPathComponent("code/game.dylib")
        guard FileManager.default.fileExists(atPath: localDylib.path) else { return .noLocalCode }
        guard let fwURL = bundledFrameworkURL(forTitleID: pkg.titleID),
              FileManager.default.fileExists(atPath: fwURL.path) else {
            return .missingFromBundle
        }
        let key = "sw.bundle_stage.\(pkg.titleID.uppercased())"
        let recorded = UserDefaults.standard.string(forKey: key)
        if let rec = recorded, let cur = localDylibFingerprint(at: localDylib), rec != cur {
            let otherCopies = games.filter {
                $0.titleID.caseInsensitiveCompare(pkg.titleID) == .orderedSame && $0.directoryURL != pkg.directoryURL
            }.map { $0.directoryURL.appendingPathComponent("code/game.dylib") }
            if SwitchStagedGameCode.matchesRecordedSource(
                at: localDylib, recorded: rec, candidates: otherCopies, fingerprint: localDylibFingerprint
            ) {
                return .bundledUpToDate
            }
            return .bundledOutdated
        }
        return .bundledUpToDate
    }

    var gamesNeedingBundleStageCount: Int {
        games.filter { pkg in
            let st = bundleCodeStatus(for: pkg)
            return st == .missingFromBundle || st == .bundledOutdated
        }.count
    }

    @discardableResult
    func stageGameCodeIntoAppBundle(_ pkg: SwitchGamePackage) throws -> URL {
        guard let fwDir = Bundle.main.privateFrameworksURL,
              let dst = bundledFrameworkURL(forTitleID: pkg.titleID) else {
            throw NSError(domain: "Switchitup", code: 70, userInfo: [NSLocalizedDescriptionKey: "App Frameworks folder is unavailable."])
        }
        let localDylib = pkg.directoryURL.appendingPathComponent("code/game.dylib")
        let fm = FileManager.default
        guard fm.fileExists(atPath: localDylib.path) else {
            throw NSError(domain: "Switchitup", code: 71, userInfo: [NSLocalizedDescriptionKey: "No local code/game.dylib found for \(pkg.name)."])
        }
        try fm.createDirectory(at: fwDir, withIntermediateDirectories: true)
        let tmp = fwDir.appendingPathComponent(".swgame_\(pkg.titleID.uppercased()).tmp")
        try? fm.removeItem(at: tmp)
        try fm.copyItem(at: localDylib, to: tmp)
        if fm.fileExists(atPath: dst.path) {
            _ = try fm.replaceItemAt(dst, withItemAt: tmp)
        } else {
            try fm.moveItem(at: tmp, to: dst)
        }
        if let fp = localDylibFingerprint(at: localDylib) {
            UserDefaults.standard.set(fp, forKey: "sw.bundle_stage.\(pkg.titleID.uppercased())")
        }
        return dst
    }

    private func stageAutomaticallyIfMissing(_ pkg: SwitchGamePackage) {
        guard isAppFrameworksWritable, let dst = bundledFrameworkURL(forTitleID: pkg.titleID) else { return }
        do {
            let staged = try SwitchStagedGameCode.stageAutomatically(at: dst) {
                _ = try stageGameCodeIntoAppBundle(pkg)
            }
            if staged {
                statusBanner = (statusBanner ?? "") + " Game code was staged; Force Sign Switchitup in FlekDeck before playing."
            } else if bundleCodeStatus(for: pkg) == .bundledOutdated {
                statusBanner = (statusBanner ?? "") + " Existing staged code was kept. If this is a different game version, stage its code and Force Sign in FlekDeck before playing."
            }
        } catch {
            SwitchDiagnostics.record("Automatic game-code staging failed", error: error)
            statusBanner = (statusBanner ?? "") + " Could not stage game code: \(error.localizedDescription)"
        }
    }

    func stageAllGameCodeIntoAppBundle() -> (staged: Int, upToDate: Int, failed: [String]) {
        var staged = 0, upToDate = 0
        var failed: [String] = []
        for pkg in games where !pkg.isLegacyEmbedded {
            let st = bundleCodeStatus(for: pkg)
            if st == .bundledUpToDate { upToDate += 1; continue }
            if st == .noLocalCode { continue }
            do {
                _ = try stageGameCodeIntoAppBundle(pkg)
                staged += 1
            } catch {
                failed.append("\(pkg.name): \(error.localizedDescription)")
            }
        }
        return (staged, upToDate, failed)
    }

    /// Removes a game from the library. For external games, NEVER deletes any files on the external drive;
    /// only removes the library entry and its small local cache. Saves are ALWAYS preserved.
    func removeGameFromLibrary(_ pkg: SwitchGamePackage) {
        let fm = FileManager.default
        var stagingWarning: String?
        if let dst = bundledFrameworkURL(forTitleID: pkg.titleID) {
            let remainingTitleIDs = games.filter { $0.id != pkg.id }.map(\.titleID)
            do {
                if try SwitchStagedGameCode.removeIfUnused(at: dst, titleID: pkg.titleID, remainingTitleIDs: remainingTitleIDs) {
                    UserDefaults.standard.removeObject(forKey: "sw.bundle_stage.\(pkg.titleID.uppercased())")
                }
            } catch {
                SwitchDiagnostics.record("Staged game-code removal failed", error: error)
                stagingWarning = " Staged game code could not be removed: \(error.localizedDescription)"
            }
        }
        if pkg.isExternal {
            if let open = activeExternalScopes.removeValue(forKey: pkg.titleID) {
                open.stopAccessingSecurityScopedResource()
            }
            var records = loadExternalRecords()
            records.removeAll(where: { $0.titleID == pkg.titleID })
            saveExternalRecords(records)
            let localDir = Self.externalCacheRootURL.appendingPathComponent(pkg.titleID, isDirectory: true)
            if fm.fileExists(atPath: localDir.path) { try? fm.removeItem(at: localDir) }
            statusBanner = "Removed \(pkg.name) from library. External drive files and saves were not touched."
        } else if pkg.storageKind == .internalStorage {
            if fm.fileExists(atPath: pkg.directoryURL.path) {
                try? fm.removeItem(at: pkg.directoryURL)
            }
            statusBanner = "Removed internal copy of \(pkg.name). Saves were preserved."
        }
        if let warning = stagingWarning {
            statusBanner = (statusBanner ?? "") + warning
        }
        reload()
    }

    // MARK: - Full-Copy Import (.swpkg / .swupd)

    /// Imports either a full game package (.swpkg folder) or an update/DLC package (.swupd folder)
    /// into Documents/Games/<TitleID>/ (or applies .swupd to a connected external game), preserving saves & settings.
    func importPackageFolder(from pickedURL: URL) {
        let scoped = pickedURL.startAccessingSecurityScopedResource()
        defer { if scoped { pickedURL.stopAccessingSecurityScopedResource() } }
        let pkgURL = pickedURL
        let fm = FileManager.default

        // Check if this is an update/DLC package (.swupd)
        let updURL = pkgURL.appendingPathComponent("update_manifest.json")
        if let data = try? Data(contentsOf: updURL),
           let upd = try? JSONDecoder().decode(SwitchUpdateManifest.self, from: data) {
            let internalTarget = Self.gamesRootURL.appendingPathComponent(upd.title_id, isDirectory: true)
            let hasInternal = fm.fileExists(atPath: internalTarget.path)
            var records = loadExternalRecords()
            let extIdx = records.firstIndex(where: { $0.titleID == upd.title_id })

            guard hasInternal || extIdx != nil else {
                statusBanner = "Base game \(upd.title_id) is not installed yet. Import or add the base game first."
                return
            }

            if hasInternal {
                do { try mergeDirectory(from: pkgURL, to: internalTarget, skipNames: ["update_manifest.json"]) }
                catch {
                    statusBanner = "Could not apply update; the game files may be incomplete: \(error.localizedDescription)"
                    return
                }
                Self.updateManifestVersion(in: internalTarget, upd: upd)
            }
            if let idx = extIdx {
                let res = resolveExternalURL(for: &records[idx], keepOpen: false)
                if let extURL = res.url {
                    let extScoped = extURL.startAccessingSecurityScopedResource()
                    defer { if extScoped { extURL.stopAccessingSecurityScopedResource() } }
                    do { try mergeDirectory(from: pkgURL, to: extURL, skipNames: ["update_manifest.json"]) }
                    catch {
                        statusBanner = "Could not apply update to the external game; files may be incomplete: \(error.localizedDescription)"
                        return
                    }
                    Self.updateManifestVersion(in: extURL, upd: upd)
                    let localDir = Self.externalCacheRootURL.appendingPathComponent(upd.title_id, isDirectory: true)
                    try? Self.syncSmallLocalFiles(from: extURL, to: localDir, iconName: records[idx].iconFileName)
                    if (upd.kind ?? "update") == "update" { records[idx].version = upd.version }
                    saveExternalRecords(records)
                } else if !hasInternal {
                    statusBanner = "External drive for \(records[idx].name) is not connected. Reconnect the drive to apply this update."
                    return
                }
            }

            let updKind = upd.kind ?? "update"
            statusBanner = "Applied \(updKind) v\(upd.version) to \(upd.title_id). Saves & settings preserved."
            reload()
            return
        }

        // Otherwise full game package (.swpkg) copied to internal storage
        let manURL = pkgURL.appendingPathComponent("manifest.json")
        guard let data = try? Data(contentsOf: manURL),
              let man = try? JSONDecoder().decode(SwitchGameManifest.self, from: data) else {
            statusBanner = "Selected item is missing manifest.json or update_manifest.json. Navigate into your .swpkg folder and tap 'Open' (top-right)."
            return
        }
        if !Self.folderHasRomFS(pkgURL) {
            statusBanner = "Selected game folder is missing romfs.img or romfs/."
            return
        }
        let target = Self.gamesRootURL.appendingPathComponent(man.title_id, isDirectory: true)
        let sourcePath = pkgURL.standardizedFileURL.resolvingSymlinksInPath().path
        let targetPath = target.standardizedFileURL.resolvingSymlinksInPath().path
        guard sourcePath != targetPath, !targetPath.hasPrefix(sourcePath + "/"), !sourcePath.hasPrefix(targetPath + "/") else {
            statusBanner = "That game is already in the selected iPad storage location."
            return
        }
        do {
            try fm.createDirectory(at: target, withIntermediateDirectories: true)
            try mergeDirectory(from: pkgURL, to: target, skipNames: [])
        } catch {
            statusBanner = "Could not import \(man.name); the copied game may be incomplete: \(error.localizedDescription)"
            return
        }
        let ver = man.version ?? "1.0.0"
        statusBanner = "Imported \(man.name) (Ver. \(ver)) to iPad storage."
        reload()
        if let imported = games.first(where: { $0.storageKind == .internalStorage && $0.titleID.caseInsensitiveCompare(man.title_id) == .orderedSame }) {
            stageAutomaticallyIfMissing(imported)
        }
    }

    private static func updateManifestVersion(in target: URL, upd: SwitchUpdateManifest) {
        let baseManifestURL = target.appendingPathComponent("manifest.json")
        if let bdata = try? Data(contentsOf: baseManifestURL),
           var dict = (try? JSONSerialization.jsonObject(with: bdata)) as? [String: Any] {
            if (upd.kind ?? "update") == "update" { dict["version"] = upd.version }
            if let out = try? JSONSerialization.data(withJSONObject: dict, options: [.prettyPrinted]) {
                try? out.write(to: baseManifestURL)
            }
        }
    }

    private func mergeDirectory(from src: URL, to dst: URL, skipNames: [String]) throws {
        let fm = FileManager.default
        let items = try fm.contentsOfDirectory(at: src, includingPropertiesForKeys: [.isDirectoryKey])
        for item in items {
            if skipNames.contains(item.lastPathComponent) { continue }
            let destItem = dst.appendingPathComponent(item.lastPathComponent)
            var isDir: ObjCBool = false
            fm.fileExists(atPath: item.path, isDirectory: &isDir)
            if isDir.boolValue {
                try fm.createDirectory(at: destItem, withIntermediateDirectories: true)
                try mergeDirectory(from: item, to: destItem, skipNames: [])
            } else {
                if fm.fileExists(atPath: destItem.path) { try fm.removeItem(at: destItem) }
                try fm.copyItem(at: item, to: destItem)
            }
        }
    }

    // MARK: - Safe Game Move (Internal <-> External, with Free-Space Check, Progress, Cancel & Verification)

    static func directoryTotalBytes(_ dir: URL, skipTopLevel: Set<String> = []) -> Int64 {
        let fm = FileManager.default
        guard let enumerator = fm.enumerator(at: dir, includingPropertiesForKeys: [.isDirectoryKey, .fileSizeKey]) else {
            return 0
        }
        var total: Int64 = 0
        let prefix = dir.path.hasSuffix("/") ? dir.path : dir.path + "/"
        for case let item as URL in enumerator {
            let rel = item.path.hasPrefix(prefix) ? String(item.path.dropFirst(prefix.count)) : item.lastPathComponent
            let firstComp = rel.split(separator: "/").first.map(String.init) ?? ""
            if skipTopLevel.contains(firstComp) { continue }
            if let vals = try? item.resourceValues(forKeys: [.isDirectoryKey, .fileSizeKey]), vals.isDirectory != true {
                total += Int64(vals.fileSize ?? 0)
            }
        }
        return total
    }

    static func volumeAvailableBytes(at url: URL) -> Int64? {
        if let vals = try? url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]),
           let cap = vals.volumeAvailableCapacityForImportantUsage, cap > 0 {
            return cap
        }
        if let vals = try? url.resourceValues(forKeys: [.volumeAvailableCapacityKey]),
           let cap = vals.volumeAvailableCapacity, cap > 0 {
            return Int64(cap)
        }
        if let attrs = try? FileManager.default.attributesOfFileSystem(forPath: url.path),
           let free = attrs[.systemFreeSize] as? NSNumber {
            return free.int64Value
        }
        return nil
    }

    static func formatBytes(_ bytes: Int64) -> String {
        let gb = Double(bytes) / 1_073_741_824.0
        if gb >= 1.0 { return String(format: "%.2f GB", gb) }
        let mb = Double(bytes) / 1_048_576.0
        return String(format: "%.0f MB", max(1.0, mb))
    }

    func cancelActiveMove() {
        activeMoveCancel?.cancel()
        DispatchQueue.main.async {
            if self.moveProgress.active {
                self.moveProgress.phase = "Cancelling and cleaning up…"
                self.moveProgress.canCancel = false
            }
        }
    }

    private static func copyDirectoryChunkedAndVerify(
        from src: URL,
        to stagingDst: URL,
        skipTopLevel: Set<String>,
        cancel: SwitchMoveCancelToken,
        onProgress: @escaping (_ phase: String, _ file: String, _ copied: Int64, _ total: Int64) -> Void
    ) throws {
        let fm = FileManager.default
        if fm.fileExists(atPath: stagingDst.path) {
            try fm.removeItem(at: stagingDst)
        }
        try fm.createDirectory(at: stagingDst, withIntermediateDirectories: true)

        guard let enumerator = fm.enumerator(at: src, includingPropertiesForKeys: [.isDirectoryKey, .fileSizeKey]) else {
            throw NSError(domain: "SwitchitupMove", code: 10, userInfo: [
                NSLocalizedDescriptionKey: "Could not read source game folder."
            ])
        }
        let prefix = src.path.hasSuffix("/") ? src.path : src.path + "/"
        var files: [(src: URL, dst: URL, rel: String, size: Int64)] = []
        var totalBytes: Int64 = 0
        for case let item as URL in enumerator {
            let rel = item.path.hasPrefix(prefix) ? String(item.path.dropFirst(prefix.count)) : item.lastPathComponent
            let firstComp = rel.split(separator: "/").first.map(String.init) ?? ""
            if skipTopLevel.contains(firstComp) { continue }
            let vals = try item.resourceValues(forKeys: [.isDirectoryKey, .fileSizeKey])
            let target = stagingDst.appendingPathComponent(rel)
            if vals.isDirectory == true {
                try fm.createDirectory(at: target, withIntermediateDirectories: true)
            } else {
                let sz = Int64(vals.fileSize ?? 0)
                files.append((item, target, rel, sz))
                totalBytes += sz
            }
        }

        // 1. Chunked copy (4 MB chunks for responsive cancellation & progress without heavy RAM usage)
        let chunkSize = 4 * 1024 * 1024
        var copiedTotal: Int64 = 0
        for entry in files {
            if cancel.isCancelled {
                throw NSError(domain: "SwitchitupMove", code: 99, userInfo: [NSLocalizedDescriptionKey: "Move cancelled by user."])
            }
            try fm.createDirectory(at: entry.dst.deletingLastPathComponent(), withIntermediateDirectories: true)
            fm.createFile(atPath: entry.dst.path, contents: nil)
            let reader = try FileHandle(forReadingFrom: entry.src)
            defer { try? reader.close() }
            let writer = try FileHandle(forWritingTo: entry.dst)
            defer { try? writer.close() }

            onProgress("Copying…", entry.rel, copiedTotal, totalBytes)
            while true {
                if cancel.isCancelled {
                    throw NSError(domain: "SwitchitupMove", code: 99, userInfo: [NSLocalizedDescriptionKey: "Move cancelled by user."])
                }
                let data = try reader.read(upToCount: chunkSize) ?? Data()
                if data.isEmpty { break }
                try writer.write(contentsOf: data)
                copiedTotal += Int64(data.count)
                onProgress("Copying…", entry.rel, copiedTotal, totalBytes)
            }
        }

        // 2. Full verification: every file exists, matches exact byte count, and romfs.img has valid DMROMFS1 magic
        onProgress("Verifying files…", "", copiedTotal, totalBytes)
        for entry in files {
            if cancel.isCancelled {
                throw NSError(domain: "SwitchitupMove", code: 99, userInfo: [NSLocalizedDescriptionKey: "Move cancelled by user."])
            }
            let attrs = try fm.attributesOfItem(atPath: entry.dst.path)
            let actual = (attrs[.size] as? NSNumber)?.int64Value ?? -1
            if actual != entry.size {
                throw NSError(domain: "SwitchitupMove", code: 11, userInfo: [
                    NSLocalizedDescriptionKey: "Verification failed for \(entry.rel) (expected \(entry.size) bytes, got \(actual))."
                ])
            }
            let lower = entry.dst.lastPathComponent.lowercased()
            if lower == "romfs.img", entry.size >= 8 {
                let fh = try FileHandle(forReadingFrom: entry.dst)
                defer { try? fh.close() }
                let magic = try fh.read(upToCount: 8) ?? Data()
                if String(data: magic, encoding: .ascii) != "DMROMFS1" {
                    throw NSError(domain: "SwitchitupMove", code: 12, userInfo: [
                        NSLocalizedDescriptionKey: "romfs.img header verification failed."
                    ])
                }
            }
        }
    }

    func moveGameToExternal(pkg: SwitchGamePackage, destinationParentURL: URL, completion: @escaping (_ ok: Bool, _ message: String) -> Void) {
        guard pkg.storageKind == .internalStorage else {
            completion(false, "Only games on iPad internal storage can be moved to an external drive.")
            return
        }
        let token = SwitchMoveCancelToken()
        activeMoveCancel = token
        let srcDir = pkg.directoryURL
        let tid = pkg.titleID
        let gameName = pkg.name

        DispatchQueue.main.async {
            self.moveProgress = SwitchGameMoveProgress(
                active: true, gameName: gameName, directionLabel: "Moving to External Drive",
                phase: "Checking free space…", currentFile: "", bytesCopied: 0, totalBytes: 0, canCancel: true
            )
        }

        DispatchQueue.global(qos: .utility).async {
            let scoped = destinationParentURL.startAccessingSecurityScopedResource()
            defer { if scoped { destinationParentURL.stopAccessingSecurityScopedResource() } }
            let fm = FileManager.default
            let finalDst = destinationParentURL.appendingPathComponent("\(tid).swpkg", isDirectory: true)
            let stagingDst = destinationParentURL.appendingPathComponent("\(tid).swpkg.swmove_tmp", isDirectory: true)

            func finish(_ ok: Bool, _ msg: String) {
                DispatchQueue.main.async {
                    self.activeMoveCancel = nil
                    self.moveProgress = SwitchGameMoveProgress()
                    self.statusBanner = msg
                    self.reload()
                    completion(ok, msg)
                }
            }

            do {
                if fm.fileExists(atPath: finalDst.path) {
                    throw NSError(domain: "SwitchitupMove", code: 20, userInfo: [
                        NSLocalizedDescriptionKey: "A folder named \(finalDst.lastPathComponent) already exists in that destination. Choose another folder or remove the old copy first."
                    ])
                }
                let needed = Self.directoryTotalBytes(srcDir)
                let margin: Int64 = 64 * 1024 * 1024
                if let avail = Self.volumeAvailableBytes(at: destinationParentURL), avail < needed + margin {
                    throw NSError(domain: "SwitchitupMove", code: 21, userInfo: [
                        NSLocalizedDescriptionKey: "Not enough free space on the external drive: needs \(Self.formatBytes(needed + margin)), only \(Self.formatBytes(avail)) available."
                    ])
                }

                try Self.copyDirectoryChunkedAndVerify(from: srcDir, to: stagingDst, skipTopLevel: [], cancel: token) { phase, file, copied, total in
                    DispatchQueue.main.async {
                        self.moveProgress.phase = phase
                        self.moveProgress.currentFile = file
                        self.moveProgress.bytesCopied = copied
                        self.moveProgress.totalBytes = total
                    }
                }

                DispatchQueue.main.async {
                    self.moveProgress.phase = "Switching library entry…"
                    self.moveProgress.canCancel = false
                }

                try fm.moveItem(at: stagingDst, to: finalDst)

                // Build security-scoped bookmark & local ExternalCache before removing internal original
                guard let bookmarkData = try? finalDst.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil) else {
                    try? fm.removeItem(at: finalDst)
                    throw NSError(domain: "SwitchitupMove", code: 22, userInfo: [
                        NSLocalizedDescriptionKey: "Could not save persistent bookmark for the external folder; original iPad copy left untouched."
                    ])
                }
                let manData = try Data(contentsOf: finalDst.appendingPathComponent("manifest.json"))
                let man = try JSONDecoder().decode(SwitchGameManifest.self, from: manData)
                let localCache = Self.externalCacheRootURL.appendingPathComponent(tid, isDirectory: true)
                try Self.syncSmallLocalFiles(from: finalDst, to: localCache, iconName: man.icon)

                let vol = Self.volumeDisplayName(for: finalDst)
                var records = self.loadExternalRecords()
                records.removeAll(where: { $0.titleID == tid })
                records.append(SwitchExternalGameRecord(
                    titleID: tid,
                    name: man.name,
                    publisher: man.publisher ?? pkg.publisher,
                    version: man.version ?? pkg.version,
                    iconFileName: man.icon,
                    bookmarkBase64: bookmarkData.base64EncodedString(),
                    lastKnownPath: finalDst.path,
                    volumeName: vol,
                    cacheOnExternalDrive: false,
                    addedAt: Date().timeIntervalSince1970
                ))
                self.saveExternalRecords(records)

                // Only now that external copy is verified and registered, remove internal copy
                try? fm.removeItem(at: srcDir)
                finish(true, "Moved \(gameName) to \(vol). Saves and pipeline cache were preserved on your iPad.")
            } catch {
                try? fm.removeItem(at: stagingDst)
                let msg = token.isCancelled
                    ? "Move cancelled. Partial copy cleaned up; \(gameName) remains on iPad storage."
                    : "Move failed (original game kept safe on iPad): \(error.localizedDescription)"
                finish(false, msg)
            }
        }
    }

    func moveGameToInternal(pkg: SwitchGamePackage, completion: @escaping (_ ok: Bool, _ message: String) -> Void) {
        guard pkg.isExternal else {
            completion(false, "This game is already on iPad internal storage.")
            return
        }
        guard let ready = ensureExternalReadyForLaunch(pkg) else {
            completion(false, "External drive is not connected. Reconnect the drive first.")
            return
        }
        let token = SwitchMoveCancelToken()
        activeMoveCancel = token
        let extDir = ready.dataDir
        let tid = pkg.titleID
        let gameName = pkg.name
        let hadExternalCache = pkg.cacheOnExternalDrive

        DispatchQueue.main.async {
            self.moveProgress = SwitchGameMoveProgress(
                active: true, gameName: gameName, directionLabel: "Moving to iPad Storage",
                phase: "Checking free space…", currentFile: "", bytesCopied: 0, totalBytes: 0, canCancel: true
            )
        }

        DispatchQueue.global(qos: .utility).async {
            let fm = FileManager.default
            let finalDst = Self.gamesRootURL.appendingPathComponent(tid, isDirectory: true)
            let stagingDst = Self.gamesRootURL.appendingPathComponent("\(tid).swmove_tmp", isDirectory: true)

            func finish(_ ok: Bool, _ msg: String) {
                DispatchQueue.main.async {
                    self.activeMoveCancel = nil
                    self.moveProgress = SwitchGameMoveProgress()
                    self.statusBanner = msg
                    self.reload()
                    completion(ok, msg)
                }
            }

            do {
                if fm.fileExists(atPath: finalDst.path) {
                    throw NSError(domain: "SwitchitupMove", code: 30, userInfo: [
                        NSLocalizedDescriptionKey: "An internal copy of \(gameName) already exists on your iPad."
                    ])
                }
                let needed = Self.directoryTotalBytes(extDir, skipTopLevel: ["switchitup_cache"])
                let cacheSrc = extDir.appendingPathComponent("switchitup_cache", isDirectory: true)
                let cacheBytes = (hadExternalCache && fm.fileExists(atPath: cacheSrc.path)) ? Self.directoryTotalBytes(cacheSrc) : 0
                let margin: Int64 = 128 * 1024 * 1024
                if let avail = Self.volumeAvailableBytes(at: Self.docsURL), avail < needed + cacheBytes + margin {
                    throw NSError(domain: "SwitchitupMove", code: 31, userInfo: [
                        NSLocalizedDescriptionKey: "Not enough free space on your iPad: needs \(Self.formatBytes(needed + cacheBytes + margin)), only \(Self.formatBytes(avail)) available."
                    ])
                }

                try Self.copyDirectoryChunkedAndVerify(from: extDir, to: stagingDst, skipTopLevel: ["switchitup_cache"], cancel: token) { phase, file, copied, total in
                    DispatchQueue.main.async {
                        self.moveProgress.phase = phase
                        self.moveProgress.currentFile = file
                        self.moveProgress.bytesCopied = copied
                        self.moveProgress.totalBytes = total
                    }
                }

                // Preserve external pipeline cache into Documents/PipelineCache/<TitleID>/ if it was stored on the drive
                if hadExternalCache && fm.fileExists(atPath: cacheSrc.path) {
                    DispatchQueue.main.async {
                        self.moveProgress.phase = "Preserving pipeline cache…"
                        self.moveProgress.canCancel = false
                    }
                    let localCacheDst = Self.pipelineCacheRootURL.appendingPathComponent(tid, isDirectory: true)
                    let cacheStage = Self.pipelineCacheRootURL.appendingPathComponent("\(tid).swmove_tmp", isDirectory: true)
                    do {
                        try Self.copyDirectoryChunkedAndVerify(from: cacheSrc, to: cacheStage, skipTopLevel: [], cancel: token) { _, file, _, _ in
                            DispatchQueue.main.async { self.moveProgress.currentFile = file }
                        }
                        if fm.fileExists(atPath: localCacheDst.path) { try? fm.removeItem(at: localCacheDst) }
                        try fm.moveItem(at: cacheStage, to: localCacheDst)
                    } catch {
                        try? fm.removeItem(at: cacheStage)
                    }
                }

                DispatchQueue.main.async {
                    self.moveProgress.phase = "Switching library entry…"
                    self.moveProgress.canCancel = false
                }

                try fm.moveItem(at: stagingDst, to: finalDst)

                // Remove external registry entry & local ExternalCache, then delete external original
                var records = self.loadExternalRecords()
                records.removeAll(where: { $0.titleID == tid })
                self.saveExternalRecords(records)
                let extCacheDir = Self.externalCacheRootURL.appendingPathComponent(tid, isDirectory: true)
                try? fm.removeItem(at: extCacheDir)

                var removedExt = true
                do {
                    try fm.removeItem(at: extDir)
                } catch {
                    removedExt = false
                }
                DispatchQueue.main.async {
                    if let open = self.activeExternalScopes.removeValue(forKey: tid) {
                        open.stopAccessingSecurityScopedResource()
                    }
                }

                let note = removedExt
                    ? "Moved \(gameName) to iPad storage. Saves and pipeline cache were preserved."
                    : "Moved \(gameName) to iPad storage (saves & cache preserved). The old external folder could not be deleted automatically."
                finish(true, note)
            } catch {
                try? fm.removeItem(at: stagingDst)
                let msg = token.isCancelled
                    ? "Move cancelled. Partial copy cleaned up; \(gameName) remains on your external drive."
                    : "Move failed (external game kept safe): \(error.localizedDescription)"
                finish(false, msg)
            }
        }
    }
}

// MARK: - Per-Game Settings Store (stored cleanly in UserDefaults, zero env var jargon in UI)

struct SwitchGamePrefs: Equatable {
    // Core & Display
    var fpsTarget: String = "60"           // "30", "40", "60"
    var frameGen: Bool = false             // DM_FRAMEGEN (synthesizes 60 from 30)
    var opMode: String = "0"               // "0" Handheld, "1" Docked
    var dockedRes: String = "auto"         // "auto", "720", "1080", "1440", "2160"
    var renderScale: Double = 0.75         // 0.50 .. 1.00
    var dynamicResolution: Bool = true     // DM_DYNAMIC_RESOLUTION
    var presentUpscale: String = "off"     // DM_PRESENT_UPSCALE: "off", "metalfx"
    var gameUpscaler: String = "game"      // DM_UPSCALER: "game", "metalfx"
    var hdrMode: String = "0"              // DM_HDR: "0" Off, "1" BT.2446, "2" Game's HDR
    var gameLanguage: String = "en-US"     // DM_LANG
    var muteAudio: Bool = false            // DM_AUDIO_MUTE
    var customViewport: Bool = false       // DM_VIEWPORT_CUSTOM
    var viewportScale: Double = 1.00       // DM_VIEWPORT_SCALE: 0.60 .. 1.00
    var viewportX: Double = 0.0            // DM_VIEWPORT_X: -1.00 .. 1.00
    var viewportY: Double = 0.0            // DM_VIEWPORT_Y: -1.00 .. 1.00
    var rotation: String = "auto"          // DM_ROTATION: "auto", "landscape", "portrait"
    var showFPS: Bool = true               // DM_SHOW_FPS

    // Controls
    var touchHaptics: Bool = true          // DM_TOUCH_HAPTICS
    var touchControlsMode: String = "auto" // DM_TOUCH_CONTROLS: auto | on | off
    var menuButton: String = "dim"         // DM_MENU_BUTTON: "dim", "fade", "off"
    var rumble: Bool = true                // DM_RUMBLE
    var rumbleGain: Double = 1.0           // DM_RUMBLE_GAIN: 0.0 .. 16.0
    var rumbleMin: Double = 0.0            // DM_RUMBLE_MIN: 0.0 .. 0.9
    var pressToJoin: Bool = false          // DM_PAD_PRESS_TO_JOIN
    var buttonsByLetter: Bool = false      // DM_PAD_LETTERS
    var deadzoneL: String = "default"      // DM_STICK_DEADZONE_L
    var deadzoneR: String = "default"      // DM_STICK_DEADZONE_R
    var switch2Pads: Bool = false          // DM_SW2

    // Performance / Engine Advanced
    var frameBuffering: Bool = false       // DM_PRESENT_SNAP
    var metal4Pipelines: Bool = true       // DM_PSO_MTL4
    var pipelinePrebuild: Bool = true      // DM_PSO_PREBUILD
    var startupShaderLimit: String = "0"   // DM_PSO_WARM_MAX: "0", "3000", "6000", "12000", "20000", "30000"
    var encodeThread: Bool = true          // DM_NVN_ENC_THREAD
    var holdFramesWhenLate: Bool = false   // DM_FPS_HOLD ("on"/"off")
    var thermalCap: Bool = false           // DM_THERMAL_CAP
    var performanceHUD: Bool = false       // DM_METAL_HUD

    // Memory, Local Play & Amiibo
    var ramLimitMB: Int = 0                // 0 = Automatic, else MiB
    var lanPlay: Bool = false              // DM_NETWORK ("lan"/"off")
    var lanPeers: String = ""              // DM_LAN_PEERS
    var selectedAmiibo: String = ""        // filename in Documents/Amiibo/

    static func testedDefaults() -> SwitchGamePrefs { SwitchGamePrefs() }

    static func load(for titleID: String) -> SwitchGamePrefs {
        let d = UserDefaults.standard
        // A game with no saved settings of its own inherits the Global Defaults scope.
        if titleID != "global" {
            let own = "sw.game.\(titleID)."
            if !d.dictionaryRepresentation().keys.contains(where: { $0.hasPrefix(own) }) {
                return load(for: "global")
            }
        }
        let p = "sw.game.\(titleID)."
        var r = SwitchGamePrefs()
        if let v = d.string(forKey: p + "fpsTarget") { r.fpsTarget = v }
        if d.object(forKey: p + "frameGen") != nil { r.frameGen = d.bool(forKey: p + "frameGen") }
        if let v = d.string(forKey: p + "opMode") { r.opMode = v }
        if let v = d.string(forKey: p + "dockedRes") { r.dockedRes = v }
        if d.object(forKey: p + "renderScale") != nil { r.renderScale = d.double(forKey: p + "renderScale") }
        if d.object(forKey: p + "dynamicResolution") != nil { r.dynamicResolution = d.bool(forKey: p + "dynamicResolution") }
        if let v = d.string(forKey: p + "presentUpscale") { r.presentUpscale = v }
        if let v = d.string(forKey: p + "gameUpscaler") { r.gameUpscaler = v }
        if let v = d.string(forKey: p + "hdrMode") { r.hdrMode = v }
        if let v = d.string(forKey: p + "gameLanguage") { r.gameLanguage = v }
        if d.object(forKey: p + "muteAudio") != nil { r.muteAudio = d.bool(forKey: p + "muteAudio") }
        if d.object(forKey: p + "customViewport") != nil { r.customViewport = d.bool(forKey: p + "customViewport") }
        if d.object(forKey: p + "viewportScale") != nil { r.viewportScale = d.double(forKey: p + "viewportScale") }
        if d.object(forKey: p + "viewportX") != nil { r.viewportX = d.double(forKey: p + "viewportX") }
        if d.object(forKey: p + "viewportY") != nil { r.viewportY = d.double(forKey: p + "viewportY") }
        if let v = d.string(forKey: p + "rotation") { r.rotation = v }
        if d.object(forKey: p + "showFPS") != nil { r.showFPS = d.bool(forKey: p + "showFPS") }
        if d.object(forKey: p + "touchHaptics") != nil { r.touchHaptics = d.bool(forKey: p + "touchHaptics") }
        if let v = d.string(forKey: p + "touchControlsMode") { r.touchControlsMode = v }
        if let v = d.string(forKey: p + "menuButton") { r.menuButton = v }
        if d.object(forKey: p + "rumble") != nil { r.rumble = d.bool(forKey: p + "rumble") }
        if d.object(forKey: p + "rumbleGain") != nil { r.rumbleGain = d.double(forKey: p + "rumbleGain") }
        if d.object(forKey: p + "rumbleMin") != nil { r.rumbleMin = d.double(forKey: p + "rumbleMin") }
        if d.object(forKey: p + "pressToJoin") != nil { r.pressToJoin = d.bool(forKey: p + "pressToJoin") }
        if d.object(forKey: p + "buttonsByLetter") != nil { r.buttonsByLetter = d.bool(forKey: p + "buttonsByLetter") }
        if let v = d.string(forKey: p + "deadzoneL") { r.deadzoneL = v }
        if let v = d.string(forKey: p + "deadzoneR") { r.deadzoneR = v }
        if d.object(forKey: p + "switch2Pads") != nil { r.switch2Pads = d.bool(forKey: p + "switch2Pads") }
        if d.object(forKey: p + "frameBuffering") != nil { r.frameBuffering = d.bool(forKey: p + "frameBuffering") }
        if d.object(forKey: p + "metal4Pipelines") != nil { r.metal4Pipelines = d.bool(forKey: p + "metal4Pipelines") }
        if d.object(forKey: p + "pipelinePrebuild") != nil { r.pipelinePrebuild = d.bool(forKey: p + "pipelinePrebuild") }
        if let v = d.string(forKey: p + "startupShaderLimit") { r.startupShaderLimit = v }
        if d.object(forKey: p + "encodeThread") != nil { r.encodeThread = d.bool(forKey: p + "encodeThread") }
        if d.object(forKey: p + "holdFramesWhenLate") != nil { r.holdFramesWhenLate = d.bool(forKey: p + "holdFramesWhenLate") }
        if d.object(forKey: p + "thermalCap") != nil { r.thermalCap = d.bool(forKey: p + "thermalCap") }
        if d.object(forKey: p + "performanceHUD") != nil { r.performanceHUD = d.bool(forKey: p + "performanceHUD") }
        if d.object(forKey: p + "ramLimitMB") != nil { r.ramLimitMB = d.integer(forKey: p + "ramLimitMB") }
        if d.object(forKey: p + "lanPlay") != nil { r.lanPlay = d.bool(forKey: p + "lanPlay") }
        if let v = d.string(forKey: p + "lanPeers") { r.lanPeers = v }
        if let v = d.string(forKey: p + "selectedAmiibo") { r.selectedAmiibo = v }
        return r
    }

    func save(for titleID: String) {
        let d = UserDefaults.standard
        let p = "sw.game.\(titleID)."
        d.set(fpsTarget, forKey: p + "fpsTarget")
        d.set(frameGen, forKey: p + "frameGen")
        d.set(opMode, forKey: p + "opMode")
        d.set(dockedRes, forKey: p + "dockedRes")
        d.set(renderScale, forKey: p + "renderScale")
        d.set(dynamicResolution, forKey: p + "dynamicResolution")
        d.set(presentUpscale, forKey: p + "presentUpscale")
        d.set(gameUpscaler, forKey: p + "gameUpscaler")
        d.set(hdrMode, forKey: p + "hdrMode")
        d.set(gameLanguage, forKey: p + "gameLanguage")
        d.set(muteAudio, forKey: p + "muteAudio")
        d.set(customViewport, forKey: p + "customViewport")
        d.set(viewportScale, forKey: p + "viewportScale")
        d.set(viewportX, forKey: p + "viewportX")
        d.set(viewportY, forKey: p + "viewportY")
        d.set(rotation, forKey: p + "rotation")
        d.set(showFPS, forKey: p + "showFPS")
        d.set(touchHaptics, forKey: p + "touchHaptics")
        d.set(touchControlsMode, forKey: p + "touchControlsMode")
        d.set(menuButton, forKey: p + "menuButton")
        d.set(rumble, forKey: p + "rumble")
        d.set(rumbleGain, forKey: p + "rumbleGain")
        d.set(rumbleMin, forKey: p + "rumbleMin")
        d.set(pressToJoin, forKey: p + "pressToJoin")
        d.set(buttonsByLetter, forKey: p + "buttonsByLetter")
        d.set(deadzoneL, forKey: p + "deadzoneL")
        d.set(deadzoneR, forKey: p + "deadzoneR")
        d.set(switch2Pads, forKey: p + "switch2Pads")
        d.set(frameBuffering, forKey: p + "frameBuffering")
        d.set(metal4Pipelines, forKey: p + "metal4Pipelines")
        d.set(pipelinePrebuild, forKey: p + "pipelinePrebuild")
        d.set(startupShaderLimit, forKey: p + "startupShaderLimit")
        d.set(encodeThread, forKey: p + "encodeThread")
        d.set(holdFramesWhenLate, forKey: p + "holdFramesWhenLate")
        d.set(thermalCap, forKey: p + "thermalCap")
        d.set(performanceHUD, forKey: p + "performanceHUD")
        d.set(performanceHUD ? "1" : "0", forKey: "launcher.DM_METAL_HUD")
        d.set(ramLimitMB, forKey: p + "ramLimitMB")
        d.set(lanPlay, forKey: p + "lanPlay")
        d.set(lanPeers, forKey: p + "lanPeers")
        d.set(selectedAmiibo, forKey: p + "selectedAmiibo")
    }

    func applyToEnvironment(applyNetwork: Bool) {
        setenv("DM_FPS_TARGET", fpsTarget, 1)
        setenv("DM_FRAMEGEN", (fpsTarget == "30" && frameGen) ? "1" : "0", 1)
        setenv("DM_OPMODE", opMode, 1)
        setenv("DM_DISPLAY_RES", dockedRes, 1)
        setenv("DM_RENDER_SCALE", String(format: "%.2f", renderScale), 1)
        setenv("DM_DYNAMIC_RESOLUTION", dynamicResolution ? "1" : "0", 1)
        setenv("DM_PRESENT_UPSCALE", presentUpscale, 1)
        setenv("DM_UPSCALER", gameUpscaler, 1)
        setenv("DM_HDR", hdrMode, 1)
        setenv("DM_LANG", gameLanguage, 1)
        setenv("DM_AUDIO_MUTE", muteAudio ? "1" : "0", 1)
        setenv("DM_VIEWPORT_CUSTOM", customViewport ? "1" : "0", 1)
        setenv("DM_VIEWPORT_SCALE", String(format: "%.2f", viewportScale), 1)
        setenv("DM_VIEWPORT_X", String(format: "%.2f", viewportX), 1)
        setenv("DM_VIEWPORT_Y", String(format: "%.2f", viewportY), 1)
        setenv("DM_ROTATION", rotation, 1)
        setenv("DM_SHOW_FPS", showFPS ? "1" : "0", 1)
        setenv("DM_TOUCH_HAPTICS", touchHaptics ? "1" : "0", 1)
        setenv("DM_TOUCH_CONTROLS", touchControlsMode, 1)
        setenv("DM_MENU_BUTTON", menuButton, 1)
        setenv("DM_RUMBLE", rumble ? "1" : "0", 1)
        setenv("DM_RUMBLE_GAIN", String(format: "%.2f", rumbleGain), 1)
        setenv("DM_RUMBLE_MIN", String(format: "%.2f", rumbleMin), 1)
        setenv("DM_PAD_PRESS_TO_JOIN", pressToJoin ? "1" : "0", 1)
        setenv("DM_PAD_LETTERS", buttonsByLetter ? "1" : "0", 1)
        setenv("DM_STICK_DEADZONE_L", deadzoneL, 1)
        setenv("DM_STICK_DEADZONE_R", deadzoneR, 1)
        setenv("DM_SW2", switch2Pads ? "1" : "0", 1)
        setenv("DM_PRESENT_SNAP", frameBuffering ? "1" : "0", 1)
        setenv("DM_PSO_MTL4", metal4Pipelines ? "1" : "0", 1)
        setenv("DM_PSO_PREBUILD", (metal4Pipelines && pipelinePrebuild) ? "1" : "0", 1)
        setenv("DM_PSO_WARM_MAX", startupShaderLimit, 1)
        setenv("DM_NVN_ENC_THREAD", encodeThread ? "1" : "0", 1)
        setenv("DM_FPS_HOLD", holdFramesWhenLate ? "on" : "off", 1)
        setenv("DM_THERMAL_CAP", thermalCap ? "1" : "0", 1)
        setenv("DM_METAL_HUD", performanceHUD ? "1" : "0", 1)
        setenv("MTL_HUD_ENABLED", performanceHUD ? "1" : "0", 1)
        if ramLimitMB >= 1024 {
            setenv("DM_RAM_LIMIT_MB", String(ramLimitMB), 1)
        } else {
            unsetenv("DM_RAM_LIMIT_MB")
        }
        if applyNetwork {
            setenv("DM_NETWORK", lanPlay ? "lan" : "off", 1)
            setenv("DM_LAN_PEERS", lanPeers.trimmingCharacters(in: .whitespacesAndNewlines), 1)
        }
        if !selectedAmiibo.isEmpty {
            let url = SwitchAmiiboStore.amiiboDirURL.appendingPathComponent(selectedAmiibo)
            if FileManager.default.fileExists(atPath: url.path) {
                setenv("DM_AMIIBO", url.path, 1)
            }
        }
    }
}

// MARK: - Per-Controller Button Remapping & Stick Inversion Profiles
// Each controller type — including split Joy-Con (L) and split Joy-Con (R) separately — has its own saved profile.

struct SwitchControllerProfile: Equatable {
    static let buttonChoices = ["A", "B", "X", "Y", "L", "R", "ZL", "ZR", "+", "-"]

    var invertLX: Bool = false
    var invertLY: Bool = false
    var invertRX: Bool = false
    var invertRY: Bool = false
    var swapSticks: Bool = false
    var mapA: String = "A"
    var mapB: String = "B"
    var mapX: String = "X"
    var mapY: String = "Y"
    var mapL: String = "L"
    var mapR: String = "R"
    var mapZL: String = "ZL"
    var mapZR: String = "ZR"

    static func defaults(for style: SwitchPadStyle) -> SwitchControllerProfile {
        var r = SwitchControllerProfile()
        if style == .xbox {
            // Xbox default matches the mapping Alfie saved: positional A/B and X/Y swapped.
            r.mapA = "B"
            r.mapB = "A"
            r.mapX = "Y"
            r.mapY = "X"
        }
        return r
    }

    static func load(for style: SwitchPadStyle) -> SwitchControllerProfile {
        let d = UserDefaults.standard
        let p = "sw.pad.profile.\(style.rawValue)."
        var r = defaults(for: style)
        r.invertLX = d.bool(forKey: p + "invertLX")
        r.invertLY = d.bool(forKey: p + "invertLY")
        r.invertRX = d.bool(forKey: p + "invertRX")
        r.invertRY = d.bool(forKey: p + "invertRY")
        r.swapSticks = d.bool(forKey: p + "swapSticks")
        if let v = d.string(forKey: p + "mapA") { r.mapA = v }
        if let v = d.string(forKey: p + "mapB") { r.mapB = v }
        if let v = d.string(forKey: p + "mapX") { r.mapX = v }
        if let v = d.string(forKey: p + "mapY") { r.mapY = v }
        if let v = d.string(forKey: p + "mapL") { r.mapL = v }
        if let v = d.string(forKey: p + "mapR") { r.mapR = v }
        if let v = d.string(forKey: p + "mapZL") { r.mapZL = v }
        if let v = d.string(forKey: p + "mapZR") { r.mapZR = v }
        return r
    }

    func save(for style: SwitchPadStyle) {
        let d = UserDefaults.standard
        let p = "sw.pad.profile.\(style.rawValue)."
        d.set(invertLX, forKey: p + "invertLX")
        d.set(invertLY, forKey: p + "invertLY")
        d.set(invertRX, forKey: p + "invertRX")
        d.set(invertRY, forKey: p + "invertRY")
        d.set(swapSticks, forKey: p + "swapSticks")
        d.set(mapA, forKey: p + "mapA")
        d.set(mapB, forKey: p + "mapB")
        d.set(mapX, forKey: p + "mapX")
        d.set(mapY, forKey: p + "mapY")
        d.set(mapL, forKey: p + "mapL")
        d.set(mapR, forKey: p + "mapR")
        d.set(mapZL, forKey: p + "mapZL")
        d.set(mapZR, forKey: p + "mapZR")
        sw_pad_profile_reload()
    }

    static func resetToDefaults(for style: SwitchPadStyle) -> SwitchControllerProfile {
        let def = defaults(for: style)
        def.save(for: style)
        return def
    }
}

// MARK: - Virtual Amiibo Store (.bin NTAG215 dumps in Documents/Amiibo/)

struct SwitchAmiiboFile: Identifiable, Hashable {
    let filename: String
    let url: URL
    let uidHex: String
    var id: String { filename }
    var displayName: String {
        (filename as NSString).deletingPathExtension
            .replacingOccurrences(of: "_", with: " ")
            .replacingOccurrences(of: "-", with: " ")
    }
}

final class SwitchAmiiboStore: ObservableObject {
    @Published var files: [SwitchAmiiboFile] = []
    @Published var activeTagName: String = ""
    @Published var note: String = ""

    static var amiiboDirURL: URL {
        SwitchLibraryStore.docsURL.appendingPathComponent("Amiibo", isDirectory: true)
    }

    func reload() {
        let fm = FileManager.default
        try? fm.createDirectory(at: Self.amiiboDirURL, withIntermediateDirectories: true)
        var list: [SwitchAmiiboFile] = []
        if let entries = try? fm.contentsOfDirectory(at: Self.amiiboDirURL, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) {
            for u in entries.sorted(by: { $0.lastPathComponent.lowercased() < $1.lastPathComponent.lowercased() }) {
                guard u.pathExtension.lowercased() == "bin" else { continue }
                if let uid = Self.validateNTAG215(at: u) {
                    list.append(SwitchAmiiboFile(filename: u.lastPathComponent, url: u, uidHex: uid))
                }
            }
        }
        files = list
        refreshActive()
    }

    func refreshActive() {
        var buf = [CChar](repeating: 0, count: 128)
        if sw_amiibo_active_name(&buf, buf.count) != 0 {
            activeTagName = String(cString: buf)
        } else {
            activeTagName = ""
        }
    }

    /// Validates an NTAG215 dump matching dm/host/hle_sdk16.c (520..4096 bytes, F1 10 FF EE at +0x0C, 0x02 at +0x5B).
    static func validateNTAG215(at url: URL) -> String? {
        guard let data = try? Data(contentsOf: url),
              data.count >= 520, data.count <= 4096,
              data[0x0C] == 0xF1, data[0x0D] == 0x10, data[0x0E] == 0xFF, data[0x0F] == 0xEE,
              data[0x5B] == 0x02 else { return nil }
        let uid = [data[0], data[1], data[2], data[4], data[5], data[6], data[7]]
        return uid.map { String(format: "%02X", $0) }.joined(separator: ":")
    }

    func importBin(from url: URL) {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        guard Self.validateNTAG215(at: url) != nil else {
            note = "\(url.lastPathComponent) is not a valid NTAG215 amiibo .bin dump."
            return
        }
        let fm = FileManager.default
        try? fm.createDirectory(at: Self.amiiboDirURL, withIntermediateDirectories: true)
        let dst = Self.amiiboDirURL.appendingPathComponent(url.lastPathComponent)
        if fm.fileExists(atPath: dst.path) { try? fm.removeItem(at: dst) }
        do {
            try fm.copyItem(at: url, to: dst)
            note = "Imported \(url.lastPathComponent)."
            reload()
        } catch {
            note = "Could not import \(url.lastPathComponent): \(error.localizedDescription)"
        }
    }

    func tap(_ file: SwitchAmiiboFile) -> Bool {
        let rc = sw_amiibo_scan(file.url.path)
        refreshActive()
        if rc == 1 {
            note = "Tapped \(file.displayName) onto the virtual NFC reader."
            return true
        } else if rc == -1 {
            note = "An amiibo is already active on the reader — remove it first."
            return false
        } else {
            note = "Could not read \(file.filename) as an NTAG215 amiibo."
            return false
        }
    }

    func removeActive() {
        sw_amiibo_remove()
        refreshActive()
        note = "Removed amiibo from the virtual NFC reader."
    }
}

// MARK: - Live Controller Inventory (ONLY subscribed while UI is on screen!)

enum SwitchPadStyle: String {
    case joyConL, joyConR, joyConPair, xbox, playstation, pro, generic
}

struct SwitchPadSlot: Identifiable {
    let id: Int
    let playerNumber: Int
    let name: String
    let style: SwitchPadStyle
    let connected: Bool
    let batteryPct: Int?
    let detail: String
}

final class SwitchControllerStore: ObservableObject {
    @Published var slots: [SwitchPadSlot] = []
    @Published var pairState: Int = 0   // 0=none, 1=separate L+R, 2=iPadOS system-combined L/R
    @Published var isSplit: Bool = false
    private var observers: [NSObjectProtocol] = []

    func startObserving() {
        stopObserving()
        refresh()
        let nc = NotificationCenter.default
        observers.append(nc.addObserver(forName: .GCControllerDidConnect, object: nil, queue: .main) { [weak self] _ in self?.refresh() })
        observers.append(nc.addObserver(forName: .GCControllerDidDisconnect, object: nil, queue: .main) { [weak self] _ in self?.refresh() })
    }

    func stopObserving() {
        let nc = NotificationCenter.default
        for o in observers { nc.removeObserver(o) }
        observers.removeAll()
    }

    func toggleSplit() {
        let next = !isSplit
        sw_joycon_split_mode_set(next ? 1 : 0)
        refresh()
    }

    func refresh() {
        pairState = Int(sw_joycon_pair_state())
        isSplit = sw_joycon_split_mode_get() != 0
        var out: [SwitchPadSlot] = []
        let pads = GCController.controllers()

        if pairState == 2 && isSplit, let combined = pads.first(where: { ($0.productCategory).contains("Joy-Con") }) {
            let bat = combined.battery.map { Int($0.batteryLevel * 100) }
            out.append(SwitchPadSlot(id: 0, playerNumber: 1, name: "Joy-Con (L) Sideways", style: .joyConL, connected: true, batteryPct: bat, detail: "Software Split • Left Stick + D-Pad"))
            out.append(SwitchPadSlot(id: 1, playerNumber: 2, name: "Joy-Con (R) Sideways", style: .joyConR, connected: true, batteryPct: bat, detail: "Software Split • Right Stick + ABXY"))
        } else {
            for (idx, c) in pads.prefix(4).enumerated() {
                let style = classify(c)
                let bat = c.battery.map { Int($0.batteryLevel * 100) }
                let detail: String
                switch style {
                case .joyConL, .joyConR: detail = isSplit ? "Sideways • SL/SR Active" : "Paired Dual Joy-Con"
                case .joyConPair: detail = "Dual Joy-Con Pair"
                case .xbox: detail = "Bluetooth • Rumble Ready"
                case .playstation: detail = "Bluetooth • Motion & Rumble"
                case .pro: detail = "Nintendo Pro Controller"
                case .generic: detail = "Extended Gamepad"
                }
                out.append(SwitchPadSlot(id: idx, playerNumber: idx + 1, name: c.vendorName ?? c.productCategory, style: style, connected: true, batteryPct: bat, detail: detail))
            }
        }
        while out.count < 4 {
            let p = out.count + 1
            out.append(SwitchPadSlot(id: out.count, playerNumber: p, name: p == 4 ? "Touch / Virtual Gamepad" : "Empty Slot", style: .generic, connected: false, batteryPct: nil, detail: p == 4 ? "Auto-hides when pad active" : "Hold Sync to pair"))
        }
        slots = out
    }

    private func classify(_ c: GCController) -> SwitchPadStyle {
        let cat = c.productCategory.lowercased()
        let ven = (c.vendorName ?? "").lowercased()
        if cat.contains("joy-con (l/r)") || (cat.contains("joy-con") && c.extendedGamepad != nil) { return .joyConPair }
        if cat.contains("joy-con (l)") { return .joyConL }
        if cat.contains("joy-con (r)") { return .joyConR }
        if cat.contains("xbox") || ven.contains("xbox") || ven.contains("microsoft") { return .xbox }
        if cat.contains("dualsense") || cat.contains("dualshock") || ven.contains("sony") || ven.contains("playstation") { return .playstation }
        if cat.contains("pro controller") || ven.contains("nintendo") { return .pro }
        return .generic
    }
}
