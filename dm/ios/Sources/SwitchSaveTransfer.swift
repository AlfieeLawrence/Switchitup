import Foundation

#if canImport(Darwin)
import Darwin
#elseif os(Linux)
import Glibc
@_silgen_name("lgetxattr")
private func linuxGetXattr(_ path: UnsafePointer<CChar>, _ name: UnsafePointer<CChar>,
                           _ value: UnsafeMutableRawPointer?, _ size: Int) -> Int
@_silgen_name("lsetxattr")
private func linuxSetXattr(_ path: UnsafePointer<CChar>, _ name: UnsafePointer<CChar>,
                           _ value: UnsafeRawPointer?, _ size: Int, _ flags: Int32) -> Int32
#endif

enum SwitchSaveInventory {
    struct Entry {
        let titleID: String
        let url: URL
        let shared: Bool
        let pending: Bool
        let sizeBytes: Int64
        let fileCount: Int
        let modifiedDate: Date?
    }

    static func scan(root: URL, documents: URL, includeLegacy: Bool, slot: Int,
                     activeTitleID: String?) throws -> [Entry] {
        guard (0..<8).contains(slot) else {
            throw NSError(domain: "SwitchitupSaves", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "Invalid user slot."])
        }
        let fm = FileManager.default
        let folders = try fm.contentsOfDirectory(at: root, includingPropertiesForKeys: [.isDirectoryKey])
        let userSuffix = slot == 0 ? "" : "_user\(slot + 1)"
        var candidates: [(String, URL, Bool)] = []
        var seen = Set<String>()
        func addCandidate(_ tid: String, _ path: URL, _ shared: Bool) {
            if seen.insert(path.path).inserted { candidates.append((tid, path, shared)) }
        }
        func isMigrated(_ tid: String) throws -> Bool {
            let marker = root.appendingPathComponent(".switchitup-layout").appendingPathComponent(tid.uppercased())
            guard fm.fileExists(atPath: marker.path) else { return false }
            guard try String(contentsOf: marker, encoding: .utf8) == "1\n" else {
                throw NSError(domain: "SwitchitupSaves", code: 1,
                              userInfo: [NSLocalizedDescriptionKey: "The save migration record for \(tid) is invalid."])
            }
            return true
        }
        for folder in folders {
            let name = folder.lastPathComponent
            guard name.count >= 16 else { continue }
            let tid = String(name.prefix(16))
            guard tid.utf8.count == 16,
                  tid.utf8.allSatisfy({ (48...57).contains($0) || (65...70).contains($0) || (97...102).contains($0) }) else { continue }
            if try isMigrated(tid) { continue }
            var suffix = String(name.dropFirst(16))
            var committed = folder
            if suffix.hasSuffix(".work"), activeTitleID?.caseInsensitiveCompare(tid) == .orderedSame {
                suffix.removeLast(5)
                committed = URL(fileURLWithPath: String(folder.path.dropLast(5)), isDirectory: true)
            }
            if suffix == userSuffix {
                addCandidate(tid, committed, false)
            } else if suffix == "_device" {
                addCandidate(tid, committed, true)
            }
        }
        let legacyID = "0400486024DEC000"
        let legacy = documents.appendingPathComponent("save", isDirectory: true)
        if includeLegacy, fm.fileExists(atPath: legacy.path), try !isMigrated(legacyID) {
            addCandidate(legacyID, URL(fileURLWithPath: legacy.path + userSuffix), false)
            addCandidate(legacyID, URL(fileURLWithPath: legacy.path + "_device"), true)
        }

