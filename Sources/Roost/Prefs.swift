import Foundation

/// What the bar shows, and whether to look for updates, switched from the menu
/// bar menu. Kept in UserDefaults.
enum Prefs {
    enum Key: String, CaseIterable {
        case openOnSessionStart, doneAnimation
        case showSessionName, showActivity, showCost, showModeButton, showCompactButton, showSessionSwitcher
        case checkForUpdates

        /// The ones listed under "Show on the Touch Bar".
        static let bar = allCases.filter { $0 != .checkForUpdates }

        var title: String {
            switch self {
            case .openOnSessionStart: return "Open the bar when a session starts"
            case .doneAnimation: return "Animation when a chat is done"
            case .showSessionName: return "Session name"
            case .showActivity: return "What it's doing"
            case .showCost: return "Cost and context"
            case .showModeButton: return "Permission mode button"
            case .showCompactButton: return "Compact button (context 70%+)"
            case .showSessionSwitcher: return "Session switcher"
            case .checkForUpdates: return "Check for Updates"
            }
        }

        var defaultValue: Bool {
            switch self {
            case .openOnSessionStart, .doneAnimation, .showSessionName, .showActivity, .showSessionSwitcher, .checkForUpdates: return true
            case .showCost, .showModeButton, .showCompactButton: return false
            }
        }
    }

    /// Roost was called Claude Touchbar up to 0.1, with its own settings:
    /// bring them over once.
    static func carryOverFromClaudeTouchbar() {
        let defaults = UserDefaults.standard
        guard !defaults.bool(forKey: "carriedOverFromClaudeTouchbar") else { return }
        let old = "com.frasirfan.claudetouchbar" as CFString
        for key in Key.allCases where defaults.object(forKey: key.rawValue) == nil {
            if let value = CFPreferencesCopyAppValue(key.rawValue as CFString, old) as? Bool {
                defaults.set(value, forKey: key.rawValue)
            }
        }
        defaults.set(true, forKey: "carriedOverFromClaudeTouchbar")
    }

    static func get(_ key: Key) -> Bool {
        UserDefaults.standard.object(forKey: key.rawValue) as? Bool ?? key.defaultValue
    }

    static func toggle(_ key: Key) {
        UserDefaults.standard.set(!get(key), forKey: key.rawValue)
    }
}
