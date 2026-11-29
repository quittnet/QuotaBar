import Foundation

enum UsageProvider: String, CaseIterable, Sendable {
    case codex, claude

    var name: String { self == .codex ? "Codex" : "Claude" }

    static func detected(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        home: URL = FileManager.default.homeDirectoryForCurrentUser, defaults: UserDefaults = .standard
    ) -> [Self] {
        let files = FileManager.default
        func hasHistory(_ base: URL, paths: [String]) -> Bool {
            return paths.contains { path in
                var isDirectory: ObjCBool = false
                return files.fileExists(atPath: base.appendingPathComponent(path).path, isDirectory: &isDirectory)
                    && isDirectory.boolValue
            }
        }
        return allCases.filter { provider in
            switch provider {
            case .codex:
                let base =
                    environment["CODEX_HOME"].flatMap { $0.isEmpty ? nil : URL(fileURLWithPath: $0) }
                    ?? home.appendingPathComponent(".codex")
                return hasHistory(base, paths: ["sessions", "archived_sessions"])
            case .claude:
                return hasHistory(
                    ClaudeProfile.resolve(defaults: defaults, environment: environment, home: home), paths: ["projects"]
                )
            }
        }
    }
}

enum ProviderSelection: String, CaseIterable {
    case codex, claude, both

    var singleProvider: UsageProvider? {
        switch self {
        case .codex: return .codex
        case .claude: return .claude
        case .both: return nil
        }
    }

    var title: String {
        switch self {
        case .codex: return "ChatGPT (Codex) Only"
        case .claude: return "Claude Only"
        case .both: return "Both Providers"
        }
    }

    static func saved(in defaults: UserDefaults) -> Self {
        defaults.string(forKey: "providerSelection").flatMap(Self.init(rawValue:)) ?? .both
    }
}

/// Stored under `menuBarLayout`. Two independent choices: whether both providers appear, and whether logos do.
/// The raw values of the first three cases predate the second choice and stay readable from saved preferences.
enum MenuBarLayout: String, CaseIterable {
    case percentage, logo, both, bothPercentage

    init(showsBoth: Bool, showsLogos: Bool) {
        switch (showsBoth, showsLogos) {
        case (true, true): self = .both
        case (true, false): self = .bothPercentage
        case (false, true): self = .logo
        case (false, false): self = .percentage
        }
    }

    var showsBoth: Bool { self == .both || self == .bothPercentage }
    var showsLogos: Bool { self == .logo || self == .both }

    /// The same logo choice with both providers shown or only the selected one.
    func showing(both: Bool) -> Self { Self(showsBoth: both, showsLogos: showsLogos) }
    func showing(logos: Bool) -> Self { Self(showsBoth: showsBoth, showsLogos: logos) }
}

/// Which limits a provider shows in the menu bar when its account reports a 5-hour window.
/// Plans differ and change over time, so the choice follows the windows each report contains.
enum MenuBarLimits: String, CaseIterable {
    case fiveHour, both

    var title: String { self == .fiveHour ? "5-Hour Limit" : "All Reported Limits" }
}

enum DailyUsageMode: String, CaseIterable {
    case off, tokens, spend, both

    static let preferenceKey = "dailyUsageMode"

    static func saved(in defaults: UserDefaults) -> Self {
        if let value = defaults.string(forKey: preferenceKey), let mode = Self(rawValue: value) { return mode }
        // Earlier betas used the Details selector for the main dropdown too.
        let initial: Self = defaults.bool(forKey: "showTokenSpend") ? .spend : .tokens
        defaults.set(initial.rawValue, forKey: preferenceKey)
        return initial
    }
}

enum PercentageMode: String, CaseIterable {
    case remaining, used

    var title: String { self == .remaining ? "Amount Left" : "Amount Used" }
    var toggled: Self { self == .remaining ? .used : .remaining }
}

/// Short-lived quota observations for one provider. A window's reset and duration identify its limit period.
struct PaceHistory {
    private struct Period: Hashable {
        let minutes: Int
        let reset: Date