        func scanUserFolder(_ number: Int, accounts: Bool, shared: Bool) throws {
            let directory = root.appendingPathComponent("User \(number)", isDirectory: true)
            guard fm.fileExists(atPath: directory.path) else { return }
            for folder in try fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.isDirectoryKey]) {
                let name = folder.lastPathComponent
                guard name.count >= 16 else { continue }
                let tid = String(name.prefix(16))
                guard tid.utf8.count == 16,
                      tid.utf8.allSatisfy({ (48...57).contains($0) || (65...70).contains($0) || (97...102).contains($0) }),
                      try isMigrated(tid) else { continue }
                var suffix = String(name.dropFirst(16))
                var committed = folder
                if suffix.hasSuffix(".work"), activeTitleID?.caseInsensitiveCompare(tid) == .orderedSame {
                    suffix.removeLast(5)
                    committed = URL(fileURLWithPath: String(folder.path.dropLast(5)), isDirectory: true)
                }
                if accounts && suffix.isEmpty { addCandidate(tid, committed, false) }
                if shared && suffix == "_device" { addCandidate(tid, committed, true) }
            }
        }
        try scanUserFolder(slot + 1, accounts: true, shared: slot == 0)
        if slot != 0 { try scanUserFolder(1, accounts: false, shared: true) }

        var result: [Entry] = []
        for (tid, committed, shared) in candidates {
            let work = URL(fileURLWithPath: committed.path + ".work", isDirectory: true)
            var foldersToInspect = [(committed, false)]
            if activeTitleID?.caseInsensitiveCompare(tid) == .orderedSame {
                foldersToInspect.append((work, true))
            }
            for (folder, pending) in foldersToInspect {
                var isDirectory: ObjCBool = false
                guard fm.fileExists(atPath: folder.path, isDirectory: &isDirectory), isDirectory.boolValue else { continue }
                var enumerationError: Error?
                guard let enumerator = fm.enumerator(at: folder,
                    includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey],
                    errorHandler: { _, error in enumerationError = error; return false }) else {
                    throw NSError(domain: "SwitchitupSaves", code: 1,
                                  userInfo: [NSLocalizedDescriptionKey: "Cannot read save folder \(folder.lastPathComponent)."])
                }
                var size: Int64 = 0
                var count = 0
                var modified = try folder.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
                for case let file as URL in enumerator {
                    let values = try file.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey])
                    guard values.isRegularFile == true else { continue }
                    count += 1
                    size += Int64(values.fileSize ?? 0)
                    if let date = values.contentModificationDate, modified == nil || date > modified! { modified = date }
                }
                if let enumerationError { throw enumerationError }
                if count > 0 {
                    result.append(Entry(titleID: tid, url: folder, shared: shared, pending: pending,
                                        sizeBytes: size, fileCount: count, modifiedDate: modified))
                }
            }
        }
        return result
    }
}

enum SwitchSaveTransfer {
    private struct Entry: Equatable {
        let relativePath: String
        let isDirectory: Bool
    }

    private static func failure(_ message: String) -> NSError {
        NSError(domain: "SwitchitupSaves", code: 1,
                userInfo: [NSLocalizedDescriptionKey: message])
    }

    private static func entries(in root: URL) throws -> [Entry] {
        let fm = FileManager.default
        let rootValues = try root.resourceValues(forKeys: [.isDirectoryKey])
        guard rootValues.isDirectory == true else { throw failure("Cannot read the original saves folder.") }
        var enumerationError: Error?
        guard let enumerator = fm.enumerator(
            at: root,
            includingPropertiesForKeys: [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey],
            errorHandler: { _, error in enumerationError = error; return false }
        ) else {
            throw failure("Cannot read the original saves folder.")
        }
        let prefix = root.standardizedFileURL.path + "/"
        var result: [Entry] = []
        for case let item as URL in enumerator {
            let path = item.standardizedFileURL.path
            guard path.hasPrefix(prefix) else { throw failure("Invalid save path.") }
            let values = try item.resourceValues(forKeys: [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey])
            guard values.isSymbolicLink != true, values.isDirectory == true || values.isRegularFile == true else {
                throw failure("The saves folder contains a link or unsupported file: \(item.lastPathComponent).")
            }
            result.append(Entry(relativePath: String(path.dropFirst(prefix.count)), isDirectory: values.isDirectory == true))
        }
        if let enumerationError { throw enumerationError }
        return result.sorted { $0.relativePath < $1.relativePath }
    }

    private static func equalContents(_ first: URL, _ second: URL) throws -> Bool {
        let a = try FileHandle(forReadingFrom: first)
        defer { try? a.close() }
        let b = try FileHandle(forReadingFrom: second)
        defer { try? b.close() }
        while true {
            let left = try a.read(upToCount: 65536) ?? Data()
            let right = try b.read(upToCount: 65536) ?? Data()
            if left != right { return false }
            if left.isEmpty { return true }
        }
    }

