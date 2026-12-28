import Foundation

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
