import Foundation

enum SwitchStagedGameCode {
    static func matchesRecordedSource(
        at source: URL, recorded: String, candidates: [URL], fingerprint: (URL) -> String?
    ) -> Bool {
        candidates.contains { candidate in
            fingerprint(candidate) == recorded &&
                FileManager.default.contentsEqual(atPath: source.path, andPath: candidate.path)
        }
    }

    static func stageAutomatically(at destination: URL, stage: () throws -> Void) throws -> Bool {
        guard !FileManager.default.fileExists(atPath: destination.path) else { return false }
        try stage()
        return true
    }

    static func removeIfUnused(at destination: URL, titleID: String, remainingTitleIDs: [String]) throws -> Bool {
        guard !remainingTitleIDs.contains(where: {
            $0.caseInsensitiveCompare(titleID) == .orderedSame
        }) else { return false }
        if FileManager.default.fileExists(atPath: destination.path) {
            try FileManager.default.removeItem(at: destination)
        }
        return true
    }
}
