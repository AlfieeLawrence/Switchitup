import Foundation

@main
struct UserPreferencesCheck {
    static func main() {
        let suite = "switchitup-test-\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suite) else { exit(1) }
        defer { defaults.removePersistentDomain(forName: suite) }
        func check(_ condition: @autoclosure () -> Bool, _ message: String) {
            if !condition() { fputs("FAIL: \(message)\n", stderr); exit(1) }
        }
        defaults.set(1, forKey: SwitchUserPreferences.activeSlotKey)
        defaults.set("coral", forKey: "sw.user.(slot).avatarColor")
        defaults.set("mint", forKey: "sw.user.(slot).menuColor")
        check(SwitchUserPreferences.value("avatarColor", slot: 0, defaults: defaults) == nil,
              "shared colour does not leak to another user")
        check(SwitchUserPreferences.value("avatarColor", slot: 1, defaults: defaults) == "coral",
              "old shared colour migrates to the active user")
        check(SwitchUserPreferences.value("menuColor", slot: 1, defaults: defaults) == "mint",
              "old shared menu colour migrates")
        SwitchUserPreferences.set("blue", field: "avatarColor", slot: 0, defaults: defaults)
        SwitchUserPreferences.set("purple", field: "menuColor", slot: 0, defaults: defaults)
        check(SwitchUserPreferences.value("avatarColor", slot: 1, defaults: defaults) == "coral",
              "changing one avatar leaves the other unchanged")
        check(SwitchUserPreferences.value("menuColor", slot: 1, defaults: defaults) == "mint",
              "changing one accent leaves the other unchanged")
        SwitchUserPreferences.clear(slot: 0, defaults: defaults)
        check(SwitchUserPreferences.value("avatarColor", slot: 0, defaults: defaults) == nil,
              "removing a profile clears its colours")
        check(SwitchUserPreferences.value("avatarColor", slot: 1, defaults: defaults) == "coral",
              "removing a profile preserves other colours")
        let eligible = SwitchUserSelection.eligibleSlots([0, 1, 3, 7], mask: 0b10001010)
        check(eligible == [1, 3, 7], "selector only shows accounts allowed by the game")
        check(SwitchUserSelection.preferredIndex(eligible, opened: 0b00000010) == 1,
              "selector prefers the first eligible user who is not in use")
        check(SwitchUserSelection.preferredIndex(eligible, opened: 0b10001010) == 0,
              "selector falls back to the first user when all are open")
        check(SwitchUserSelection.eligibleSlots([0, 9, -1], mask: nil) == [0],
              "invalid account slots are not selectable")
        print("user preference checks passed")
    }
}
