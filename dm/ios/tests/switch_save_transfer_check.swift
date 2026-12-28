import Foundation
#if canImport(Darwin)
import Darwin
#elseif os(Linux)
import Glibc
@_silgen_name("lsetxattr")
private func linuxSetXattr(_ path: UnsafePointer<CChar>, _ name: UnsafePointer<CChar>,
                           _ value: UnsafeRawPointer?, _ size: Int, _ flags: Int32) -> Int32
@_silgen_name("lgetxattr")
private func linuxGetXattrForTest(_ path: UnsafePointer<CChar>, _ name: UnsafePointer<CChar>,
                                  _ value: UnsafeMutableRawPointer?, _ size: Int) -> Int
#endif

@main
struct SaveTransferCheck {
    static func main() throws {
        let fm = FileManager.default
        let root = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
        func directory(_ name: String) throws -> URL {
            let url = root.appendingPathComponent(name, isDirectory: true)
            try fm.createDirectory(at: url, withIntermediateDirectories: true)
            return url
        }
        func check(_ condition: @autoclosure () -> Bool, _ message: String) {
            if !condition() { fputs("FAIL: \(message)\n", stderr); exit(1) }
        }
        func rejects(_ source: URL, _ destination: URL, _ label: String) throws {
            do {
                _ = try SwitchSaveTransfer.copy(from: source, to: destination)
                throw NSError(domain: "test", code: 1, userInfo: [NSLocalizedDescriptionKey: "accepted \(label)"])
            } catch let error as NSError {
                if error.domain == "test" { throw error }
            }
        }

        let src = try directory("source")
        let dst = try directory("destination")
        let user = src.appendingPathComponent("0400000000000000_user2")
        try fm.createDirectory(at: user, withIntermediateDirectories: false)
        try Data("account".utf8).write(to: user.appendingPathComponent("data"))
        try Data("registry".utf8).write(to: src.appendingPathComponent("switchitup.users"))
        try Data("hidden".utf8).write(to: src.appendingPathComponent(".hidden"))
        let legacy = try directory("legacy")
        try Data("old".utf8).write(to: legacy.appendingPathComponent("slot"))
        let count = try SwitchSaveTransfer.copy(from: src, to: dst, legacy: [(legacy, "0400486024DEC000")])
        check(count == 4, "all files copied")
        check(fm.contentsEqual(atPath: user.appendingPathComponent("data").path,
                               andPath: dst.appendingPathComponent("0400000000000000_user2/data").path), "user data matches")
        check(fm.fileExists(atPath: dst.appendingPathComponent(".hidden").path), "hidden files copied")
        check(fm.fileExists(atPath: dst.appendingPathComponent("0400486024DEC000/slot").path), "legacy save copied")
        check(fm.fileExists(atPath: user.appendingPathComponent("data").path), "source retained")
        check(fm.fileExists(atPath: legacy.appendingPathComponent("slot").path), "legacy source retained")
        try rejects(src, dst, "non-empty destination")
        check(fm.fileExists(atPath: dst.appendingPathComponent("switchitup.users").path), "destination preserved")
        try rejects(src, src, "same folder")
        let nested = src.appendingPathComponent("nested")
        try fm.createDirectory(at: nested, withIntermediateDirectories: false)
        try rejects(src, nested, "nested destination")
        let missing = root.appendingPathComponent("missing")
        let empty = try directory("empty")
        try rejects(missing, empty, "missing source")
        let links = try directory("links")
        try fm.createSymbolicLink(at: links.appendingPathComponent("link"), withDestinationURL: legacy)
        try rejects(links, empty, "symbolic link")
        let emptyContents = try fm.contentsOfDirectory(atPath: empty.path)
        check(emptyContents.isEmpty, "failed copy leaves destination empty")
        let conflictSrc = try directory("conflict-source")
        try Data("existing".utf8).write(to: conflictSrc.appendingPathComponent("0400486024DEC000"))
        do {
            _ = try SwitchSaveTransfer.copy(from: conflictSrc, to: empty, legacy: [(legacy, "0400486024DEC000")])
            throw NSError(domain: "test", code: 1, userInfo: [NSLocalizedDescriptionKey: "accepted legacy collision"])
        } catch let error as NSError {
            if error.domain == "test" { throw error }
        }
        check(fm.fileExists(atPath: conflictSrc.appendingPathComponent("0400486024DEC000").path), "collision leaves source intact")
        let afterConflict = try fm.contentsOfDirectory(atPath: empty.path)
        check(afterConflict.isEmpty, "collision leaves destination empty")

        let docs = try directory("inventory-docs")
        let saves = docs.appendingPathComponent("Saves")
        try fm.createDirectory(at: saves, withIntermediateDirectories: false)
        func saveFile(_ base: URL, _ name: String, _ contents: String) throws {
            let folder = base.appendingPathComponent(name)
            try fm.createDirectory(at: folder, withIntermediateDirectories: false)
            try Data(contents.utf8).write(to: folder.appendingPathComponent("data"))
        }
        try saveFile(docs, "save", "legacy")
        try saveFile(docs, "save_user2", "legacy user two")
        try saveFile(saves, "0400000000000000", "user one")
        try saveFile(saves, "0400000000000000_user2", "user two")
        try saveFile(saves, "0400000000000000_user2.work", "pending user two")
        try saveFile(saves, "0400000000000000_device", "shared")
        try saveFile(saves, "0400000000000000.new", "not a save")
        let one = try SwitchSaveInventory.scan(root: saves, documents: docs, includeLegacy: true, slot: 0, activeTitleID: nil)
        check(one.count == 3 && one.contains(where: { $0.url.lastPathComponent == "save" }), "user one sees legacy, account and shared saves")
        check(!one.contains(where: { $0.url.lastPathComponent.contains("user2") }), "user one excludes user two")
        let two = try SwitchSaveInventory.scan(root: saves, documents: docs, includeLegacy: true, slot: 1, activeTitleID: "0400000000000000")
        check(two.count == 4 && two.contains(where: { $0.url.lastPathComponent == "save_user2" }), "user two sees legacy, account, shared and work saves")
        check(two.contains(where: { $0.pending && $0.url.lastPathComponent == "0400000000000000_user2.work" }), "active transaction shown separately from committed copy")
        let withoutLegacy = try SwitchSaveInventory.scan(root: saves, documents: docs, includeLegacy: false, slot: 1, activeTitleID: nil)
        check(withoutLegacy.count == 2 && !withoutLegacy.contains(where: { $0.pending }), "custom root excludes legacy and stale transactions")
        try saveFile(saves, "0400486024DEC000", "new Zelda")
        let migrated = try SwitchSaveInventory.scan(root: saves, documents: docs, includeLegacy: true, slot: 0, activeTitleID: nil)
        check(migrated.contains(where: { $0.url.lastPathComponent == "save" }) &&
              migrated.contains(where: { $0.url.lastPathComponent == "0400486024DEC000" }),
              "both legacy and current saves remain visible")
        check(fm.fileExists(atPath: docs.appendingPathComponent("save/data").path), "inventory never changes saves")

        let layoutDocs = try directory("layout-docs")
        let layoutRoot = layoutDocs.appendingPathComponent("Saves")
        try fm.createDirectory(at: layoutRoot, withIntermediateDirectories: false)
        let id = "0400000000000000"
        try saveFile(layoutRoot, id, "first user")
        try saveFile(layoutRoot, id + "_user2", "second user")
        try saveFile(layoutRoot, id + "_device", "device")
        try Data("capacity".utf8).write(to: layoutRoot.appendingPathComponent(id + "_user2.size"))
        try SwitchSaveTransfer.prepareUserLayout(root: layoutRoot, documents: layoutDocs, titleID: id, includeLegacy: true)
        let first = layoutRoot.appendingPathComponent("User 1/\(id)")
        let second = layoutRoot.appendingPathComponent("User 2/\(id)")
        check(fm.contentsEqual(atPath: first.appendingPathComponent("data").path,
                               andPath: layoutRoot.appendingPathComponent(id + "/data").path), "user one migrated without removing source")
        check(fm.contentsEqual(atPath: second.appendingPathComponent("data").path,
                               andPath: layoutRoot.appendingPathComponent(id + "_user2/data").path), "user two migrated without removing source")
        check(fm.fileExists(atPath: layoutRoot.appendingPathComponent("User 1/\(id)_device/data").path), "shared save migrated")
        check(fm.fileExists(atPath: layoutRoot.appendingPathComponent("User 2/\(id).size").path), "save metadata migrated")
        let nestedInventory = try SwitchSaveInventory.scan(root: layoutRoot, documents: layoutDocs, includeLegacy: true, slot: 1, activeTitleID: nil)
        check(nestedInventory.count == 2 && nestedInventory.contains(where: { $0.url == second }) &&
              nestedInventory.contains(where: { $0.shared }), "user inventory shows the active account and shared saves, not legacy backups")
        try Data("new progress".utf8).write(to: second.appendingPathComponent("data"))
        try SwitchSaveTransfer.prepareUserLayout(root: layoutRoot, documents: layoutDocs, titleID: id, includeLegacy: true)
        let progress = try String(contentsOf: second.appendingPathComponent("data"), encoding: .utf8)
        check(progress == "new progress", "migration does not overwrite later progress")

        let blockedID = "0400000000000001"
        try saveFile(layoutRoot, blockedID, "original")
        try Data("journal".utf8).write(to: layoutRoot.appendingPathComponent(blockedID + ".pull"))
        do {
            try SwitchSaveTransfer.prepareUserLayout(root: layoutRoot, documents: layoutDocs, titleID: blockedID, includeLegacy: true)
            throw NSError(domain: "test", code: 1, userInfo: [NSLocalizedDescriptionKey: "accepted unfinished cloud recovery"])
        } catch let error as NSError {
            if error.domain == "test" { throw error }
        }
        check(fm.fileExists(atPath: layoutRoot.appendingPathComponent(blockedID + "/data").path),
              "unfinished recovery leaves original intact")
        let conflictID = "0400000000000002"
        try saveFile(layoutRoot, conflictID, "original")
        try saveFile(layoutRoot.appendingPathComponent("User 1"), conflictID, "different")
        do {
            try SwitchSaveTransfer.prepareUserLayout(root: layoutRoot, documents: layoutDocs, titleID: conflictID, includeLegacy: true)
            throw NSError(domain: "test", code: 1, userInfo: [NSLocalizedDescriptionKey: "accepted conflicting saves"])
        } catch let error as NSError {
            if error.domain == "test" { throw error }
        }
        let keptOriginal = try String(contentsOf: layoutRoot.appendingPathComponent("\(conflictID)/data"), encoding: .utf8)
        let keptDestination = try String(contentsOf: layoutRoot.appendingPathComponent("User 1/\(conflictID)/data"), encoding: .utf8)
        check(keptOriginal == "original" && keptDestination == "different", "conflict preserves both versions")

        #if canImport(Darwin) || os(Linux)
        func setGuestName(_ item: URL, _ value: String) throws {
            #if os(Linux)
            let name = "user.org.d2rmobile.guest-name"
            #else
            let name = "org.d2rmobile.guest-name"
            #endif
            let data = Data(value.utf8)
            let result = item.path.withCString { path in
                name.withCString { attribute in
                    data.withUnsafeBytes { bytes in
                        #if os(Linux)
                        return linuxSetXattr(path, attribute, bytes.baseAddress, bytes.count, 0)
                        #else
                        return setxattr(path, attribute, bytes.baseAddress, bytes.count, 0, XATTR_NOFOLLOW)
                        #endif
                    }
                }
            }
            guard result == 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        }
        let moveSource = try directory("metadata-move-source")
        let moveDestination = try directory("metadata-move-destination")
        let moveFolder = moveSource.appendingPathComponent(".dm-case-1")
        let moveFile = moveFolder.appendingPathComponent(".dm-case-2")
        try fm.createDirectory(at: moveFolder, withIntermediateDirectories: false)
        try Data("data".utf8).write(to: moveFile)
        try setGuestName(moveFolder, "Folder")
        try setGuestName(moveFile, "File")
        _ = try SwitchSaveTransfer.copy(from: moveSource, to: moveDestination)
        let movedFolder = moveDestination.appendingPathComponent(".dm-case-1")
        let movedFile = movedFolder.appendingPathComponent(".dm-case-2")
        func readGuestName(_ item: URL) -> String? {
            var bytes = [UInt8](repeating: 0, count: 128)
            let count = item.path.withCString { path in
                bytes.withUnsafeMutableBytes { buffer in
                    #if os(Linux)
                    return "user.org.d2rmobile.guest-name".withCString {
                        linuxGetXattrForTest(path, $0, buffer.baseAddress, buffer.count)
                    }
                    #else
                    return getxattr(path, "org.d2rmobile.guest-name", buffer.baseAddress, buffer.count, 0, XATTR_NOFOLLOW)
                    #endif
                }
            }
            guard count >= 0 else { return nil }
            return String(bytes: bytes.prefix(count), encoding: .utf8)
        }
        check(readGuestName(movedFolder) == "Folder" && readGuestName(movedFile) == "File",
              "moving saves preserves filename metadata on folders and files")
        let attrID = "0400000000000003"
        let sourceAttr = layoutRoot.appendingPathComponent(attrID)
        let destinationAttr = layoutRoot.appendingPathComponent("User 1/\(attrID)")
        for base in [sourceAttr, destinationAttr] {
            let folder = base.appendingPathComponent(".dm-case-1")
            try fm.createDirectory(at: folder, withIntermediateDirectories: true)
            try Data("data".utf8).write(to: folder.appendingPathComponent(".dm-case-2"))
            try setGuestName(folder, "Folder")
            try setGuestName(folder.appendingPathComponent(".dm-case-2"), "File")
        }
        func expectMetadataConflict(_ kind: String) throws {
            do {
                try SwitchSaveTransfer.prepareUserLayout(root: layoutRoot, documents: layoutDocs, titleID: attrID, includeLegacy: false)
                throw NSError(domain: "test", code: 1, userInfo: [NSLocalizedDescriptionKey: "accepted differing \(kind) filename metadata"])
            } catch let error as NSError {
                if error.domain == "test" { throw error }
            }
            check(!fm.fileExists(atPath: layoutRoot.appendingPathComponent(".switchitup-layout/\(attrID)").path),
                  "metadata conflict does not mark migration complete")
            check(fm.fileExists(atPath: sourceAttr.appendingPathComponent(".dm-case-1/.dm-case-2").path),
                  "metadata conflict retains original")
        }
        let destinationFolder = destinationAttr.appendingPathComponent(".dm-case-1")
        let destinationFile = destinationFolder.appendingPathComponent(".dm-case-2")
        try setGuestName(destinationFolder, "folder")
        try expectMetadataConflict("directory")
        try setGuestName(destinationFolder, "Folder")
        try setGuestName(destinationFile, "file")
        try expectMetadataConflict("file")
        try setGuestName(destinationFile, "File")
        try SwitchSaveTransfer.prepareUserLayout(root: layoutRoot, documents: layoutDocs, titleID: attrID, includeLegacy: false)
        check(fm.fileExists(atPath: layoutRoot.appendingPathComponent(".switchitup-layout/\(attrID)").path),
              "matching filename metadata allows migration")
        let copiedID = "0400000000000004"
        let copiedSource = layoutRoot.appendingPathComponent(copiedID)
        let aliasFolder = copiedSource.appendingPathComponent(".dm-case-1")
        try fm.createDirectory(at: aliasFolder, withIntermediateDirectories: true)
        try Data("data".utf8).write(to: aliasFolder.appendingPathComponent(".dm-case-2"))
        try setGuestName(aliasFolder, "Folder")
        try setGuestName(aliasFolder.appendingPathComponent(".dm-case-2"), "File")
        do {
            try SwitchSaveTransfer.prepareUserLayout(root: layoutRoot, documents: layoutDocs, titleID: copiedID, includeLegacy: false)
            check(fm.fileExists(atPath: layoutRoot.appendingPathComponent(".switchitup-layout/\(copiedID)").path),
                  "verified metadata copy is recorded")
        } catch {
            check(error.localizedDescription.contains("Save verification failed"),
                  "only an unpreserved metadata copy may be refused")
            check(!fm.fileExists(atPath: layoutRoot.appendingPathComponent(".switchitup-layout/\(copiedID)").path),
                  "unpreserved filename metadata is not recorded as migrated")
            check(fm.fileExists(atPath: aliasFolder.appendingPathComponent(".dm-case-2").path),
                  "unpreserved filename metadata leaves the original intact")
        }
        #endif

        try saveFile(layoutDocs, "save", "legacy one")
        try saveFile(layoutDocs, "save_user2", "legacy two")
        let zelda = "0400486024DEC000"
        try SwitchSaveTransfer.prepareUserLayout(root: layoutRoot, documents: layoutDocs, titleID: zelda, includeLegacy: true)
        let legacyTwo = try String(contentsOf: layoutRoot.appendingPathComponent("User 2/\(zelda)/data"), encoding: .utf8)
        check(legacyTwo == "legacy two" && fm.fileExists(atPath: layoutDocs.appendingPathComponent("save_user2/data").path),
              "legacy per-user saves are copied and retained")
        let unsafeRoot = try directory("unsafe-layout")
        let otherFolder = try directory("unsafe-target")
        try fm.createSymbolicLink(at: unsafeRoot.appendingPathComponent("User 2"), withDestinationURL: otherFolder)
        do {
            try SwitchSaveTransfer.prepareUserLayout(root: unsafeRoot, documents: layoutDocs, titleID: id, includeLegacy: false)
            throw NSError(domain: "test", code: 1, userInfo: [NSLocalizedDescriptionKey: "accepted linked user folder"])
        } catch let error as NSError {
            if error.domain == "test" { throw error }
        }
        let unsafeContents = try fm.contentsOfDirectory(atPath: otherFolder.path)
        check(unsafeContents.isEmpty, "linked folder is not modified")
        print("save transfer checks passed")
    }
}