        init?(_ window: QuotaWindow) {
            guard let minutes = window.minutes, minutes > 0, let reset = window.resetsAt else { return nil }
            self.minutes = minutes
            // Match on the minute, so sub-second differences between reports of the same reset still
            // land in one period. Real periods of the same length are hours apart.
            self.reset = Date(
                timeIntervalSinceReferenceDate: (reset.timeIntervalSinceReferenceDate / 60).rounded() * 60)
        }
    }

    private struct Sample {
        let date: Date
        let used: Double
    }

    struct RecentPace {
        let rate: Double
        let steady: Bool
    }

    private static let retention: TimeInterval = 30 * 60
    private static let maximumGap: TimeInterval = 12 * 60
    private static let minimumInterval: TimeInterval = 5 * 60
    private static let sampleSpacing: TimeInterval = 30
    /// Recent pace covers at most `retention`, which says little about a much longer limit. Over a weekly
    /// limit, one short session would be projected across days, so longer limits keep the window average.
    static let maximumRecentPaceWindow: TimeInterval = 12 * 60 * 60
    private var samplesByPeriod: [Period: [Sample]] = [:]
    private var workspaceFingerprint: String?
    private var accountFingerprint: String?

    mutating func record(_ reading: QuotaReading?) {
        guard let reading, reading.ordinaryUsageAllowed != false else {
            self = Self()
            return
        }
        let accountChanged = reading.resetCountOnlyFingerprint.map { $0 != accountFingerprint } ?? false
        if workspaceFingerprint != reading.resetAccountFingerprint || accountChanged {
            self = Self()
        }
        workspaceFingerprint = reading.resetAccountFingerprint
        // The account fingerprint is only requested on some Codex refreshes.
        accountFingerprint = reading.resetCountOnlyFingerprint ?? accountFingerprint

        let date = reading.fetchedAt
        let cutoff = date - Self.retention
        var reported: Set<Period> = []
        var next: [Period: [Sample]] = [:]
        for window in reading.windows {
            guard let period = Period(window) else { continue }
            guard reported.insert(period).inserted else {
                // Two limits with the same duration and reset date cannot be tracked separately.
                next.removeValue(forKey: period)
                continue
            }
            let length = Double(period.minutes) * 60
            guard length <= Self.maximumRecentPaceWindow, let reset = window.resetsAt, reset > date,
                reset.timeIntervalSince(date) <= length, (0...100).contains(window.used)
            else { continue }
            let sample = Sample(date: date, used: window.used)
            var samples = samplesByPeriod[period] ?? []
            if let last = samples.last {
                if last.date == date && last.used == window.used {
                    // A cached report may be delivered repeatedly with the same observation time.
                    next[period] = samples
                    continue
                }
                if date <= last.date || date.timeIntervalSince(last.date) > Self.maximumGap || window.used < last.used {
                    samples.removeAll()
                } else {
                    samples.removeAll { $0.date < cutoff }
                    // Keep the latest observation in each bucket, even with repeated manual refreshes.
                    if Self.bucket(last.date) == Self.bucket(date) { samples.removeLast() }
                }
            }
            samples.append(sample)
            next[period] = samples
        }
        samplesByPeriod = next
    }

    private static func bucket(_ date: Date) -> Double {
        floor(date.timeIntervalSinceReferenceDate / sampleSpacing)
    }

    func recentPace(for window: QuotaWindow, sampledAt date: Date) -> RecentPace? {
        guard let period = Period(window), Double(period.minutes) * 60 <= Self.maximumRecentPaceWindow,
            let samples = samplesByPeriod[period],
            let last = samples.last, last.date == date, last.used == window.used,
            let middle = samples.last(where: { $0.date <= last.date - Self.minimumInterval }),
            let first = samples.last(where: { $0.date <= middle.date - Self.minimumInterval })
        else { return nil }
        let firstInterval = middle.date.timeIntervalSince(first.date)
        let secondInterval = last.date.timeIntervalSince(middle.date)
        let firstRate = (middle.used - first.used) / firstInterval
        let secondRate = (last.used - middle.used) / secondInterval
        let rate = (last.used - first.used) / (firstInterval + secondInterval)
        // Whole-percentage reporting can shift each interval's change by one point, so the two rates can
        // differ by up to 1/first + 1/second from rounding alone. Also allow modest real variation.
        let tolerance = max(1 / firstInterval + 1 / secondInterval, rate * 0.5)
        return RecentPace(rate: rate, steady: abs(firstRate - secondRate) <= tolerance)
    }
}

