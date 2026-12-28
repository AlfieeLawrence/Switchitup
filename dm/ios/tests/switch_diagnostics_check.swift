import Foundation

@main
struct SwitchDiagnosticsCheck {
    static func main() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("switchitup-diagnostics-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let log = directory.appendingPathComponent("diagnostic.log")
        let underlying = NSError(domain: NSPOSIXErrorDomain, code: 13,
                                 userInfo: [NSLocalizedDescriptionKey: "denied /private/example"])
        let error = NSError(domain: NSCocoaErrorDomain, code: 257,
                            userInfo: [NSLocalizedDescriptionKey: "cannot read",
                                       NSUnderlyingErrorKey: underlying])

        let description = SwitchDiagnostics.errorDescription(error)
        precondition(description.contains("NSCocoaErrorDomain 257"))
        precondition(description.contains("NSPOSIXErrorDomain 13"))
        precondition(description.contains("denied /private/example"))

        SwitchDiagnostics.record("External picker: opening", to: log)
        SwitchDiagnostics.record("External link: manifest read failed", error: error, to: log)
        let lines = try String(contentsOf: log, encoding: .utf8).split(separator: "\n")
        precondition(lines.count == 2)
        precondition(lines[1].contains("[NSCocoaErrorDomain 257]"))
        precondition(lines[1].contains("[NSPOSIXErrorDomain 13]"))
        precondition(!lines[1].contains("/private/example"))
        print("Switch diagnostics checks passed")
    }
}
