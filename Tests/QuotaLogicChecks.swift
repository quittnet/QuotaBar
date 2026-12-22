import Foundation
import os

@main
@MainActor
struct QuotaLogicChecks {
    static func main() async throws {
        let reports = checkReports()
        let transitions = checkAccountTransitions()
        try await checkExpiredResetPolling()
        try await checkResetPollingAfterRelaunch()
        try await checkResetNoticeOnSignOut()
        try await checkHistoryPageOwner()
        try await checkHistoryAfterAccountChange()
        checkMenuBarLimitsSetting()
        checkMenuBarLayoutSetting()
        try await checkDashboardStatus()
        checkTokenSpendSetting()
        checkDropdownAppearanceSetting()
        checkDailyUsageSetting()
        try checkCombinedCodexUsage()
        try await checkCLIChoiceOrdering()
        try await checkTransientRetryAfterPermanentFailure()
        try await checkNodeSetupFailure()
        try await checkSharedRefreshCountdown()
        try await checkStaleWindowReset()
        try await checkVisibleHistoryReaders()
        checkRefreshCountdownSchedule()
        checkHistoryText()
        checkResetCountdownSchedule()
        checkDailyUsage()
        try await checkInitialResetReadFailure()
        try await checkClaudeConnectionActions()
        try await checkOverlappingConnectionChecks()
        try await checkLiveRefreshDuringClaudeCacheRead()
        try await checkClaudeProfiles()
        try await checkClaudeProfileLinkRetarget()
        try await checkClaudeProfileIdentityLoss()
        try await checkClaudeProfileLinkChangedDuringRefresh()
        try await checkClaudeAuthenticationSwitch()
        print("Passed \(reports) quota display scenarios and \(transitions) account restriction transitions.")
    }

    static func checkRefreshCountdownSchedule() {
        let deadline = Date(timeIntervalSinceReferenceDate: 800_000_000)
        let schedule = RefreshCountdownSchedule(deadline: deadline)
        let start = deadline.addingTimeInterval(-179.5)
        let times = schedule.entries(from: start, mode: .normal).map { deadline.timeIntervalSince($0) }
        precondition(times == [179.5, 120, 60] + (0...59).reversed().map(Double.init))
        precondition(Array(schedule.entries(from: deadline, mode: .normal)) == [deadline])
        let overdue = deadline.addingTimeInterval(5)
        precondition(Array(schedule.entries(from: overdue, mode: .normal)) == [overdue])
        precondition(QuotaDisplay.refreshCountdown(deadline.timeIntervalSince(overdue)) == "Refresh due")
        let finalSecond = deadline.addingTimeInterval(-0.1)
        precondition(Array(schedule.entries(from: finalSecond, mode: .normal)) == [finalSecond, deadline])
    }

    static func checkResetCountdownSchedule() {
        let start = Date(timeIntervalSinceReferenceDate: 800_000_000)
        for (remaining, expectedOffset) in [
            (180_123.4, 123.401), (86_400.2, 0.201), (3_600.4, 0.401),
            (121.2, 1.201), (60.2, 0.201), (59.2, 0.2), (1.4, 0.4), (0.2, 0.2),
        ] {
            let reset = start.addingTimeInterval(remaining)
            var entries = ResetCountdownSchedule(reset: reset).entries(from: start, mode: .normal).makeIterator()
            precondition(entries.next() == start)
            let next = entries.next()!
            precondition(abs(next.timeIntervalSince(start) - expectedOffset) < 0.0001)
            var previous = next
            while let change = entries.next() {
                precondition(change > previous && change <= reset)
                previous = change
            }
            precondition(previous == reset)
        }
        let far = ResetCountdownSchedule(reset: Date(timeIntervalSince1970: Double(Int64.max)))
        let initial = Array(far.entries(from: start, mode: .normal).prefix(3))
        precondition(initial.count == 3 && initial[0] < initial[1] && initial[1] < initial[2])
        let ended = ResetCountdownSchedule(reset: start).entries(from: start, mode: .normal)
        precondition(Array(ended) == [start])

        // A forecast adds its own redraw moments between the countdown's, just after each one, and never
        // past the reset. The countdown's own entries stay the same.
        let reset = start.addingTimeInterval(3_600.4)
        let plain = Array(ResetCountdownSchedule(reset: reset).entries(from: start, mode: .normal))
        let marks = [start + 9.1, start + 195, start + 7_200, start - 5]
        let forecast = Array(
            ResetCountdownSchedule(reset: reset, alsoAt: marks).entries(from: start, mode: .normal))
        func hasEntry(_ offset: TimeInterval) -> Bool {
            forecast.contains { abs($0.timeIntervalSince(start) - offset) < 0.0001 }
        }
        precondition(hasEntry(9.101) && hasEntry(195.001))
        precondition(Set(plain).isSubset(of: Set(forecast)) && forecast.count == plain.count + 2)
        precondition(zip(forecast, forecast.dropFirst()).allSatisfy { $0 < $1 } && forecast.last == reset)
    }

    static func checkDashboardStatus() async throws {
        let suite = testPreferencesDomain()
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set("both", forKey: "providerSelection")
        defaults.set("both", forKey: "menuBarLayout")
        defaults.set("claude", forKey: "selectedProvider")
        let now = Date()
        let codex = QuotaReading(
            fetchedAt: now - 10,
            windows: [
                QuotaWindow(minutes: 300, remaining: 65, resetsAt: now + 7200),
                QuotaWindow(minutes: 10080, remaining: 80, resetsAt: now + 300_000),
            ])
        let claude = QuotaReading(
            fetchedAt: now - 90, windows: [QuotaWindow(minutes: 300, remaining: 12, resetsAt: nil)])
        let app = AppDelegate(
            resetStore: UsageResets(file: URL(fileURLWithPath: suite + ".reset")),
            defaults: defaults, monitorNetwork: false, quotaNow: { now },
            readCodex: { _ in codex }, readClaude: { claude }, readClaudeConnectionStatus: { (.notConfigured, false) })
        app.networkChanged(available: false)
        precondition(app.makePanel().offline && app.makePanel().summaries.allSatisfy { $0.savedLimits.isEmpty })
        app.networkChanged(available: true)
        let deadline = ContinuousClock.now.advanced(by: .seconds(4))
        while app.makePanel().summaries.contains(where: { $0.display.refreshing }) && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        let panel = app.makePanel()
        precondition(!panel.offline && panel.previewReadings.map(\.menuBarTitle) == ["65%", "12%"])
        precondition(ToolStatus(summary: panel.summaries[0], offline: false, legacy: false).label == "Connected")
        precondition(ToolStatus(summary: nil, offline: false, legacy: false).label == "Disabled")
        precondition(ToolStatus(summary: panel.summaries[1], offline: false, legacy: true).label == "Status line")
        panel.selectMenuBarLimits?(.both, .codex)
        panel.setCompactLimits?(true)
        precondition(app.makePanel().previewReadings.map(\.menuBarTitle) == ["5:65 7:80", "12"])
        panel.selectLayout(.percentage)
        panel.selectPercentageMode(.used)
        precondition(app.makePanel().previewReadings.map(\.menuBarTitle) == ["88"])
        precondition(MenuBarBadges.font(small: true).pointSize == MenuBarBadges.font(small: false).pointSize - 2)
        app.networkChanged(available: false)
        let offline = app.makePanel()
        precondition(offline.offline && offline.previewReadings.allSatisfy { !$0.hasCurrentPercentage })
        precondition(
            offline.summaries[0].savedLimits == ["Saved 5-hour limit · 35% used", "Saved weekly limit · 20% used"])
        precondition(offline.summaries[1].savedLimits == ["Saved 5-hour limit · 88% used"])
        precondition(offline.summaries[1].lastReport == offline.display.reportTime(claude.fetchedAt))
        precondition(ToolStatus(summary: offline.summaries[0], offline: true, legacy: false).label == "Offline")
        let expired = Dashboard.Summary(
            display: QuotaDisplay(reading: codex, now: now + 7200, failed: true, refreshing: false),
            failure: nil, missingCLI: false, tokens: nil, countingTokens: false)
        precondition(expired.savedLimits == ["Saved weekly limit · 80% left"])
        let restricted = Dashboard.Summary(
            display: QuotaDisplay(
                reading: codex, now: now, failed: true, refreshing: false, restrictionUnconfirmed: true),
            failure: nil, missingCLI: false, tokens: nil, countingTokens: false)
        precondition(restricted.savedLimits.isEmpty)
        print(
            "Preview matched both badge modes. Offline limits retained per-provider dates and omitted expired or restricted amounts."
        )
    }