enum PaceForecast: Equatable {
    case runsOut(Date)
    case mayRunOutNow
    case paceChanging
    /// The window lasts, with this much of it used when it resets (at most 100).
    case lastsUntilReset(usedAtReset: Double)

    /// Whether the limit is projected to run out by its reset.
    var exhausts: Bool {
        switch self {
        case .runsOut, .mayRunOutNow: return true
        case .paceChanging: return false
        case .lastsUntilReset(let usedAtReset): return usedAtReset >= 100
        }
    }

    // Early readings swing widely, so wait until the window has been open long enough.
    static let minimumElapsedFraction = 0.05
    static let minimumElapsed: TimeInterval = 15 * 60

    /// Measures the pace when the reading was sampled, so an older reading doesn't look slower than it was.
    static func estimate(
        _ window: QuotaWindow, sampledAt sample: Date, now: Date, recent: PaceHistory.RecentPace? = nil
    ) -> Self? {
        guard let minutes = window.minutes, minutes > 0, let reset = window.resetsAt, reset > now, reset > sample,
            window.used.isFinite, window.used > 0, window.used < 100
        else { return nil }
        let length = TimeInterval(minutes) * 60
        let remaining = reset.timeIntervalSince(sample)
        let elapsed = length - remaining
        // A reset further out than the window's length means the report doesn't match the window. Skip it.
        guard elapsed >= max(minimumElapsed, length * minimumElapsedFraction), elapsed <= length else { return nil }
        let average = window.used / elapsed
        var rate = average
        if let recent {
            // Ignore large ratios when the projected difference is only a few percentage points.
            let diverges =
                max(average, recent.rate) >= 2 * min(average, recent.rate)
                && abs(average - recent.rate) * min(remaining, 3_600) >= 3
            if diverges && !recent.steady { return .paceChanging }
            // Recent use responds to a sustained change, while the full window tempers ordinary bursts.
            rate += (recent.rate - average) * 0.7
        }
        let runOut = sample.addingTimeInterval((100 - window.used) / rate)
        guard runOut < reset else { return .lastsUntilReset(usedAtReset: min(100, window.used + rate * remaining)) }
        return runOut > now ? .runsOut(runOut) : .mayRunOutNow
    }
}

struct QuotaDisplay {
    /// The dropdown line for a pace forecast, such as "At this pace, runs out ~3:40 PM" or
    /// "At this pace, ~25% left at reset". The amount at reset follows the percentage mode.
    static func paceForecastText(
        _ forecast: PaceForecast, now: Date, mode: PercentageMode = .remaining, calendar: Calendar = .current,
        locale: Locale = .current
    ) -> String {
        switch forecast {
        case .paceChanging:
            return "Pace changing"
        case .lastsUntilReset(let usedAtReset):
            guard usedAtReset < 100 else { return "At this pace, runs out right at reset" }
            // Round once, so the two modes always add up to 100. A partly used window never shows 0% or 100%.
            let used = min(99, max(1, Int(usedAtReset.rounded())))
            let whole = mode == .remaining ? 100 - used : used
            return "At this pace, ~\(whole)% " + (mode == .remaining ? "left" : "used") + " at reset"
        case .mayRunOutNow:
            return "At this pace, may run out any time"
        case .runsOut(let date):
            var style = Date.FormatStyle(date: .omitted, time: .shortened, locale: locale, calendar: calendar)
            style.timeZone = calendar.timeZone
            // Across a daylight-saving change a clock time can repeat, so name the zone to tell them apart.
            let zone = calendar.timeZone
            if zone.isDaylightSavingTime(for: date) != zone.isDaylightSavingTime(for: now) {
                style = style.timeZone(.specificName(.short))
            }
            let days =
                calendar.dateComponents([.day], from: calendar.startOfDay(for: now), to: calendar.startOfDay(for: date))
                .day ?? 0
            // A weekday alone is ambiguous a week or more out, so those show the date.
            if days >= 7 {
                style = style.month(.abbreviated).day()
            } else if days > 0 {
                style = style.weekday(.abbreviated)
            }
            return "At this pace, runs out ~" + date.formatted(style)
        }
    }

