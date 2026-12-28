import Foundation

enum SwitchDiagnostics {
    static var logURL: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("switchitup-diagnostic.log")
    }

    static func errorDescription(_ error: Error) -> String {
        var current: NSError? = error as NSError
        var descriptions: [String] = []
        for _ in 0..<4 {
            guard let item = current else { break }
            var detail = "\(item.domain) \(item.code): \(item.localizedDescription)"
            if let reason = item.localizedFailureReason, !reason.isEmpty {
                detail += " (\(reason))"
            }
            descriptions.append(detail)
            current = item.userInfo[NSUnderlyingErrorKey] as? NSError
        }
        return descriptions.joined(separator: " → ")
    }

    static func record(_ event: String, error: Error? = nil, to url: URL = logURL) {
        var line = "\(ISO8601DateFormatter().string(from: Date())) \(event)"
        var current = error as NSError?
        for _ in 0..<4 {
            guard let item = current else { break }
            line += " [\(item.domain) \(item.code)]"
            current = item.userInfo[NSUnderlyingErrorKey] as? NSError
        }
        line += "\n"
        do {
            if !FileManager.default.fileExists(atPath: url.path) {
                guard FileManager.default.createFile(atPath: url.path, contents: nil) else {
                    throw CocoaError(.fileWriteUnknown)
                }
            }
            let file = try FileHandle(forWritingTo: url)
            defer { file.closeFile() }
            try file.seekToEnd()
            try file.write(contentsOf: Data(line.utf8))
        } catch {
            let item = error as NSError
            fputs("[RED] Could not write Switchitup diagnostic log (\(item.domain) \(item.code)).\n", stderr)
        }
    }
}