    static func checkCLIChoiceOrdering() async throws {
        let suite = testPreferencesDomain()
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let files = FileManager.default
        let folder = URL(fileURLWithPath: suite + "-tools", isDirectory: true)
        try files.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: folder) }
        func wrapper(_ name: String) throws -> URL {
            let url = folder.appendingPathComponent(name)
            try Data("#!/bin/sh\nexit 0\n".utf8).write(to: url)
            try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
            return url.resolvingSymlinksInPath()
        }
        let first = try wrapper("first")
        let second = try wrapper("second")
        let app = AppDelegate(
            resetStore: UsageResets(file: folder.appendingPathComponent("reset")), defaults: defaults,
            monitorNetwork: false, readCodex: { _ in throw QuotaError.codexNotFound },
            readClaude: { throw ClaudeUsageClient.Failure.notInstalled },
            readClaudeConnectionStatus: { (.notConfigured, false) })
        app.networkChanged(available: false)
        app.networkChanged(available: true)
        let deadline = ContinuousClock.now.advanced(by: .seconds(4))
        while app.makePanel().summaries.contains(where: { !$0.missingCLI }) && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        precondition(app.makePanel().summaries.count == 2 && app.makePanel().summaries.allSatisfy(\.missingCLI))
        app.networkChanged(available: false)
        func delayedChoice(_ gate: DispatchSemaphore) -> Task<Void, Never> {
            app.chooseCLI(for: .codex) {
                precondition(gate.wait(timeout: .now() + 5) == .success)
                return try ProviderExecutable.Selection(first)
            }
        }
        let automaticGate = DispatchSemaphore(value: 0)
        let beforeAutomatic = delayedChoice(automaticGate)
        app.makePanel().automaticCLI(.codex)
        precondition(app.makePanel().summaries.filter(\.missingCLI).map(\.display.provider) == [.claude])
        automaticGate.signal()
        await beforeAutomatic.value
        precondition(!ProviderExecutable.hasSelection("codex", defaults: defaults))
        precondition(ProviderExecutable.configuration("codex", defaults: defaults) == .automatic)

        let replaceGate = DispatchSemaphore(value: 0)
        let beforeReplace = delayedChoice(replaceGate)
        await app.chooseCLI(for: .codex) { try ProviderExecutable.Selection(second) }.value
        replaceGate.signal()
        await beforeReplace.value
        precondition(ProviderExecutable.selected("codex", defaults: defaults) == second)

        let independentGate = DispatchSemaphore(value: 0)
        let independent = delayedChoice(independentGate)
        await app.chooseCLI(for: .claude) { try ProviderExecutable.Selection(second) }.value
        precondition(app.makePanel().summaries.allSatisfy { !$0.missingCLI })
        independentGate.signal()
        await independent.value
        precondition(ProviderExecutable.selected("codex", defaults: defaults) == first)
        precondition(ProviderExecutable.selected("claude", defaults: defaults) == second)
        precondition(app.makePanel().toolSelections.isEmpty)
        app.makePanel().selectPage(.settings)
        app.makePanel().selectSettingsTab?(.more)
        var tools = app.makePanel()
        precondition(
            tools.toolSelections == [.codex: .selected(path: first.path), .claude: .selected(path: second.path)])
        tools.discardHiddenSettingsData()
        precondition(tools.toolSelections.isEmpty && tools.summaries.isEmpty && !tools.isPresented)
        app.makePanel().selectSettingsTab?(.menuBar)
        precondition(app.makePanel().toolSelections.isEmpty)
        defaults.set("codex", forKey: "providerSelection")
        let now = Date()
        let retry = AppDelegate(
            resetStore: UsageResets(file: folder.appendingPathComponent("retry")), defaults: defaults,
            monitorNetwork: false, quotaNow: { now }, readCodex: { _ in throw URLError(.timedOut) })
        retry.networkChanged(available: false)
        retry.networkChanged(available: true)
        for changeCLI in [false, true] {
            if changeCLI { await retry.chooseCLI(for: .codex) { try ProviderExecutable.Selection(second) }.value }
            let end = ContinuousClock.now.advanced(by: .seconds(4))
            while retry.display.refreshing && ContinuousClock.now < end { try await Task.sleep(for: .milliseconds(5)) }
            precondition(retry.nextRefreshDate == now.addingTimeInterval(5))
        }
        print("Automatic detection and the latest file choice take precedence for each provider independently.")
    }

    static func checkTransientRetryAfterPermanentFailure() async throws {
        let suite = testPreferencesDomain()
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set("codex", forKey: "providerSelection")
        var now = Date()
        let failure = OSAllocatedUnfairLock(initialState: QuotaError.timedOut)
        let app = AppDelegate(
            resetStore: UsageResets(file: URL(fileURLWithPath: suite + ".reset")), defaults: defaults,
            monitorNetwork: false, quotaNow: { now }, readCodex: { _ in throw failure.withLock { $0 } })
        app.networkChanged(available: false)
        app.networkChanged(available: true)
        let attempts: [(error: QuotaError, delay: TimeInterval)] = [
            (.timedOut, 5), (.transportFailed, 15), (.signInRequired, QuotaDisplay.refreshInterval),
            (.subscriptionRequired(.apiKey), QuotaDisplay.refreshInterval),
            (.codexNotFound, QuotaDisplay.refreshInterval), (.timedOut, 5), (.transportFailed, 15),
        ]
        for (index, attempt) in attempts.enumerated() {
            if index > 0 {
                failure.withLock { $0 = attempt.error }
                app.tick()
            }
            let timeout = ContinuousClock.now.advanced(by: .seconds(4))
            while app.display.refreshing && ContinuousClock.now < timeout {
                try await Task.sleep(for: .milliseconds(5))
            }
            let next = now.addingTimeInterval(attempt.delay)
            let status = ToolStatus(summary: app.makePanel().summaries.first, offline: false, legacy: false)
            precondition(app.makePanel().summaries.first?.completedToolChecks == UInt64(index + 1))
            if attempt.error == .signInRequired {
                precondition(status.label == "Sign-in needed" && status.guidance == attempt.error.errorDescription)
            } else if attempt.error == .subscriptionRequired(.apiKey) {
                precondition(status.label == "Switch account" && status.guidance == attempt.error.errorDescription)
            } else if attempt.error == .codexNotFound {
                precondition(status.label == "Setup needed")
            } else {
                precondition(status.label == "Check failed")
            }
            precondition(app.nextRefreshDate == next, "Unexpected retry deadline after \(attempt.error)")
            now = next
        }
    }

    static func checkNodeSetupFailure() async throws {
        let suite = testPreferencesDomain()
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set("both", forKey: "providerSelection")
        let now = Date()
        let app = AppDelegate(
            resetStore: UsageResets(file: URL(fileURLWithPath: suite + ".reset")), defaults: defaults,
            monitorNetwork: false, quotaNow: { now },
            readCodex: { _ in throw ProviderCLIPaths.MissingNode(provider: "codex") },
            readClaude: { throw ProviderCLIPaths.MissingNode(provider: "claude") },
            readClaudeConnectionStatus: { (.notConfigured, false) })
        app.networkChanged(available: false)
        app.networkChanged(available: true)
        let deadline = ContinuousClock.now.advanced(by: .seconds(4))
        while app.makePanel().summaries.contains(where: { $0.display.refreshing }) && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        let summaries = app.makePanel().summaries
        precondition(summaries.count == 2 && summaries.allSatisfy(\.missingCLI))
        for summary in summaries {
            precondition(summary.failure?.contains(summary.display.provider.name) == true)
            precondition(summary.failure?.contains("Install Node.js") == true)
        }
        precondition(app.nextRefreshDate == now.addingTimeInterval(QuotaDisplay.refreshInterval))
    }

    static func checkSharedRefreshCountdown() async throws {
        for retry in [false, true] {
            let suite = testPreferencesDomain()
            let defaults = UserDefaults(suiteName: suite)!
            defer { defaults.removePersistentDomain(forName: suite) }
            defaults.set("both", forKey: "providerSelection")
            defaults.set("claude", forKey: "selectedProvider")
            let now = Date()
            let reset = now.addingTimeInterval(12)
            let store = UsageResets(file: URL(fileURLWithPath: suite + ".reset"))
            let app = AppDelegate(
                resetStore: store, defaults: defaults, monitorNetwork: false, quotaNow: { now },
                readCodex: { _ in
                    if retry { throw URLError(.timedOut) }
                    return QuotaReading(
                        fetchedAt: now, windows: [.init(minutes: 300, remaining: 42, resetsAt: reset)],
                        resetCredits: .init(availableCount: 1), resetCountOnlyFingerprint: "fixture")
                },
                readClaude: {
                    QuotaReading(fetchedAt: now, windows: [.init(minutes: 300, remaining: 52, resetsAt: nil)])
                },
                readClaudeConnectionStatus: { (.notConfigured, false) })
            app.networkChanged(available: false)
            app.makePanel().refresh()
            app.networkChanged(available: true)
            let deadline = ContinuousClock.now.advanced(by: .seconds(4))
            while app.makePanel().summaries.contains(where: { $0.display.refreshing }) && ContinuousClock.now < deadline
            {
                try await Task.sleep(for: .milliseconds(5))
            }
            let panel = app.makePanel()
            precondition(panel.display.provider == .claude && !panel.detailsExpanded)
            precondition(panel.nextAutoRefresh == (retry ? now.addingTimeInterval(5) : reset))
            if !retry {
                store.prepare(panel.summaries.first { $0.display.provider == .codex }!.display)
                precondition(store.phase == .confirming && app.nextRefreshDate == reset)
                store.cancel()
            }
            panel.selectProviderSelection(.claude)
            precondition(app.nextRefreshDate == now.addingTimeInterval(QuotaDisplay.refreshInterval))
            app.networkChanged(available: false)
            precondition(app.nextRefreshDate == nil)
        }
        print("The shared footer follows enabled-provider retries, window resets and expiring confirmations.")
    }

    static func checkStaleWindowReset() async throws {
        let suite = testPreferencesDomain()
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set("codex", forKey: "providerSelection")
        let start = Date()
        let first = start.addingTimeInterval(5)
        let second = start.addingTimeInterval(18)
        var now = start
        let reads = OSAllocatedUnfairLock(initialState: 0)
        let app = AppDelegate(
            resetStore: UsageResets(file: URL(fileURLWithPath: suite + ".reset")),
            defaults: defaults, monitorNetwork: false, quotaNow: { now },
            readCodex: { _ in
                reads.withLock { $0 += 1 }
                return QuotaReading(
                    fetchedAt: start,
                    windows: [
                        .init(minutes: 300, remaining: 40, resetsAt: first),
                        .init(minutes: 10_080, remaining: 80, resetsAt: second),
                    ])
            })
        app.networkChanged(available: false)
        app.networkChanged(available: true)
        for (index, expected) in [first, second].enumerated() {
            let timeout = ContinuousClock.now.advanced(by: .seconds(5))
            while app.display.refreshing && ContinuousClock.now < timeout {
                try await Task.sleep(for: .milliseconds(5))
            }
            precondition(app.nextRefreshDate == expected && reads.withLock { $0 } == index + 1)
            now = expected
            app.tick()
        }
        let timeout = ContinuousClock.now.advanced(by: .seconds(5))
        while app.display.refreshing && ContinuousClock.now < timeout { try await Task.sleep(for: .milliseconds(5)) }
        app.tick()
        precondition(app.nextRefreshDate == nil && !app.display.refreshing && reads.withLock { $0 } == 3)
    }

    static func checkVisibleHistoryReaders() async throws {
        let cases: [(Dashboard.Page, DailyUsageMode, Bool, UsageProvider, Set<UsageProvider>)] = [
            (.settings, .both, true, .codex, []), (.help, .tokens, true, .claude, []),
            (.usage, .off, false, .codex, []), (.usage, .off, true, .codex, [.codex]),
            (.usage, .off, true, .claude, [.claude]), (.usage, .spend, false, .claude, [.codex, .claude]),
        ]
        for (page, mode, expanded, selected, expected) in cases {
            let suite = testPreferencesDomain()
            let defaults = UserDefaults(suiteName: suite)!
            defer { defaults.removePersistentDomain(forName: suite) }
            defaults.set("both", forKey: "providerSelection")
            defaults.set(selected.rawValue, forKey: "selectedProvider")
            defaults.set(mode.rawValue, forKey: DailyUsageMode.preferenceKey)
            defaults.set(expanded ? ["details"] : [], forKey: "expandedDashboardSections")
            let app = AppDelegate(
                resetStore: UsageResets(file: URL(fileURLWithPath: suite + ".reset")), defaults: defaults,
                monitorNetwork: false, readCodex: { _ in preconditionFailure("Unexpected quota read") },
                readClaude: { preconditionFailure("Unexpected quota read") })
            app.makePanel().selectPage(page)
            app.refreshVisibleTokensIfDue()
            let active = app.makePanel().summaries.filter(\.countingTokens).map(\.display.provider)
            precondition(Set(active) == expected)
            let deadline = ContinuousClock.now.advanced(by: .seconds(10))
            while app.makePanel().summaries.contains(where: \.countingTokens) && ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(5))
            }
            precondition(app.makePanel().summaries.allSatisfy { !$0.countingTokens })
        }
        print("Interim history reads run only for providers with visible token or spend rows.")
    }

    static func checkDropdownAppearanceSetting() {
        let suite = testPreferencesDomain()
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let file = URL(fileURLWithPath: suite).appendingPathExtension("resets")
        func launch() -> AppDelegate {
            AppDelegate(resetStore: UsageResets(file: file), defaults: defaults, monitorNetwork: false)
        }
        let app = launch()
        precondition(app.makePanel().dropdownAppearance == .glass)
        app.makePanel().setDetailsExpanded(true)
        app.makePanel().setShowSpend(true)
        let percentageMode = app.percentageMode
        for appearance in [DropdownAppearance.classic, .glass, .classic] {
            app.makePanel().selectDropdownAppearance!(appearance)
            precondition(app.makePanel().dropdownAppearance == appearance)
            precondition(defaults.string(forKey: DropdownAppearance.preferenceKey) == appearance.rawValue)
            let reopened = launch().makePanel()
            precondition(reopened.dropdownAppearance == appearance)
            precondition(reopened.detailsExpanded && reopened.showSpend)
            precondition(reopened.display.percentageMode == percentageMode)
        }
        defaults.set("unknown", forKey: DropdownAppearance.preferenceKey)
        precondition(launch().makePanel().dropdownAppearance == .glass)
        print("Dropdown appearance survives relaunch and preserves Details, metric and percentage preferences.")
    }

    static func checkTokenSpendSetting() {
        let suite = testPreferencesDomain()
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let file = URL(fileURLWithPath: suite).appendingPathExtension("resets")
        func launch(_ provider: UsageProvider) -> AppDelegate {
            defaults.set(provider.rawValue, forKey: "providerSelection")
            return AppDelegate(resetStore: UsageResets(file: file), defaults: defaults, monitorNetwork: false)
        }
        let codex = launch(.codex)
        precondition(!codex.makePanel().showSpend)
        codex.makePanel().setShowSpend(true)
        precondition(codex.makePanel().showSpend)
        let claude = launch(.claude)
        precondition(claude.makePanel().display.provider == .claude && claude.makePanel().showSpend)
        claude.makePanel().setShowSpend(false)
        precondition(!claude.makePanel().showSpend && !launch(.codex).makePanel().showSpend)
        print("History defaults to Tokens and remembers Spend or Tokens across providers and launches.")
    }

    static func checkLiveRefreshDuringClaudeCacheRead() async throws {
        let domain = testPreferencesDomain()
        let defaults = UserDefaults(suiteName: domain)!
        defer { defaults.removePersistentDomain(forName: domain) }
        defaults.set("claude", forKey: "providerSelection")
        let liveReads = OSAllocatedUnfairLock(initialState: 0)
        let cacheReads = OSAllocatedUnfairLock(initialState: 0)
        let releaseCache = DispatchSemaphore(value: 0)
        let store = UsageResets(file: URL(fileURLWithPath: domain + ".reset"))
        let old = QuotaReading(fetchedAt: Date(), windows: [.init(minutes: 300, remaining: 19, resetsAt: nil)])
        let fresh = QuotaReading(fetchedAt: Date(), windows: [.init(minutes: 300, remaining: 83, resetsAt: nil)])
        let app = AppDelegate(
            resetStore: store, defaults: defaults, monitorNetwork: false, readCodex: { _ in fresh },
            readClaude: {
                let count = liveReads.withLock {
                    $0 += 1
                    return $0
                }
                if count == 1 { throw ClaudeUsageClient.Failure.unsupported }
                return fresh
            },
            readLegacyClaude: {
                let count = cacheReads.withLock {
                    $0 += 1
                    return $0
                }
                if count == 2 { precondition(releaseCache.wait(timeout: .now() + 5) == .success) }
                return old
            }, readClaudeConnectionStatus: { (.configured, true) })
        func wait(for condition: () -> Bool) async throws {
            let end = ContinuousClock.now.advanced(by: .seconds(3))
            while !condition(), ContinuousClock.now < end { try await Task.sleep(for: .milliseconds(10)) }
            precondition(condition(), "A live Claude refresh was lost during a status-line cache read")
        }

        app.networkChanged(available: false)
        app.networkChanged(available: true)
        try await wait { app.makePanel().claudeUsesLegacyReport && !app.display.refreshing }
        app.tick()
        try await wait { cacheReads.withLock { $0 == 2 } }
        app.makePanel().selectProviderSelection(.both)
        precondition(app.display.menuBarTitle == "19%", "A pending live check hid a current Claude reading")
        app.tick()
        releaseCache.signal()
        try await wait { app.display.menuBarTitle == "83%" && !app.display.refreshing }
        precondition(liveReads.withLock { $0 } == 2 && cacheReads.withLock { $0 } == 2)
        print("A provider refresh during a Claude cache read performed one live check and displayed its new balance.")
    }

    static func checkDailyUsageSetting() {
        let suite = testPreferencesDomain()
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set("codex", forKey: "providerSelection")
        let file = URL(fileURLWithPath: suite).appendingPathExtension("resets")
        func launch() -> AppDelegate {
            AppDelegate(resetStore: UsageResets(file: file), defaults: defaults, monitorNetwork: false)
        }
        precondition(launch().makePanel().dailyUsageMode == .tokens)
        defaults.removeObject(forKey: DailyUsageMode.preferenceKey)
        defaults.set(true, forKey: "showTokenSpend")
        let app = launch()
        precondition(app.makePanel().dailyUsageMode == .spend)
        app.makePanel().setShowSpend(false)
        precondition(launch().makePanel().dailyUsageMode == .spend)
        for mode in DailyUsageMode.allCases {
            app.makePanel().setDailyUsageMode(mode)
            precondition(app.makePanel().dailyUsageMode == mode && !app.makePanel().showSpend)
            precondition(launch().makePanel().dailyUsageMode == mode)
        }
        print("Daily usage preserves the previous beta selection and saves all four modes independently of Details.")
    }

    /// Codex shows one history: OpenAI's report, with this Mac filling the days it doesn't cover yet.
    static func checkCombinedCodexUsage() throws {
        func report(_ days: [(String, Int64)], peak: Int64? = 900) throws -> CodexAccountUsage {
            let buckets = days.map { #"{"startDate":"\#($0.0)","tokens":\#($0.1)}"# }.joined(separator: ",")
            let peak = peak.map(String.init) ?? "null"
            return try JSONDecoder().decode(
                CodexAccountUsage.self,
                from: Data(
                    #"{"summary":{"lifetimeTokens":5000,"peakDailyTokens":\#(peak)},"dailyUsageBuckets":[\#(buckets)]}"#
                        .utf8))
        }
        let instant = ISO8601DateFormatter()
        for zone in ["GMT", "America/New_York", "America/Santiago", "Pacific/Kiritimati"] {
            let timeZone = TimeZone(identifier: zone)!
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = timeZone
            // Noon keeps the intended local date in every zone, including the days Santiago changes its clocks.
            func local(_ day: String) -> Date {
                let parts = day.split(separator: "-").map { Int($0)! }
                return calendar.date(from: DateComponents(year: parts[0], month: parts[1], day: parts[2], hour: 12))!
            }
            func key(_ day: String) -> Date { instant.date(from: day + "T00:00:00Z")! }
            func fill(_ usage: CodexAccountUsage, _ days: [(String, Int64)], now: String) -> CodexAccountUsage {
                usage.filled(
                    fromThisMac: days.map { (calendar.startOfDay(for: local($0.0)), $0.1) }, now: local(now),
                    timeZone: timeZone)
            }
            func day(_ usage: CodexAccountUsage, _ date: String) -> CodexAccountUsage.Day {
                usage.periods.flatMap(\.days).first { $0.date == key(date) }!
            }

            let usage = try report([("2026-09-01", 900), ("2026-09-03", 400), ("2026-09-04", 0)])
            let combined = fill(
                usage,
                [
                    ("2026-09-01", 50), ("2026-09-02", 30), ("2026-09-03", 700), ("2026-09-04", 20),
                    ("2026-09-05", 0), ("2026-09-06", 7),
                ], now: "2026-09-06")
            // A reported day already includes this Mac. It is never added to, or replaced by, the local count.
            for (date, count) in [("2026-09-01", 900), ("2026-09-03", 400), ("2026-09-04", 0)] as [(String, Int64)] {
                precondition(day(combined, date).tokens == count && !day(combined, date).thisMacOnly, zone + date)
            }
            precondition(day(combined, "2026-09-02").tokens == nil, "A later report may already hold this use.")
            precondition(day(combined, "2026-09-05").tokens == nil, "An idle Mac must not turn no report into zero.")
            precondition(day(combined, "2026-09-06").tokens == 7 && day(combined, "2026-09-06").thisMacOnly)
            precondition(combined.periods.count == 1 && combined.periods[0].end == key("2026-09-06"))
            precondition(combined.periods[0].month.tokens == 1307 && combined.periods[0].month.reported == 4)
            precondition(combined.periods[0].month.estimated && combined.periods[0].week.estimated)
            precondition(!usage.periods[0].month.estimated && !usage.periods[0].week.estimated)
            precondition(combined.lifetimeTokens == 5000 && combined.peakDailyTokens == 900)
            precondition(combined.peakDate == key("2026-09-01"))
            precondition(combined.tokens(on: local("2026-09-06"), timeZone: timeZone) == 7)
            precondition(usage.tokens(on: local("2026-09-06"), timeZone: timeZone) == nil)

            // Today's report can still be growing, so the larger count wins without adding the two.
            for (mac, expected, local) in [(6, 6, true), (5, 5, false), (4, 5, false)] as [(Int64, Int64, Bool)] {
                let today = fill(try report([("2026-09-06", 5)]), [("2026-09-06", mac)], now: "2026-09-06")
                precondition(day(today, "2026-09-06").tokens == expected, zone)
                precondition(day(today, "2026-09-06").thisMacOnly == local, zone)
            }
            // One evening west of Greenwich can already be in tomorrow's report. Don't count it under today as well.
            let ahead = fill(try report([("2026-09-07", 100)]), [("2026-09-06", 100)], now: "2026-09-06")
            precondition(ahead.periods[0].month.tokens == 100 && day(ahead, "2026-09-06").tokens == nil)
            // Today's own figure still matches the summary under the provider.
            precondition(ahead.today?.tokens == 100 && ahead.today?.thisMacOnly == true)
            for (rows, mac, expected, local) in [
                ([("2026-09-07", 9), ("2026-09-06", 5)], 6, 6, true),
                ([("2026-09-07", 9), ("2026-09-06", 5)], 5, 5, false), ([("2026-09-05", 9)], 0, 0, true),
            ] as [([(String, Int64)], Int64, Int64, Bool)] {
                let today = fill(try report(rows), [("2026-09-06", mac)], now: "2026-09-06").today
                precondition(today?.tokens == expected && today?.thisMacOnly == local, zone)
            }
            precondition(fill(usage, [], now: "2026-09-06").today == nil)
            let behind = fill(
                try report([("2026-09-03", 9)]), [("2026-09-04", 1), ("2026-09-05", 2), ("2026-09-06", 3)],
                now: "2026-09-06")
            precondition(
                behind.periods[0].month.tokens == 15 && behind.periods[0].days.suffix(3).allSatisfy(\.thisMacOnly))
            let quiet = fill(usage, [("2026-09-06", 0)], now: "2026-09-06")
            precondition(day(quiet, "2026-09-06").tokens == 0 && day(quiet, "2026-09-06").thisMacOnly)
            let record = fill(usage, [("2026-09-06", 901)], now: "2026-09-06")
            precondition(
                record.peakDailyTokens == 900 && record.peakDate == key("2026-09-01"),
                "This Mac can hold several accounts, so it must not set the account's peak.")
            let noPeak = fill(try report([("2026-09-01", 9)], peak: nil), [("2026-09-06", 901)], now: "2026-09-06")
            precondition(noPeak.peakDailyTokens == nil && noPeak.peakDate == nil)
            // A page that ends today can sit above older reports without repeating or losing a day.
            let old = fill(try report([("2026-04-30", 3), ("2026-03-31", 4)]), [("2026-09-06", 7)], now: "2026-09-06")
            precondition(old.periods.map(\.end) == ["2026-09-06", "2026-04-30", "2026-03-31"].map(key))
            precondition(old.periods.compactMap(\.month.tokens) == [7, 3, 4])
            precondition(old.periods.map(\.month.estimated) == [true, false, false])

            let exact = usage.periods[0].month
            let estimate = combined.periods[0].month
            func shown(_ total: CodexAccountUsage.Total, _ partial: Bool) -> [String] {
                [
                    CodexAccountHistory.amount(total, partial: partial) { String($0) },
                    CodexAccountHistory.spokenAmount(total, partial: partial),
                ]
            }
            precondition(shown(exact, true) == ["1300", HistoryText.tokens(1300)])
            precondition(shown(estimate, false) == ["≈1307", "estimated " + HistoryText.tokens(1307)])
            precondition(shown(estimate, true) == ["≈1307*", "estimated " + HistoryText.tokens(1307) + ", partial"])
        }
        let bar = HistoryDay(date: .distantPast, tokens: 7, label: "Sep 6", partial: true)
        precondition(bar.title == "Sep 6*" && bar.spoken == "Sep 6, 7 tokens, partial")
        let missing = HistoryDay(date: .distantPast, tokens: nil, label: "Sep 5")
        precondition(missing.title == "Sep 5" && missing.spoken == "Sep 5, No report")

        let now = Date()
        let calendar = Calendar.current
        let today = CodexAccountUsage.Day.key(for: now, in: .current)
        let format = Date.ISO8601FormatStyle().year().month().day()
        func reading(_ usage: CodexAccountUsage?, account: String? = "a", user: String? = "u") -> QuotaReading {
            var reading = QuotaReading(fetchedAt: now, windows: [], resetAccountFingerprint: account)
            reading.accountUsage = usage
            reading.usageUserFingerprint = user
            return reading
        }
        func row(_ usage: CodexAccountUsage?, _ totals: TokenTotals?, counting: Bool = false) -> Dashboard.Summary {
            Dashboard.Summary(
                display: QuotaDisplay(reading: reading(usage), now: now, failed: false, refreshing: false),
                failure: nil, missingCLI: false, tokens: totals, countingTokens: counting)
        }
        var totals = TokenTotals(allTime: 100, month: 90, week: 13, yesterday: 8, today: 5, partial: true)
        totals.spend.today.add(0.12)
        totals.recentDays = [
            TokenDay(date: calendar.startOfDay(for: calendar.date(byAdding: .day, value: -1, to: now)!), tokens: 8),
            TokenDay(date: calendar.startOfDay(for: now), tokens: 5),
        ]
        let earlier = try report([(format.format(today - 86_400), 89)])
        let current = try report([(format.format(today), 89)])
        let spend = row(nil, totals).dailyUsage(mode: .spend)!
        precondition(row(earlier, totals).dailyUsage(mode: .tokens) == "5 tokens (partial)")
        precondition(row(current, totals).dailyUsage(mode: .tokens) == "89 tokens")
        precondition(row(current, totals).dailyUsage(mode: .both) == "89 tokens · " + spend)
        precondition(row(current, totals).dailyUsage(mode: .spend) == spend)
        precondition(row(current, nil, counting: true).dailyUsage(mode: .tokens) == "89 tokens")
        precondition(row(earlier, nil, counting: true).dailyUsage(mode: .tokens) == "Counting…")
        precondition(row(current, nil).dailyUsage(mode: .spend) == "Spend unavailable")
        precondition(row(current, nil).dailyUsage(mode: .both) == "89 tokens · Spend unavailable")
        precondition(row(earlier, totals).codexUsage?.periods[0].month.tokens == 94)
        precondition(row(earlier, nil).codexUsage?.periods[0].month.tokens == 89)
        precondition(row(nil, totals).codexUsage == nil)
        // A report without daily counts leaves local history in place, or shows its lifetime when there is none.
        let undated = try report([])
        precondition(row(undated, totals).codexUsage == nil)
        precondition(row(undated, nil).codexUsage?.lifetimeTokens == 5000)

        for (display, shown) in [
            (QuotaDisplay(reading: reading(earlier), now: now, failed: true, refreshing: false), true),
            (QuotaDisplay(reading: reading(earlier), now: now + 86_400, failed: false, refreshing: false), true),
            (QuotaDisplay(reading: reading(earlier), now: now - 1, failed: false, refreshing: false), false),
            (QuotaDisplay(reading: nil, now: now, failed: false, refreshing: false), false),
            (
                QuotaDisplay(reading: reading(earlier), now: now, failed: false, refreshing: false, provider: .claude),
                false
            ),
        ] { precondition((display.accountUsage != nil) == shown) }

        func kept(_ next: QuotaReading, _ previous: QuotaReading?) -> Int64? {
            next.keepingAccountUsage(from: previous).accountUsage?.latestDay?.tokens
        }
        precondition(kept(reading(nil), reading(earlier)) == 89, "One missed report must not drop the history.")
        let newer = try report([("2026-01-01", 1)])
        precondition(kept(reading(newer), reading(earlier)) == 1)
        precondition(kept(reading(nil), nil) == nil && kept(reading(nil, account: "b"), reading(earlier)) == nil)
        precondition(kept(reading(nil, account: nil), reading(earlier, account: nil)) == nil)
        precondition(kept(reading(nil), reading(earlier, user: "v")) == nil)
        // Without a confirmed user on both readings, the report may belong to someone else in the workspace.
        for (next, previous) in [("u", nil), (nil, "u"), (nil, nil)] as [(String?, String?)] {
            precondition(kept(reading(nil, user: next), reading(earlier, user: previous)) == nil)
        }
        let again = reading(nil).keepingAccountUsage(from: reading(earlier))
        precondition(kept(reading(nil), again) == 89 && kept(reading(nil, user: "v"), again) == nil)
        print("Codex combined account and local days without double counting, across time zones and missed reports.")
    }

    static func checkHistoryText() {
        let locale = Locale(identifier: "en_US")
        for (count, text) in [
            (0, "0"), (9_999, "9,999"), (10_000, "10K"), (12_345, "12.3K"), (999_999, "1M"),
            (613_987_553, "614M"), (4_052_100_000, "4.05B"), (23_456_789_012, "23.5B"),
        ] as [(Int64, String)] {
            precondition(HistoryText.compact(count, locale: locale) == text, HistoryText.compact(count, locale: locale))
        }
        precondition(HistoryText.compact(.max, locale: locale).count <= 12)
        precondition(HistoryText.tokens(1) == "1 token" && HistoryText.tokens(0) == "0 tokens")
        let day = ISO8601DateFormatter().date(from: "2026-01-15T00:00:00Z")!
        let nextYear = ISO8601DateFormatter().date(from: "2027-01-15T00:00:00Z")!
        let full = CodexAccountUsage.Day.label(for: day)
        let short = CodexAccountUsage.Day.label(for: day, omittingYearOf: day)
        precondition(full.contains("2026") && !short.contains("2026") && short.contains("15"))
        precondition(CodexAccountUsage.Day.label(for: day, omittingYearOf: nextYear) == full)
        print("History figures kept short labels, exact amounts and unambiguous years.")
    }

    static func checkDailyUsage() {
        func row(_ totals: TokenTotals?, counting: Bool = false, provider: UsageProvider = .codex) -> Dashboard.Summary
        {
            let display = QuotaDisplay(reading: nil, now: Date(), failed: false, refreshing: false, provider: provider)
            return Dashboard.Summary(
                display: display, failure: nil, missingCLI: false, tokens: totals, countingTokens: counting)
        }
        precondition(row(nil, counting: true).dailyUsage(mode: .off) == nil)
        precondition(row(nil, counting: true).dailyUsage(mode: .spend) == "Counting…")
        precondition(row(nil).dailyUsage(mode: .spend) == "Spend unavailable")
        let lifetimeOnly = TokenTotals(
            allTime: 0, month: 0, week: 0, yesterday: 0, today: 0, partial: true,
            hasRetainedUsage: false, claudeStatsLifetime: 500)
        precondition(row(lifetimeOnly).dailyUsage(mode: .tokens) == "Tokens unavailable")
        precondition(row(lifetimeOnly).dailyUsage(mode: .both) == "Usage unavailable")
        var totals = TokenTotals(allTime: 10, month: 10, week: 10, yesterday: 9, today: 1, partial: false)
        precondition(row(totals).dailyUsage(mode: .tokens) == "1 token")
        totals.spend.today.add(nil)
        precondition(row(totals).dailyUsage(mode: .spend) == "Spend unavailable")
        precondition(row(totals).dailyUsage(mode: .both) == "1 token · Spend unavailable")
        totals.spend.today.add(0.003)
        let amount = totals.spend.today.formattedUSD(historyPartial: false)!
        precondition(amount.hasPrefix("<"))
        var incomplete = TokenTotals(allTime: 1, month: 1, week: 1, yesterday: 0, today: 1, partial: true)
        for provider in UsageProvider.allCases {
            let mixedPrices = row(totals, provider: provider)
            precondition(mixedPrices.dailyUsage(mode: .tokens) == "1 token")
            precondition(mixedPrices.dailyUsage(mode: .spend) == amount + " (partial)")
            precondition(mixedPrices.dailyUsage(mode: .both) == "1 token · " + amount + " (partial)")
            let missingHistory = row(incomplete, provider: provider)
            precondition(missingHistory.dailyUsage(mode: .tokens) == "1 token (partial)")
            precondition(missingHistory.dailyUsage(mode: .spend) == "Spend unavailable")
            precondition(missingHistory.dailyUsage(mode: .both) == "1 token (partial) · Spend unavailable")
        }
        incomplete.spend.today.add(1)
        let partialEstimate = "≈" + incomplete.spend.today.formattedUSD(historyPartial: true)! + " (partial)"
        precondition(row(incomplete).dailyUsage(mode: .spend) == partialEstimate)
        precondition(row(incomplete).dailyUsage(mode: .both) == "1 token · " + partialEstimate)
        let quiet = TokenTotals(allTime: 12, month: 12, week: 12, yesterday: 12, today: 0, partial: false)
        precondition(row(quiet).dailyUsage(mode: .tokens) == "0 tokens")
        let zero = quiet.spend.today.formattedUSD(historyPartial: false)!
        precondition(row(quiet).dailyUsage(mode: .spend) == "≈" + zero)
        precondition(row(quiet).dailyUsage(mode: .both) == "0 tokens · ≈" + zero)
        print("Daily summary distinguishes no history, a quiet day, incomplete pricing and available tokens.")
    }

    static func checkClaudeProfiles() async throws {
        let files = FileManager.default
        guard let home = ProcessInfo.processInfo.environment["CFFIXED_USER_HOME"] else {
            fatalError("Run profile checks with check.sh in an isolated home")
        }
        let root = URL(fileURLWithPath: home).appendingPathComponent("profile-check-" + UUID().uuidString)
        let first = root.appendingPathComponent("one")
        let second = root.appendingPathComponent("two")
        let now = Date()
        defer { try? files.removeItem(at: root) }
        for (profile, amount) in [(first, 23), (second, 75)] {
            let projects = profile.appendingPathComponent("projects")
            try files.createDirectory(at: projects, withIntermediateDirectories: true)
            let transcript =
                #"{"type":"assistant","timestamp":"2026-11-18T12:00:00Z","message":{"id":"same-id","model":"test","stop_reason":"end_turn","usage":{"input_tokens":0,"output_tokens":\#(amount)}}}"#
            try (transcript + "\n").write(
                to: projects.appendingPathComponent("session.jsonl"), atomically: true, encoding: .utf8)
            let report = #"{"session_id":"same-id","rate_limits":{"five_hour":{"used_percentage":\#(amount)}}}"#
            let file = ClaudeQuotaSource.cacheFile(for: profile)
            precondition(
                file.resolvingSymlinksInPath().path.hasPrefix(
                    URL(fileURLWithPath: home).resolvingSymlinksInPath().path + "/"))
            try ClaudeQuotaSource.capture(statusLine: Data(report.utf8), file: file)
        }
        let reader = LocalTokenReader()
        let alias = root.appendingPathComponent("active")
        for (profile, amount) in [(first, 23), (second, 75), (first, 23)] {
            try files.createSymbolicLink(at: alias, withDestinationURL: profile)
            let report = try ClaudeQuotaSource.read(file: ClaudeQuotaSource.cacheFile(for: alias))
            let (result, observed) = await reader.claudeTotals(now: now, profile: alias)
            let totals = try result.get()
            precondition(observed.identity?.directory.path == ClaudeProfile.canonicalPath(profile))
            precondition(
                report?.windows.first?.used == Double(amount) && totals.allTime == Int64(amount) && !totals.partial)
            precondition(files.fileExists(atPath: ClaudeTokenHistory.cacheFile(for: profile)!.path))
            try files.removeItem(at: alias)
        }
        let suite = testPreferencesDomain()
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        try files.createSymbolicLink(at: alias, withDestinationURL: first)
        defaults.set("claude", forKey: "providerSelection")
        ClaudeProfile.select(alias, defaults: defaults)
        let app = AppDelegate(
            resetStore: UsageResets(file: root.appendingPathComponent("pending")), defaults: defaults,
            monitorNetwork: false, readCodex: { _ in preconditionFailure("offline fixture") },
            readClaude: { preconditionFailure("offline fixture") },
            readClaudeConnectionStatus: {
                ClaudeProfile.canonicalPath(alias) == ClaudeProfile.canonicalPath(first)
                    ? (.needsUpgrade, true) : (.notConfigured, false)
            })
        app.networkChanged(available: false)
        app.makePanel().refresh()
        func waitForProfile(_ expected: Int64?) async throws {
            let end = ContinuousClock.now.advanced(by: .seconds(4))
            while (app.makePanel().tokens?.allTime != expected || app.makePanel().countingTokens)
                && ContinuousClock.now < end
            {
                try await Task.sleep(for: .milliseconds(5))
            }
            precondition(app.makePanel().tokens?.allTime == expected && !app.makePanel().countingTokens)
        }
        try await waitForProfile(23)
        let statusDeadline = ContinuousClock.now.advanced(by: .seconds(4))
        while !app.makePanel().canDisconnectClaude && ContinuousClock.now < statusDeadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        precondition(app.makePanel().canDisconnectClaude)
        let offlineMessage = app.makePanel().failure
        precondition(offlineMessage?.hasPrefix("Offline.") == true)
        app.makePanel().selectProviderSelection(.codex)
        precondition(app.makePanel().failure == offlineMessage)
        try files.removeItem(at: alias)
        try files.createSymbolicLink(at: alias, withDestinationURL: second)
        app.makePanel().selectProviderSelection(.claude)
        precondition(app.makePanel().tokens == nil && !app.makePanel().canDisconnectClaude)
        precondition(app.makePanel().claudeSettingsAction == nil)
        precondition(app.makePanel().failure == offlineMessage)
        try await waitForProfile(75)
        let projects = second.appendingPathComponent("projects")
        let savedProjects = root.appendingPathComponent("saved-projects")
        try files.moveItem(at: projects, to: savedProjects)
        app.makePanel().refresh()
        let recount = app.makePanel()
        precondition(recount.countingTokens && recount.tokens?.allTime == 75)
        try await waitForProfile(nil)
        precondition(app.makePanel().tokenFailure != nil)
        try files.moveItem(at: savedProjects, to: projects)
        app.makePanel().refresh()
        let retry = app.makePanel()
        precondition(retry.countingTokens && retry.tokens == nil && retry.tokenFailure == nil)
        precondition(retry.summaries.first?.dailyUsage(mode: .tokens) == "Counting…")
        try await waitForProfile(75)
        print("Switching Claude profiles cleared prior totals and controls and loaded the selected history.")
    }

    static func checkClaudeProfileLinkRetarget() async throws {
        let suite = testPreferencesDomain()
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let files = FileManager.default
        let root = URL(fileURLWithPath: suite + "-profile-retarget", isDirectory: true)
        let first = root.appendingPathComponent("first")
        let second = root.appendingPathComponent("second")
        let active = root.appendingPathComponent("active")
        let replacement = root.appendingPathComponent("replacement")
        defer { try? files.removeItem(at: root) }
        for (directory, tokens) in [(first, 23), (second, 75)] {
            let projects = directory.appendingPathComponent("projects")
            try files.createDirectory(at: projects, withIntermediateDirectories: true)
            let transcript =
                #"{"type":"assistant","timestamp":"2026-11-18T12:00:00Z","message":{"id":"fixture","model":"test","stop_reason":"end_turn","usage":{"input_tokens":0,"output_tokens":\#(tokens)}}}"#
            try (transcript + "\n").write(
                to: projects.appendingPathComponent("session.jsonl"), atomically: true, encoding: .utf8)
        }
        func retarget(_ destination: URL) throws {
            try files.createSymbolicLink(at: replacement, withDestinationURL: destination)
            precondition(rename(replacement.path, active.path) == 0)
        }
        try retarget(first)
        defaults.set("claude", forKey: "providerSelection")
        ClaudeProfile.select(active, defaults: defaults)
        let reads = OSAllocatedUnfairLock(initialState: 0)
        let app = AppDelegate(
            resetStore: UsageResets(file: root.appendingPathComponent("pending")), defaults: defaults,
            monitorNetwork: false,
            readClaude: {
                reads.withLock { $0 += 1 }
                let remaining = ClaudeProfile.canonicalPath(active) == ClaudeProfile.canonicalPath(first) ? 23 : 75
                return QuotaReading(
                    fetchedAt: Date(), windows: [.init(minutes: 300, remaining: Double(remaining), resetsAt: nil)])
            }, readClaudeConnectionStatus: { (.notConfigured, false) })
        func wait(for condition: () -> Bool) async throws {
            let deadline = ContinuousClock.now.advanced(by: .seconds(4))
            while !condition(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
            precondition(condition(), "Claude did not finish reading the retargeted profile")
        }

        app.networkChanged(available: false)
        app.makePanel().refresh()
        try await wait { app.tokenTotals?.allTime == 23 }
        app.networkChanged(available: true)
        try await wait { app.display.menuBarTitle == "23%" }
        app.networkChanged(available: false)
        precondition(app.makePanel().summaries.first?.savedLimits.count == 1)
        try retarget(second)
        app.makePanel().refresh()
        try await wait { app.tokenTotals?.allTime == 75 }
        precondition(app.makePanel().summaries.first?.savedLimits.isEmpty == true)
        precondition(app.display.reading == nil && reads.withLock { $0 } == 1)

        app.networkChanged(available: true)
        try await wait { app.display.menuBarTitle == "75%" }
        precondition(app.tokenTotals?.allTime == 75)
        // Reconnecting checks quota before starting a new local history read.
        app.networkChanged(available: false)
        try retarget(first)
        app.networkChanged(available: true)
        try await wait {
            if app.display.menuBarTitle == "23%" {
                precondition(
                    app.tokenTotals?.allTime != 75, "A new limit was paired with the previous profile’s totals")
                return app.tokenTotals?.allTime == 23
            }
            return false
        }
        print("Retargeting a Claude profile discarded limits and local history from the previous profile.")
    }

    static func checkClaudeProfileIdentityLoss() async throws {
        let suite = testPreferencesDomain()
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let files = FileManager.default
        let root = URL(fileURLWithPath: suite + "-profile-identity", isDirectory: true)
        let profile = root.appendingPathComponent("profile")
        let active = root.appendingPathComponent("active")
        let replacement = root.appendingPathComponent("replacement")
        let projects = profile.appendingPathComponent("projects")
        let oldProfile = root.appendingPathComponent("old-profile")
        defer { try? files.removeItem(at: root) }
        func writeHistory(_ tokens: Int) throws {
            try files.createDirectory(at: projects, withIntermediateDirectories: true)
            let transcript =
                #"{"type":"assistant","timestamp":"2026-11-18T12:00:00Z","message":{"id":"fixture","model":"test","stop_reason":"end_turn","usage":{"input_tokens":0,"output_tokens":\#(tokens)}}}"#
            try (transcript + "\n").write(
                to: projects.appendingPathComponent("session.jsonl"), atomically: true, encoding: .utf8)
        }
        func retarget(_ destination: URL) throws {
            try files.createSymbolicLink(at: replacement, withDestinationURL: destination)
            precondition(rename(replacement.path, active.path) == 0)
        }
        try writeHistory(25)
        try retarget(profile)
        defaults.set("claude", forKey: "providerSelection")
        ClaudeProfile.select(active, defaults: defaults)
        let reads = OSAllocatedUnfairLock(initialState: 0)
        let connectionStarts = OSAllocatedUnfairLock(initialState: 0)
        let releaseConnection = DispatchSemaphore(value: 0)
        let app = AppDelegate(
            resetStore: UsageResets(file: root.appendingPathComponent("pending")), defaults: defaults,
            monitorNetwork: false,
            readClaude: {
                let count = reads.withLock {
                    $0 += 1
                    return $0
                }
                return QuotaReading(
                    fetchedAt: Date(), windows: [.init(minutes: 300, remaining: count == 1 ? 25 : 64, resetsAt: nil)])
            }, readClaudeConnectionStatus: { (.configured, true) },
            performClaudeConnectionChange: { _ in
                connectionStarts.withLock { $0 += 1 }
                precondition(releaseConnection.wait(timeout: .now() + 5) == .success)
                throw CocoaError(.fileWriteNoPermission)
            })
        func wait(for condition: () -> Bool) async throws {
            let deadline = ContinuousClock.now.advanced(by: .seconds(4))
            while !condition(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
            precondition(condition(), "Claude did not finish reading the profile identity fixture")
        }

        app.networkChanged(available: false)
        app.makePanel().refresh()
        try await wait { app.tokenTotals?.allTime == 25 }
        app.networkChanged(available: true)
        try await wait { app.display.menuBarTitle == "25%" && app.makePanel().canDisconnectClaude }
        app.networkChanged(available: false)
        precondition(app.makePanel().summaries.first?.savedLimits.count == 1)

        // Failed history parsing in a valid profile must leave its saved quota usable.
        try files.removeItem(at: projects)
        try "{invalid".write(
            to: profile.appendingPathComponent("stats-cache.json"), atomically: true, encoding: .utf8)
        app.makePanel().refresh()
        try await wait { app.makePanel().tokenFailure != nil && !app.makePanel().countingTokens }
        precondition(app.tokenTotals == nil && app.makePanel().summaries.first?.savedLimits.count == 1)
        precondition(app.makePanel().canDisconnectClaude)

        app.makePanel().connectClaude()
        try await wait { connectionStarts.withLock { $0 } == 1 }
        try files.moveItem(at: profile, to: oldProfile)
        try writeHistory(64)
        precondition(ClaudeProfile.canonicalPath(active) == ClaudeProfile.canonicalPath(profile))
        app.makePanel().refresh()
        try await wait { app.tokenTotals?.allTime == 64 }
        precondition(app.makePanel().summaries.first?.savedLimits.isEmpty == true)
        precondition(app.display.reading == nil && reads.withLock { $0 } == 1)
        releaseConnection.signal()
        try await wait { !app.makePanel().connectingClaude && app.makePanel().canDisconnectClaude }
        precondition(app.makePanel().claudeSetupError == nil)

        app.networkChanged(available: true)
        try await wait { app.display.menuBarTitle == "64%" && app.makePanel().canDisconnectClaude }
        app.networkChanged(available: false)
        app.makePanel().connectClaude()
        try await wait { connectionStarts.withLock { $0 } == 2 }
        try retarget(active)
        app.makePanel().refresh()
        try await wait { app.makePanel().tokenFailure != nil && !app.makePanel().countingTokens }
        precondition(app.makePanel().summaries.first?.savedLimits.isEmpty == true)
        precondition(app.display.reading == nil && app.tokenTotals == nil && !app.makePanel().canDisconnectClaude)
        precondition(reads.withLock { $0 } == 2)
        releaseConnection.signal()
        try await wait { !app.makePanel().connectingClaude }
        precondition(app.makePanel().claudeSetupError == nil)
        try retarget(profile)
        app.makePanel().refresh()
        try await wait { app.tokenTotals?.allTime == 64 && app.makePanel().canDisconnectClaude }
        precondition(app.makePanel().tokenFailure == nil && app.display.reading == nil)
        precondition(reads.withLock { $0 } == 2)
        print("Replacing or losing access to a Claude profile cleared quota and recovered local history offline.")
    }

    static func checkClaudeProfileLinkChangedDuringRefresh() async throws {
        let suite = testPreferencesDomain()
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let files = FileManager.default
        let root = URL(fileURLWithPath: suite + "-profiles", isDirectory: true)
        let first = root.appendingPathComponent("first")
        let second = root.appendingPathComponent("second")
        let active = root.appendingPathComponent("active")
        try files.createDirectory(at: first, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: root) }
        try files.createDirectory(at: second, withIntermediateDirectories: false)
        try files.createSymbolicLink(at: active, withDestinationURL: first)
        defaults.set("claude", forKey: "providerSelection")
        ClaudeProfile.select(active, defaults: defaults)
        let entered = OSAllocatedUnfairLock(initialState: 0)
        let gate = DispatchSemaphore(value: 0)
        @Sendable func readingFirstProfile() -> Bool {
            let isFirst = ClaudeProfile.canonicalPath(active) == ClaudeProfile.canonicalPath(first)
            if isFirst {
                entered.withLock { $0 += 1 }
                precondition(gate.wait(timeout: .now() + 5) == .success)
            }
            return isFirst
        }
        let app = AppDelegate(
            resetStore: UsageResets(file: root.appendingPathComponent("pending")), defaults: defaults,
            monitorNetwork: false,
            readClaude: {
                QuotaReading(
                    fetchedAt: Date(),
                    windows: [.init(minutes: 300, remaining: readingFirstProfile() ? 11 : 77, resetsAt: nil)])
            },
            readClaudeConnectionStatus: {
                readingFirstProfile() ? (.needsUpgrade, true) : (.configured, false)
            })
        app.networkChanged(available: false)
        app.networkChanged(available: true)
        let deadline = ContinuousClock.now.advanced(by: .seconds(4))
        while entered.withLock({ $0 }) != 2 && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        precondition(entered.withLock { $0 } == 2)
        let next = root.appendingPathComponent("next")
        try files.createSymbolicLink(at: next, withDestinationURL: second)
        precondition(rename(next.path, active.path) == 0)
        gate.signal()
        gate.signal()
        while (app.display.refreshing || app.makePanel().claudeConnectionStatus != .configured)
            && ContinuousClock.now < deadline
        {
            try await Task.sleep(for: .milliseconds(5))
        }
        precondition(
            app.display.menuBarTitle == "77%" && app.makePanel().claudeConnectionStatus == .configured
                && !app.makePanel().canDisconnectClaude)

        // Two round trips to another profile should defer the next read until the retry deadline.
        let reads = OSAllocatedUnfairLock(initialState: 0)
        var now = Date()
        let unstable = AppDelegate(
            resetStore: UsageResets(file: root.appendingPathComponent("pending")), defaults: defaults,
            monitorNetwork: false, quotaNow: { now },
            readClaude: {
                let count = reads.withLock {
                    $0 += 1
                    return $0
                }
                if count <= 2 {
                    for destination in [first, second] {
                        try FileManager.default.createSymbolicLink(at: next, withDestinationURL: destination)
                        precondition(rename(next.path, active.path) == 0)
                    }
                }
                return QuotaReading(
                    fetchedAt: Date(), windows: [.init(minutes: 300, remaining: count <= 2 ? 11 : 77, resetsAt: nil)])
            }, readClaudeConnectionStatus: { (.notConfigured, false) })
        unstable.networkChanged(available: false)
        unstable.networkChanged(available: true)
        func finish() async throws {
            let end = ContinuousClock.now.advanced(by: .seconds(4))
            while unstable.display.refreshing && ContinuousClock.now < end {
                try await Task.sleep(for: .milliseconds(5))
            }
            precondition(!unstable.display.refreshing)
        }
        try await finish()
        precondition(unstable.display.reading == nil && reads.withLock { $0 } == 2)
        precondition(unstable.nextRefreshDate == now.addingTimeInterval(5))
        now = now.addingTimeInterval(5)
        unstable.tick()
        try await finish()
        precondition(unstable.display.menuBarTitle == "77%" && reads.withLock { $0 } == 3)
    }

    static func checkClaudeAuthenticationSwitch() async throws {
        let environment = ProcessInfo.processInfo.environment
        guard let home = environment["CFFIXED_USER_HOME"] else {
            fatalError("Run authentication checks with check.sh in an isolated home")
        }
        let standard = URL(fileURLWithPath: home, isDirectory: true).appendingPathComponent(".claude")
        setenv("CLAUDE_CONFIG_DIR", standard.path, 1)
        defer {
            if let inherited = environment["CLAUDE_CONFIG_DIR"] {
                setenv("CLAUDE_CONFIG_DIR", inherited, 1)
            } else {
                unsetenv("CLAUDE_CONFIG_DIR")
            }
        }

        let suite = testPreferencesDomain()
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set("claude", forKey: "providerSelection")
        let store = UsageResets(file: URL(fileURLWithPath: suite).appendingPathExtension("resets"))

        for selectStandard in [true, false] {
            ClaudeProfile.select(selectStandard ? nil : standard, defaults: defaults)
            precondition(
                ClaudeProfile.childConfigurationDirectory(defaults: defaults) == (selectStandard ? standard.path : nil))
            let reads = OSAllocatedUnfairLock(initialState: 0)
            let releaseFirst = DispatchSemaphore(value: 0)
            let releaseSecond = DispatchSemaphore(value: 0)
            let app = AppDelegate(
                resetStore: store, defaults: defaults, monitorNetwork: false,
                readClaude: {
                    let call = reads.withLock {
                        $0 += 1
                        return $0
                    }
                    precondition(call == 1 || call == 2)
                    let release = call == 1 ? releaseFirst : releaseSecond
                    precondition(release.wait(timeout: .now() + 5) == .success)
                    return QuotaReading(
                        fetchedAt: Date(),
                        windows: [.init(minutes: 300, remaining: call == 1 ? 21 : 87, resetsAt: nil)])
                }, readClaudeConnectionStatus: { (.notConfigured, false) })

            func wait(until ready: () -> Bool) async throws {
                let deadline = ContinuousClock.now.advanced(by: .seconds(3))
                while !ready(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
                precondition(ready(), "The profile switch must start a new Claude read")
            }

            app.networkChanged(available: false)
            app.networkChanged(available: true)
            try await wait { reads.withLock { $0 == 1 } }
            let oldPath = app.makePanel().claudeProfilePath
            if selectStandard {
                app.selectClaudeProfile(standard)
            } else {
                app.makePanel().useDefaultClaudeProfile()
            }
            precondition(app.makePanel().claudeProfilePath == oldPath && oldPath == standard.path)
            precondition(
                ClaudeProfile.childConfigurationDirectory(defaults: defaults) == (selectStandard ? nil : standard.path))
            releaseFirst.signal()
            try await wait { reads.withLock { $0 == 2 } }
            precondition(
                app.display.refreshing && app.display.reading == nil, "An obsolete Claude report became visible")
            releaseSecond.signal()
            try await wait { !app.display.refreshing }
            precondition(app.display.menuBarTitle == "87%")
        }
        print("Changing Claude authentication at the same folder discarded in-flight reads in both directions.")
    }

    static func checkClaudeConnectionActions() async throws {
        let suite = testPreferencesDomain()
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set("claude", forKey: "providerSelection")
        let store = UsageResets(file: URL(fileURLWithPath: suite).appendingPathExtension("resets"))
        let reading = QuotaReading(fetchedAt: Date(), windows: [.init(minutes: 300, remaining: 52, resetsAt: nil)])
        let upgrade = "Upgrade Claude Code Connection"
        for legacy in [false, true] {
            for status: ClaudeConnection.Status in [.needsUpgrade, .configured, .notConfigured] {
                for available in [false, true] {
                    let app = AppDelegate(
                        resetStore: store, defaults: defaults, monitorNetwork: false,
                        readCodex: { _ in preconditionFailure("Codex is disabled") },
                        readClaude: {
                            if legacy { throw ClaudeUsageClient.Failure.unsupported }
                            return available ? reading : nil
                        },
                        readLegacyClaude: {
                            precondition(legacy)
                            return available ? reading : nil
                        }, readClaudeConnectionStatus: { (status, status != .notConfigured) })
                    app.networkChanged(available: false)
                    app.networkChanged(available: true)
                    let deadline = ContinuousClock.now.advanced(by: .seconds(5))
                    while (app.display.refreshing || app.makePanel().claudeConnectionStatus != status)
                        && ContinuousClock.now < deadline
                    {
                        try await Task.sleep(for: .milliseconds(10))
                    }
                    let panel = app.makePanel()
                    precondition(!panel.display.refreshing && panel.display.hasCurrentPercentage == available)
                    precondition(panel.claudeUsesLegacyReport == legacy)
                    let action = panel.claudeSetupAction(for: panel.display)
                    switch status {
                    case .needsUpgrade:
                        precondition(action == upgrade && panel.claudeSettingsAction == upgrade)
                    case .configured:
                        precondition(action == nil && panel.claudeSettingsAction == "Reconnect Claude Code")
                    case .notConfigured:
                        precondition(action == (legacy && !available ? "Connect Claude Code" : nil))
                        precondition(panel.claudeSettingsAction == nil)
                    }
                }
            }
        }
        let app = AppDelegate(
            resetStore: store, defaults: defaults, monitorNetwork: false,
            readClaude: { throw ClaudeUsageClient.Failure.unavailable },
            readClaudeConnectionStatus: { (.needsUpgrade, true) })
        app.networkChanged(available: false)
        app.networkChanged(available: true)
        app.networkChanged(available: false)
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while app.makePanel().claudeSettingsAction == nil && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        precondition(!app.display.hasCurrentPercentage && app.makePanel().claudeSettingsAction == upgrade)
    }

    static func checkOverlappingConnectionChecks() async throws {
        let domain = testPreferencesDomain()
        let defaults = UserDefaults(suiteName: domain)!
        defer { defaults.removePersistentDomain(forName: domain) }
        defaults.set("claude", forKey: "providerSelection")
        let count = OSAllocatedUnfairLock(initialState: 0)
        let firstRead = DispatchSemaphore(value: 0)
        let secondRead = DispatchSemaphore(value: 0)
        let app = AppDelegate(
            resetStore: UsageResets(file: URL(fileURLWithPath: domain + ".json")),
            defaults: defaults, monitorNetwork: false,
            readClaudeConnectionStatus: {
                let index = count.withLock {
                    $0 += 1
                    return $0
                }
                if index == 1 {
                    precondition(firstRead.wait(timeout: .now() + 5) == .success)
                    return (.configured, true)
                }
                if index == 2 { precondition(secondRead.wait(timeout: .now() + 5) == .success) }
                return (.needsUpgrade, true)
            })
        app.networkChanged(available: false)
        app.makePanel().refresh()
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while count.withLock({ $0 }) == 0 && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        precondition(count.withLock { $0 } == 1)
        for _ in 0..<24 { app.makePanel().refresh() }
        firstRead.signal()
        while count.withLock({ $0 }) < 2 && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        precondition(app.makePanel().claudeConnectionStatus == .notConfigured && !app.makePanel().canDisconnectClaude)
        secondRead.signal()
        while app.makePanel().claudeConnectionStatus != .needsUpgrade && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        precondition(app.makePanel().canDisconnectClaude && count.withLock { $0 } == 2)
        print("Overlapping offline refreshes used one Claude connection check and one follow-up.")
    }

    static func checkExpiredResetPolling() async throws {
        let suite = testPreferencesDomain()
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set("codex", forKey: "providerSelection")
        let file = URL(fileURLWithPath: suite).appendingPathExtension("resets")
        let receipt = file.appendingPathExtension("completed")
        defer { try? FileManager.default.removeItem(at: receipt) }
        let store = UsageResets(file: file)
        let app = AppDelegate(
            resetStore: store, defaults: defaults, monitorNetwork: false,
            readCodex: { _ in
                return QuotaReading(
                    fetchedAt: Date(), windows: [], resetCredits: .init(availableCount: 3),
                    resetCountOnlyFingerprint: "sample")
            },
            redeem: { _ in preconditionFailure("Balance verification must not submit a reset") })
        try JSONSerialization.data(withJSONObject: [
            "account": "sample", "count": 3, "time": Date().addingTimeInterval(-3600).timeIntervalSinceReferenceDate,
        ]).write(to: receipt)
        app.networkChanged(available: false)
        app.networkChanged(available: true)
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while !store.awaitingUpdatedBalance && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        precondition(store.awaitingUpdatedBalance, "The expired receipt must still block new spending")
        precondition(app.nextRefreshDate == nil, "An expired receipt must not schedule an extra quota read")
    }

    static func checkResetPollingAfterRelaunch() async throws {
        let suite = testPreferencesDomain()
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set("codex", forKey: "providerSelection")
        let file = URL(fileURLWithPath: suite).appendingPathExtension("resets")
        let receipt = file.appendingPathExtension("completed")
        defer { try? FileManager.default.removeItem(at: receipt) }
        let origin = Date(timeIntervalSinceReferenceDate: 800_000_000)
        try JSONSerialization.data(withJSONObject: [
            "account": "sample", "count": 3, "time": origin.timeIntervalSinceReferenceDate,
        ]).write(to: receipt)

        func finishRead(_ app: AppDelegate, failed: () -> Bool = { false }) async throws {
            let deadline = ContinuousClock.now.advanced(by: .seconds(5))
            while app.display.refreshing && ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(1))
            }
            precondition(!app.display.refreshing && app.display.failed == failed())
        }

        let cases: [(relaunch: Int, polls: [Int], slept: Bool, failures: Set<Int>, error: QuotaError)] = [
            (14, [29, 44, 59], false, [], .timedOut), (29, [44, 59], false, [], .timedOut),
            (44, [59], false, [], .timedOut), (44, [], true, [], .timedOut),
            (14, [29, 44, 59], false, [29], .timedOut),
            (14, [29, 44, 59], false, [29, 44, 59], .transportFailed),
            (14, [29], false, [29], .signInRequired),
        ]
        for scenario in cases {
            let fixture = OSAllocatedUnfairLock(initialState: (age: 0, readAges: [Int]()))
            func launch() -> AppDelegate {
                let app = AppDelegate(
                    resetStore: UsageResets(file: file), defaults: defaults, monitorNetwork: false,
                    quotaNow: { origin.addingTimeInterval(Double(fixture.withLock { $0.age })) },
                    readCodex: { needsIdentity in
                        precondition(needsIdentity)
                        let age = fixture.withLock { state in
                            state.readAges.append(state.age)
                            return state.age
                        }
                        if scenario.failures.contains(age) { throw scenario.error }
                        return QuotaReading(
                            fetchedAt: origin.addingTimeInterval(Double(age)),
                            windows: [.init(minutes: 300, remaining: 64, resetsAt: nil)],
                            resetCredits: .init(availableCount: 3), resetCountOnlyFingerprint: "sample")
                    },
                    redeem: { _ in preconditionFailure("Balance verification must not submit a reset") })
                app.networkChanged(available: false)
                app.networkChanged(available: true)
                return app
            }

            do {
                let original = launch()
                try await finishRead(original)
                precondition(original.nextRefreshDate == origin.addingTimeInterval(15))
            }
            fixture.withLock { $0.age = scenario.relaunch }
            let app = launch()
            try await finishRead(app)
            let firstDue = scenario.relaunch + 15
            precondition(app.nextRefreshDate == origin.addingTimeInterval(Double(firstDue)))
            let firstTick = scenario.slept ? 60 : scenario.relaunch + 1
            for age in firstTick...105 {
                fixture.withLock { $0.age = age }
                app.tick()
                try await finishRead(app) {
                    fixture.withLock { $0.readAges.last.map(scenario.failures.contains) == true }
                }
            }
            let readAges = fixture.withLock { $0.readAges }
            precondition(readAges == [0, scenario.relaunch] + scenario.polls, "Unexpected Codex reads: \(readAges)")
            precondition(app.nextRefreshDate == nil && app.makePanel().resetBalanceUnconfirmed)
            precondition(!app.makePanel().canUseReset)
            print("Codex relaunch at +\(scenario.relaunch)s, slept=\(scenario.slept), observed read ages \(readAges).")
        }
    }

    static func checkResetNoticeOnSignOut() async throws {
        for (error, status) in [
            (QuotaError.signInRequired, "Sign in"), (.subscriptionRequired(.apiKey), "API key"),
            (.subscriptionRequired(.amazonBedrock), "Amazon Bedrock"), (.subscriptionRequired(.gcp), "Google Cloud"),
            (.transportFailed, "connection closed"),
        ] {
            let suite = testPreferencesDomain()
            let defaults = UserDefaults(suiteName: suite)!
            defer { defaults.removePersistentDomain(forName: suite) }
            defaults.set("codex", forKey: "providerSelection")
            defaults.set(["first-user"], forKey: "restrictedCodexAccounts")
            let store = UsageResets(file: URL(fileURLWithPath: suite + ".reset"))
            let failure = OSAllocatedUnfairLock<QuotaError?>(initialState: nil)
            let now = Date()
            let app = AppDelegate(
                resetStore: store, defaults: defaults, monitorNetwork: false, quotaNow: { now },
                readCodex: { _ in
                    if let error = failure.withLock({ $0 }) { throw error }
                    return QuotaReading(
                        fetchedAt: now, windows: [.init(minutes: 300, remaining: 31, resetsAt: nil)],
                        resetCredits: .init(availableCount: 2), resetCountOnlyFingerprint: "first-user")
                })
            func settle() async throws {
                let end = ContinuousClock.now.advanced(by: .seconds(4))
                while app.display.refreshing, ContinuousClock.now < end {
                    try await Task.sleep(for: .milliseconds(5))
                }
                precondition(!app.display.refreshing)
            }
            app.networkChanged(available: false)
            app.networkChanged(available: true)
            try await settle()
            precondition(app.display.restrictionMessage != nil)
            store.prepare(app.display)
            precondition(store.begin(app.display) != nil)
            failure.withLock { $0 = error }
            app.finishReset(.nothingToReset)
            try await settle()
            let panel = app.makePanel()
            let sameAccountMayRemain = error == .transportFailed
            precondition(panel.failure?.contains(status) == true)
            let delay = sameAccountMayRemain ? 5 : QuotaDisplay.refreshInterval
            precondition(app.nextRefreshDate == now.addingTimeInterval(delay))
            precondition((panel.resetNotice != nil) == sameAccountMayRemain)
            precondition((panel.display.reading != nil) == sameAccountMayRemain)
            precondition(
                !panel.canUseReset && !panel.display.hasCurrentPercentage && panel.display.restrictionMessage == nil)
            precondition(defaults.stringArray(forKey: "restrictedCodexAccounts") == ["first-user"])
        }
    }

    static func checkHistoryPageOwner() async throws {
        struct Next {
            var user: String? = "first"
            var afterward: String?
            var workspace = "shared"
            var reports = true
            var error: (any Error)?
        }
        func failure(_ error: QuotaError = .requestFailed, workspace: String? = nil, user: String? = nil) -> Next {
            Next(error: CodexReadFailure(error: error, workspace: workspace, user: user))
        }
        let suite = testPreferencesDomain()
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set("codex", forKey: "providerSelection")
        let usage = try JSONDecoder().decode(
            CodexAccountUsage.self,
            from: Data(
                #"{"summary":{},"dailyUsageBuckets":[{"startDate":"2026-09-06","tokens":5},{"startDate":"2026-04-30","tokens":3}]}"#
                    .utf8))
        let older = usage.periods[1].end
        let next = OSAllocatedUnfairLock(initialState: Next())
        let app = AppDelegate(
            resetStore: UsageResets(file: URL(fileURLWithPath: suite + ".reset")), defaults: defaults,
            monitorNetwork: false,
            readCodex: { _ in
                let next = next.withLock { $0 }
                if let error = next.error { throw error }
                var reading = QuotaReading(
                    fetchedAt: Date(), windows: [.init(minutes: 300, remaining: 31, resetsAt: nil)],
                    resetAccountFingerprint: next.workspace)
                reading.usageUserFingerprint = next.user
                reading.userNamedAfterward = next.afterward
                if next.reports { reading.accountUsage = usage }
                return reading
            })
        func refresh(_ change: Next) async throws {
            next.withLock { $0 = change }
            app.makePanel().refresh()
            let end = ContinuousClock.now.advanced(by: .seconds(4))
            while app.display.refreshing, ContinuousClock.now < end {
                try await Task.sleep(for: .milliseconds(5))
            }
            precondition(!app.display.refreshing)
        }
        app.networkChanged(available: false)
        app.networkChanged(available: true)
        for (change, keepsPage, keepsHistory) in [
            (Next(), true, true), (Next(reports: false), true, true),
            (Next(error: QuotaError.transportFailed), true, true),
            (Next(user: "second"), false, true), (Next(user: "second", reports: false), false, false),
            (Next(user: nil, reports: false), false, false), (Next(workspace: "other"), false, true),
            (Next(error: QuotaError.signInRequired), false, false),
            // The report came before Codex named anyone. If that is someone new, it may be the last person's.
            (Next(user: nil, afterward: "first"), false, true), (Next(user: nil, afterward: "second"), false, false),
            // The limits failed, but Codex still said who is signed in.
            (failure(user: "first"), true, true), (failure(user: "second"), false, false),
            (failure(.quotaUnavailable, workspace: "shared"), true, true),
            (failure(.quotaUnavailable, workspace: "shared", user: "first"), true, true),
            (failure(.quotaUnavailable, workspace: "shared", user: "second"), false, false),
            (failure(.quotaUnavailable, workspace: "other", user: "first"), false, false),
            (failure(.quotaUnavailable, workspace: "other"), false, false),
        ] as [(Next, Bool, Bool)] {
            try await refresh(Next())
            let visit = app.makePanel().codexHistoryVisit
            app.makePanel().selectCodexHistoryEnd(older)
            precondition(app.makePanel().codexHistoryEnd == older)
            try await refresh(change)
            precondition((app.makePanel().codexHistoryEnd == older) == keepsPage, "\(change)")
            precondition((app.display.accountUsage != nil) == keepsHistory, "\(change)")
            precondition((app.makePanel().codexHistoryVisit == visit) == keepsPage, "A selected day must go too.")
            // Another account's limits and resets are as wrong as its history.
            let accepted = change.error == nil && change.afterward != "second"
            precondition(accepted || (app.display.reading != nil) == keepsHistory, "\(change)")
        }
        // Limits stay when the last reading never named its user, but its history could be anyone's.
        try await refresh(Next(user: nil))
        precondition(app.display.accountUsage != nil)
        try await refresh(failure(user: "second"))
        precondition(app.display.accountUsage == nil && app.display.reading != nil)
        for (user, keepsLimits) in [("first", true), ("second", false)] {
            try await refresh(Next(user: nil, afterward: "first"))
            precondition(app.display.accountUsage != nil)
            try await refresh(failure(user: user))
            precondition(app.display.accountUsage == nil && (app.display.reading != nil) == keepsLimits)
        }
        print("Codex history and its open page never pass to another user, an unidentified user or a signed-out Mac.")
    }

    /// An account change can surface outside a finished refresh. The refresh that follows may never succeed.
    static func checkHistoryAfterAccountChange() async throws {
        let suite = testPreferencesDomain()
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set("codex", forKey: "providerSelection")
        let usage = try JSONDecoder().decode(
            CodexAccountUsage.self,
            from: Data(
                #"{"summary":{"lifetimeTokens":100},"dailyUsageBuckets":[{"startDate":"2026-09-06","tokens":5},{"startDate":"2026-04-30","tokens":3}]}"#
                    .utf8))
        let older = usage.periods[1].end
        func reading(
            user: String? = "first", afterward: String? = nil, workspace: String = "shared"
        ) -> QuotaReading {
            var reading = QuotaReading(
                fetchedAt: Date(), windows: [.init(minutes: 300, remaining: 31, resetsAt: nil)],
                resetCredits: .init(availableCount: 2), resetAccountFingerprint: workspace,
                resetCountOnlyFingerprint: user.map { workspace + $0 })
            reading.usageUserFingerprint = user
            reading.userNamedAfterward = afterward
            reading.accountUsage = usage
            return reading
        }
        struct Reads {
            var result: Result<QuotaReading, any Error>
            var holds = false
            var started = false
        }
        let reads = OSAllocatedUnfairLock(initialState: Reads(result: .success(reading())))
        let release = DispatchSemaphore(value: 0)
        func launch(_ store: UsageResets) -> AppDelegate {
            AppDelegate(
                resetStore: store, defaults: defaults, monitorNetwork: false,
                readCodex: { _ in
                    let (result, holds) = reads.withLock { state in
                        let read = (state.result, state.holds)
                        state.started = true
                        // Every read after a held one loses its connection.
                        if state.holds { state = Reads(result: .failure(QuotaError.transportFailed), started: true) }
                        return read
                    }
                    if holds { release.wait() }
                    return try result.get()
                }, redeem: { _ in preconditionFailure("The outcome is supplied by the check") })
        }
        func settle(_ app: AppDelegate) async throws {
            let end = ContinuousClock.now.advanced(by: .seconds(4))
            while app.display.refreshing, ContinuousClock.now < end { try await Task.sleep(for: .milliseconds(5)) }
            precondition(!app.display.refreshing)
        }
        func openHistory(_ app: AppDelegate) async throws -> UInt64 {
            let current = reading()
            reads.withLock { $0 = Reads(result: .success(current)) }
            app.networkChanged(available: false)
            app.networkChanged(available: true)
            try await settle(app)
            app.makePanel().selectCodexHistoryEnd(older)
            precondition(app.display.accountUsage != nil && app.makePanel().codexHistoryEnd == older)
            return app.makePanel().codexHistoryVisit
        }
        func check(_ app: AppDelegate, visit: UInt64, keeps: Bool, _ label: String) {
            let panel = app.makePanel()
            precondition((app.display.reading != nil) == keeps && (app.display.accountUsage != nil) == keeps, label)
            precondition(
                (panel.codexHistoryEnd == older) == keeps && (panel.codexHistoryVisit == visit) == keeps, label)
            precondition(keeps || app.display.restrictionMessage == nil, label)
        }

        let same = CodexAccount(workspace: "shared", user: "first")
        let second = CodexAccount(workspace: "shared", user: "second")
        let elsewhere = CodexAccount(workspace: "other")
        let signedOut = CodexAccount(ended: .signInRequired)
        for (index, (outcome, account, keeps)) in [
            (QuotaResetClaimResult.accountChanged, second, false), (.accountChanged, elsewhere, false),
            (.accountChanged, signedOut, false),
            // The reset failed for another reason, after Codex had already named someone else.
            (.failedBeforeSending, elsewhere, false), (.failedBeforeSending, CodexAccount(user: "second"), false),
            (.failedBeforeSending, CodexAccount(ended: .subscriptionRequired(.apiKey)), false),
            (.accountUnconfirmed, elsewhere, false),
            // Nothing named another account, so what is on screen still belongs to this one.
            (.accountUnconfirmed, CodexAccount(), true), (.accountUnconfirmed, CodexAccount(workspace: "shared"), true),
            (.failedBeforeSending, CodexAccount(), true), (.failedBeforeSending, same, true),
            (.unavailable, same, true), (.noCredit, same, true),
        ].enumerated() {
            for (online, retries) in [(true, false), (true, true), (false, false), (false, true)] {
                if retries, outcome == .noCredit { continue }
                let store = UsageResets(file: URL(fileURLWithPath: "\(suite)-\(index)-\(online)-\(retries).reset"))
                let app = launch(store)
                let visit = try await openHistory(app)
                store.prepare(app.display)
                precondition(store.begin(app.display) != nil)
                if retries {
                    store.finish(.unknown, reading: app.display.reading)
                    store.prepare(app.display)
                    precondition(store.begin(app.display) != nil && store.phase == .submitting)
                }
                reads.withLock { $0.result = .failure(QuotaError.transportFailed) }
                if !online { app.networkChanged(available: false) }
                app.finishReset(outcome, account: account)
                let label = "\(outcome), \(account), retries \(retries), online \(online)"
                check(app, visit: visit, keeps: keeps, label + ", before its refresh")
                try await settle(app)
                check(app, visit: visit, keeps: keeps, label)
                let notice = store.notice ?? ""
                if keeps {
                    precondition(!notice.contains("changed") && !notice.contains("original"), label)
                } else {
                    precondition(notice.contains(retries ? "original Codex account" : "account changed"), label)
                }
                // A saved request still waits for its own account.
                precondition((store.phase == .uncertain) == retries, label)
            }
        }

        let app = launch(UsageResets(file: URL(fileURLWithPath: suite + ".reset")))
        for (label, result, keeps) in [
            ("same user", .success(reading()), true), ("unconfirmed user", .success(reading(user: nil)), true),
            ("second user", .success(reading(user: "second")), false),
            ("same user, named last", .success(reading(user: nil, afterward: "first")), true),
            ("second user, named last", .success(reading(user: nil, afterward: "second")), false),
            ("other workspace", .success(reading(workspace: "other")), false),
            (
                "failure naming the second user",
                .failure(CodexReadFailure(error: .requestFailed, workspace: nil, user: "second")), false
            ),
            (
                "failure naming the same user",
                .failure(CodexReadFailure(error: .requestFailed, workspace: nil, user: "first")), true
            ),
            ("sign-out", .failure(QuotaError.signInRequired), false),
            ("API key", .failure(QuotaError.subscriptionRequired(.apiKey)), false),
            ("timeout", .failure(QuotaError.timedOut), true),
        ] as [(String, Result<QuotaReading, any Error>, Bool)] {
            let visit = try await openHistory(app)
            reads.withLock { $0 = Reads(result: result, holds: true) }
            app.makePanel().refresh()
            let end = ContinuousClock.now.advanced(by: .seconds(4))
            while !reads.withLock({ $0.started }), ContinuousClock.now < end {
                try await Task.sleep(for: .milliseconds(5))
            }
            precondition(reads.withLock { $0.started })
            // The network drops and returns, so this read's result is replaced by one that fails.
            app.networkChanged(available: false)
            app.networkChanged(available: true)
            release.signal()
            try await settle(app)
            precondition(app.display.failed, label)
            check(app, visit: visit, keeps: keeps, "Replaced read: " + label)
        }
        print("A reset or replaced refresh that found another account cleared the last one's history at once.")
    }

    static func checkMenuBarLimitsSetting() {
        let suite = testPreferencesDomain()
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let file = URL(fileURLWithPath: suite).appendingPathExtension("resets")
        func launch() -> AppDelegate {
            AppDelegate(resetStore: UsageResets(file: file), defaults: defaults, monitorNetwork: false)
        }
        precondition(launch().menuBarLimits == [.codex: .fiveHour, .claude: .fiveHour], "5-hour is the default.")
        defaults.set("mostUsed", forKey: "claudeMenuBarLimits")
        precondition(launch().menuBarLimits[.claude] == .fiveHour, "The retired most-used choice falls back to 5-hour.")
        launch().selectMenuBarLimits(.both, for: .claude)
        precondition(defaults.string(forKey: "claudeMenuBarLimits") == "both")
        precondition(
            launch().menuBarLimits == [.codex: .fiveHour, .claude: .both], "Each provider keeps its own choice.")
        launch().selectMenuBarLimits(.both, for: .codex)
        precondition(defaults.string(forKey: "codexMenuBarLimits") == "both" && launch().menuBarLimits[.codex] == .both)
        precondition(!launch().compactMenuBarLimits, "The labeled style with exact values is the default.")
        launch().setCompactMenuBarLimits(true)
        precondition(defaults.bool(forKey: "compactMenuBarLimits") && launch().compactMenuBarLimits)
        precondition(!launch().smallMenuBarText, "The menu bar's own text size is the default.")
        launch().setSmallMenuBarText(true)
        precondition(defaults.bool(forKey: "smallMenuBarText") && launch().smallMenuBarText)
        precondition(launch().showsPaceForecast, "The pace forecast is on by default.")
        precondition(defaults.object(forKey: "showPaceForecast") == nil, "The default isn't written until changed.")
        launch().setShowsPaceForecast(false)
        precondition(defaults.object(forKey: "showPaceForecast") as? Bool == false && !launch().showsPaceForecast)
        launch().setShowsPaceForecast(true)
        precondition(defaults.bool(forKey: "showPaceForecast") && launch().showsPaceForecast)
        print("Menu bar limits settings persisted per provider across relaunch.")
    }

    /// Which providers appear and whether logos appear are separate choices, including percentages only for both.
    static func checkMenuBarLayoutSetting() {
        for both in [false, true] {
            for logos in [false, true] {
                let layout = MenuBarLayout(showsBoth: both, showsLogos: logos)
                precondition(layout.showsBoth == both && layout.showsLogos == logos)
                precondition(layout.showing(both: !both) == MenuBarLayout(showsBoth: !both, showsLogos: logos))
                precondition(layout.showing(logos: !logos) == MenuBarLayout(showsBoth: both, showsLogos: !logos))
            }
        }
        let suite = testPreferencesDomain()
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let file = URL(fileURLWithPath: suite).appendingPathExtension("resets")
        func launch() -> AppDelegate {
            let app = AppDelegate(
                resetStore: UsageResets(file: file), defaults: defaults, monitorNetwork: false,
                readClaudeConnectionStatus: { (.notConfigured, false) })
            app.networkChanged(available: false)
            return app
        }
        defaults.set("both", forKey: "providerSelection")
        defaults.set("both", forKey: "menuBarLayout")
        let app = launch()
        app.makePanel().selectLayout(.bothPercentage)
        precondition(app.menuLayout == .bothPercentage && defaults.string(forKey: "menuBarLayout") == "bothPercentage")
        let restored = launch().menuLayout
        precondition(restored.showsBoth && !restored.showsLogos, "Both providers without logos must survive relaunch.")

        // A single provider cannot show both, and keeps the logo choice when the saved layout showed both.
        defaults.set("claude", forKey: "providerSelection")
        let single = launch()
        precondition(single.menuLayout == .percentage)
        single.makePanel().selectLayout(.bothPercentage)
        precondition(single.menuLayout == .percentage)
        precondition(defaults.string(forKey: "menuBarLayout") == "bothPercentage", "A rejected choice must not save.")
        defaults.set("both", forKey: "menuBarLayout")
        precondition(launch().menuLayout == .logo)

        for both in [false, true] {
            defaults.removePersistentDomain(forName: suite)
            let app = launch()
            let choice = MenuBarLayout(showsBoth: both, showsLogos: true)
            app.makePanel().selectLayout(choice.showing(both: !both))
            app.makePanel().selectLayout(choice)
            app.makePanel().selectProviderSelection(.codex)
            precondition(app.menuLayout == .logo && app.provider == .codex)
            let relaunched = launch()
            relaunched.makePanel().selectProviderSelection(.claude)
            relaunched.makePanel().selectLayout(.percentage)
            let updated = launch()
            precondition(updated.menuLayout == .percentage && updated.provider == .claude)
            updated.makePanel().selectProviderSelection(.both)
            precondition(updated.menuLayout == choice.showing(logos: false) && updated.provider == .claude)
            precondition(launch().menuLayout == updated.menuLayout)
        }

        defaults.removePersistentDomain(forName: suite)
        let fresh = launch()
        let detectedLayout: MenuBarLayout = UsageProvider.detected(defaults: defaults).count > 1 ? .both : .percentage
        precondition(fresh.menuLayout == detectedLayout)
        let logos = !detectedLayout.showsLogos
        fresh.makePanel().selectLayout(fresh.menuLayout.showing(logos: logos))
        let logoOnlyChange = launch()
        logoOnlyChange.makePanel().selectProviderSelection(.codex)
        let reenabled = launch()
        reenabled.makePanel().selectProviderSelection(.both)
        precondition(reenabled.menuLayout == MenuBarLayout(showsBoth: true, showsLogos: logos))
        precondition(launch().menuLayout == reenabled.menuLayout)

        // An older version forced a single badge when only one provider was enabled.
        defaults.removePersistentDomain(forName: suite)
        defaults.set("logo", forKey: "menuBarLayout")
        defaults.set("codex", forKey: "providerSelection")
        let legacy = launch()
        precondition(legacy.menuLayout == .logo)
        legacy.makePanel().selectProviderSelection(.both)
        precondition(legacy.menuLayout == .both)

        // A single badge saved by an older version with both providers enabled was an actual layout choice.
        defaults.removePersistentDomain(forName: suite)
        defaults.set("logo", forKey: "menuBarLayout")
        let migrated = launch()
        migrated.makePanel().selectProviderSelection(.claude)
        let enabled = launch()
        enabled.makePanel().selectProviderSelection(.both)
        precondition(enabled.menuLayout == .logo && enabled.provider == .claude)
        print("Saved badge count and logos survived provider changes and relaunches.")
    }

    static func checkInitialResetReadFailure() async throws {
        let suite = testPreferencesDomain()
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set("codex", forKey: "providerSelection")
        let dir = URL(fileURLWithPath: suite).appendingPathExtension("resets")
        defer { try? FileManager.default.removeItem(at: dir) }
        for (index, outcome) in [QuotaResetClaimResult.reset, .nothingToReset].enumerated() {
            let store = UsageResets(file: dir.appendingPathComponent("pending-\(index).json"))
            let app = AppDelegate(
                resetStore: store, defaults: defaults, monitorNetwork: false,
                readCodex: { _ in throw URLError(.timedOut) },
                redeem: { _ in preconditionFailure("Balance verification must not submit a reset") })
            let now = Date()
            let reading = QuotaReading(
                fetchedAt: now, windows: [.init(minutes: 300, remaining: 64, resetsAt: nil)],
                resetCredits: .init(availableCount: 3), resetCountOnlyFingerprint: "sample")
            let display = QuotaDisplay(reading: reading, now: now, failed: false, refreshing: false)
            store.received(reading, generation: store.readGeneration())
            store.prepare(display)
            precondition(store.begin(display) != nil)
            app.finishReset(outcome)
            precondition(app.display.refreshing, "A reset outcome must refresh the current balance immediately")
            let deadline = ContinuousClock.now.advanced(by: .seconds(5))
            while app.display.refreshing && ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(10))
            }
            precondition(!app.display.refreshing && app.display.failed)
            if outcome == .reset {
                precondition(store.awaitingUpdatedBalance && !store.canPrepare(display))
                precondition(app.nextRefreshDate == nil, "A failed post-spend read must not start a retry chain")
            } else {
                precondition(app.nextRefreshDate != nil, "An ordinary quota read must keep its transient error retry")
            }
        }
    }

    static func checkReports() -> Int {
        let fetched = Date(timeIntervalSince1970: 1_700_000_000)
        var count = 0
        for short in [0, 1, 48, 52, 99, 100] {
            for weekly in [0, 1, 48, 52, 99, 100] {
                for resetsIn: Int? in [nil, 0, 60, 194, 196] {
                    let fiveHour = QuotaWindow(
                        minutes: 300, used: Double(short),
                        resetsAt: resetsIn.map { fetched.addingTimeInterval(Double($0)) })
                    let week = QuotaWindow(minutes: 10080, used: Double(weekly), resetsAt: nil)
                    for age in [-1, 0, 59, 60, 193, 194, 195, 196] {
                        for provider in UsageProvider.allCases {
                            for mode in PercentageMode.allCases {
                                for failed in [false, true] {
                                    for blocked in [false, true] {
                                        let reading = QuotaReading(
                                            fetchedAt: fetched,
                                            windows: count.isMultiple(of: 3) ? [week, fiveHour] : [fiveHour, week],
                                            ordinaryUsageAllowed: blocked ? false : nil)
                                        let display = QuotaDisplay(
                                            reading: reading, now: fetched.addingTimeInterval(Double(age)),
                                            failed: failed,
                                            refreshing: !failed, provider: provider, percentageMode: mode)
                                        let fresh = (0..<195).contains(age) && age < (resetsIn ?? Int.max) && !failed
                                        let used = max(short, weekly)
                                        let expected =
                                            fresh && !blocked ? "\(mode == .used ? used : 100 - used)%" : "–%"
                                        precondition(
                                            display.title == expected
                                                && display.hasCurrentPercentage == (fresh && !blocked),
                                            "Case \(count), \(provider) \(mode), expected \(expected), got \(display.title)"
                                        )
                                        if fresh && !blocked {
                                            let minutes = short >= weekly ? 300 : 10080
                                            precondition(
                                                display.limitingWindow?.minutes == minutes,
                                                "Wrong limit in case \(count)")
                                        }
                                        count += 1
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }
        return count
    }

    static func checkAccountTransitions() -> Int {
        // Exercise all three-event histories for two known identities and one unidentified account.
        let owners: [String?] = ["account-A", "account-B", nil]
        let permissions: [Bool?] = [false, true, nil]
        let suite = testPreferencesDomain()
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let file = URL(fileURLWithPath: suite).appendingPathExtension("resets")
        defer { try? FileManager.default.removeItem(at: file) }
        func launch() -> AppDelegate {
            AppDelegate(resetStore: UsageResets(file: file), defaults: defaults, monitorNetwork: false)
        }
        func check(_ app: AppDelegate, _ owner: String?, _ allowed: Bool?) -> Bool {
            app.restrictionNeedsConfirmation(
                QuotaReading(
                    fetchedAt: Date(), windows: [], resetCountOnlyFingerprint: owner, ordinaryUsageAllowed: allowed))
        }
        defaults.set(["unidentified"], forKey: "restrictedCodexAccounts")
        var migrated = launch()
        precondition(check(migrated, "account-A", nil))
        for owner in ["account-A", "account-B"] {
            precondition(!check(migrated, owner, true))
        }
        migrated = launch()
        precondition(!check(migrated, "account-A", nil) && !check(migrated, "account-B", nil))
        precondition(!check(migrated, nil, false))
        precondition(check(migrated, "account-A", nil) && check(migrated, "account-B", nil))
        precondition(!check(migrated, "account-A", true))
        migrated = launch()
        precondition(!check(migrated, "account-A", nil) && check(migrated, "account-B", nil))
        precondition(check(migrated, nil, nil))

        var count = 0
        for trace in 0..<729 {
            defaults.removePersistentDomain(forName: suite)
            defaults.set("codex", forKey: "providerSelection")
            var app = launch()
            var unknownRestriction = false
            var decisions = [Bool?](repeating: nil, count: 2)
            var events = trace
            for step in 0..<3 {
                let event = events % 9
                events /= 9
                let identity = event / 3
                let allowed = permissions[event % 3]
                let reading = QuotaReading(
                    fetchedAt: Date(), windows: [], resetCountOnlyFingerprint: owners[identity],
                    ordinaryUsageAllowed: allowed)
                let expected: Bool
                if let allowed {
                    if owners[identity] != nil {
                        decisions[identity] = allowed
                    } else if !allowed {
                        unknownRestriction = true
                        decisions = decisions.map { $0 == true ? nil : $0 }
                    }
                    expected = false
                } else {
                    if owners[identity] == nil {
                        expected = unknownRestriction || decisions.contains(false)
                    } else {
                        expected = decisions[identity].map { !$0 } ?? unknownRestriction
                    }
                }
                if step == 2 { app = launch() }
                precondition(
                    app.restrictionNeedsConfirmation(reading) == expected, "Restriction trace \(trace), step \(step)")
                count += 1
            }
        }
        return count
    }
}
