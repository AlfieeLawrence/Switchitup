import Foundation

enum SwitchUserPreferences {
    static let activeSlotKey = "sw.user.activeSlot"

    private static func key(_ slot: Int, _ field: String) -> String {
        "sw.user.\(slot).\(field)"
    }

    static func migrateSharedColours(defaults: UserDefaults = .standard) {
        let slot = min(7, max(0, defaults.object(forKey: activeSlotKey) as? Int ?? 0))
        for field in ["avatarColor", "menuColor"] {
            let old = "sw.user.(slot).\(field)"
            let current = key(slot, field)
            if let value = defaults.string(forKey: old) {
                if defaults.string(forKey: current) == nil { defaults.set(value, forKey: current) }
                defaults.removeObject(forKey: old)
            }
        }
    }

    static func value(_ field: String, slot: Int, defaults: UserDefaults = .standard) -> String? {
        migrateSharedColours(defaults: defaults)
        return defaults.string(forKey: key(slot, field))
    }

    static func set(_ value: String, field: String, slot: Int, defaults: UserDefaults = .standard) {
        migrateSharedColours(defaults: defaults)
        defaults.set(value, forKey: key(slot, field))
    }

    static func clear(slot: Int, defaults: UserDefaults = .standard) {
        migrateSharedColours(defaults: defaults)
        defaults.removeObject(forKey: key(slot, "avatarColor"))
        defaults.removeObject(forKey: key(slot, "menuColor"))
    }
}

enum SwitchUserSelection {
    static func eligibleSlots(_ registered: [Int], mask: UInt32?) -> [Int] {
        registered.filter { slot in
            guard (0..<8).contains(slot) else { return false }
            guard let mask else { return true }
            return (mask & (UInt32(1) << slot)) != 0
        }
    }

    static func preferredIndex(_ slots: [Int], opened: UInt32) -> Int {
        slots.firstIndex(where: { opened & (UInt32(1) << $0) == 0 }) ?? 0
    }
}
