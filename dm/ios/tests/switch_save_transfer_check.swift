import Foundation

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
        print("save transfer checks passed")
    }
}