    /// The forecast line for a window, or nil when the reading can't support one.
    /// Freshness is judged at `date`, the moment it's drawn, which can be later than this display was built.
    func paceForecastText(for window: QuotaWindow, at date: Date) -> String? {
        paceForecast(for: window, at: date).map { Self.paceForecastText($0, now: date, mode: percentageMode) }
    }

    /// The forecast for a window, under the same freshness rules as its text.
    func paceForecast(for window: QuotaWindow, at date: Date) -> PaceForecast? {
        guard let reading, !stale, let validUntil, reading.fetchedAt <= date, date < validUntil,
            restrictionMessage == nil, !hasReset(window)
        else { return nil }
        return estimatePaceForecast(window, sampledAt: reading.fetchedAt, at: date)
    }

    /// Where the bar would stand at the reset, in the same terms as `percentage(for:)`.
    func projectedPercentage(_ forecast: PaceForecast) -> Double? {
        let used: Double
        switch forecast {
        case .paceChanging: return nil
        case .lastsUntilReset(let usedAtReset): used = min(100, max(0, usedAtReset))
        case .runsOut, .mayRunOutNow: used = 100
        }
        return percentageMode == .remaining ? 100 - used : used
    }

    /// The forecast without its "At this pace," lead, for the short note beside the countdown.
    /// For example "Runs out ~3:40 PM" or "~25% left at reset".
    static func shortPaceForecastText(_ text: String) -> String {
        let lead = "At this pace, "
        guard text.hasPrefix(lead) else { return text }
        let rest = text.dropFirst(lead.count)
        return rest.prefix(1).uppercased() + rest.dropFirst()
    }

    /// The moments a window's forecast line changes on its own: when the reading expires and when the
    /// projected run-out passes. The dropdown redraws at these as well as on its countdown schedule.
    func paceForecastChanges(for window: QuotaWindow) -> [Date] {
        guard let reading, let validUntil else { return [] }
        var dates = [validUntil]
        if case .runsOut(let runOut) = estimatePaceForecast(window, sampledAt: reading.fetchedAt, at: now) {
            dates.append(runOut)
        }
        return dates
    }

    private func estimatePaceForecast(_ window: QuotaWindow, sampledAt sample: Date, at date: Date) -> PaceForecast? {
        PaceForecast.estimate(
            window, sampledAt: sample, now: date, recent: paceHistory.recentPace(for: window, sampledAt: sample))
    }

    static func refreshCountdown(_ remaining: TimeInterval) -> String {
        guard remaining > 0 else { return "Refresh due" }
        if remaining >= 60 {
            return "Refreshes in " + String(Int(ceil(remaining / 60))) + " min"
        }
        return "Refreshes in " + String(max(1, Int(remaining))) + " sec"
    }

    static func resetCountdown(_ remaining: TimeInterval) -> String {
        guard remaining > 0 else { return "Awaiting update" }
        return "Limit resets in " + countdownDuration(remaining, width: .wide)
    }

    /// The countdown in narrow units, such as "Resets in 2h 29m". It changes at the same moments as
    /// `resetCountdown(_:)`, which stays the spoken label.
    static func shortResetCountdown(_ remaining: TimeInterval, locale: Locale = .current) -> String {
        guard remaining > 0 else { return "Awaiting update" }
        return "Resets in " + countdownDuration(remaining, width: .narrow, locale: locale)
    }

    private static func countdownDuration(
        _ remaining: TimeInterval, width: Duration.UnitsFormatStyle.UnitWidth, locale: Locale = .current
    ) -> String {
        let units: Set<Duration.UnitsFormatStyle.Unit>
        let precision: Double
        switch remaining {
        case 86_400...: (units, precision) = ([.days, .hours], 3_600)
        case 3_600...: (units, precision) = ([.hours, .minutes], 60)
        case 60...: (units, precision) = ([.minutes], 60)
        default: (units, precision) = ([.seconds], 1)
        }
        let seconds = precision == 1 ? ceil(remaining) : floor(remaining / precision) * precision
        return Duration.seconds(seconds).formatted(.units(allowed: units, width: width).locale(locale))
    }