    private static func guestName(_ item: URL) throws -> Data? {
        guard item.lastPathComponent.hasPrefix(".dm-case-") else { return nil }
        #if canImport(Darwin) || os(Linux)
        #if os(Linux)
        let name = "user.org.d2rmobile.guest-name"
        let missing = ENODATA
        #else
        let name = "org.d2rmobile.guest-name"
        let missing = ENOATTR
        #endif
        func read(_ buffer: UnsafeMutableRawPointer?, _ size: Int) -> Int {
            item.path.withCString { path in
                name.withCString { attribute in
                    #if os(Linux)
                    return linuxGetXattr(path, attribute, buffer, size)
                    #else
                    return getxattr(path, attribute, buffer, size, 0, XATTR_NOFOLLOW)
                    #endif
                }
            }
        }
        let length = read(nil, 0)
        if length < 0 {
            if errno == missing { return nil }
            throw failure("Cannot read save filename metadata for \(item.lastPathComponent).")
        }
        var data = Data(count: length)
        let count = data.withUnsafeMutableBytes { read($0.baseAddress, length) }
        guard count == length else { throw failure("Cannot read save filename metadata for \(item.lastPathComponent).") }
        return data
        #else
        throw failure("Cannot verify save filename metadata on this platform.")
        #endif
    }

    private static func setGuestName(_ value: Data?, on item: URL) throws {
        guard let value else { return }
        #if canImport(Darwin) || os(Linux)
        #if os(Linux)
        let name = "user.org.d2rmobile.guest-name"
        #else
        let name = "org.d2rmobile.guest-name"
        #endif
        let result = item.path.withCString { path in
            name.withCString { attribute in
                value.withUnsafeBytes { bytes in
                    #if os(Linux)
                    return linuxSetXattr(path, attribute, bytes.baseAddress, bytes.count, 0)
                    #else
                    return setxattr(path, attribute, bytes.baseAddress, bytes.count, 0, XATTR_NOFOLLOW)
                    #endif
                }
            }
        }
        guard result == 0 else { throw failure("Cannot preserve save filename metadata for \(item.lastPathComponent).") }
        #else
        throw failure("Cannot preserve save filename metadata on this platform.")
        #endif
    }

