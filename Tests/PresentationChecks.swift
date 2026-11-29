import Foundation

@main
enum PresentationChecks {
    static func main() throws {
        let domain = testPreferencesDomain()
        // Seed the fixture first so a misrouted suite fails before its first preference write.
        let preferenceRoot = URL(fileURLWithPath: ProcessInfo.processInfo.environment["QUOTABAR_TEST_PREFERENCES"]!)
        let fixture = preferenceRoot.appendingPathComponent((domain as NSString).lastPathComponent)
            .appendingPathExtension("plist")
        let marker = UUID().uuidString
        let seed = try PropertyListSerialization.data(fromPropertyList: ["marker": marker], format: .binary, options: 0)
        try seed.write(to: fixture)
        let preferences = UserDefaults(suiteName: domain)!
        precondition(preferences.string(forKey: "marker") == marker, "Suite failed to read the private fixture plist")
        preferences.set("written", forKey: "marker")
        precondition(preferences.synchronize())
        // cfprefsd can acknowledge synchronize() before its atomic file replacement completes.
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while true {
            let stored = try PropertyListSerialization.propertyList(from: Data(contentsOf: fixture), format: nil)
            if (stored as? [String: String])?["marker"] == "written" { break }
            precondition(ContinuousClock.now < deadline, "Suite did not write the private fixture plist")
            Thread.sleep(forTimeInterval: 0.02)
        }
        print("Swift preferences read and wrote the private fixture plist.")
        defer { preferences.removePersistentDomain(forName: domain) }
        let files = FileManager.default
        let home = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? files.removeItem(at: home) }
        try files.createDirectory(
            at: home.appendingPathComponent(".claude/projects"), withIntermediateDirectories: true)
        precondition(UsageProvider.detected(environment: [:], home: home, defaults: preferences) == [.claude])
        let codexRoot = home.appendingPathComponent("alternate-codex")
        try files.createDirectory(at: codexRoot, withIntermediateDirectories: true)
        try Data().write(to: codexRoot.appendingPathComponent("sessions"))
        let env = ["CODEX_HOME": codexRoot.path]
        precondition(UsageProvider.detected(environment: env, home: home, defaults: preferences) == [.claude])
        try files.createDirectory(
            at: codexRoot.appendingPathComponent("archived_sessions"), withIntermediateDirectories: true)
        precondition(UsageProvider.detected(environment: env, home: home, defaults: preferences) == [.codex, .claude])
        ClaudeProfile.select(codexRoot, defaults: preferences)
        precondition(UsageProvider.detected(environment: env, home: home, defaults: preferences) == [.codex])
        for (seconds, expected) in [
            (180.0, "3 min"), (61, "2 min"), (60, "1 min"), (59.9, "59 sec"), (20, "20 sec"), (0.1, "1 sec"),
        ] {
            precondition(QuotaDisplay.refreshCountdown(seconds) == "Refreshes in " + expected)
        }
        for (seconds, expected) in [
            (0.1, "1 second"), (59, "59 seconds"), (60, "1 minute"), (3600, "1 hour"), (86400, "1 day"),
        ] {
            precondition(QuotaDisplay.resetCountdown(seconds) == "Limit resets in " + expected)
        }
        precondition(QuotaDisplay.resetCountdown(0) == "Awaiting update")
        precondition(QuotaDisplay.refreshCountdown(0) == "Refresh due")
        let now = Date()
        let session = QuotaWindow(minutes: 300, remaining: 42, resetsAt: now.addingTimeInterval(60))
        let week = QuotaWindow(minutes: 10_080, remaining: 77, resetsAt: now.addingTimeInterval(600))
        func sample(_ windows: [QuotaWindow], age: Double = 0, failed: Bool = false) -> QuotaDisplay {
            let reading = QuotaReading(fetchedAt: now.addingTimeInterval(-age), windows: windows)
            return QuotaDisplay(reading: reading, now: now, failed: failed, refreshing: false)
        }
        precondition(sample([week, session]).title == "42%")
        precondition(sample([week]).title == "77%")
        precondition(sample([week]).accessibilityTitle.contains("Weekly limit, 77% remaining"))
        precondition(sample([session], age: 601).stale)
        precondition(sample([week], failed: true).stale)
        precondition(sample([week], failed: true).title == "–%")
        precondition(sample([week], age: QuotaDisplay.maximumAge - 1).hasCurrentPercentage)
        precondition(!sample([week], age: QuotaDisplay.maximumAge).hasCurrentPercentage)
        precondition(sample([week], age: -1).title == "–%")
        precondition(sample([week]).accessibilityReading.contains("Codex read "))
        func shown(
            _ windows: [QuotaWindow], provider: UsageProvider = .claude, limits: MenuBarLimits = .fiveHour,
            mode: PercentageMode = .remaining, failed: Bool = false, compact: Bool = false
        ) -> QuotaDisplay {
            QuotaDisplay(
                reading: QuotaReading(fetchedAt: now, windows: windows), now: now, failed: failed, refreshing: false,
                provider: provider, percentageMode: mode, menuBarLimits: limits, compactLimits: compact)
        }
        let unlabeled = QuotaWindow(minutes: nil, remaining: 27, resetsAt: now.addingTimeInterval(600))
        let compactWithUnknownDuration = shown([session, unlabeled], provider: .codex, limits: .both, compact: true)
        precondition(compactWithUnknownDuration.menuBarTitle == "5:42 27", compactWithUnknownDuration.menuBarTitle)
        // Either provider shows its 5-hour window by default, even when the weekly window is more used.
        let busyWeek = QuotaWindow(minutes: 10_080, remaining: 30, resetsAt: now.addingTimeInterval(600))
        for provider in UsageProvider.allCases {
            let fiveHour = shown([busyWeek, session], provider: provider)
            precondition(fiveHour.menuBarTitle == "42%", fiveHour.menuBarTitle)
            precondition(fiveHour.accessibilityTitle.contains("5-hour limit, 42% remaining"))
            precondition(!fiveHour.accessibilityTitle.contains("Weekly"))
            precondition(fiveHour.offersFiveHourChoice)
            precondition(shown([busyWeek, session], provider: provider, mode: .used).menuBarTitle == "58%")
            let day = QuotaWindow(minutes: 1_440, remaining: 52, resetsAt: now.addingTimeInterval(600))
            let dailyAndSession = shown([day, session], provider: provider, limits: .both)
            precondition(dailyAndSession.offersFiveHourChoice && MenuBarLimits.both.title == "All Reported Limits")
            precondition(dailyAndSession.menuBarTitle == "5h 42% · 1d 52%")
            let both = shown([busyWeek, session], provider: provider, limits: .both)
            precondition(both.menuBarTitle == "5h 42% · 7d 30%", both.menuBarTitle)
            precondition(
                shown([busyWeek, session], provider: provider, limits: .both, mode: .used).menuBarTitle
                    == "5h 58% · 7d 70%")
            precondition(both.accessibilityTitle.contains("5-hour limit, 42% remaining · Weekly limit, 30% remaining"))
            // By default three limits keep their names and exact values. The compact style shows only whole
            // numbers, and a partly used window never reads 0 or 100.
            let opus = QuotaWindow(minutes: 10_080, used: 0.3, resetsAt: now.addingTimeInterval(600))
            let fine = QuotaWindow(minutes: 300, used: 41.6, resetsAt: now.addingTimeInterval(600))
            let three = [busyWeek, opus, fine]
            precondition(
                shown(three, provider: provider, limits: .both).menuBarTitle == "5h 58.4% · 7d 30% · 7d 99.7%")
            precondition(
                shown(three, provider: provider, limits: .both, compact: true).menuBarTitle == "5:58 7:30 7:99")
            precondition(
                shown(three, provider: provider, limits: .both, mode: .used, compact: true).menuBarTitle
                    == "5:42 7:70 7:1")
            precondition(shown([busyWeek, session], provider: provider, compact: true).menuBarTitle == "42")
            // Different lengths never share a compact label: 5 hours and 5 days keep their units.
            let fiveDay = QuotaWindow(minutes: 7_200, remaining: 29, resetsAt: now.addingTimeInterval(600))
            let fiveHourWindow = QuotaWindow(minutes: 300, remaining: 97, resetsAt: now.addingTimeInterval(600))
            let sameDigit = shown([fiveDay, fiveHourWindow], provider: provider, limits: .both, compact: true)
            precondition(sameDigit.menuBarTitle == "5h:97 5d:29", sameDigit.menuBarTitle)
            precondition(
                shown([fiveDay, fiveHourWindow, opus], provider: provider, limits: .both, compact: true).menuBarTitle
                    == "5h:97 5d:29 7d:99")
            precondition(
                shown([busyWeek, session], provider: provider, limits: .both, failed: true, compact: true)
                    .menuBarTitle == "–%")
            precondition(
                shown(three, provider: provider, limits: .both).accessibilityTitle.contains(
                    "5-hour limit, 58.4% remaining"))
            precondition(
                shown([busyWeek, session], provider: provider, limits: .both, failed: true).menuBarTitle == "–%")
            // Plans without a 5-hour window keep the most-used window and get no choice.
            for limits in MenuBarLimits.allCases {
                let weekly = shown([busyWeek], provider: provider, limits: limits)
                precondition(weekly.menuBarTitle == "30%" && !weekly.offersFiveHourChoice)
                let daily = QuotaWindow(minutes: 1_440, remaining: 20, resetsAt: now.addingTimeInterval(600))
                let noFive = shown([busyWeek, daily], provider: provider, limits: limits)
                precondition(noFive.menuBarTitle == "20%" && !noFive.offersFiveHourChoice)
            }
            let tighterSession = QuotaWindow(minutes: 300, remaining: 4, resetsAt: now.addingTimeInterval(90))
            for order in [[session, tighterSession], [tighterSession, session]] {
                let compact = shown(order, provider: provider)
                precondition(compact.menuBarTitle == "4%" && compact.accessibilityTitle.contains("4% remaining"))
                precondition(shown(order, provider: provider, mode: .used).menuBarTitle == "96%")
                precondition(shown(order, provider: provider, limits: .both).menuBarWindows.count == 2)
            }
            precondition(!shown([session], provider: provider).offersFiveHourChoice)
        }
        print("Menu bar 5-hour limits: shown by default when reported, both windows on request, for either provider.")
        let expired = QuotaWindow(minutes: 300, remaining: 10, resetsAt: now)
        precondition(sample([expired]).title == "–%")
        precondition(sample([expired, week]).stale)
        precondition(sample([expired, week]).title == "–%")
        precondition(QuotaDisplay.percent(0) == "0%")
        precondition(QuotaDisplay.percent(0.2) == "0.2%")
        precondition(QuotaDisplay.percent(100) == "100%")
        let initial = QuotaDisplay(reading: nil, now: now, failed: true, refreshing: false)
        precondition(initial.title == "–%")

