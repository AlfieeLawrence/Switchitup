import Foundation

@main
struct SwitchStagedGameCodeCheck {
    static func main() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("staged-game-code-\(UUID().uuidString)")
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: root) }
        let staged = root.appendingPathComponent("game.dylib")
        let source = Data("unsigned game code".utf8)
        let signed = Data("FlekDeck signed game code".utf8)
        var stagingCalls = 0
        func stage() throws {
            stagingCalls += 1
            try source.write(to: staged)
        }

        let initiallyStaged = try SwitchStagedGameCode.stageAutomatically(at: staged, stage: stage)
        precondition(initiallyStaged)
        precondition(stagingCalls == 1)
        try signed.write(to: staged)
        let restaged = try SwitchStagedGameCode.stageAutomatically(at: staged, stage: stage)
        precondition(!restaged)
        precondition(stagingCalls == 1)
        let preserved = try Data(contentsOf: staged)
        precondition(preserved == signed)

        let internalCopy = root.appendingPathComponent("internal.dylib")
        let externalCopy = root.appendingPathComponent("external.dylib")
        try source.write(to: internalCopy)
        try source.write(to: externalCopy)
        let fingerprints = [internalCopy: "internal-time", externalCopy: "external-time"]
        func fingerprint(_ url: URL) -> String? { fingerprints[url] }
        precondition(SwitchStagedGameCode.matchesRecordedSource(
            at: externalCopy, recorded: "internal-time", candidates: [internalCopy], fingerprint: fingerprint))
        try Data("different game build".utf8).write(to: externalCopy)
        precondition(!SwitchStagedGameCode.matchesRecordedSource(
            at: externalCopy, recorded: "internal-time", candidates: [internalCopy], fingerprint: fingerprint))
        precondition(!SwitchStagedGameCode.matchesRecordedSource(
            at: externalCopy, recorded: "unknown", candidates: [internalCopy], fingerprint: fingerprint))

        let removedWithCopy = try SwitchStagedGameCode.removeIfUnused(
            at: staged, titleID: "ABCD", remainingTitleIDs: ["abcd"])
        precondition(!removedWithCopy)
        let stillPreserved = try Data(contentsOf: staged)
        precondition(stillPreserved == signed)
        let removedWithoutCopy = try SwitchStagedGameCode.removeIfUnused(
            at: staged, titleID: "ABCD", remainingTitleIDs: ["OTHER"])
        precondition(removedWithoutCopy)
        precondition(!fm.fileExists(atPath: staged.path))

        do {
            _ = try SwitchStagedGameCode.stageAutomatically(at: staged) {
                throw CocoaError(.fileWriteNoPermission)
            }
            preconditionFailure("Staging failure must be reported")
        } catch let error as CocoaError {
            precondition(error.code == .fileWriteNoPermission)
        }
        print("Staged game code checks passed")
    }
}