    static func prepareUserLayout(root: URL, documents: URL, titleID: String, includeLegacy: Bool) throws {
        let fm = FileManager.default
        let id = titleID.uppercased()
        guard id.utf8.count == 16,
              id.utf8.allSatisfy({ (48...57).contains($0) || (65...70).contains($0) }) else {
            throw failure("Cannot prepare saves for an invalid game ID.")
        }
        for slot in 1...8 {
            let folder = root.appendingPathComponent("User \(slot)", isDirectory: true)
            try fm.createDirectory(at: folder, withIntermediateDirectories: true)
            let values = try folder.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            guard values.isDirectory == true, values.isSymbolicLink != true else {
                throw failure("The folder for User \(slot) is not a regular directory.")
            }
        }
        let markerDir = root.appendingPathComponent(".switchitup-layout", isDirectory: true)
        if fm.fileExists(atPath: markerDir.path) {
            let values = try markerDir.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            guard values.isDirectory == true, values.isSymbolicLink != true else {
                throw failure("The save migration records are not in a regular directory.")
            }
        }
        let marker = markerDir.appendingPathComponent(id)
        if fm.fileExists(atPath: marker.path) {
            guard try String(contentsOf: marker, encoding: .utf8) == "1\n" else {
                throw failure("The save migration record for \(id) is invalid.")
            }
            return
        }

        var sourceRoot = root
        var prefix = id
        if includeLegacy, id == "0400486024DEC000",
           !fm.fileExists(atPath: root.appendingPathComponent(id).path),
           fm.fileExists(atPath: documents.appendingPathComponent("save").path) {
            sourceRoot = documents
            prefix = "save"
        }

        var items: [(source: URL, destination: URL)] = []
        for source in try fm.contentsOfDirectory(at: sourceRoot, includingPropertiesForKeys: nil) {
            let name = source.lastPathComponent
            guard name.hasPrefix(prefix) else { continue }
            var suffix = String(name.dropFirst(prefix.count))
            var slot = 1
            if suffix.hasPrefix("_user"), suffix.count >= 6 {
                let digit = suffix[suffix.index(suffix.startIndex, offsetBy: 5)]
                guard let number = digit.wholeNumberValue, (2...8).contains(number) else { continue }
                let remainder = String(suffix.dropFirst(6))
                guard remainder.isEmpty || remainder.hasPrefix(".") || remainder.hasPrefix("-") else { continue }
                slot = number
                suffix = remainder
            } else {
                guard suffix.isEmpty || suffix.hasPrefix(".") || suffix.hasPrefix("-") ||
                        suffix == "_device" || suffix.hasPrefix("_device.") || suffix.hasPrefix("_device-") else { continue }
            }
            if suffix == ".pull" { throw failure("An unfinished cloud save recovery must be resolved before reorganising \(id).") }
            let folder = root.appendingPathComponent("User \(slot)", isDirectory: true)
            items.append((source, folder.appendingPathComponent(id + suffix)))
        }

        func sameItem(_ original: URL, _ copy: URL) throws -> Bool {
            let values = try original.resourceValues(forKeys: [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey])
            guard values.isSymbolicLink != true else { throw failure("A save contains an unsupported symbolic link.") }
            let copyValues = try copy.resourceValues(forKeys: [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey])
            guard copyValues.isSymbolicLink != true, values.isDirectory == copyValues.isDirectory,
                  values.isRegularFile == copyValues.isRegularFile else { return false }
            guard try guestName(original) == guestName(copy) else { return false }
            if values.isRegularFile == true { return try equalContents(original, copy) }
            guard values.isDirectory == true else { throw failure("A save contains an unsupported file.") }
            let contents = try entries(in: original)
            guard try entries(in: copy) == contents else { return false }
            for entry in contents {
                let source = original.appendingPathComponent(entry.relativePath)
                let destination = copy.appendingPathComponent(entry.relativePath)
                guard try guestName(source) == guestName(destination) else { return false }
                if !entry.isDirectory, try !equalContents(source, destination) { return false }
            }
            return true
        }

        for item in items where fm.fileExists(atPath: item.destination.path) {
            guard try sameItem(item.source, item.destination) else {
                throw failure("Two different saves exist for \(item.destination.lastPathComponent); neither was changed.")
            }
        }
        let staging = root.appendingPathComponent(".switchitup-layout-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: staging, withIntermediateDirectories: false)
        defer {
            do { try fm.removeItem(at: staging) }
            catch { fputs("[RED] saves: cannot remove migration staging: \(error.localizedDescription)\n", stderr) }
        }
        var staged: [(source: URL, copy: URL, destination: URL)] = []
        for (index, item) in items.enumerated() where !fm.fileExists(atPath: item.destination.path) {
            let copy = staging.appendingPathComponent(String(index))
            try fm.copyItem(at: item.source, to: copy)
            guard try sameItem(item.source, copy) else { throw failure("Save verification failed for \(item.source.lastPathComponent).") }
            staged.append((item.source, copy, item.destination))
        }
        for item in items {
            let copy = staged.first(where: { $0.destination == item.destination })?.copy ?? item.destination
            guard try sameItem(item.source, copy) else { throw failure("The original saves changed during migration.") }
        }
        for item in staged {
            try fm.createDirectory(at: item.destination.deletingLastPathComponent(), withIntermediateDirectories: true)
            try fm.moveItem(at: item.copy, to: item.destination)
        }
        try fm.createDirectory(at: markerDir, withIntermediateDirectories: true)
        try Data("1\n".utf8).write(to: marker, options: .atomic)
    }

    /// Copies into an empty destination and retains the original as a backup.
    static func copy(from source: URL, to destination: URL, legacy: [(URL, String)] = []) throws -> Int {
        let fm = FileManager.default
        let src = source.standardizedFileURL
        let dst = destination.standardizedFileURL
        let realSrc = src.resolvingSymlinksInPath().path
        let realDst = dst.resolvingSymlinksInPath().path
        let srcPath = realSrc.hasSuffix("/") ? realSrc : realSrc + "/"
        let dstPath = realDst.hasSuffix("/") ? realDst : realDst + "/"
        guard realSrc != realDst, !realDst.hasPrefix(srcPath), !realSrc.hasPrefix(dstPath) else {
            throw failure("Choose a folder outside the current saves folder.")
        }
        guard try fm.contentsOfDirectory(atPath: dst.path).isEmpty else {
            throw failure("Choose an empty destination folder; existing files will not be overwritten.")
        }
        let original = try entries(in: src)
        let staging = dst.appendingPathComponent(".switchitup-saves-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: staging, withIntermediateDirectories: false)
        defer {
            do { try fm.removeItem(at: staging) }
            catch { fputs("[RED] saves: cannot remove temporary copy: \(error.localizedDescription)\n", stderr) }
        }

        var files: [(URL, URL)] = []
        var metadata: [(URL, URL)] = []
        var legacyDirectories: [(URL, [Entry])] = []
        func copyEntry(_ from: URL, _ to: URL, directory: Bool) throws {
            let name = try guestName(from)
            if directory {
                try fm.createDirectory(at: to, withIntermediateDirectories: false)
            } else {
                try fm.copyItem(at: from, to: to)
                guard try equalContents(from, to) else { throw failure("Verification failed for \(from.lastPathComponent).") }
                files.append((from, to))
            }
            try setGuestName(name, on: to)
            guard try guestName(to) == name else { throw failure("Save filename metadata verification failed for \(from.lastPathComponent).") }
            metadata.append((from, to))
        }
        for entry in original {
            try copyEntry(src.appendingPathComponent(entry.relativePath),
                          staging.appendingPathComponent(entry.relativePath), directory: entry.isDirectory)
        }
        for (item, name) in legacy {
            let target = staging.appendingPathComponent(name)
            guard !fm.fileExists(atPath: target.path) else {
                throw failure("The legacy save conflicts with an existing save: \(name).")
            }
            let values = try item.resourceValues(forKeys: [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey])
            guard values.isSymbolicLink != true, values.isDirectory == true || values.isRegularFile == true else {
                throw failure("The legacy save contains an unsupported file: \(item.lastPathComponent).")
            }
            if values.isDirectory == true {
                try fm.createDirectory(at: target, withIntermediateDirectories: false)
                let contents = try entries(in: item)
                legacyDirectories.append((item, contents))
                for entry in contents {
                    try copyEntry(item.appendingPathComponent(entry.relativePath),
                                  target.appendingPathComponent(entry.relativePath), directory: entry.isDirectory)
                }
            } else {
                try copyEntry(item, target, directory: false)
            }
        }
        guard try entries(in: src) == original else { throw failure("The original saves changed during copying.") }
        for (directory, before) in legacyDirectories {
            guard try entries(in: directory) == before else { throw failure("The original saves changed during copying.") }
        }
        for (originalFile, copiedFile) in files {
            guard try equalContents(originalFile, copiedFile) else {
                throw failure("The original saves changed during copying.")
            }
        }
        for (originalItem, copiedItem) in metadata {
            guard try guestName(originalItem) == guestName(copiedItem) else {
                throw failure("The original save filename metadata changed during copying.")
            }
        }
        let copied = try entries(in: staging).filter { !$0.isDirectory }.count
        for item in try fm.contentsOfDirectory(at: staging, includingPropertiesForKeys: nil) {
            try fm.moveItem(at: item, to: dst.appendingPathComponent(item.lastPathComponent))
        }
        return copied
    }
}

@_cdecl("sw_migrate_saves_for_title")
public func swMigrateSavesForTitle(_ root: UnsafePointer<CChar>?, _ documents: UnsafePointer<CChar>?,
                                   _ title: UnsafePointer<CChar>?, _ includeLegacy: Int32,
                                   _ errorBuffer: UnsafeMutablePointer<CChar>?, _ errorCapacity: Int) -> Int32 {
    do {
        guard let root, let documents, let title,
              let rootPath = String(validatingUTF8: root),
              let documentsPath = String(validatingUTF8: documents),
              let titleID = String(validatingUTF8: title) else {
            throw NSError(domain: "SwitchitupSaves", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "Invalid save folder or game ID."])
        }
        try SwitchSaveTransfer.prepareUserLayout(root: URL(fileURLWithPath: rootPath, isDirectory: true),
                                                 documents: URL(fileURLWithPath: documentsPath, isDirectory: true),
                                                 titleID: titleID, includeLegacy: includeLegacy != 0)
        return 1
    } catch {
        if let errorBuffer, errorCapacity > 0 {
            let bytes = Array(error.localizedDescription.utf8CString)
            let count = min(bytes.count - 1, errorCapacity - 1)
            for index in 0..<count { errorBuffer[index] = bytes[index] }
            errorBuffer[count] = 0
        }
        return 0
    }
}
