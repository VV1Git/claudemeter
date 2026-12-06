import AppKit
import Combine
import SwiftUI
import UsageCore

@main
struct ClaudeMeterApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate

    var body: some Scene {
        MenuBarExtra {
            PanelView()
                .environment(delegate.model)
        } label: {
            MenuBarLabel(model: delegate.model)
        }
        // Charts and DisclosureGroups cannot live in a plain NSMenu, so the panel needs
        // the window style.
        .menuBarExtraStyle(.window)

        // No `Settings` scene: in an accessory app its window opens without reliably coming
        // forward, so the gear appeared to do nothing much of the time. `SettingsWindowController`
        // owns an `NSWindow` instead.
    }
}

/// Owns the `AppModel` so polling begins at launch instead of on the first panel open.
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    let model = AppModel()

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Info.plist already sets LSUIElement; this also keeps an unbundled `swift run`
        // out of the Dock and the app switcher.
        NSApp.setActivationPolicy(.accessory)
        // Seeds the registration domain before anything reads it, so the model's direct
        // `UserDefaults` reads and the views' `@AppStorage` defaults cannot disagree.
        Prefs.registerDefaults()
        SettingsWindowController.shared.attach(model: model)
        model.start()
    }

}

/// The always-visible menu bar item: rasterised ring plus the text for the chosen format, for
/// the limit chosen under Settings > Menu bar > Shows (`Prefs.menuBarSource`).
private struct MenuBarLabel: View {
    let model: AppModel

    @AppStorage(Prefs.menuBarFormat) private var formatRaw = Prefs.Default.menuBarFormat.rawValue
    @AppStorage(Prefs.menuBarSource) private var sourceRaw = Prefs.Default.menuBarSource.rawValue
    @Environment(\.colorScheme) private var colorScheme
    @State private var now = Date()

    /// The countdown variant has to advance between polls, and a failed poll can back off for
    /// up to 300s. Each tick also re-asks `MenuBarIcon` for its image, which is what eventually
    /// picks up a system accent change — nothing pushes one.
    @MainActor private static let ticker = Timer
        .publish(every: 30, tolerance: 5, on: .main, in: .common)
        .autoconnect()

    var body: some View {
        // Reading colorScheme is what invalidates this label when the menu bar appearance
        // flips, so the ring is re-rasterised for the new appearance. It is read rather than
        // applied as an `.id`, which would re-create the label and its ticker subscription
        // instead of just redrawing it.
        _ = colorScheme

        // Automatic is the 5-hour window on plans that have one and the weekly window on Claude
        // Ultra, which stopped reporting a 5-hour window on 30 October 2026. Settings can pin it
        // to the weekly window or to a per-model limit such as Fable's.
        let reading = model.menuBarReading(for: MenuBarSource(rawValue: sourceRaw))
        let text = MenuBarLabelText.text(
            format: format,
            percent: reading.percent,
            projectedAtReset: reading.projectedAtReset,
            resetsAt: reading.resetsAt,
            now: now
        )

        return HStack(spacing: 3) {
            // The badge rides inside this image rather than beside it as its own `Image`. A
            // `MenuBarExtra` label renders the first `Image` and the first `Text` and drops what
            // follows — a sibling badge was simply never drawn, which is the sort of thing only a
            // screenshot tells you.
            Image(nsImage: MenuBarIcon.image(
                percent: reading.percent,
                severity: reading.severity,
                showsCapDot: reading.willCapEarly,
                badge: status?.symbol,
                label: reading.label
            ))
            .renderingMode(.original)
            // Names the limit being shown. A fixed "Claude usage" here overrode the description
            // baked into the image, so VoiceOver never said which limit the ring was tracking.
            .accessibilityLabel(Text(status?.description ?? spokenReading(reading)))

            if !text.isEmpty {
                Text(text).monospacedDigit()
            }
        }
        .help(status?.description ?? "")
        .onReceive(Self.ticker) { now = $0 }
    }

    private func spokenReading(_ reading: AppModel.MenuBarReading) -> String {
        guard let percent = reading.percent, percent.isFinite else { return "Claude usage" }
        let pace = reading.willCapEarly ? ", on pace to run out before it resets" : ""
        return "Claude \(reading.label) usage \(Int(min(max(percent, 0), 100).rounded())) "
            + "percent\(pace)"
    }

    /// The badge, when the figures beside it are not live. Nil is the ordinary case.
    private var status: MenuBarStatus? { MenuBarStatus.forHealth(model.health) }

    private var format: MenuBarFormat {
        MenuBarFormat(rawValue: formatRaw) ?? Prefs.Default.menuBarFormat
    }
}