        var used = sample([week, session])
        precondition(used.percentageMode == .remaining)
        used.percentageMode = used.percentageMode.toggled
        precondition(used.percentageMode == .used && used.percentageMode.toggled == .remaining)
        precondition(used.limitingWindow == session && used.title == "58%")
        precondition(used.percentage(for: week) == 23)
        precondition(used.accessibilityTitle == "Codex · 5-hour limit, 58% used")

        var stale = sample([expired, week], failed: true)
        stale.provider = .claude
        stale.percentageMode = .used
        precondition(stale.limitingWindow == week && stale.title == "–%")
        precondition(stale.accessibilityTitle.hasPrefix("Current Claude limits unavailable. Last report "))
        var unavailable = sample([expired])
        unavailable.percentageMode = .used
        precondition(unavailable.limitingWindow == nil && unavailable.title == "–%")
        precondition(unavailable.accessibilityTitle.hasPrefix("Current Codex limits unavailable"))
        let checking = QuotaDisplay(
            reading: nil, now: now, failed: false, refreshing: true, provider: .claude, percentageMode: .used)
        precondition(checking.title == "–%" && checking.accessibilityTitle == "Checking Claude limits")

        for (usedPercent, expectedRemaining, expectedUsed) in [
            (0.0, "100%", "0%"), (100.0, "0%", "100%"),
            (0.2, "99.8%", "0.2%"), (99.8, "0.2%", "99.8%"),
            (0.0001, ">99.99%", "<0.01%"), (99.99999, "<0.01%", ">99.99%"),
            (Double.leastNonzeroMagnitude, ">99.99%", "<0.01%"), (100.001, "0%", ">100%"),
            (12.0, "88%", "12%"), (87.8, "12.2%", "87.8%"), (110.0, "0%", "110%"),
        ] {
            let window = QuotaWindow(minutes: nil, used: usedPercent, resetsAt: nil)
            var display = sample([window])
            precondition(display.title == expectedRemaining)
            display.percentageMode = .used
            precondition(display.title == expectedUsed)
        }

