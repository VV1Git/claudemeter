import Foundation
import UserNotifications
import UsageCore

/// Threshold and pace alerts for the two limit windows, and threshold alerts for each model's own
/// weekly limit (Fable's, say).
///
/// Authorisation is requested only from `requestAuthorization()`, and only the settings toggle
/// calls that, so a default install — notifications off — never raises a system permission prompt.
@MainActor
final class Notifier: NSObject, UNUserNotificationCenterDelegate {
    static let shared = Notifier()

    /// Cooldown used when a window reports no reset time, or reports one that has already passed.
    /// Without a future reset to suppress on there is no window identity either, so the same
    /// window would alert on every poll.
    private static let unknownResetCooldown: TimeInterval = 24 * 3600

    private struct Alert {
        let title: String
        let body: String
    }

    private let defaults = UserDefaults.standard
    private var didInstallDelegate = false

    private override init() { super.init() }

    // MARK: - Preferences

    var isEnabled: Bool { Prefs.Current.notificationsEnabled(defaults) }

    /// Read through `Prefs.Current`, which applies the documented default and clamps to the range
    /// the settings stepper offers. Reading `UserDefaults` directly would accept anything that is
    /// in the plist — an unset key reads back as 0, and 0 alerts at any percentage at all.
    var thresholdPercent: Int { Prefs.Current.notifyThresholdPercent(defaults) }

    // MARK: - Authorisation

    /// The only call site is the settings toggle being switched on.
    @discardableResult
    func requestAuthorization() async -> Bool {
        guard let center = Self.center else { return false }
        installDelegate(on: center)
        do {
            return try await center.requestAuthorization(options: [.alert, .sound])
        } catch {
            return false
        }
    }

    /// Reads the current permission state. Does not prompt, so it is safe to call on every
    /// appearance of the settings pane.
    func authorizationStatus() async -> UNAuthorizationStatus {
        guard let center = Self.center else { return .notDetermined }
        return await center.notificationSettings().authorizationStatus
    }

    // MARK: - Evaluation

    /// Called after a poll updates the projections. Posts at most one notification per window
    /// instance, however many polls that window survives.
    func evaluate(
        fiveHour: Projection?, sevenDay: Projection?, modelLimits: [RateLimit],
        now: Date = Date()
    ) {
        guard isEnabled, let center = Self.center else { return }
        installDelegate(on: center)

        let stored = Prefs.Current.firedNotificationKeys(defaults)
        // A key whose reset has passed can no longer be suppressing anything, so dropping it here
        // is both the prune and the "this is a new window" test. The set therefore holds at most
        // one key per window kind and cannot grow with the age of the install.
        var live = Self.unexpired(stored, now: now)

        for projection in [fiveHour, sevenDay].compactMap({ $0 }) {
            let id = projection.kind.rawValue
            guard !Self.holdsKey(live, id: id),
                let alert = alerts(for: projection, now: now).first
            else { continue }
            let key = Self.key(id: id, stamp: stamp(for: projection, now: now))
            live.insert(key)
            post(alert, key: key, on: center)
        }

        // A model's own limit has no window to fit a pace from, so it gets the threshold alert
        // only. It is a separate cap from the all-models weekly one, and can run out first.
        for limit in modelLimits {
            guard let name = limit.scopeLabel else { continue }
            let id = Self.modelPrefix + name.lowercased()
            guard !Self.holdsKey(live, id: id), let alert = alert(for: limit, name: name, now: now)
            else { continue }
            let key = Self.key(id: id, stamp: stamp(for: limit, now: now))
            live.insert(key)
            post(alert, key: key, on: center)
        }

        // Covers both new alerts and the prune above, and leaves defaults untouched otherwise.
        if live != stored { Prefs.Current.setFiredNotificationKeys(live, in: defaults) }
    }


    /// Forgets which windows have been alerted on. The settings pane calls this when the threshold
    /// changes: a key identifies a window, not a threshold, so lowering 95 → 80 has to be able to
    /// alert on a window that already notified under the old setting.
    func clearFiredKeys() {
        defaults.removeObject(forKey: Prefs.firedNotificationKeys)
    }

    // MARK: - Alert construction

    /// Most urgent first; only the first entry is ever posted, because a window instance gets one
    /// alert. Running out before the reset is the more actionable of the two, so it outranks the
    /// bare threshold crossing.
    private func alerts(for projection: Projection, now: Date) -> [Alert] {
        let label = projection.kind.longLabel
        let percent = Int(projection.currentPercent.rounded())
        var alerts: [Alert] = []

        if projection.willCapEarly, let cap = projection.timeToCap {
            let capIn = MenuBarLabelText.compactDuration(until: cap, now: now)
            let resetClause = projection.resetsAt.map {
                ", before the window resets in "
                    + MenuBarLabelText.compactDuration(until: $0, now: now)
            } ?? ""
            alerts.append(
                Alert(
                    title: "\(label) limit on pace to run out",
                    body: "At \(rateText(projection.percentPerHour)) you reach 100% in "
                        + "\(capIn)\(resetClause)."))
        }

        if percent >= thresholdPercent {
            let resetClause = projection.resetsAt.map {
                "Resets in " + MenuBarLabelText.compactDuration(until: $0, now: now) + "."
            } ?? "No reset time reported."
            alerts.append(Alert(title: "\(label) limit at \(percent)%", body: resetClause))
        }

        return alerts
    }

