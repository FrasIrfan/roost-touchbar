import AppKit
import UserNotifications

/// Tells you when a newer Roost is out: a notification, once per version, and
/// an item in the bird menu. Once a day it asks GitHub for the latest release.
/// That is Roost's only network request; it sends nothing about you, and the
/// bird menu switches it off. It never downloads or installs anything itself.
final class UpdateChecker: NSObject, UNUserNotificationCenterDelegate {
    private static let latest = URL(string: "https://api.github.com/repos/FrasIrfan/roost-touchbar/releases/latest")!
    private static let page = URL(string: "https://github.com/FrasIrfan/roost-touchbar/releases/latest")!
    private static let announcedKey = "announcedUpdate"

    /// The newer version, or nil when this one is the latest.
    var onChange: ((String?) -> Void)?
    private var checkedAt: Date?

    /// This copy's version.
    static var current: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0"
    }

    func start() {
        UNUserNotificationCenter.current().delegate = self
        // Hourly, so a check missed while asleep or offline is soon made up for.
        Timer.scheduledTimer(withTimeInterval: 3600, repeats: true) { [weak self] _ in self?.checkIfDue() }
        checkIfDue()
    }

    func checkIfDue() {
        guard Prefs.get(.checkForUpdates) else {
            checkedAt = nil   // switched on again: look right away
            onChange?(nil)
            return
        }
        if let checkedAt, Date().timeIntervalSince(checkedAt) < 24 * 3600 { return }
        var request = URLRequest(url: Self.latest, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        URLSession.shared.dataTask(with: request) { [weak self] data, response, _ in
            guard (response as? HTTPURLResponse)?.statusCode == 200, let data,
                  let release = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                  let tag = release["tag_name"] as? String else { return }   // tries again in an hour
            DispatchQueue.main.async {
                self?.checkedAt = Date()
                self?.found(tag)
            }
        }.resume()
    }

    /// `tag` is the latest release, like "v0.3.0".
    func found(_ tag: String) {
        guard Prefs.get(.checkForUpdates) else { return }
        let version = tag.hasPrefix("v") ? String(tag.dropFirst()) : tag
        guard Self.isNewer(version, than: Self.current) else { onChange?(nil); return }
        onChange?(version)
        guard UserDefaults.standard.string(forKey: Self.announcedKey) != version else { return }
        ActivityLog.write("update: \(version) is out, this is \(Self.current)")
        announce(version)
    }

    static func isNewer(_ version: String, than current: String) -> Bool {
        version.compare(current, options: .numeric) == .orderedDescending
    }

    func openPage() { NSWorkspace.shared.open(Self.page) }

    // MARK: - Notification

    /// macOS asks to allow notifications here, the first time there is one.
    private func announce(_ version: String) {
        let center = UNUserNotificationCenter.current()
        center.requestAuthorization(options: [.alert]) { granted, error in
            guard granted else {
                ActivityLog.write("update: notification not allowed\(error.map { " (\($0.localizedDescription))" } ?? "")")
                return
            }
            let content = UNMutableNotificationContent()
            content.title = "Roost \(version) is out"
            content.body = "Click to see what's new and download it."
            center.add(UNNotificationRequest(identifier: "update", content: content, trigger: nil)) { error in
                if error == nil { UserDefaults.standard.set(version, forKey: Self.announcedKey) }
            }
        }
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                withCompletionHandler done: @escaping () -> Void) {
        if response.actionIdentifier == UNNotificationDefaultActionIdentifier { openPage() }
        done()
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                withCompletionHandler show: @escaping (UNNotificationPresentationOptions) -> Void) {
        show([.banner, .list])
    }
}