        let full = QuotaWindow(minutes: 300, used: 100, resetsAt: nil)
        let over = QuotaWindow(minutes: 10_080, used: 110, resetsAt: nil)
        var atLimit = sample([full, over])
        precondition(atLimit.limitingWindow == over && atLimit.title == "0%")
        atLimit.percentageMode = .used
        precondition(atLimit.limitingWindow == over && atLimit.title == "110%")
        precondition(QuotaDisplay.percent(.greatestFiniteMagnitude).hasSuffix("%"))
        print("Menu percentage modes, stale, unavailable, zero, reset and weekly-only checks passed")
        checkPaceForecast()
        checkRecentPaceForecast()
    }

    static func checkPaceForecast() {
        let now = Date(timeIntervalSince1970: 1_795_867_200)  // November 28, 2026 at 12:00 UTC
        let hour: TimeInterval = 3_600
        func session(used: Double, elapsed: TimeInterval, minutes: Int? = 300) -> QuotaWindow {
            let length = TimeInterval(minutes ?? 300) * 60
            return QuotaWindow(minutes: minutes, used: used, resetsAt: now.addingTimeInterval(length - elapsed))
        }
        func est(_ window: QuotaWindow, at date: Date) -> PaceForecast? {
            PaceForecast.estimate(window, sampledAt: date, now: date)
        }
        // 50% after 2 hours is 25% an hour, so the other 50% lasts 2 more hours, before the reset 3 hours out.
        precondition(est(session(used: 50, elapsed: 2 * hour), at: now) == .runsOut(now + 2 * hour))
        // 40% after 2 hours reaches 100% exactly at the reset, which counts as lasting.
        // 40% after 2 hours reaches 100% exactly at the reset, which counts as lasting.
        precondition(est(session(used: 40, elapsed: 2 * hour), at: now) == .lastsUntilReset(usedAtReset: 100))
        // 10% after 4 of 5 hours ends the window at 12.5% used.
        precondition(est(session(used: 10, elapsed: 4 * hour), at: now) == .lastsUntilReset(usedAtReset: 12.5))
        // A 5-hour window needs 15 minutes; a week needs 5% of its length, 8.4 hours.
        precondition(est(session(used: 5, elapsed: 14 * 60), at: now) == nil)
        precondition(est(session(used: 5, elapsed: 15 * 60), at: now) != nil)
        precondition(est(session(used: 5, elapsed: 8 * hour, minutes: 10_080), at: now) == nil)
        precondition(
            est(session(used: 5, elapsed: 9 * hour, minutes: 10_080), at: now)
                == .lastsUntilReset(usedAtReset: 5 * 604_800 / (9 * hour)))
        precondition(
            est(session(used: 60, elapsed: 24 * hour, minutes: 10_080), at: now)
                == .runsOut(now + 16 * hour))
        for used in [0, 100, 110, -1, Double.nan, Double.infinity] {
            precondition(est(session(used: used, elapsed: 2 * hour), at: now) == nil)
        }
        precondition(est(QuotaWindow(minutes: nil, used: 50, resetsAt: now + hour), at: now) == nil)
        precondition(est(QuotaWindow(minutes: 300, used: 50, resetsAt: nil), at: now) == nil)
        precondition(est(QuotaWindow(minutes: 0, used: 50, resetsAt: now + hour), at: now) == nil)
        precondition(est(QuotaWindow(minutes: 300, used: 50, resetsAt: now), at: now) == nil)
        // A reset further out than the window's own length can't be placed in the window.
        precondition(
            est(QuotaWindow(minutes: 300, used: 50, resetsAt: now + 6 * hour), at: now) == nil)

        // The pace comes from the sample time. A 3-minute-old reading of 50% after 2 hours still runs out
        // 2 hours after its sample, and a run-out already passed by the time it's shown says so.
        let sampled = session(used: 50, elapsed: 2 * hour)
        precondition(
            PaceForecast.estimate(sampled, sampledAt: now, now: now + 180) == .runsOut(now + 2 * hour))
        let nearlyOut = session(used: 99.9, elapsed: 4 * hour)
        precondition(PaceForecast.estimate(nearlyOut, sampledAt: now, now: now + 180) == .mayRunOutNow)
        precondition(PaceForecast.estimate(sampled, sampledAt: now + 3 * hour + 1, now: now) == nil)

        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = TimeZone(identifier: "UTC")!
        let locale = Locale(identifier: "en_US")
        func text(_ forecast: PaceForecast) -> String {
            QuotaDisplay.paceForecastText(forecast, now: now, calendar: utc, locale: locale)
                .replacingOccurrences(of: "\u{202F}", with: " ")
        }
        // The amount at reset follows the percentage mode, in whole numbers that never round a partly used
        // window to 0% or 100%. Reaching 100% exactly at the reset says so.
        func atReset(_ used: Double, _ mode: PercentageMode = .remaining) -> String {
            QuotaDisplay.paceForecastText(.lastsUntilReset(usedAtReset: used), now: now, mode: mode)
        }
        precondition(atReset(75) == "At this pace, ~25% left at reset")
        precondition(atReset(75, .used) == "At this pace, ~75% used at reset")
        precondition(atReset(12.5) == "At this pace, ~87% left at reset", atReset(12.5))
        precondition(atReset(99.8) == "At this pace, ~1% left at reset" && atReset(99.8, .used).contains("~99% used"))
        precondition(atReset(0.2) == "At this pace, ~99% left at reset" && atReset(0.2, .used).contains("~1% used"))
        precondition(atReset(100) == "At this pace, runs out right at reset" && atReset(100, .used) == atReset(100))
        precondition(text(.mayRunOutNow) == "At this pace, may run out any time")
        let nextWeek = text(.runsOut(now + 7 * 86_400))
        precondition(nextWeek.contains("Dec 5") && !nextWeek.contains("Sat"), nextWeek)
        // At 1:50 a.m. EDT on November 1, 2026, clocks fall back. 20 minutes later reads 1:10 a.m. again,
        // so the zone tells it apart. Times on the same side of the change stay unlabeled.
        var eastern = Calendar(identifier: .gregorian)
        eastern.timeZone = TimeZone(identifier: "America/New_York")!
        let beforeChange = Date(timeIntervalSince1970: 1_793_512_200)
        let repeated = QuotaDisplay.paceForecastText(
            .runsOut(beforeChange + 20 * 60), now: beforeChange, calendar: eastern, locale: locale)
        precondition(repeated.contains("1:10") && repeated.contains("EST"), repeated)
        let sameSide = QuotaDisplay.paceForecastText(
            .runsOut(beforeChange + 5 * 60), now: beforeChange, calendar: eastern, locale: locale)
        precondition(sameSide.contains("1:55") && !sameSide.contains("EDT"), sameSide)
        precondition(
            text(.runsOut(now + 3 * hour + 40 * 60)) == "At this pace, runs out ~3:40 PM",
            text(.runsOut(now + 3 * hour + 40 * 60)))
        let tomorrow = text(.runsOut(now + 21 * hour + 15 * 60))
        precondition(tomorrow.hasPrefix("At this pace, runs out ~") && tomorrow.contains("Sun"), tomorrow)
        precondition(tomorrow.contains("9:15 AM"), tomorrow)

        // The display adds the reading's own checks. A run-out time reads the same in either percentage mode;
        // the amount at reset follows the mode.
        let active = session(used: 50, elapsed: 2 * hour)
        let week = session(used: 10, elapsed: 2 * hour, minutes: 10_080)
        func display(
            _ windows: [QuotaWindow], age: TimeInterval = 0, failed: Bool = false, allowed: Bool? = nil,
            mode: PercentageMode = .remaining
        ) -> QuotaDisplay {
            QuotaDisplay(
                reading: QuotaReading(fetchedAt: now - age, windows: windows, ordinaryUsageAllowed: allowed), now: now,
                failed: failed, refreshing: false, percentageMode: mode)
        }
        let remaining = display([active, week]).paceForecastText(for: active, at: now)
        precondition(
            remaining != nil
                && remaining == display([active, week], mode: .used).paceForecastText(for: active, at: now))
        precondition(
            display([active, week]).paceForecastText(for: week, at: now) == nil, "Each window has its own threshold.")
        let lasting = session(used: 10, elapsed: 4 * hour)
        precondition(display([lasting]).paceForecastText(for: lasting, at: now) == "At this pace, ~87% left at reset")
        precondition(
            display([lasting], mode: .used).paceForecastText(for: lasting, at: now)
                == "At this pace, ~13% used at reset")
        precondition(
            display([active], age: 600).paceForecastText(for: active, at: now) == nil, "Stale readings get none.")
        precondition(display([active], failed: true).paceForecastText(for: active, at: now) == nil)
        precondition(display([active], allowed: false).paceForecastText(for: active, at: now) == nil)
        let ended = QuotaWindow(minutes: 300, used: 50, resetsAt: now - 1)
        precondition(display([ended, week]).paceForecastText(for: ended, at: now) == nil)
        // A display built earlier is judged when the line is drawn: past the reading's 195 seconds, or once
        // another window in the same reading resets, the forecast goes away.
        let fresh = display([active, week])
        precondition(fresh.paceForecastText(for: active, at: now + 194) != nil)
        precondition(fresh.paceForecastText(for: active, at: now + 195) == nil)
        precondition(fresh.paceForecastText(for: active, at: now - 1) == nil)
        let soonEnding = QuotaWindow(minutes: 300, used: 20, resetsAt: now + 60)
        let sibling = display([active, soonEnding])
        precondition(sibling.paceForecastText(for: active, at: now + 59) != nil)
        precondition(sibling.paceForecastText(for: active, at: now + 60) == nil)
        // Redraws are due when the reading expires and when the run-out passes.
        precondition(fresh.paceForecastChanges(for: active) == [now + 195, now + 2 * hour])
        precondition(fresh.paceForecastChanges(for: week) == [now + 195])
        precondition(display([]).paceForecastChanges(for: active) == [now + 195, now + 2 * hour])
        // The dropdown row: the bar's projected reach, the short countdown and the short forecast note.
        precondition(fresh.paceForecast(for: active, at: now) == .runsOut(now + 2 * hour))
        precondition(fresh.paceForecast(for: active, at: now + 195) == nil)
        precondition(fresh.projectedPercentage(.runsOut(now)) == 0 && fresh.projectedPercentage(.mayRunOutNow) == 0)
        precondition(display([lasting]).projectedPercentage(.lastsUntilReset(usedAtReset: 12.5)) == 87.5)
        precondition(display([lasting], mode: .used).projectedPercentage(.lastsUntilReset(usedAtReset: 12.5)) == 12.5)
        precondition(display([], mode: .used).projectedPercentage(.runsOut(now)) == 100)
        precondition(display([]).projectedPercentage(.lastsUntilReset(usedAtReset: 130)) == 0)
        precondition(PaceForecast.runsOut(now).exhausts && PaceForecast.mayRunOutNow.exhausts)
        precondition(PaceForecast.lastsUntilReset(usedAtReset: 100).exhausts)
        precondition(!PaceForecast.lastsUntilReset(usedAtReset: 99.9).exhausts)
        let short = QuotaDisplay.shortPaceForecastText
        precondition(short("At this pace, runs out ~1:39 AM") == "Runs out ~1:39 AM")
        precondition(short("At this pace, ~87% left at reset") == "~87% left at reset")
        precondition(short("At this pace, may run out any time") == "May run out any time")
        precondition(short("Something else") == "Something else")
        let english = Locale(identifier: "en_US")
        for (seconds, expected) in [
            (0.1, "1s"), (59, "59s"), (60, "1m"), (8_940, "2h 29m"), (8_999, "2h 29m"), (169_200, "1d 23h"),
        ] {
            let text = QuotaDisplay.shortResetCountdown(seconds, locale: english)
            precondition(text == "Resets in " + expected, text)
        }
        precondition(QuotaDisplay.shortResetCountdown(0) == "Awaiting update")
        print("Pace forecast projection, thresholds, formatting and display gating checks passed")
    }

    static func checkRecentPaceForecast() {
        let start = Date(timeIntervalSince1970: 1_795_867_200)
        let minute: TimeInterval = 60
        let reset = start + 300 * minute
        func reading(
            _ elapsed: TimeInterval, _ used: Double, resetAt: Date? = nil, account: String = "account-a"
        ) -> QuotaReading {
            let window = QuotaWindow(minutes: 300, used: used, resetsAt: resetAt ?? reset)
            return QuotaReading(
                fetchedAt: start + elapsed * minute, windows: [window], resetAccountFingerprint: account)
        }
        func display(_ sample: QuotaReading, history: PaceHistory = PaceHistory()) -> QuotaDisplay {
            QuotaDisplay(reading: sample, now: sample.fetchedAt, failed: false, refreshing: false, paceHistory: history)
        }
        func forecast(_ sample: QuotaReading, history: PaceHistory = PaceHistory()) -> PaceForecast? {
            display(sample, history: history).paceForecast(for: sample.windows[0], at: sample.fetchedAt)
        }

        var history = PaceHistory()
        for sample in [reading(105, 42), reading(110, 44), reading(115, 46)] { history.record(sample) }
        let steady = reading(115, 46)
        precondition(forecast(steady, history: history) == forecast(steady), "Regular use keeps the original pace.")

        let burst = reading(120, 55)
        history.record(burst)
        let burstDisplay = display(burst, history: history)
        let burstWindow = burst.windows[0]
        precondition(forecast(burst, history: history) == .paceChanging, "One jump does not establish a new pace.")
        precondition(burstDisplay.paceForecastText(for: burstWindow, at: burst.fetchedAt) == "Pace changing")
        precondition(!PaceForecast.paceChanging.exhausts && burstDisplay.projectedPercentage(.paceChanging) == nil)
        precondition(burstDisplay.paceForecastChanges(for: burstWindow) == [burst.fetchedAt + QuotaDisplay.maximumAge])
        for _ in 0..<40 { history.record(burst) }
        precondition(
            forecast(burst, history: history) == .paceChanging,
            "Re-reading the same snapshot adds no evidence.")

        let sustained = reading(125, 64)
        history.record(sustained)
        guard case .runsOut(let early) = forecast(sustained, history: history),
            case .runsOut(let original) = forecast(sustained)
        else { preconditionFailure("Both methods should predict exhaustion for sustained heavy use.") }
        let blendedRate = 0.3 * (64.0 / 125) + 0.7 * (9.0 / 5)
        let expected = sustained.fetchedAt + (36 / blendedRate) * minute
        let exhaustionAtSustainedPace = sustained.fetchedAt + 20 * minute
        precondition(abs(early.timeIntervalSince(expected)) < 1 && early < original - 40 * minute)
        precondition(
            abs(early.timeIntervalSince(exhaustionAtSustainedPace))
                < abs(original.timeIntervalSince(exhaustionAtSustainedPace)))
        let sustainedDisplay = display(sustained, history: history)
        precondition(
            sustainedDisplay.paceForecastChanges(for: sustained.windows[0])
                == [sustained.fetchedAt + QuotaDisplay.maximumAge, early])

        func expectFallback(_ sample: QuotaReading, after intervening: [QuotaReading?] = []) {
            var trial = history
            for intermediate in intervening { trial.record(intermediate) }
            trial.record(sample)
            precondition(forecast(sample, history: trial) == forecast(sample))
        }
        expectFallback(reading(130, 73, resetAt: reset + 30 * minute))
        expectFallback(reading(130, 73, account: "account-b"))
        expectFallback(reading(130, 63))
        expectFallback(reading(138, 73))
        expectFallback(reading(130, 73), after: [nil])
        expectFallback(reading(130, 73), after: [QuotaReading(fetchedAt: start + 128 * minute, windows: [])])
        expectFallback(
            reading(130, 73),
            after: [
                QuotaReading(
                    fetchedAt: start + 128 * minute,
                    windows: [sustained.windows[0], reading(128, 45).windows[0]],
                    resetAccountFingerprint: "account-a")
            ])
        expectFallback(
            reading(130, 73),
            after: [
                QuotaReading(
                    fetchedAt: start + 128 * minute, windows: sustained.windows, resetAccountFingerprint: "account-a",
                    ordinaryUsageAllowed: false)
            ])

        let weekly = QuotaWindow(minutes: 10_080, used: 15, resetsAt: start + (10_080 - 2 * 1_440) * minute)
        let weeklySample = QuotaReading(fetchedAt: sustained.fetchedAt, windows: [weekly, sustained.windows[0]])
        let combined = display(weeklySample, history: history)
        precondition(
            combined.paceForecast(for: weekly, at: weeklySample.fetchedAt)
                == display(weeklySample).paceForecast(for: weekly, at: weeklySample.fetchedAt),
            "A window without its own history keeps the full-window estimate.")

        // A weekly limit with its own recent history still keeps the full-window estimate. One whole-point
        // tick in ten minutes is 19 times the weekly average and would otherwise forecast a run-out in a day.
        let weeklyReset = start + (10_080 - 2 * 1_440) * minute
        func weeklyReading(_ elapsed: TimeInterval, _ used: Double) -> QuotaReading {
            QuotaReading(
                fetchedAt: start + elapsed * minute,
                windows: [QuotaWindow(minutes: 10_080, used: used, resetsAt: weeklyReset)],
                resetAccountFingerprint: "account-a")
        }
        var weeklyHistory = PaceHistory()
        for sample in [weeklyReading(100, 15), weeklyReading(105, 15), weeklyReading(110, 16)] {
            weeklyHistory.record(sample)
        }
        let weeklyTick = weeklyReading(110, 16)
        precondition(
            forecast(weeklyTick, history: weeklyHistory) == forecast(weeklyTick),
            "A short session does not move a weekly forecast.")
        guard case .lastsUntilReset = forecast(weeklyTick, history: weeklyHistory) else {
            preconditionFailure("Light weekly use lasts until the reset.")
        }

        // Reports of the same reset that differ by under a second still share history.
        var jittered = PaceHistory()
        for (elapsed, used, offset) in [(105.0, 42.0, 0.3), (110, 44, -0.2), (115, 46, 0.1), (120, 55, 0.4)] {
            jittered.record(reading(elapsed, used, resetAt: reset + offset))
        }
        precondition(
            forecast(reading(120, 55, resetAt: reset + 0.4), history: jittered) == .paceChanging,
            "Sub-second reset differences keep the recent history.")

        // Steady use reported in whole points over 12 and 5 minute intervals rounds to 2 and 2 points.
        // Rounding alone makes the two rates differ, which is not a change of pace.
        var rounded = PaceHistory()
        for sample in [reading(200, 10), reading(212, 12), reading(217, 14)] { rounded.record(sample) }
        guard case .lastsUntilReset = forecast(reading(217, 14), history: rounded) else {
            preconditionFailure("Whole-point rounding of a steady pace is not a pace change.")
        }
        print("Recent pace replay, stability and history boundary checks passed")
    }
}
