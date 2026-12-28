import Foundation

enum SwitchShaderQueue {
    static func start(_ pkg: SwitchGamePackage) {
        let data = pkg.isExternal ? (pkg.externalDataURL ?? pkg.directoryURL) : pkg.directoryURL
        let msl = data.appendingPathComponent("msl", isDirectory: true)
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        var cache = docs.appendingPathComponent("PipelineCache", isDirectory: true).appendingPathComponent(pkg.titleID, isDirectory: true)
        if pkg.isExternal && pkg.cacheOnExternalDrive, let ext = pkg.externalDataURL {
            cache = ext.appendingPathComponent("switchitup_cache", isDirectory: true)
        }
        sw_shader_queue_start(pkg.titleID, msl.path, cache.path)
    }

    static func statusText() -> String {
        var tid = [CChar](repeating: 0, count: 32)
        var done: Int = 0
        var total: Int = 0
        var state: Int32 = 0
        _ = sw_shader_queue_progress(&tid, tid.count, &done, &total, &state)
        let id = String(cString: tid)
        switch state {
        case 1: return "Preparing shader libraries for \(id): \(done) of \(total)"
        case 2: return "Shader preparation for \(id) paused while memory is low: \(done) of \(total)"
        case 3: return "Shader libraries prepared for \(id): \(done) of \(total)"
        case 4: return "Could not prepare shader libraries for \(id)"
        default: return "No background shader preparation is running"
        }
    }
}
