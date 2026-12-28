import Foundation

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
        for folder in folders {
            let name = folder.lastPathComponent
            guard name.count >= 16 else { continue }
            let tid = String(name.prefix(16))
            guard tid.utf8.count == 16,
                  tid.utf8.allSatisfy({ (48...57).contains($0) || (65...70).contains($0) || (97...102).contains($0) }) else { continue }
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
        if includeLegacy, fm.fileExists(atPath: legacy.path) {
            addCandidate(legacyID, URL(fileURLWithPath: legacy.path + userSuffix), false)
            addCandidate(legacyID, URL(fileURLWithPath: legacy.path + "_device"), true)
        }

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
        var legacyDirectories: [(URL, [Entry])] = []
        func copyEntry(_ from: URL, _ to: URL, directory: Bool) throws {
            if directory {
                try fm.createDirectory(at: to, withIntermediateDirectories: false)
            } else {
                try fm.copyItem(at: from, to: to)
                guard try equalContents(from, to) else { throw failure("Verification failed for \(from.lastPathComponent).") }
                files.append((from, to))
            }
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
        let copied = try entries(in: staging).filter { !$0.isDirectory }.count
        for item in try fm.contentsOfDirectory(at: staging, includingPropertiesForKeys: nil) {
            try fm.moveItem(at: item, to: dst.appendingPathComponent(item.lastPathComponent))
        }
        return copied
    }
}