    static let refreshInterval: TimeInterval = 180
    // A scheduled read has up to 15 seconds to complete.
    static let maximumAge = refreshInterval + 15
    let reading: QuotaReading?
    let now: Date
    let failed: Bool
    let refreshing: Bool
    var provider: UsageProvider = .codex
    var percentageMode: PercentageMode = .remaining

    var restrictionUnconfirmed = false
    var menuBarLimits: MenuBarLimits = .fiveHour
    /// Whether the menu bar shows only whole numbers, without names or percent signs.
    var compactLimits = false
    var paceHistory = PaceHistory()

    var windows: [QuotaWindow] {
        (reading?.windows ?? []).sorted { ($0.minutes ?? Int.max) < ($1.minutes ?? Int.max) }
    }

    func hasReset(_ window: QuotaWindow) -> Bool {
        window.resetsAt.map { $0 <= now } ?? false
    }

    var limitingWindow: QuotaWindow? {
        windows.filter { !hasReset($0) }.min {
            if $0.used != $1.used { return $0.used > $1.used }
            return ($0.minutes ?? Int.max) < ($1.minutes ?? Int.max)
        }
    }

    var validUntil: Date? {
        guard let reading else { return nil }
        let expiry = reading.fetchedAt.addingTimeInterval(Self.maximumAge)
        return reading.windows.compactMap(\.resetsAt).min().map { min($0, expiry) } ?? expiry
    }

    var stale: Bool {
        guard let reading, let validUntil else { return false }
        return failed || reading.fetchedAt > now || now >= validUntil
    }

    var restrictionMessage: String? {
        guard !stale else { return nil }
        if reading?.ordinaryUsageAllowed == false { return "Codex reports a usage restriction" }
        return restrictionUnconfirmed ? "Codex hasn’t confirmed that usage is available again" : nil
    }

    var hasCurrentPercentage: Bool { !stale && restrictionMessage == nil && limitingWindow != nil }

    /// The windows shown in the menu bar. A report with an active 5-hour window shows that window, or every
    /// active window when both are requested. A report without one shows its most-used window.
    var menuBarWindows: [QuotaWindow] {
        guard hasCurrentPercentage, let limiting = limitingWindow else { return [] }
        let active = windows.filter { !hasReset($0) }
        guard let fiveHour = active.filter({ $0.minutes == 300 }).max(by: { $0.used < $1.used }) else {
            return [limiting]
        }
        return menuBarLimits == .both ? active : [fiveHour]
    }

    /// Whether the account reports a 5-hour window alongside another limit, so Settings offers the choice.
    var offersFiveHourChoice: Bool {
        let reported = reading?.windows ?? []
        return reported.count > 1 && reported.contains { $0.minutes == 300 }
    }

    var menuBarTitle: String {
        let shown = menuBarWindows
        // The compact style shows whole numbers, shortest window first. Several limits keep a short window
        // prefix, as in "5:97 7:29"; a single limit is just its number. When two different lengths would share a
        // prefix, such as 5 hours and 5 days, every prefix keeps its unit ("5h:97 5d:29"). The accessibility
        // title and the dropdown keep the names and exact values.
        if compactLimits, !shown.isEmpty {
            guard shown.count > 1 else { return wholePercentage(for: shown[0]) }
            let lengths = Set(shown.map(\.minutes))
            let keepsUnits = Set(shown.map(Self.compactName)).count < lengths.count
            return shown.map { window in
                let name = keepsUnits ? Self.shortName(window) : Self.compactName(window)
                let percentage = wholePercentage(for: window)
                return name.isEmpty ? percentage : name + ":" + percentage
            }.joined(separator: " ")
        }
        guard shown.count > 1 else { return shown.first.map(formattedPercentage) ?? title }
        return shown.map { Self.shortName($0) + " " + formattedPercentage(for: $0) }.joined(separator: " · ")
    }