    private func alert(for limit: RateLimit, name: String, now: Date) -> Alert? {
        guard limit.percent.isFinite else { return nil }
        let percent = Int(min(max(limit.percent, 0), 999).rounded())
        guard percent >= thresholdPercent else { return nil }
        let resetClause = limit.resetsAt.map {
            "Resets in " + MenuBarLabelText.compactDuration(until: $0, now: now) + "."
        } ?? "No reset time reported."
        return Alert(
            title: "\(name) limit at \(percent)%",
            body: "\(name) has its own weekly limit, separate from the all-models one. "
                + resetClause)
    }

    private func rateText(_ percentPerHour: Double) -> String {
        let magnitude = abs(percentPerHour)
        let formatted = magnitude >= 10
            ? String(format: "%.0f", percentPerHour)
            : String(format: "%.1f", percentPerHour)
        return "~\(formatted) pts/hr"
    }

    // MARK: - Fired-key persistence

    /// Keyed by the window's reset time, because that is a limit window's only identity, and
    /// matched by *kind* against the stored stamp rather than by an exact stamp equality: the
    /// 5-hour window is rolling, so `resets_at` creeps forward as usage ages out (see
    /// `WindowKind.nominalDuration`). An exact match would mint a fresh key on every poll whose
    /// reported reset had moved by even a second, and post a banner every 60 seconds — the exact
    /// storm the fired set exists to prevent.
    ///
    /// The stored stamp is the reset the user was told about, so the suppression lapses precisely
    /// when that window is over and a genuinely new window can alert again.
    ///
    /// The identity is the window kind's raw value (`fiveHour`, `sevenDay`), as it always was, or
    /// `model:<name>` for a model's own limit, lower-cased so a casing change in the API's
    /// display name does not alert twice.
    private static func key(id: String, stamp: Date) -> String {
        "\(id)|\(Int(stamp.timeIntervalSince1970.rounded()))"
    }

    private static let modelPrefix = "model:"

    private static func parse(_ key: String) -> (id: String, stamp: Double)? {
        let parts = key.split(separator: "|")
        guard parts.count == 2, let stamp = Double(parts[1]) else { return nil }
        let id = String(parts[0])
        guard WindowKind(rawValue: id) != nil
            || (id.hasPrefix(modelPrefix) && id.count > modelPrefix.count)
        else { return nil }
        return (id, stamp)
    }

    /// Keys whose window has not reset yet. Unparseable keys are dropped rather than kept, so a
    /// hand-edited or older-format value cannot suppress alerts forever.
    private static func unexpired(_ keys: Set<String>, now: Date) -> Set<String> {
        let nowSeconds = now.timeIntervalSince1970
        return keys.filter { key in
            guard let stamp = parse(key)?.stamp else { return false }
            return stamp > nowSeconds
        }
    }

    private static func holdsKey(_ keys: Set<String>, id: String) -> Bool {
        keys.contains { parse($0)?.id == id }
    }

    /// The reset this alert is about. A window with no reset time — or one whose reported reset
    /// has already passed — gets a synthetic cooldown instead of a stamp in the past, which would
    /// expire immediately and re-alert on the next poll. An implausibly distant reset is capped at
    /// twice the window length so a corrupt payload cannot silence alerts indefinitely.
    private func stamp(for projection: Projection, now: Date) -> Date {
        guard let resetsAt = projection.resetsAt, resetsAt > now else {
            return now.addingTimeInterval(
                min(projection.kind.nominalDuration, Self.unknownResetCooldown))
        }
        return min(resetsAt, now.addingTimeInterval(projection.kind.nominalDuration * 2))
    }

    /// The same rule for a model's own limit, which is weekly.
    private func stamp(for limit: RateLimit, now: Date) -> Date {
        let length = WindowKind.sevenDay.nominalDuration
        guard let resetsAt = limit.resetsAt, resetsAt > now else {
            return now.addingTimeInterval(min(length, Self.unknownResetCooldown))
        }
        return min(resetsAt, now.addingTimeInterval(length * 2))
    }

    // MARK: - Delivery

    private func post(_ alert: Alert, key: String, on center: UNUserNotificationCenter) {
        let content = UNMutableNotificationContent()
        content.title = alert.title
        content.body = alert.body
        content.sound = .default
        // The identifier is the fired key, so even a double evaluation collapses to one banner.
        let request = UNNotificationRequest(identifier: key, content: content, trigger: nil)
        Task { try? await center.add(request) }
    }

    /// Opening the panel activates the app, and macOS suppresses banners for the active app unless
    /// a delegate asks for them — the alert would be swallowed exactly while the user is looking at
    /// their usage.
    private func installDelegate(on center: UNUserNotificationCenter) {
        guard !didInstallDelegate else { return }
        didInstallDelegate = true
        center.delegate = self
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter, willPresent notification: UNNotification
    ) async -> UNNotificationPresentationOptions {
        [.banner, .sound]
    }

    // MARK: - Center

    /// `UNUserNotificationCenter.current()` traps in a process with no bundle identifier — the
    /// binary run straight out of `.build` rather than from the packaged `.app` — so every entry
    /// point degrades to a no-op there instead of crashing the app.
    private static var center: UNUserNotificationCenter? {
        guard Bundle.main.bundleIdentifier != nil else { return nil }
        return UNUserNotificationCenter.current()
    }
}
