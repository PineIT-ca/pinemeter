import Foundation

/// The Google AI Pro quota as ordinary meter bars, so the popover chart and
/// the menu bar mini bars draw it like every other provider.
extension AntigravityQuotaSnapshot {
    /// The CLI reports the fraction still available. Every other meter shows
    /// the share used, so convert once, here.
    static func usedPercentage(remainingFraction: Double) -> Double {
        max(0, min((1 - remainingFraction) * 100, 100))
    }

    /// Short owner name under the chart column and the name used in tooltips
    /// and accessibility text, for the only two group labels the parser lets
    /// through. Anything else has no bar, so an unverified label never shows.
    private static func displayNames(forGroup name: String) -> (owner: String, label: String)? {
        switch name.lowercased() {
        case "gemini models": return ("Google Gemini", "Google AI Pro Gemini")
        case "claude and gpt models": return ("Google Claude/GPT", "Google AI Pro Claude/GPT")
        default: return nil
        }
    }

    /// One bar per group and window, in snapshot order (5-hour then weekly).
    /// A window the CLI did not report, or whose reset time has already
    /// passed, has no bar: its usage is unknown, and an unknown must never
    /// read as 0% used. Staleness is not decided here; each bar carries the
    /// sample time and the chart marks it like any other provider's data.
    func quotaBars(
        now: Date,
        colorScheme: MenuBarColorScheme,
        resetAnnouncement: (Date) -> String?
    ) -> [MenuBarQuotaBar] {
        groups.flatMap { group -> [MenuBarQuotaBar] in
            guard let names = Self.displayNames(forGroup: group.name) else { return [] }
            return Window.allCases.compactMap { window -> MenuBarQuotaBar? in
                guard let bucket = group.windows[window], bucket.resetAt > now,
                      bucket.remainingFraction.isFinite else { return nil }
                let used = Self.usedPercentage(remainingFraction: bucket.remainingFraction)
                let isFiveHour = window == .fiveHour
                return MenuBarQuotaBar(
                    label: "\(names.label) \(isFiveHour ? "5h" : "weekly")",
                    percentage: used,
                    status: UsageLimit(utilization: used, resetAt: bucket.resetAt).status,
                    detail: resetAnnouncement(bucket.resetAt),
                    heading: isFiveHour ? "5h" : "Weekly",
                    owner: names.owner,
                    colorScheme: colorScheme,
                    lastUpdated: sampledAt
                )
            }
        }
    }
}