    var title: String {
        guard hasCurrentPercentage, let window = limitingWindow else { return "–%" }
        return formattedPercentage(for: window)
    }

    var accessibilityTitle: String {
        if let restrictionMessage { return restrictionMessage }
        guard hasCurrentPercentage, let window = limitingWindow else {
            let status = refreshing ? "Checking \(provider.name) limits" : "Current \(provider.name) limits unavailable"
            if let reading, stale {
                return status + ". Last report " + reportTime(reading.fetchedAt) + "."
            }
            return status
        }
        let shown = menuBarWindows.isEmpty ? [window] : menuBarWindows
        return provider.name + " · "
            + shown.map { Self.name($0) + ", " + accessibilityPercentage(for: $0) }.joined(separator: " · ")
    }

    func reportTime(_ date: Date) -> String {
        date.formatted(
            date: Calendar.current.isDate(date, inSameDayAs: now) ? .omitted : .abbreviated, time: .shortened)
    }

    var accessibilityReading: String {
        guard hasCurrentPercentage, let reading else { return accessibilityTitle }
        let source = provider == .claude ? " · Claude Code report " : " · Codex read "
        return accessibilityTitle + source + reportTime(reading.fetchedAt)
    }

    func formattedPercentage(for window: QuotaWindow) -> String {
        // Subtracting a tiny nonzero double from 100 can round all the way back to 100.
        if percentageMode == .remaining, window.used > 0, window.remaining == 100 { return ">99.99%" }
        return Self.percent(percentage(for: window))
    }

    /// A whole number without the percent sign that never rounds a partly used window to 0 or 100.
    func wholePercentage(for window: QuotaWindow) -> String {
        let value = percentage(for: window)
        guard value.isFinite, abs(value) < 1e12 else {
            return formattedPercentage(for: window).replacingOccurrences(of: "%", with: "")
        }
        let partlyUsed = window.used > 0 && window.used < 100
        var whole = Int(value.rounded())
        if partlyUsed { whole = min(99, max(1, whole)) }
        if value > 100 { whole = max(101, whole) }
        return String(whole)
    }

    func percentage(for window: QuotaWindow) -> Double {
        percentageMode == .remaining ? window.remaining : window.used
    }

    func accessibilityPercentage(for window: QuotaWindow) -> String {
        formattedPercentage(for: window) + (percentageMode == .remaining ? " remaining" : " used")
    }

    static func name(_ window: QuotaWindow) -> String {
        guard let minutes = window.minutes else { return "Usage limit" }
        switch minutes {
        case 300: return "5-hour limit"
        case 10_080: return "Weekly limit"
        case 1_440: return "Daily limit"
        default:
            if minutes % 1_440 == 0 { return "\(minutes / 1_440)-day limit" }
            if minutes % 60 == 0 { return "\(minutes / 60)-hour limit" }
            return "\(minutes)-minute limit"
        }
    }

    /// A compact window label for the menu bar, such as 5h or 7d.
    static func shortName(_ window: QuotaWindow) -> String {
        guard let minutes = window.minutes else { return "" }
        if minutes % 1_440 == 0 { return "\(minutes / 1_440)d" }
        if minutes % 60 == 0 { return "\(minutes / 60)h" }
        return "\(minutes)m"
    }

    /// The window's length without its unit, such as "5" for 5 hours or "7" for 7 days.
    static func compactName(_ window: QuotaWindow) -> String {
        String(shortName(window).prefix { $0.isNumber })
    }

    static func percent(_ value: Double) -> String {
        if value > 0 && value < 0.01 { return "<0.01%" }
        if value > 99.99 && value < 100 { return ">99.99%" }
        if value > 100 && value < 100.01 { return ">100%" }
        if let whole = Int(exactly: value) { return "\(whole)%" }
        if value < Double(Int.max) {
            return value.formatted(.number.grouping(.never).precision(.fractionLength(0...2))) + "%"
        }
        return value.formatted(.number.notation(.scientific).precision(.significantDigits(1...3)).rounded(rule: .down))
            + "%"
    }
}
