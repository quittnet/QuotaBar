import AppKit
import Foundation
import SwiftUI

private final class MockRedemption: @unchecked Sendable {
    private let lock = NSLock()
    private var calls = 0
    var count: Int { lock.withLock { calls } }
    func submit(_ attempt: ResetAttempt, isRetry: Bool) -> QuotaResetClaim {
        precondition(!isRetry, "A first request must not skip the check for who asked")
        lock.withLock { calls += 1 }
        return QuotaResetClaim(result: .reset)
    }
}

private final class ClaudeFixture: @unchecked Sendable {
    private let lock = NSLock()
    private var reading: QuotaReading?
    func get() -> QuotaReading? { lock.withLock { reading } }
    func clear() {
        lock.withLock { reading = nil }
    }

    func populate() {
        let now = Date()
        lock.withLock {
            reading = QuotaReading(
                // Give each provider a distinct report time in the expanded footer.
                fetchedAt: now.addingTimeInterval(-75),
                windows: [
                    QuotaWindow(minutes: 300, remaining: 84, resetsAt: now.addingTimeInterval(7200)),
                    QuotaWindow(minutes: 10080, remaining: 52, resetsAt: now.addingTimeInterval(86400)),
                ])
        }
    }
}

private final class FixtureReads: @unchecked Sendable {
    private let lock = NSLock()
    let responses = DispatchGroup()
    private var counts: [UsageProvider: Int] = [:]

    func record(_ provider: UsageProvider) {
        lock.withLock { counts[provider, default: 0] += 1 }
        precondition(responses.wait(timeout: .now() + 60) == .success, "The refresh burst did not finish.")
    }

    func count(_ provider: UsageProvider) -> Int { lock.withLock { counts[provider, default: 0] } }

    func holdResponses(during actions: () -> Void) {
        responses.enter()
        defer { responses.leave() }
        actions()
    }
}

// Run in a logged-in macOS session. Only this temporary test app's own views are inspected.
@main
enum MenuChecks {
    private enum Step {
        case startingCombined
        case checkingCombinedEmpty
        case checkingUnavailableClick
        case checkingUnavailableSecondaryClick
        case checkingPostedCodexClick
        case checkingCombinedUpdated
        case pickingCodexDetails
        case checkingBothDetails
        case checkingReopenedDetails(UsageProvider, afterBadgeDismissal: Bool)
        case checkingOppositeBadgeClosed(UsageProvider)
        case checkingBothClaudeDetails
        case checkingRefreshDoubleClick
        case checkingCombinedPrimaryOpened(QuotaDisplay)
        case checkingCombinedUsed(QuotaDisplay)
        case checkingCombinedPrimaryClosed(QuotaDisplay)
        case checkingCombinedRemainingClosed(QuotaDisplay)
        case checkingPostedClaudeClick
        case waitingForLogo
        case checkingLogoPercentageClosed(QuotaDisplay)
        case checkingLogoUsedClosed(QuotaDisplay)
        case checkingPercentagePrimaryOpened(QuotaDisplay)
        case checkingPercentageSecondaryUsed(QuotaDisplay)
        case checkingPercentageControlRemaining(QuotaDisplay)
        case checkingPercentageSecondaryClosed(QuotaDisplay)
        case waitingForModeFeedbackExpiry(QuotaDisplay, Date)
        case opening
        case waitingForClaude
        case checkingClaudeQuota
        case inspecting
        case checkingAnchorAfterLayout
        case checkingDetailsClick(NSRect)
        case checkingSettingsOpened(NSPanel)
        case checkingSettingsPreference(NSPanel, PercentageMode)
        case checkingMenuBarTab(NSPanel)
        case checkingSettingsTab(NSPanel)
        case checkingHelpOpened(NSPanel)
        case checkingHelpBack(NSPanel)
        case checkingHelpEscape(NSPanel)
        case checkingHelpEscapeReturn(NSPanel)
        case checkingSettingsBack(NSPanel)
        case checkingSettingsEscape(NSPanel)
        case checkingSettingsEscapeReturn(NSPanel)
        case checkingSettingsDismissal(NSPanel)
        case checkingUsagePanel
        case checkingConfirmationFrame(NSRect)
        case waitingForRefresh(Date)
        case waitingToConfirmReset
        case waitingForOfflineReset
        case waitingForMock
        case startingStress
        case waitingForStress(Int, Int, Date)
    }

    @MainActor static func main() {
        let app = NSApplication.shared
        let scratch = FileManager.default.temporaryDirectory.appendingPathComponent(
            "QuotaBar-check-" + UUID().uuidString)
        let mock = MockRedemption()
        let reads = FixtureReads()
        let claude = ClaudeFixture()
        let suite = testPreferencesDomain()
        let preferences = UserDefaults(suiteName: suite)!
        let useFixtures = ProcessInfo.processInfo.environment["QUOTABAR_TEST_FIXTURES"] == "1"
        let stress = ProcessInfo.processInfo.environment["QUOTABAR_STRESS"] == "1"
        precondition(!stress || useFixtures, "UI stress requires isolated provider fixtures.")
        if stress { setbuf(stdout, nil) }
        defer { preferences.removePersistentDomain(forName: suite) }
        let initialProvider = UsageProvider.detected(defaults: preferences).first ?? .codex
        precondition(AppDelegate(defaults: preferences).provider == initialProvider)
        // Launch with Claude selected so the initial Codex reading must load in the background.
        preferences.set(UsageProvider.claude.rawValue, forKey: "selectedProvider")
        let resetStore = UsageResets(file: scratch.appendingPathComponent("pending.json"))
        var increaseContrast = NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast
        let controller = AppDelegate(
            resetStore: resetStore,
            defaults: preferences,
            monitorNetwork: false,
            increaseContrast: { increaseContrast },
            readCodex: { includeCountOnlyIdentity in
                guard useFixtures else {
                    return try QuotaSource.read(includeCountOnlyIdentity: includeCountOnlyIdentity)
                }
                reads.record(.codex)
                let now = Date()
                return QuotaReading(
                    fetchedAt: now,
                    windows: [
                        QuotaWindow(minutes: 300, remaining: 72, resetsAt: now.addingTimeInterval(7200)),
                        QuotaWindow(minutes: 10080, remaining: 46, resetsAt: now.addingTimeInterval(86400)),
                    ],
                    resetCredits: .init(availableCount: 1), resetCountOnlyFingerprint: "test-account")
            },
            readClaude: {
                reads.record(.claude)
                return claude.get()
            },
            redeem: { mock.submit($0, isRetry: $1) })
        let initialLayout: MenuBarLayout = UsageProvider.detected().count > 1 ? .both : .percentage
        precondition(controller.menuLayout == initialLayout)
        precondition(controller.percentageMode == .remaining)
        precondition(!controller.detailsExpanded)
        preferences.set(["details"], forKey: "expandedDashboardSections")
        precondition(AppDelegate(defaults: preferences).detailsExpanded)
        preferences.set(["resets", "tokens"], forKey: "expandedDashboardSections")
        precondition(!AppDelegate(defaults: preferences).detailsExpanded)
        preferences.removeObject(forKey: "expandedDashboardSections")
        app.setActivationPolicy(.accessory)
        app.delegate = controller
        let deadline = Date().addingTimeInterval(300)
        var step = Step.startingCombined
        var checkedBothDetails = false
        let refreshDoubleClick = DispatchGroup()
        _ = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { _ in
            MainActor.assumeIsolated {
                let preferences = UserDefaults(suiteName: suite)!
                if Date() > deadline {
                    fputs("The live dropdown check timed out while \(step).\n", stderr)
                    exit(1)
                }
                guard let item = controller.item, let button = item.button else { return }
                if case .waitingForStress(_, _, let started) = step {
                    precondition(
                        Date().timeIntervalSince(started) < 10,
                        "The provider refresh burst did not settle within ten seconds.")
                }
                if case .startingCombined = step {
                    precondition(
                        !controller.dropdown.isVisible && !controller.dashboard.rootView.isPresented,
                        "A new process must keep its dashboard inactive until the first open.")
                    precondition(controller.provider == .claude)
                    if initialLayout == .percentage {
                        precondition(button.image == nil && button.title == "–%")
                        button.performClick(nil)
                        precondition(controller.dropdown.isVisible)
                        controller.dashboard.rootView.selectLayout(.both)
                        precondition(controller.dropdown.isVisible)
                        button.performClick(nil)
                    }
                    precondition(controller.menuLayout == .both && !controller.dropdown.isVisible)
                    step = .checkingCombinedEmpty
                    return
                }
                if case .checkingCombinedEmpty = step {
                    let label = checkCombinedButton(item, button: button)
                    guard label.contains("Codex ·"), label.contains("Current Claude limits unavailable") else { return }
                    precondition(controller.provider == .claude && !controller.dropdown.isVisible)
                    let point = combinedPoint(.claude, in: button, percentage: true, title: "–%")
                    postStatusClick(at: point, button: button, app: app)
                    step = .checkingUnavailableClick
                    return
                }
                if case .checkingUnavailableClick = step {
                    precondition(controller.provider == .claude)
                    precondition(
                        controller.dropdown.isVisible && controller.dashboard.rootView.display.provider == .claude,
                        "Expected open Claude panel, visible=\(controller.dropdown.isVisible), button=\(String(describing: button.window?.frame)), screen=\(String(describing: button.window?.screen?.frame))"
                    )
                    precondition(controller.percentageMode == .remaining)
                    controller.handleClick(on: button, at: combinedPoint(.claude, in: button))
                    precondition(!controller.dropdown.isVisible)
                    postStatusClick(
                        at: combinedPoint(.claude, in: button, percentage: true, title: "–%"),
                        button: button, app: app, secondary: true)
                    step = .checkingUnavailableSecondaryClick
                    return
                }
                if case .checkingUnavailableSecondaryClick = step {
                    precondition(controller.dropdown.isVisible && controller.provider == .claude)
                    precondition(controller.percentageMode == .remaining)
                    postCombinedClick(.codex, button: button, app: app)
                    step = .checkingPostedCodexClick
                    return
                }
                if case .checkingPostedCodexClick = step {
                    precondition(
                        controller.dropdown.isVisible && controller.dashboard.rootView.display.provider == .codex)
                    controller.handleClick(on: button, at: combinedPoint(.codex, in: button))
                    precondition(!controller.dropdown.isVisible)
                    button.performClick(nil)
                    precondition(
                        controller.dropdown.isVisible && controller.dashboard.rootView.display.provider == .codex)
                    claude.populate()
                    controller.dashboard.rootView.refresh()
                    step = .checkingCombinedUpdated
                    return
                }
                if case .checkingCombinedUpdated = step {
                    let label = checkCombinedButton(item, button: button)
                    guard label.contains("Claude · 5-hour limit, 84%"),
                        !controller.dashboard.rootView.display.refreshing
                    else { return }
                    precondition(controller.provider == .codex && controller.dropdown.isVisible)
                    checkSummaryProviders(controller, expected: [.codex, .claude])
                    if !checkedBothDetails {
                        checkBothSummaries(controller, detailsVisible: false)
                        if useFixtures {
                            checkProviderAccessibility(in: controller.dropdown)
                            checkHistoryAccessibility()
                        }
                        if let path = CommandLine.arguments.dropFirst(5).first,
                            let content = controller.dropdown.contentView
                        {
                            capture(content, at: path)
                        }
                        checkedBothDetails = true
                        if useFixtures {
                            checkCopyExpandedUsage(controller)
                        } else {
                            controller.dashboard.rootView.setDetailsExpanded(true)
                        }
                        controller.dashboard.rootView.selectProvider(.claude)
                        step = .pickingCodexDetails
                        return
                    }
                    let badgeImage = button.image
                    controller.dashboard.rootView.cancelReset()
                    precondition(badgeImage != nil && button.image === badgeImage)
                    for (offset, appearance) in [NSAppearance.Name.aqua, .darkAqua].enumerated() {
                        if let path = CommandLine.arguments.dropFirst(3 + offset).first {
                            let original = button.appearance
                            button.appearance = NSAppearance(named: appearance)
                            capture(button, at: path)
                            button.appearance = original
                        }
                    }
                    let original = controller.dashboard.rootView.display
                    precondition(original.limitingWindow != nil)
                    controller.handleClick(on: button, at: combinedPoint(.codex, in: button))
                    precondition(!controller.dropdown.isVisible)
                    postStatusClick(
                        at: combinedPoint(
                            .codex, in: button, percentage: true,
                            title: shownPercentage(.remaining, original: original)),
                        button: button, app: app)
                    step = .checkingCombinedPrimaryOpened(original)
                    return
                }
                if case .pickingCodexDetails = step {
                    clickDetailsProvider(.codex, in: controller.dropdown, app: app)
                    step = .checkingBothDetails
                    return
                }
                if case .checkingBothDetails = step {
                    let view = controller.dashboard.rootView
                    guard !view.countingTokens, !view.display.refreshing else { return }
                    checkBothSummaries(controller, detailsVisible: true)
                    precondition(controller.dashboard.rootView.display.provider == .codex)
                    if useFixtures {
                        precondition(view.canUseReset)
                        checkReportFooter(view.display, in: controller.dropdown)
                    }
                    if let path = CommandLine.arguments.dropFirst(6).first,
                        let content = controller.dropdown.contentView
                    {
                        capture(content, at: path)
                    }
                    checkGlobalClicks(on: button, dropdown: controller.dropdown)
                    precondition(!controller.dropdown.isVisible && !controller.dashboard.rootView.isPresented)
                    postCombinedClick(.claude, button: button, app: app)
                    step = .checkingReopenedDetails(.codex, afterBadgeDismissal: false)
                    return
                }
                if case .checkingRefreshDoubleClick = step {
                    guard refreshDoubleClick.wait(timeout: .now()) == .success else { return }
                    sendKey("\u{1b}", code: 53, to: controller.dropdown, in: app)
                    precondition(!controller.dropdown.isVisible && !controller.dashboard.rootView.isPresented)
                    postCombinedClick(.codex, button: button, app: app)
                    step = .checkingReopenedDetails(.claude, afterBadgeDismissal: false)
                    return
                }
                if case .checkingBothClaudeDetails = step {
                    let view = controller.dashboard.rootView
                    guard !view.countingTokens, !view.display.refreshing else { return }
                    checkBothSummaries(controller, detailsVisible: true)
                    precondition(controller.dashboard.rootView.display.provider == .claude)
                    precondition(!controller.dashboard.rootView.canUseReset)
                    if useFixtures { checkReportFooter(view.display, in: controller.dropdown) }
                    precondition(controller.dashboard.rootView.display.limitingWindow?.remaining == 52)
                    if let path = CommandLine.arguments.dropFirst(7).first,
                        let content = controller.dropdown.contentView
                    {
                        capture(content, at: path)
                    }
                    step = .checkingRefreshDoubleClick
                    if useFixtures {
                        refreshDoubleClick.enter()
                        Task { @MainActor in
                            await checkRefreshDoubleClick(controller, button: button, reads: reads, app: app)
                            refreshDoubleClick.leave()
                        }
                    }
                    return
                }
                if case .checkingOppositeBadgeClosed(let expected) = step {
                    precondition(!controller.dropdown.isVisible && !controller.dashboard.rootView.isPresented)
                    precondition(controller.provider == expected)
                    postCombinedClick(expected == .codex ? .claude : .codex, button: button, app: app)
                    step = .checkingReopenedDetails(expected, afterBadgeDismissal: true)
                    return
                }
                if case .checkingReopenedDetails(let expected, let afterBadgeDismissal) = step {
                    let view = controller.dashboard.rootView
                    precondition(controller.dropdown.isVisible && view.isPresented && view.detailsExpanded)
                    precondition(
                        view.display.provider == expected,
                        "Reopened expanded Details expected \(expected.name), displayed \(view.display.provider.name).")
                    let expectedButton = detailsProviderButton(expected, in: controller.dropdown)
                    let otherButton = detailsProviderButton(
                        expected == .codex ? .claude : .codex, in: controller.dropdown)
                    precondition(
                        expectedButton.isAccessibilitySelected?() == true
                            && otherButton.isAccessibilitySelected?() != true,
                        "Reopened Details must expose the selected provider.")
                    guard !view.countingTokens, !view.display.refreshing,
                        let summary = view.summaries.first(where: { $0.display.provider == expected })
                    else { return }
                    precondition(view.display.windows == summary.display.windows && view.tokens == summary.tokens)
                    checkContentFits(controller.dashboard, in: controller.dropdown)
                    if useFixtures { precondition(view.canUseReset == (expected == .codex)) }
                    let restored = AppDelegate(defaults: preferences)
                    precondition(restored.detailsExpanded && restored.provider == expected)
                    if !afterBadgeDismissal {
                        postCombinedClick(expected == .codex ? .claude : .codex, button: button, app: app)
                        step = .checkingOppositeBadgeClosed(expected)
                        return
                    }
                    if expected == .codex {
                        clickDetailsProvider(.claude, in: controller.dropdown, app: app)
                        step = .checkingBothClaudeDetails
                        return
                    }
                    view.selectProvider(.codex)
                    controller.dashboard.rootView.setDetailsExpanded(false)
                    print(
                        "Expanded Codex and Claude Details each reopened on their selected provider after an opposite-badge click."
                    )
                    step = .checkingCombinedUpdated
                    return
                }
                if case .checkingCombinedPrimaryOpened(let original) = step {
                    checkPercentageMode(
                        .remaining, controller: controller, preferences: preferences, original: original)
                    postStatusClick(
                        at: combinedPoint(.claude, in: button, percentage: true),
                        button: button, app: app, secondary: true)
                    step = .checkingCombinedUsed(original)
                    return
                }
                if case .checkingCombinedUsed(let original) = step {
                    checkPercentageMode(.used, controller: controller, preferences: preferences, original: original)
                    let label = checkCombinedButton(item, button: button)
                    let used = shownPercentage(.used, original: original)
                    precondition(label.contains("Claude · 5-hour limit, 16% used"))
                    checkReadout(.used, original: original, in: label)
                    let point = combinedPoint(.codex, in: button, percentage: true, title: used)
                    postStatusClick(at: point, button: button, app: app)
                    step = .checkingCombinedPrimaryClosed(original)
                    return
                }
                if case .checkingCombinedPrimaryClosed(let original) = step {
                    precondition(!controller.dropdown.isVisible && controller.provider == .codex)
                    precondition(controller.percentageMode == .used)
                    let point = combinedPoint(
                        .codex, in: button, percentage: true, title: shownPercentage(.used, original: original))
                    postStatusClick(at: point, button: button, app: app, secondary: true)
                    step = .checkingCombinedRemainingClosed(original)
                    return
                }
                if case .checkingCombinedRemainingClosed(let original) = step {
                    precondition(!controller.dropdown.isVisible && controller.provider == .codex)
                    precondition(controller.percentageMode == .remaining)
                    let label = checkCombinedButton(item, button: button)
                    precondition(label.contains("Claude · 5-hour limit, 84% remaining"))
                    checkReadout(.remaining, original: original, in: label)
                    button.performClick(nil)
                    checkPercentageMode(
                        .remaining, controller: controller, preferences: preferences, original: original)
                    controller.dashboard.rootView.selectPercentageMode(.used)
                    checkPercentageMode(.used, controller: controller, preferences: preferences, original: original)
                    controller.dashboard.rootView.selectPercentageMode(.remaining)
                    checkPercentageMode(
                        .remaining, controller: controller, preferences: preferences, original: original)
                    postCombinedClick(.claude, button: button, app: app)
                    step = .checkingPostedClaudeClick
                    return
                }
                if case .checkingPostedClaudeClick = step {
                    precondition(
                        controller.dropdown.isVisible && controller.dashboard.rootView.display.provider == .claude)
                    controller.handleClick(on: button, at: combinedPoint(.claude, in: button))
                    precondition(!controller.dropdown.isVisible)
                    let padding = NSPoint(x: button.bounds.minX + 1, y: button.bounds.midY)
                    controller.handleClick(on: button, at: padding)
                    precondition(
                        controller.dropdown.isVisible && controller.dashboard.rootView.display.provider == .codex)
                    checkContentFits(controller.dashboard, in: controller.dropdown)
                    controller.dashboard.rootView.selectLayout(.logo)
                    precondition(controller.dropdown.isVisible && controller.dashboard.rootView.menuLayout == .logo)
                    precondition(
                        button.title.hasSuffix("% left") && button.image?.isTemplate == true
                            && button.imagePosition == .imageLeading)
                    precondition(AppDelegate(defaults: preferences).menuLayout == .logo)
                    step = .waitingForLogo
                    return
                }
                if case .waitingForLogo = step {
                    let original = controller.dashboard.rootView.display
                    guard !original.refreshing else { return }
                    postStatusClick(at: titleCenter(in: button), button: button, app: app)
                    step = .checkingLogoPercentageClosed(original)
                    return
                }
                if case .checkingLogoPercentageClosed(let original) = step {
                    precondition(!controller.dropdown.isVisible && controller.provider == .codex)
                    precondition(controller.percentageMode == .remaining)
                    checkSingleReadout(.remaining, original: original, button: button)
                    postStatusClick(at: titleCenter(in: button), button: button, app: app, secondary: true)
                    step = .checkingLogoUsedClosed(original)
                    return
                }
                if case .checkingLogoUsedClosed(let original) = step {
                    precondition(!controller.dropdown.isVisible && controller.provider == .codex)
                    precondition(controller.percentageMode == .used)
                    checkSingleReadout(.used, original: original, button: button)
                    guard let imageRect = button.cell?.imageRect(forBounds: button.bounds), !imageRect.isEmpty else {
                        preconditionFailure("The logo and percentage status button needs an image rect.")
                    }
                    controller.handleClick(on: button, at: NSPoint(x: imageRect.midX, y: imageRect.midY))
                    checkPercentageMode(.used, controller: controller, preferences: preferences, original: original)
                    controller.dashboard.rootView.selectPercentageMode(.remaining)
                    controller.dashboard.rootView.selectLayout(.both)
                    precondition(controller.dropdown.isVisible && controller.dashboard.rootView.menuLayout == .both)
                    precondition(AppDelegate(defaults: preferences).menuLayout == .both)
                    controller.dashboard.rootView.selectLayout(.percentage)
                    precondition(
                        controller.dropdown.isVisible && controller.dashboard.rootView.menuLayout == .percentage)
                    precondition(
                        button.title.hasSuffix("% left") && button.image == nil && button.imagePosition == .noImage)
                    precondition(AppDelegate(defaults: preferences).menuLayout == .percentage)
                    button.performClick(nil)
                    precondition(!controller.dropdown.isVisible)
                    postStatusClick(at: titleCenter(in: button), button: button, app: app)
                    step = .checkingPercentagePrimaryOpened(original)
                    return
                }
                if case .checkingPercentagePrimaryOpened(let original) = step {
                    checkPercentageMode(
                        .remaining, controller: controller, preferences: preferences, original: original)
                    checkSingleReadout(.remaining, original: original, button: button)
                    postStatusClick(at: titleCenter(in: button), button: button, app: app, secondary: true)
                    step = .checkingPercentageSecondaryUsed(original)
                    return
                }
                if case .checkingPercentageSecondaryUsed(let original) = step {
                    precondition(button.title == shownPercentage(.used, original: original) + " used")
                    checkPercentageMode(.used, controller: controller, preferences: preferences, original: original)
                    checkSingleReadout(.used, original: original, button: button)
                    postStatusClick(at: titleCenter(in: button), button: button, app: app, modifiers: .control)
                    step = .checkingPercentageControlRemaining(original)
                    return
                }
                if case .checkingPercentageControlRemaining(let original) = step {
                    checkPercentageMode(
                        .remaining, controller: controller, preferences: preferences, original: original)
                    checkSingleReadout(.remaining, original: original, button: button)
                    button.performClick(nil)
                    precondition(!controller.dropdown.isVisible)
                    postStatusClick(at: titleCenter(in: button), button: button, app: app, secondary: true)
                    step = .checkingPercentageSecondaryClosed(original)
                    return
                }
                if case .checkingPercentageSecondaryClosed(let original) = step {
                    precondition(!controller.dropdown.isVisible && controller.provider == .codex)
                    precondition(controller.percentageMode == .used)
                    checkSingleReadout(.used, original: original, button: button)
                    button.performClick(nil)
                    checkPercentageMode(.used, controller: controller, preferences: preferences, original: original)
                    controller.dashboard.rootView.selectPercentageMode(.remaining)
                    checkPercentageMode(
                        .remaining, controller: controller, preferences: preferences, original: original)
                    checkSingleReadout(.remaining, original: original, button: button)
                    button.performClick(nil)
                    precondition(!controller.dropdown.isVisible)
                    precondition(button.title == shownPercentage(.remaining, original: original) + " left")
                    step = .waitingForModeFeedbackExpiry(original, Date())
                    return
                }
                if case .waitingForModeFeedbackExpiry(let original, let start) = step {
                    let elapsed = Date().timeIntervalSince(start)
                    if elapsed < 0.8 {
                        precondition(button.title == shownPercentage(.remaining, original: original) + " left")
                    }
                    guard elapsed > 1.1 else { return }
                    precondition(button.title == shownPercentage(.remaining, original: original))
                    checkProviderSelection(controller, preferences: preferences, button: button)
                    claude.clear()
                    print(
                        "Live menu layouts, both background readings, native status width, accessibility label, mouse regions, keyboard path, and saved layout passed."
                    )
                    print(
                        "Primary clicks opened and closed details without changing percentages. Secondary and Control-clicks toggled saved mode while preserving dropdown visibility and quota data."
                    )
                    step = .opening
                    return
                }
                switch step {
                case .checkingAnchorAfterLayout, .waitingForStress, .checkingSettingsPreference, .checkingMenuBarTab,
                    .checkingSettingsTab,
                    .checkingHelpOpened,
                    .checkingHelpBack,
                    .checkingHelpEscape, .checkingHelpEscapeReturn, .checkingSettingsBack, .checkingSettingsEscape,
                    .checkingSettingsEscapeReturn, .checkingSettingsDismissal, .checkingUsagePanel:
                    // Changing the settings picker temporarily adds "left" or "used" to the status title.
                    break
                default:
                    guard !button.title.isEmpty else { return }
                    precondition(item.isVisible && button.window != nil && button.image == nil)
                    precondition((button.title.last == "%" || button.title == "···") && !button.title.contains(" "))
                }
                if case .opening = step {
                    guard button.title != "–%", button.title != "···", controller.tokenTotals != nil else { return }
                    print("The percentage-only status item is attached.")
                    button.performClick(nil)
                    let host = controller.dashboard!
                    host.rootView.selectProvider(.claude)
                    host.rootView.selectProvider(.codex)
                    precondition(button.accessibilityLabel()?.contains("Codex") == true)
                    host.rootView.selectProvider(.claude)
                    step = .waitingForClaude
                    return
                }
                if case .waitingForClaude = step {
                    let view = controller.dashboard.rootView
                    guard !view.display.refreshing, !view.countingTokens else { return }
                    precondition(view.display.provider == .claude && button.title == "–%")
                    precondition(view.failure == nil && !view.canUseReset && view.resetNotice == nil)
                    precondition(
                        button.accessibilityLabel()?.contains("Claude") == true
                            && preferences.string(forKey: "selectedProvider") == "claude")
                    precondition(AppDelegate(defaults: preferences).provider == .claude)
                    view.prepareReset()
                    view.confirmReset()
                    precondition(mock.count == 0 && controller.dashboard.rootView.resetPhase == .ready)
                    if let totals = view.tokens {
                        precondition(
                            totals.allTime >= totals.month && totals.month >= totals.week && totals.week >= totals.today
                        )

                    } else {
                        precondition(view.tokenFailure != nil)
                    }
                    checkContentFits(controller.dashboard, in: controller.dropdown)
                    if let path = CommandLine.arguments.dropFirst(2).first,
                        let content = controller.dropdown.contentView
                    {
                        capture(content, at: path)
                    }
                    claude.populate()
                    view.refresh()
                    step = .checkingClaudeQuota
                    return
                }
                if case .checkingClaudeQuota = step {
                    let view = controller.dashboard.rootView
                    guard !view.display.refreshing, !view.countingTokens else { return }
                    precondition(view.display.windows.count == 2 && button.title == "84%")
                    checkMenuBarContrast(controller, button: button) { increaseContrast = $0 }
                    precondition(view.display.windows.first { $0.minutes == 10_080 }?.remaining == 52)
                    precondition(button.accessibilityLabel()?.contains("Claude · 5-hour limit, 84%") == true)
                    checkContentFits(controller.dashboard, in: controller.dropdown)
                    precondition(!view.detailsExpanded)
                    view.setDetailsExpanded(true)
                    view.selectProvider(.codex)
                    precondition(controller.dashboard.rootView.detailsExpanded)
                    precondition(AppDelegate(defaults: preferences).detailsExpanded)
                    controller.dashboard.rootView.setDetailsExpanded(false)
                    precondition(preferences.string(forKey: "selectedProvider") == "codex")
                    precondition(button.accessibilityLabel()?.contains("Codex") == true)
                    print(
                        "Provider switching, preference restoration, empty Claude state, fixture quota and reset isolation passed."
                    )
                    step = .inspecting
                    return
                }
                guard let totals = controller.tokenTotals else { return }
                precondition(
                    totals.allTime >= totals.month && totals.month >= totals.week && totals.week >= totals.today
                        && totals.today >= 0)

                guard let dropdown = controller.dropdown, dropdown.isVisible,
                    let host = controller.dashboard, let content = dropdown.contentView
                else {
                    fputs("The dropdown was not visible while \(step).\n", stderr)
                    exit(2)
                }
                let beforeRefresh: Date
                switch step {
                case .startingCombined, .checkingCombinedEmpty, .checkingUnavailableClick,
                    .checkingUnavailableSecondaryClick, .checkingPostedCodexClick,
                    .checkingCombinedUpdated, .pickingCodexDetails, .checkingBothDetails, .checkingBothClaudeDetails,
                    .checkingRefreshDoubleClick, .checkingReopenedDetails, .checkingOppositeBadgeClosed,
                    .checkingCombinedPrimaryOpened, .checkingCombinedUsed,
                    .checkingCombinedPrimaryClosed,
                    .checkingCombinedRemainingClosed, .checkingPostedClaudeClick, .waitingForLogo,
                    .checkingLogoPercentageClosed,
                    .checkingLogoUsedClosed, .checkingPercentagePrimaryOpened, .checkingPercentageSecondaryUsed,
                    .checkingPercentageControlRemaining, .checkingPercentageSecondaryClosed,
                    .waitingForModeFeedbackExpiry, .opening,
                    .waitingForClaude, .checkingClaudeQuota:
                    preconditionFailure("The live check has not opened the dropdown.")
                case .inspecting, .checkingAnchorAfterLayout:
                    guard host.rootView.display.reading != nil, !host.rootView.display.refreshing,
                        !host.rootView.countingTokens
                    else { return }
                    if case .inspecting = step, useFixtures {
                        host.rootView.selectLayout(.logo)
                        step = .checkingAnchorAfterLayout
                        return
                    }
                    if case .checkingAnchorAfterLayout = step {
                        checkPanelAnchor(dropdown, under: button)
                        host.rootView.selectLayout(.percentage)
                    }
                    precondition(
                        !dropdown.styleMask.contains(.titled) && dropdown.styleMask.contains(.nonactivatingPanel))
                    precondition(!host.rootView.detailsExpanded)
                    checkContentFits(host, in: dropdown)
                    step = .checkingDetailsClick(dropdown.frame)
                    // Click the Details label on the same compact footer row as Refresh and Settings.
                    let point = content.convert(NSPoint(x: 48, y: 23), to: nil)
                    postClick(at: point, in: dropdown, app: app)
                    return
                case .checkingDetailsClick(let compactFrame):
                    guard !host.rootView.display.refreshing, !host.rootView.countingTokens else { return }
                    precondition(host.rootView.detailsExpanded)
                    checkDisclosureSizing(host, compact: compactFrame, in: dropdown, under: button)
                    precondition(AppDelegate(defaults: preferences).detailsExpanded)

                    if let path = CommandLine.arguments.dropFirst().first {
                        capture(content, at: path)
                    }
                    print(
                        "Status button opened the live quota dropdown (\(Int(content.bounds.width)) x \(Int(content.bounds.height)))."
                    )
                    if useFixtures {
                        clickSettingsGear(in: content, panel: dropdown, app: app)
                        step = .checkingSettingsOpened(dropdown)
                    } else {
                        step = .checkingUsagePanel
                    }
                    return
                case .checkingSettingsOpened(let originalPanel):
                    precondition(dropdown === originalPanel && host.rootView.page == .settings)
                    checkDropdownAppearance(controller)
                    precondition(content.subviews.contains { $0 is NSHostingView<AnyView> && $0.isHidden })
                    checkSettingsPresentation(host, in: dropdown)
                    let settingsViews = descendants(of: content)
                    checkPageViewport(host, in: dropdown)
                    let originalMode = controller.percentageMode
                    clickPercentageMode(originalMode.toggled, in: settingsViews, panel: dropdown, app: app)
                    step = .checkingSettingsPreference(originalPanel, originalMode)
                    return
                case .checkingSettingsPreference(let originalPanel, let originalMode):
                    precondition(dropdown === originalPanel && host.rootView.page == .settings)
                    precondition(controller.percentageMode != originalMode)
                    precondition(AppDelegate(defaults: preferences).percentageMode == controller.percentageMode)
                    precondition(host.rootView.settingsTab == .dropdown, "Settings should open on its first tab.")
                    // A keyboard user who picks a tab should stay on the tabs.
                    precondition(dropdown.makeFirstResponder(settingsTabs(in: descendants(of: content))))
                    precondition(dropdown.settingsTabsHaveFocus)
                    clickSettingsTab(.menuBar, in: descendants(of: content), panel: dropdown, app: app)
                    step = .checkingMenuBarTab(originalPanel)
                    return
                case .checkingMenuBarTab(let originalPanel):
                    precondition(dropdown === originalPanel && host.rootView.page == .settings)
                    precondition(host.rootView.settingsTab == .menuBar, "The Menu Bar tab should be selected.")
                    precondition(dropdown.settingsTabsHaveFocus, "Switching tabs should keep focus on the tabs.")
                    checkSettingsPresentation(host, in: dropdown)
                    checkPageViewport(host, in: dropdown)
                    clickSettingsTab(.more, in: descendants(of: content), panel: dropdown, app: app)
                    step = .checkingSettingsTab(originalPanel)
                    return
                case .checkingSettingsTab(let originalPanel):
                    precondition(dropdown === originalPanel && host.rootView.page == .settings)
                    precondition(host.rootView.settingsTab == .more, "The More tab should be selected.")
                    precondition(dropdown.settingsTabsHaveFocus, "Switching tabs should keep focus on the tabs.")
                    checkSettingsPresentation(host, in: dropdown)
                    checkPageViewport(host, in: dropdown)
                    // Help sits in the footer of every tab, so this also checks the panel refit to the new tab.
                    clickHelp(in: dropdown, app: app)
                    step = .checkingHelpOpened(originalPanel)
                    return
                case .checkingHelpOpened(let originalPanel):
                    precondition(dropdown === originalPanel && host.rootView.page == .help)
                    precondition(!app.windows.contains { $0.title == "QuotaBar Help" && $0.isVisible })
                    precondition(content.subviews.contains { $0 is NSHostingView<AnyView> && $0.isHidden })
                    host.view.layoutSubtreeIfNeeded()
                    checkPageViewport(host, in: dropdown)
                    clickPageBack(in: dropdown, app: app)
                    step = .checkingHelpBack(originalPanel)
                    return
                case .checkingHelpBack(let originalPanel):
                    precondition(dropdown === originalPanel && host.rootView.page == .settings)
                    precondition(host.rootView.settingsTab == .more, "Returning from Help should keep the tab.")
                    checkSettingsPresentation(host, in: dropdown)
                    clickHelp(in: dropdown, app: app)
                    step = .checkingHelpEscape(originalPanel)
                    return
                case .checkingHelpEscape(let originalPanel):
                    precondition(dropdown === originalPanel && host.rootView.page == .help)
                    sendKey("\u{1b}", code: 53, repeats: 2, to: dropdown, in: app)
                    step = .checkingHelpEscapeReturn(originalPanel)
                    return
                case .checkingHelpEscapeReturn(let originalPanel):
                    precondition(dropdown === originalPanel && host.rootView.page == .settings)
                    print("Help fit inside the dropdown. Back and Escape each returned to Settings in the same panel.")
                    clickPageBack(in: dropdown, app: app)
                    step = .checkingSettingsBack(originalPanel)
                    return
                case .checkingSettingsBack(let originalPanel):
                    precondition(dropdown === originalPanel)
                    checkRestoredUsage(host, in: dropdown)
                    clickSettingsGear(in: content, panel: dropdown, app: app)
                    step = .checkingSettingsEscape(originalPanel)
                    return
                case .checkingSettingsEscape(let originalPanel):
                    precondition(dropdown === originalPanel && host.rootView.page == .settings)
                    sendKey("\u{1b}", code: 53, to: dropdown, in: app)
                    precondition(dropdown.isVisible && host.rootView.page == .usage)
                    step = .checkingSettingsEscapeReturn(originalPanel)
                    return
                case .checkingSettingsEscapeReturn(let originalPanel):
                    precondition(dropdown === originalPanel)
                    checkRestoredUsage(host, in: dropdown)
                    clickSettingsGear(in: content, panel: dropdown, app: app)
                    step = .checkingSettingsDismissal(originalPanel)
                    return
                case .checkingSettingsDismissal(let originalPanel):
                    precondition(dropdown === originalPanel && host.rootView.page == .settings)
                    button.performClick(nil)
                    precondition(!dropdown.isVisible)
                    button.performClick(nil)
                    precondition(controller.dropdown === originalPanel && dropdown.isVisible)
                    checkRestoredUsage(host, in: dropdown)
                    precondition(
                        host.rootView.settingsTab == .dropdown, "Reopening should return Settings to Dropdown.")
                    host.rootView.selectPercentageMode(.remaining)
                    print(
                        "Settings saved a preference. Back, Escape, and reopening restored limits and Details in the same panel."
                    )
                    step = .checkingUsagePanel
                    return
                case .checkingUsagePanel:
                    guard button.title.last == "%", let reading = host.rootView.display.reading,
                        !host.rootView.display.refreshing,
                        !host.rootView.countingTokens
                    else { return }
                    button.performClick(nil)
                    precondition(!dropdown.isVisible && !host.rootView.isPresented)
                    button.performClick(nil)
                    precondition(dropdown.isVisible && host.rootView.isPresented)
                    precondition(host.rootView.detailsExpanded)
                    print("Status button closed and reopened the dropdown.")
                    sendOutsideClick(in: app)
                    precondition(!dropdown.isVisible)
                    button.performClick(nil)
                    precondition(dropdown.isVisible)
                    print("Clicking another test window dismissed the dropdown.")
                    precondition(!useFixtures || host.rootView.canUseReset)
                    if host.rootView.canUseReset {
                        let frame = dropdown.frame
                        host.rootView.prepareReset()
                        precondition(host.rootView.resetPhase == .confirming && mock.count == 0)
                        step = .checkingConfirmationFrame(frame)
                        return
                    }
                    sendKey("\u{1b}", code: 53, to: dropdown, in: app)
                    precondition(!dropdown.isVisible)
                    button.performClick(nil)
                    precondition(dropdown.isVisible)
                    host.rootView.setDetailsExpanded(false)
                    beforeRefresh = reading.fetchedAt
                case .checkingConfirmationFrame(let originalFrame):
                    checkContentFits(host, in: dropdown)
                    precondition(dropdown.frame.height > originalFrame.height)
                    precondition(abs(dropdown.frame.maxY - originalFrame.maxY) <= 1)
                    let prepareWhileExpanded = host.rootView.prepareReset
                    let confirmWhileExpanded = host.rootView.confirmReset
                    host.rootView.setDetailsExpanded(false)
                    prepareWhileExpanded()
                    confirmWhileExpanded()
                    precondition(host.rootView.resetPhase == .ready && mock.count == 0)
                    precondition(!host.rootView.detailsExpanded)
                    checkContentFits(host, in: dropdown)
                    host.rootView.setDetailsExpanded(true)
                    precondition(host.rootView.resetPhase == .ready)
                    print("Collapsing Details canceled confirmation without issuing a claim.")
                    host.rootView.prepareReset()
                    precondition(host.rootView.resetPhase == .confirming && mock.count == 0)
                    let priorConfirmation = host.rootView
                    priorConfirmation.cancelReset()
                    precondition(host.rootView.resetPhase == .ready && mock.count == 0)
                    host.rootView.prepareReset()
                    precondition(host.rootView.resetPhase == .confirming && mock.count == 0)
                    priorConfirmation.confirmReset()
                    precondition(host.rootView.resetPhase == .confirming && mock.count == 0)
                    priorConfirmation.cancelReset()
                    precondition(host.rootView.resetPhase == .confirming && mock.count == 0)
                    sendKey("\u{1b}", code: 53, to: dropdown, in: app)
                    precondition(!dropdown.isVisible && mock.count == 0)
                    button.performClick(nil)
                    precondition(dropdown.isVisible && host.rootView.resetPhase == .ready && mock.count == 0)
                    print("Confirmation grew downward and Escape dismissed it without issuing a claim.")
                    host.rootView.setDetailsExpanded(false)
                    guard let reading = host.rootView.display.reading else { exit(7) }
                    beforeRefresh = reading.fetchedAt
                case .waitingForRefresh(let previousReading):
                    guard !host.rootView.display.refreshing, !host.rootView.countingTokens else { return }
                    precondition((host.rootView.display.reading?.fetchedAt ?? .distantPast) > previousReading)
                    precondition(!host.rootView.detailsExpanded)
                    print("Command-R refreshed the quota while Details was collapsed.")
                    host.rootView.setDetailsExpanded(true)
                    if useFixtures {
                        host.rootView.prepareReset()
                        precondition(host.rootView.resetPhase == .confirming)
                        let expiredConfirmation = host.rootView.confirmReset
                        controller.networkChanged(available: false)
                        precondition(host.rootView.resetPhase == .ready)
                        controller.networkChanged(available: true)
                        expiredConfirmation()
                        precondition(resetStore.phase == .ready && mock.count == 0)
                    }
                    step = .waitingToConfirmReset
                    return
                case .waitingToConfirmReset:
                    guard !host.rootView.display.refreshing else { return }
                    precondition(!useFixtures || host.rootView.canUseReset)
                    if host.rootView.canUseReset {
                        host.rootView.prepareReset()
                        precondition(host.rootView.resetPhase == .confirming && mock.count == 0)
                        let confirm = host.rootView.confirmReset
                        confirm()
                        confirm()
                        if useFixtures {
                            controller.networkChanged(available: false)
                            step = .waitingForOfflineReset
                        } else {
                            step = .waitingForMock
                        }
                        return
                    }
                    finish(dropdown: dropdown, scratch: scratch, preferencesSuite: suite, app: app)
                    return
                case .waitingForOfflineReset:
                    guard resetStore.phase != .submitting else { return }
                    precondition(host.rootView.resetPhase == .ready && host.rootView.resetNotice == "Reset applied.")
                    precondition(mock.count == 1)
                    print("The open dropdown showed the completed synthetic reset while offline.")
                    controller.networkChanged(available: true)
                    step = .waitingForMock
                    return
                case .waitingForMock:
                    guard host.rootView.resetPhase == .ready, !host.rootView.display.refreshing else { return }
                    precondition(host.rootView.resetNotice == "Reset applied." && mock.count == 1)
                    print(
                        "Confirmation, cancellation, one simulated redemption, double-click guard and refresh passed.")
                    if stress {
                        step = .startingStress
                        return
                    }
                    finish(dropdown: dropdown, scratch: scratch, preferencesSuite: suite, app: app)
                    return
                case .startingStress:
                    guard host.rootView.summaries.allSatisfy({ !$0.display.refreshing }),
                        !host.rootView.countingTokens
                    else { return }
                    let codexBefore = reads.count(.codex)
                    let claudeBefore = reads.count(.claude)
                    // Native clicks can run AppKit's event loop. Hold fixture responses so the requests overlap.
                    reads.holdResponses {
                        stressInteractions(controller, button: button, preferences: preferences, app: app)
                    }
                    precondition(mock.count == 1)
                    step = .waitingForStress(codexBefore, claudeBefore, Date())
                    return
                case .waitingForStress(let codexBefore, let claudeBefore, _):
                    guard
                        host.rootView.summaries.allSatisfy({ $0.display.hasCurrentPercentage && !$0.display.refreshing }
                        ),
                        !host.rootView.countingTokens
                    else { return }
                    let codexReads = reads.count(.codex) - codexBefore
                    let claudeReads = reads.count(.claude) - claudeBefore
                    precondition((1...2).contains(codexReads), "Unexpected Codex reads: \(codexReads)")
                    precondition((1...2).contains(claudeReads), "Unexpected Claude reads: \(claudeReads)")
                    precondition(host.rootView.summaries.map(\.display.title) == ["46%", "52%"])
                    precondition(mock.count == 1 && host.rootView.resetPhase == .ready)
                    for _ in 0..<100 {
                        controller.handleClick(on: button, at: nil, secondaryClick: true)
                        precondition(controller.percentageMode == .used && dropdown.isVisible)
                        controller.handleClick(on: button, at: nil, secondaryClick: true)
                        precondition(controller.percentageMode == .remaining && dropdown.isVisible)
                    }
                    checkContentFits(host, in: dropdown)
                    let restored = AppDelegate(defaults: preferences)
                    precondition(restored.providerSelection == .both && restored.provider == .codex)
                    precondition(restored.menuLayout == .both && restored.percentageMode == .remaining)
                    precondition(!restored.detailsExpanded)
                    print(
                        "UI stress passed: 60 settings/provider/layout cycles, 200 secondary clicks, 121 overlapping refresh requests, fixed scroll bounds, saved preferences, \(codexReads) Codex reads and \(claudeReads) Claude reads."
                    )
                    finish(dropdown: dropdown, scratch: scratch, preferencesSuite: suite, app: app)
                    return
                }
                sendKey("r", code: 15, modifiers: .command, to: dropdown, in: app)
                step = .waitingForRefresh(beforeRefresh)
            }
        }
        withExtendedLifetime(controller) { app.run() }
    }

    @MainActor private static func checkRefreshDoubleClick(
        _ controller: AppDelegate, button: NSStatusBarButton, reads: FixtureReads, app: NSApplication
    ) async {
        let panel = controller.dropdown!
        let host = controller.dashboard!
        let image = button.image
        let width = button.bounds.width
        let tokens = host.rootView.summaries.map(\.tokens)
        let readsBefore = UsageProvider.allCases.map(reads.count)
        // Refresh is immediately left of Settings in the panel footer. Keep the pointer stationary.
        let screenPoint = panel.convertPoint(toScreen: NSPoint(x: panel.frame.width - 57, y: 23))
        reads.responses.enter()
        postClick(at: panel.convertPoint(fromScreen: screenPoint), in: panel, app: app)
        let deadline = Date().addingTimeInterval(5)
        while !host.rootView.summaries.allSatisfy({ $0.display.refreshing && !$0.countingTokens }) {
            precondition(Date() < deadline, "The first click must start a refresh while token scans finish.")
            try? await Task.sleep(for: .milliseconds(5))
        }
        precondition(button.image === image && button.bounds.width == width)
        var deliveredSecondMouseUp = false
        let monitor = NSEvent.addLocalMonitorForEvents(matching: .leftMouseUp) { event in
            if event.window === panel && event.clickCount == 2 { deliveredSecondMouseUp = true }
            return event
        }
        defer { if let monitor { NSEvent.removeMonitor(monitor) } }
        postClick(at: panel.convertPoint(fromScreen: screenPoint), in: panel, app: app, clickCount: 2)
        while !deliveredSecondMouseUp {
            precondition(Date() < deadline, "AppKit did not deliver the second refresh click.")
            try? await Task.sleep(for: .milliseconds(5))
        }
        precondition(
            button.image === image && button.bounds.width == width && button.window != nil,
            "A double-click on Refresh must keep the existing percentages in the status item.")
        precondition(host.rootView.summaries.allSatisfy { $0.display.hasCurrentPercentage })
        precondition(host.rootView.summaries.map(\.tokens) == tokens)
        precondition(panel.isVisible && host.rootView.detailsExpanded && host.rootView.display.provider == .claude)
        reads.responses.leave()
        while host.rootView.summaries.contains(where: { $0.display.refreshing || $0.countingTokens }) {
            precondition(Date() < deadline, "The double-click refresh did not settle.")
            try? await Task.sleep(for: .milliseconds(10))
        }
        precondition(UsageProvider.allCases.map(reads.count) == readsBefore.map { $0 + 2 })
        print("A native refresh double-click kept both percentage badges through the requested follow-up read.")
    }

    @MainActor private static func stressInteractions(
        _ controller: AppDelegate, button: NSStatusBarButton, preferences: UserDefaults, app: NSApplication
    ) {
        let host = controller.dashboard!
        let dropdown = controller.dropdown!
        for iteration in 0..<60 {
            let selection = ProviderSelection.allCases[iteration % ProviderSelection.allCases.count]
            host.rootView.selectProviderSelection(selection)
            precondition(controller.providerSelection == selection)
            let expectedProviders = selection.singleProvider.map { [$0] } ?? UsageProvider.allCases
            checkSummaryProviders(controller, expected: expectedProviders)
            if let single = selection.singleProvider {
                precondition(controller.provider == single && !controller.menuLayout.showsBoth)
                host.rootView.selectLayout(.both)
                host.rootView.selectLayout(.bothPercentage)
                precondition(!controller.menuLayout.showsBoth)
            } else {
                for provider in UsageProvider.allCases {
                    host.rootView.selectProvider(provider)
                    precondition(controller.provider == provider)
                }
                for layout in MenuBarLayout.allCases {
                    host.rootView.selectLayout(layout)
                    precondition(controller.menuLayout == layout)
                    precondition(preferences.string(forKey: "menuBarLayout") == layout.rawValue)
                }
            }
            for mode in PercentageMode.allCases {
                host.rootView.selectPercentageMode(mode)
                precondition(controller.percentageMode == mode)
                precondition(preferences.string(forKey: "percentageMode") == mode.rawValue)
            }
            for expanded in [true, false] {
                host.rootView.setDetailsExpanded(expanded)
                precondition(controller.detailsExpanded == expanded)
                checkContentFits(host, in: dropdown)
            }
            let modeBeforeClick = controller.percentageMode
            button.performClick(nil)
            precondition(!dropdown.isVisible && controller.percentageMode == modeBeforeClick)
            button.performClick(nil)
            precondition(dropdown.isVisible && controller.percentageMode == modeBeforeClick)
            host.rootView.refresh()
            sendKey("r", code: 15, modifiers: .command, to: dropdown, in: app)
            if let next = host.rootView.nextAutoRefresh {
                precondition((175...181).contains(next.timeIntervalSinceNow))
            } else {
                preconditionFailure("Refreshing must restart the countdown.")
            }
        }
        host.rootView.selectProviderSelection(.both)
        host.rootView.selectProvider(.codex)
        host.rootView.selectLayout(.both)
        host.rootView.selectPercentageMode(.remaining)
        host.rootView.setDetailsExpanded(false)
        host.rootView.refresh()
    }

    @MainActor private static func detailsProviderButton(_ provider: UsageProvider, in panel: NSPanel) -> AnyObject {
        // Querying the application role initializes SwiftUI’s accessibility tree before traversal.
        var appRole: CFTypeRef?
        _ = AXUIElementCopyAttributeValue(
            AXUIElementCreateApplication(getpid()), kAXRoleAttribute as CFString, &appRole)
        var buttons: [AnyObject] = []
        func visit(_ node: AnyObject) {
            if node.accessibilityIdentifier?() == "details-provider-\(provider.rawValue)" {
                buttons.append(node)
            }
            for child in node.accessibilityChildren?() ?? [] { visit(child as AnyObject) }
        }
        visit(panel)
        precondition(buttons.count == 1, "Expected one Details button for \(provider.name).")
        let button = buttons[0]
        precondition(button.accessibilityRole?() == .button && button.accessibilityLabel?() == provider.name)
        return button
    }

    @MainActor private static func clickDetailsProvider(
        _ provider: UsageProvider, in panel: NSPanel, app: NSApplication
    ) {
        let button = detailsProviderButton(provider, in: panel)
        guard let frame = button.accessibilityFrame?(), !frame.isEmpty, panel.frame.contains(frame) else {
            preconditionFailure("The Details button for \(provider.name) is outside the panel.")
        }
        let point = panel.convertPoint(fromScreen: NSPoint(x: frame.midX, y: frame.midY))
        postClick(at: point, in: panel, app: app)
    }

    @MainActor private static func checkCombinedButton(_ item: NSStatusItem, button: NSStatusBarButton) -> String {
        guard let image = button.image, let label = button.accessibilityLabel() else {
            preconditionFailure("The combined status button needs a template image and an accessibility label.")
        }
        precondition(item.isVisible && item.length == NSStatusItem.variableLength && button.window != nil)
        precondition(image.isTemplate && button.title.isEmpty && button.imagePosition == .imageOnly)
        precondition(button.bounds.width >= image.size.width && button.bounds.width <= image.size.width + 24)
        precondition(button.toolTip == nil && label.contains("Codex") && label.contains("Claude"))
        let help = button.accessibilityHelp() ?? ""
        precondition(help.contains("Settings") && help.contains(Dashboard.SettingsTab.dropdown.title))
        precondition(help.contains("Show Percentage As"))
        return label
    }

    @MainActor private static func checkPercentageMode(
        _ mode: PercentageMode, controller: AppDelegate, preferences: UserDefaults, original: QuotaDisplay,
        file: StaticString = #fileID, line: UInt = #line
    ) {
        precondition(
            controller.percentageMode == mode && controller.provider == original.provider,
            "Expected \(original.provider) in \(mode) mode, got \(controller.provider) in \(controller.percentageMode) mode.",
            file: file, line: line)
        precondition(controller.dropdown.isVisible, "Expected the dropdown to remain visible.", file: file, line: line)
        let display = controller.dashboard.rootView.display
        precondition(display.provider == original.provider && display.percentageMode == mode, file: file, line: line)
        precondition(
            display.reading?.fetchedAt == original.reading?.fetchedAt,
            "Changing display mode should preserve the last refresh timestamp.", file: file, line: line)
        precondition(
            display.reading?.windows == original.reading?.windows,
            "Changing display mode should preserve the original quota windows.", file: file, line: line)
        precondition(
            display.limitingWindow == original.limitingWindow,
            "Changing display mode should preserve the limiting window.", file: file, line: line)
        precondition(AppDelegate(defaults: preferences).percentageMode == mode, file: file, line: line)
    }

    @MainActor private static func checkProviderSelection(
        _ controller: AppDelegate, preferences: UserDefaults, button: NSStatusBarButton
    ) {
        button.performClick(nil)
        precondition(controller.dropdown.isVisible)
        controller.dashboard.rootView.selectProviderSelection(.codex)
        precondition(controller.providerSelection == .codex && controller.provider == .codex)
        precondition(!controller.menuLayout.showsBoth)
        precondition(controller.dashboard.rootView.providerSelection == .codex)
        checkSummaryProviders(controller, expected: [.codex])
        precondition(button.accessibilityLabel()?.contains("Codex") == true)
        precondition(button.accessibilityLabel()?.contains("Claude") == false)
        let savedCodex = AppDelegate(defaults: preferences)
        precondition(savedCodex.providerSelection == .codex && savedCodex.provider == .codex)
        precondition(!savedCodex.menuLayout.showsBoth)
        controller.dashboard.rootView.setDetailsExpanded(true)
        checkSingleProviderReopen(.codex, controller: controller, button: button)

        controller.dashboard.rootView.selectProviderSelection(.claude)
        precondition(controller.providerSelection == .claude && controller.provider == .claude)
        precondition(!controller.menuLayout.showsBoth)
        precondition(controller.dashboard.rootView.providerSelection == .claude)
        checkSummaryProviders(controller, expected: [.claude])
        precondition(button.accessibilityLabel()?.contains("Claude") == true)
        precondition(button.accessibilityLabel()?.contains("Codex") == false)
        let savedClaude = AppDelegate(defaults: preferences)
        precondition(savedClaude.providerSelection == .claude && savedClaude.provider == .claude)
        precondition(!savedClaude.menuLayout.showsBoth)
        checkSingleProviderReopen(.claude, controller: controller, button: button)
        controller.dashboard.rootView.setDetailsExpanded(false)

        controller.dashboard.rootView.selectProviderSelection(.both)
        precondition(controller.providerSelection == .both && controller.menuLayout == .percentage)
        precondition(controller.dashboard.rootView.providerSelection == .both)
        checkSummaryProviders(controller, expected: [.codex, .claude])
        precondition(button.accessibilityLabel()?.contains("Claude") == true)
        precondition(button.accessibilityLabel()?.contains("Codex") == false)
        let savedBoth = AppDelegate(defaults: preferences)
        precondition(savedBoth.providerSelection == .both && savedBoth.provider == .claude)
        precondition(savedBoth.menuLayout == .percentage)
        controller.dashboard.rootView.selectProvider(.codex)
        precondition(button.accessibilityLabel()?.contains("Codex") == true)
        precondition(button.accessibilityLabel()?.contains("Claude") == false)
        button.performClick(nil)
        precondition(!controller.dropdown.isVisible && controller.provider == .codex)
        print("Provider choices persisted and the single menu badge followed the selected account.")
    }

    @MainActor private static func checkMenuBarContrast(
        _ controller: AppDelegate, button: NSStatusBarButton, setIncreaseContrast: (Bool) -> Void
    ) {
        let originalAppearance = button.appearance
        let originalLayout = controller.menuLayout
        func changeContrast(_ increased: Bool) {
            setIncreaseContrast(increased)
            NSWorkspace.shared.notificationCenter.post(
                name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: NSWorkspace.shared)
        }
        defer {
            changeContrast(NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast)
            button.appearance = originalAppearance
            controller.dashboard.rootView.selectLayout(originalLayout)
        }
        precondition(controller.provider == .claude)
        func linear(_ channel: CGFloat) -> CGFloat {
            channel <= 0.04045 ? channel / 12.92 : pow((channel + 0.055) / 1.055, 2.4)
        }
        func claudeInk(in image: NSImage) -> NSColor {
            guard !image.isTemplate, let data = image.tiffRepresentation,
                let bitmap = NSBitmapImageRep(data: data)?.converting(to: .sRGB, renderingIntent: .default),
                bitmap.bitsPerSample == 8, bitmap.samplesPerPixel == 4, bitmap.hasAlpha,
                !bitmap.bitmapFormat.contains(.alphaFirst)
            else { preconditionFailure("Expected an 8-bit sRGB badge image with RGBA samples.") }
            // colorAt can label sRGB samples as Generic RGB. Read an opaque Claude stroke in the bitmap's own space.
            var rgba = [0, 0, 0, 0]
            for x in (bitmap.pixelsWide / 2..<bitmap.pixelsWide).reversed() {
                for y in 0..<bitmap.pixelsHigh {
                    bitmap.getPixel(&rgba, atX: x, y: y)
                    if rgba[3] == 255 {
                        return NSColor(
                            srgbRed: CGFloat(rgba[0]) / 255, green: CGFloat(rgba[1]) / 255,
                            blue: CGFloat(rgba[2]) / 255, alpha: 1)
                    }
                }
            }
            preconditionFailure("Missing Claude text in the combined badge image.")
        }

        let appearances: [(NSAppearance.Name, CGFloat)] = [
            (.aqua, 0xcc / 255.0), (.darkAqua, 0x44 / 255.0),
        ]
        for layout in [MenuBarLayout.percentage, .bothPercentage] {
            controller.dashboard.rootView.selectLayout(layout)
            for (name, background) in appearances {
                button.appearance = NSAppearance(named: name)!
                var standardContrast: CGFloat = 0
                // Accessibility appearance names are match-only. Toggle the independent workspace option.
                for increased in [false, true] {
                    changeContrast(increased)
                    let ink: NSColor
                    if layout.showsBoth {
                        ink = claudeInk(in: button.image!)
                        let expected = UsageProvider.claude.menuBarColor(
                            in: button.effectiveAppearance, increaseContrast: increased)
                        let tolerance: CGFloat = 1.01 / 255
                        precondition(
                            abs(ink.redComponent - expected.redComponent) <= tolerance
                                && abs(ink.greenComponent - expected.greenComponent) <= tolerance
                                && abs(ink.blueComponent - expected.blueComponent) <= tolerance,
                            "The combined badge's opaque Claude glyph changed color during rasterization.")
                    } else {
                        let title = button.attributedTitle
                        let color = title.attribute(.foregroundColor, at: 0, effectiveRange: nil) as! NSColor
                        ink = color.usingColorSpace(.sRGB)!
                        precondition(ink.alphaComponent == 1)
                    }
                    precondition(ink.redComponent > ink.greenComponent && ink.greenComponent > ink.blueComponent)
                    let text =
                        0.2126 * linear(ink.redComponent) + 0.7152 * linear(ink.greenComponent)
                        + 0.0722 * linear(ink.blueComponent)
                    let bar = linear(background)
                    let contrast = (max(text, bar) + 0.05) / (min(text, bar) + 0.05)
                    let minimum: CGFloat = increased ? 7 : 4.5
                    precondition(
                        contrast >= minimum,
                        "Claude text contrast was \(contrast) in \(layout) under \(name), expected \(minimum):1.")
                    if increased {
                        precondition(contrast > standardContrast)
                    } else {
                        standardContrast = contrast
                    }
                }
            }
        }
        print("Claude's percentage passed light and dark contrast checks in both layouts, including Increase Contrast.")
    }

    @MainActor private static func checkSingleProviderReopen(
        _ expected: UsageProvider, controller: AppDelegate, button: NSStatusBarButton
    ) {
        button.performClick(nil)
        precondition(!controller.dropdown.isVisible)
        button.performClick(nil)
        let view = controller.dashboard.rootView
        precondition(controller.dropdown.isVisible && view.detailsExpanded && view.display.provider == expected)
    }

    @MainActor private static func checkSummaryProviders(_ controller: AppDelegate, expected: [UsageProvider]) {
        precondition(controller.dashboard.rootView.summaries.map(\.display.provider) == expected)
    }

    @MainActor private static func checkBothSummaries(_ controller: AppDelegate, detailsVisible: Bool) {
        let host = controller.dashboard!
        checkSummaryProviders(controller, expected: [.codex, .claude])
        precondition(host.rootView.summaries[1].display.limitingWindow?.remaining == 52)
        precondition(host.rootView.detailsExpanded == detailsVisible)
        checkContentFits(host, in: controller.dropdown)
    }

    @MainActor private static func checkDropdownAppearance(_ controller: AppDelegate) {
        let panel = controller.dropdown!
        let host = controller.dashboard!
        let content = panel.contentView!
        let originalAppearance = host.rootView.dropdownAppearance
        let originalFrame = panel.frame
        let effects = descendants(of: content).compactMap { $0 as? NSVisualEffectView }
        guard let backdrop = effects.first(where: { $0.superview === content }) else {
            preconditionFailure("The dropdown must have its own backdrop.")
        }
        for appearance in [DropdownAppearance.classic, .glass, originalAppearance] {
            host.rootView.selectDropdownAppearance!(appearance)
            content.layoutSubtreeIfNeeded()
            content.displayIfNeeded()
            precondition(panel.isVisible && controller.dropdown === panel && controller.dashboard === host)
            precondition(host.rootView.page == .settings && host.rootView.dropdownAppearance == appearance)
            precondition(backdrop.isHidden == (appearance == .classic))
            let expectedOpacity = NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency ? 1.0 : 0.8
            precondition(abs(backdrop.alphaValue - expectedOpacity) < 0.001)
            precondition(panel.frame == originalFrame, "Appearance must not move or resize Settings.")
            checkSettingsPresentation(host, in: panel)
        }
        print("Appearance switches in place between solid and translucent backdrops without rebuilding the panel.")
    }

    @MainActor private static func checkCopyExpandedUsage(_ controller: AppDelegate) {
        let panel = controller.dropdown!
        let content = panel.contentView!
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }

        for alreadyExpanded in [false, true] {
            precondition(controller.dashboard.rootView.detailsExpanded == alreadyExpanded)
            pasteboard.clearContents()
            precondition(controller.copyExpandedUsage(to: pasteboard))
            precondition(panel.isVisible)
            checkBothSummaries(controller, detailsVisible: true)
            guard let data = pasteboard.data(forType: .png),
                data.starts(with: [0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a]),
                let bitmap = NSBitmapImageRep(data: data)
            else { preconditionFailure("Copy must put a decodable PNG on the pasteboard.") }
            guard let viewport = controller.dashboard.view.enclosingScrollView,
                let document = viewport.documentView
            else { preconditionFailure("Expected a usage document.") }
            var bounds = content.bounds
            bounds.size.height += document.frame.height - viewport.frame.height
            let size = content.convertToBacking(bounds).size
            precondition(bitmap.pixelsWide == Int(size.width.rounded()))
            precondition(bitmap.pixelsHigh == Int(size.height.rounded()))

            checkExpandedUsagePixels(bitmap, in: panel)
        }
        print("Copy produced an expanded usage PNG from both disclosure states and kept the panel open.")
    }

    @MainActor private static func checkExpandedUsagePixels(_ bitmap: NSBitmapImageRep, in panel: NSWindow) {
        var frames: [String: NSRect] = [:]
        func visit(_ node: AnyObject) {
            let readValue: (() -> Any?)? = node.accessibilityValue
            let frame = node.accessibilityFrame?() ?? .zero
            if !frame.isEmpty {
                for text in [node.accessibilityLabel?(), readValue?() as? String].compactMap({ $0 }) {
                    frames[text] = frame
                }
            }
            for child in node.accessibilityChildren?() ?? [] { visit(child as AnyObject) }
        }
        visit(panel)

        let viewport = panel.contentView!.subviews.compactMap { $0 as? NSScrollView }.first!
        let body = viewport.documentView!
        let screen = panel.convertToScreen(body.convert(body.bounds, to: nil))
        let scaleX = CGFloat(bitmap.pixelsWide) / screen.width
        let scaleY = scaleX
        func crop(_ frame: NSRect) -> NSBitmapImageRep {
            precondition(!frame.isEmpty && screen.contains(frame), "Missing or clipped snapshot landmark: \(frame)")
            // Accessibility uses a bottom-left screen origin. CGImage cropping starts at the top left.
            let pixels = CGRect(
                x: (frame.minX - screen.minX) * scaleX, y: (screen.maxY - frame.maxY) * scaleY,
                width: frame.width * scaleX, height: frame.height * scaleY)
            return NSBitmapImageRep(cgImage: bitmap.cgImage!.cropping(to: pixels.integral)!)
        }

        for provider in UsageProvider.allCases {
            for limit in ["5-hour limit", "weekly limit"] {
                let label = provider.name + " " + limit
                guard let percentage = frames[label],
                    let countdown = frames.first(where: { $0.key.hasPrefix(label + ". Limit resets in ") })?.value
                else { preconditionFailure("Missing snapshot reference frames for \(label).") }
                // Each fixture fills at least the first quarter of its bar. Check an entire span between
                // the percentage and countdown, away from both the rounded cap and the forecast.
                let width = percentage.maxX - countdown.minX
                let bar = crop(
                    NSRect(
                        x: countdown.minX + width * 0.05, y: countdown.maxY,
                        width: width * 0.15, height: percentage.minY - countdown.maxY))
                let hasFill = (0..<bar.pixelsHigh).contains { y in
                    (0..<bar.pixelsWide).allSatisfy { x in
                        guard let color = bar.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { return false }
                        if provider == .codex { return color.blueComponent > color.redComponent + 0.25 }
                        return color.redComponent > color.greenComponent + 0.2
                            && color.greenComponent > color.blueComponent + 0.05
                    }
                }
                precondition(hasFill, "Missing \(label) bar in the copied PNG.")
            }
        }

        for title in ["Tokens on this Mac", "Usage resets"] {
            guard let frame = frames[title] else { preconditionFailure("Missing Details heading: \(title)") }
            let heading = crop(frame)
            // Across letter strokes, ink and background alternate in either light or dark appearance.
            let hasText = (0..<heading.pixelsHigh).contains { y in
                var previous: CGFloat?
                var transitions = 0
                for x in 0..<heading.pixelsWide {
                    guard let color = heading.colorAt(x: x, y: y)?.usingColorSpace(.genericGray) else { continue }
                    let white = color.whiteComponent
                    if let previous, abs(white - previous) > 0.18 { transitions += 1 }
                    previous = white
                }
                return transitions >= 4
            }
            precondition(hasText, "Missing rendered Details heading in the copied PNG: \(title)")
        }
    }

    @MainActor private static func checkReportFooter(_ display: QuotaDisplay, in window: NSWindow) {
        guard let reading = display.reading else { preconditionFailure("Expected the selected provider's reading.") }
        let date = reading.fetchedAt
        let expectedTime = display.reportTime(date)
        let expectedStatus = display.stale ? "Last known" : "Limit updated"
        let clock = date.formatted(date: .omitted, time: .shortened)
        let clockSize = NSHostingView(rootView: Text(verbatim: clock).font(.caption).fixedSize()).fittingSize
        var row: [NSRect] = []
        func visit(_ node: AnyObject) {
            let readValue: (() -> Any?)? = node.accessibilityValue
            let value = readValue?() as? String ?? ""
            let label = node.accessibilityLabel?() ?? ""
            let identifier = node.accessibilityIdentifier?()
            if identifier == "limit-report-time" {
                precondition(
                    node.accessibilityRole?() == .staticText && value.hasPrefix(expectedStatus)
                        && value.hasSuffix(expectedTime))
                let frame = node.accessibilityFrame?() ?? .zero
                precondition(
                    frame.width + 1 >= clockSize.width && frame.height + 1 >= clockSize.height,
                    "The footer must have room for the localized clock time: \(frame), needed \(clockSize).")
                row.append(frame)
            } else if node.accessibilityRole?() == .staticText && value.hasPrefix("Refresh")
                || label == "Refresh limits and token totals" || identifier == "copy-expanded-usage"
                || identifier == "open-settings"
            {
                row.append(node.accessibilityFrame?() ?? .zero)
            }
            for child in node.accessibilityChildren?() ?? [] { visit(child as AnyObject) }
        }
        visit(window)
        precondition(row.count == 5, "Expected the report time, countdown, Copy, Refresh and Settings in the footer.")
        for frame in row {
            precondition(!frame.isEmpty && window.frame.contains(frame))
            precondition(abs(frame.midY - row[0].midY) <= 2, "Footer items must share one line.")
        }
        for (leading, trailing) in zip(row, row.dropFirst()) {
            precondition(leading.maxX <= trailing.minX, "Footer reading order must follow its visual order.")
        }
    }

    @MainActor private static func checkProviderAccessibility(in window: NSWindow) {
        // Ask only this running app for its role so SwiftUI builds its accessibility tree.
        var appRole: CFTypeRef?
        _ = AXUIElementCopyAttributeValue(
            AXUIElementCreateApplication(getpid()), kAXRoleAttribute as CFString, &appRole)
        var buttons: [String: String] = [:]
        var countdowns: [String] = []
        var copyButtons = 0
        func visit(_ node: AnyObject) {
            let readValue: (() -> Any?)? = node.accessibilityValue
            let value = readValue?() as? String
            switch node.accessibilityRole?() {
            case .button:
                if node.accessibilityIdentifier?() == "copy-expanded-usage" {
                    precondition(node.accessibilityLabel?()?.localizedCaseInsensitiveContains("copy") == true)
                    copyButtons += 1
                }
                if let label = node.accessibilityLabel?(), let value { buttons[label] = value }
            case .staticText:
                if let value { countdowns.append(value) }
            default: break
            }
            for child in node.accessibilityChildren?() ?? [] { visit(child as AnyObject) }
        }
        visit(window)
        precondition(copyButtons == 1, "The collapsed panel must expose the Copy button.")
        for (label, value) in [
            ("Codex 5-hour limit", "72% remaining"), ("Codex weekly limit", "46% remaining"),
            ("Claude 5-hour limit", "84% remaining"), ("Claude weekly limit", "52% remaining"),
        ] {
            precondition(buttons[label] == value, "Missing quota button \(label) in \(buttons)")
            precondition(
                countdowns.contains { $0.hasPrefix(label + ". Limit resets in ") }, "Missing countdown for \(label)")
        }
    }

    @MainActor private static func checkHistoryAccessibility() {
        var totals = TokenTotals(allTime: 8, month: 8, week: 8, yesterday: 7, today: 1, partial: false)
        let date = Date(timeIntervalSinceReferenceDate: 800_000_000)
        totals.peakDay = TokenDay(date: date, tokens: 7)
        totals.recentDays = (0..<30).map { TokenDay(date: date + Double($0) * 86_400, tokens: Int64($0 % 8)) }
        totals.spend.today.add(nil)
        totals.spend.yesterday.add(0.25)
        totals.spend.yesterday.add(nil)
        let partialAmount = totals.spend.yesterday.formattedUSD(historyPartial: false)!
        for spend in [false, true] {
            let table = TokenHistoryTable(totals: totals, provider: .codex, showSpend: spend)
            let host = NSHostingView(rootView: table.frame(width: 280))
            let window = NSWindow(
                contentRect: NSRect(origin: .zero, size: host.fittingSize), styleMask: .borderless,
                backing: .buffered, defer: false)
            window.contentView = host
            host.layoutSubtreeIfNeeded()
            var rows: [String] = []
            var identifiers: [String] = []
            var peakRecords: [String] = []
            func visit(_ node: AnyObject) {
                if node.accessibilityIdentifier?() == "history-peak-day" {
                    precondition(node.accessibilityLabel?() == "Peak day")
                    peakRecords.append(node.accessibilityValueDescription?() ?? "")
                }
                let readValue: (() -> Any?)? = node.accessibilityValue
                if let id = node.accessibilityIdentifier?(), id.hasPrefix("history-") {
                    identifiers.append(id)
                    rows.append(
                        (node.accessibilityLabel?() ?? "") + ", " + (node.accessibilityValueDescription?() ?? ""))
                } else if node.accessibilityRole?() == .staticText, let value = readValue?() as? String {
                    rows.append(value)
                }
                for child in node.accessibilityChildren?() ?? [] { visit(child as AnyObject) }
            }
            visit(window)
            let peakDescription = date.formatted(date: .long, time: .omitted) + ", 7 tokens"
            precondition(peakRecords == (spend ? [] : [peakDescription]))
            precondition(identifiers.contains("history-daily-chart") == !spend, "Spend has no daily chart.")
            let periods = ["All retained sessions", "Last 30 days", "Last 7 days", "Yesterday", "Today"]
            for period in periods {
                precondition(rows.filter { $0.hasPrefix(period + ", ") }.count == 1, "Missing history row: \(rows)")
                precondition(!rows.contains(period))
            }
            precondition(rows.contains("This Mac only. API rates from \(TokenPricing.tableDate).") == spend)
            if spend {
                precondition(rows.contains("Today, estimated API cost unavailable"))
                precondition(rows.contains("Yesterday, partial estimated API cost, " + partialAmount))
            } else {
                precondition(rows.contains("Today, 1 token") && rows.contains("Yesterday, 7 tokens"))
            }
        }
    }

    private static func shownPercentage(_ mode: PercentageMode, original: QuotaDisplay) -> String {
        guard let limit = original.menuBarWindows.first else { preconditionFailure("Expected a provider quota.") }
        return QuotaDisplay.percent(mode == .used ? limit.used : limit.remaining)
    }

    private static func checkReadout(_ mode: PercentageMode, original: QuotaDisplay, in label: String) {
        guard let limit = original.menuBarWindows.first else { preconditionFailure("Expected a provider quota.") }
        let window = QuotaDisplay.name(limit)
        let value = shownPercentage(mode, original: original)
        precondition(label.contains("\(original.provider.name) · \(window), \(value) \(mode.rawValue)"), label)
    }

    @MainActor private static func checkSingleReadout(
        _ mode: PercentageMode, original: QuotaDisplay, button: NSStatusBarButton
    ) {
        let expected = shownPercentage(mode, original: original)
        precondition(button.title == expected || button.title == expected + (mode == .remaining ? " left" : " used"))
        guard let label = button.accessibilityLabel() else { preconditionFailure("Expected a status label.") }
        checkReadout(mode, original: original, in: label)
        precondition(button.toolTip == nil)
    }

    @MainActor private static func combinedPoint(
        _ provider: UsageProvider, in button: NSStatusBarButton, percentage: Bool = false, title: String = "52%"
    ) -> NSPoint {
        guard let imageRect = button.cell?.imageRect(forBounds: button.bounds), !imageRect.isEmpty else {
            preconditionFailure("The combined status button needs an image rect.")
        }
        let font = button.font ?? NSFont.menuBarFont(ofSize: 0)
        let textWidth = ceil(NSAttributedString(string: title, attributes: [.font: font]).size().width)
        let logoAndGap: CGFloat = 17
        let logoCenter: CGFloat = 7
        let start = provider == .codex ? imageRect.minX : imageRect.maxX - logoAndGap - textWidth
        let x = start + (percentage ? logoAndGap + textWidth / 2 : logoCenter)
        return NSPoint(x: x, y: imageRect.midY)
    }

    @MainActor private static func titleCenter(in button: NSStatusBarButton) -> NSPoint {
        guard let titleRect = button.cell?.titleRect(forBounds: button.bounds), !titleRect.isEmpty else {
            preconditionFailure("The status button needs a title rect.")
        }
        return NSPoint(x: titleRect.midX, y: titleRect.midY)
    }

    @MainActor private static func postCombinedClick(
        _ provider: UsageProvider, button: NSStatusBarButton, app: NSApplication
    ) {
        postStatusClick(at: combinedPoint(provider, in: button), button: button, app: app)
    }

    @MainActor private static func postStatusClick(
        at point: NSPoint, button: NSStatusBarButton, app: NSApplication, secondary: Bool = false,
        modifiers: NSEvent.ModifierFlags = []
    ) {
        guard let window = button.window else { preconditionFailure("The status button is detached.") }
        postClick(at: button.convert(point, to: nil), in: window, app: app, secondary: secondary, modifiers: modifiers)
    }

    @MainActor private static func postClick(
        at point: NSPoint, in window: NSWindow, app: NSApplication, secondary: Bool = false,
        modifiers: NSEvent.ModifierFlags = [], clickCount: Int = 1
    ) {
        let types: [NSEvent.EventType] = secondary ? [.rightMouseDown, .rightMouseUp] : [.leftMouseDown, .leftMouseUp]
        for type in types {
            guard
                let event = NSEvent.mouseEvent(
                    with: type, location: point, modifierFlags: modifiers,
                    timestamp: ProcessInfo.processInfo.systemUptime,
                    windowNumber: window.windowNumber, context: nil, eventNumber: 0,
                    clickCount: clickCount, pressure: 1), event.window === window
            else {
                preconditionFailure("Could not create a click in the test window.")
            }
            app.postEvent(event, atStart: false)
        }
    }

    @MainActor private static func capture(_ content: NSView, at path: String) {
        guard let rep = content.bitmapImageRepForCachingDisplay(in: content.bounds) else { exit(3) }
        content.cacheDisplay(in: content.bounds, to: rep)
        guard let bytes = rep.representation(using: .png, properties: [:]) else { exit(4) }
        do { try bytes.write(to: URL(fileURLWithPath: path)) } catch { exit(5) }
    }

    @MainActor private static func checkGlobalClicks(on button: NSStatusBarButton, dropdown: DropdownPanel) {
        guard let window = button.window else { preconditionFailure("The status button is detached.") }
        let center = NSPoint(x: button.bounds.midX, y: button.bounds.midY)
        let windowPoint = button.convert(center, to: nil)
        let screenPoint = window.convertPoint(toScreen: windowPoint)
        let outside = NSPoint(x: screenPoint.x, y: screenPoint.y - button.bounds.height)

        // Deliver recorded mouse-downs without moving the live pointer between them.
        let clicks: [(NSPoint, NSWindow?, Bool)] = [
            (windowPoint, window, true), (screenPoint, nil, true), (outside, nil, false),
        ]
        for (point, sourceWindow, staysOpen) in clicks {
            guard
                let event = NSEvent.mouseEvent(
                    with: .leftMouseDown, location: point, modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: sourceWindow?.windowNumber ?? 0,
                    context: nil, eventNumber: 0, clickCount: 1, pressure: 1), event.window === sourceWindow
            else { preconditionFailure("Could not create the global click fixture.") }
            dropdown.handleGlobalClick(event)
            precondition(dropdown.isVisible == staysOpen, "Dismissal must use the recorded click location.")
        }
    }

    @MainActor private static func sendOutsideClick(in app: NSApplication) {
        let outside = NSWindow(
            contentRect: NSRect(x: 60, y: 60, width: 100, height: 100),
            styleMask: .titled, backing: .buffered, defer: false)
        outside.isReleasedWhenClosed = false
        defer { outside.close() }
        guard
            let event = NSEvent.mouseEvent(
                with: .leftMouseDown, location: NSPoint(x: 20, y: 20),
                modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: outside.windowNumber, context: nil, eventNumber: 0,
                clickCount: 1, pressure: 1), event.window === outside
        else {
            preconditionFailure("Could not create a click in the test window.")
        }
        app.sendEvent(event)
    }

    @MainActor private static func sendKey(
        _ characters: String, code: UInt16, modifiers: NSEvent.ModifierFlags = [], repeats: Int = 0,
        to window: NSWindow, in app: NSApplication
    ) {
        for index in 0..<(repeats + 2) {
            let type: NSEvent.EventType = index <= repeats ? .keyDown : .keyUp
            guard
                let event = NSEvent.keyEvent(
                    with: type, location: .zero, modifierFlags: modifiers,
                    timestamp: ProcessInfo.processInfo.systemUptime,
                    windowNumber: window.windowNumber, context: nil, characters: characters,
                    charactersIgnoringModifiers: characters, isARepeat: index > 0 && type == .keyDown, keyCode: code
                )
            else { preconditionFailure("Could not create a keyboard event for the dropdown.") }
            app.sendEvent(event)
        }
    }

    @MainActor private static func clickSettingsGear(in content: NSView, panel: NSPanel, app: NSApplication) {
        // The 22-point gear is the trailing control in the footer, inset by 17 points.
        let point = content.convert(NSPoint(x: content.bounds.maxX - 28, y: 23), to: nil)
        postClick(at: point, in: panel, app: app)
    }

    @MainActor private static func clickHelp(in panel: NSPanel, app: NSApplication) {
        // Help is the leading button in the Settings footer.
        postClick(at: NSPoint(x: 39, y: 26), in: panel, app: app)
    }

    @MainActor private static func clickPageBack(in panel: NSPanel, app: NSApplication) {
        // Settings and Help put Back in the leading edge of their headers.
        postClick(at: NSPoint(x: 35, y: panel.frame.height - 19), in: panel, app: app)
    }

    @MainActor private static func descendants(of view: NSView) -> [NSView] {
        view.subviews.flatMap { [$0] + descendants(of: $0) }
    }

    @MainActor private static func checkSettingsPresentation(
        _ host: NSHostingController<Dashboard>, in panel: NSPanel
    ) {
        panel.contentView?.layoutSubtreeIfNeeded()
        precondition(panel.frame.width <= 288, "Settings should stay in one narrow column.")
        // A Settings host nested inside the SwiftUI placeholder can expose controls while painting a blank panel.
        guard let body = host.view.superview, let settings = body.subviews.last, settings !== host.view,
            settings.window === panel, !settings.isHiddenOrHasHiddenAncestor, settings.frame == host.view.frame,
            let picker = descendants(of: settings).compactMap({ $0 as? NSSegmentedControl }).first
        else { preconditionFailure("Settings controls must occupy the frontmost sibling above the dashboard.") }
        let center = NSPoint(x: picker.bounds.midX, y: picker.bounds.midY)
        let point = picker.convert(center, to: body.superview)
        guard let hit = body.hitTest(point), hit === settings || hit.isDescendant(of: settings) else {
            preconditionFailure("The visible Settings host must receive hits at its picker.")
        }
    }

    @MainActor private static func settingsTabs(in views: [NSView]) -> NSSegmentedControl {
        let count = Dashboard.SettingsTab.allCases.count
        guard let control = views.compactMap({ $0 as? NSSegmentedControl }).first(where: { $0.segmentCount == count })
        else { preconditionFailure("Could not find the Settings tabs.") }
        return control
    }

    @MainActor private static func clickSettingsTab(
        _ tab: Dashboard.SettingsTab, in views: [NSView], panel: NSPanel, app: NSApplication
    ) {
        let count = Dashboard.SettingsTab.allCases.count
        let control = settingsTabs(in: views)
        guard let index = Dashboard.SettingsTab.allCases.firstIndex(of: tab)
        else { preconditionFailure("Unknown Settings tab.") }
        let bounds = control.bounds
        let x = bounds.minX + bounds.width * (CGFloat(index) + 0.5) / CGFloat(count)
        postClick(at: control.convert(NSPoint(x: x, y: bounds.midY), to: nil), in: panel, app: app)
    }

    @MainActor private static func clickPercentageMode(
        _ mode: PercentageMode, in views: [NSView], panel: NSPanel, app: NSApplication
    ) {
        guard let control = views.compactMap({ $0 as? NSSegmentedControl }).first(where: { $0.segmentCount == 2 })
        else {
            preconditionFailure("Could not find the percentage control in Settings.")
        }
        let bounds = control.bounds
        let fraction: CGFloat = mode == .remaining ? 0.25 : 0.75
        let point = control.convert(NSPoint(x: bounds.minX + bounds.width * fraction, y: bounds.midY), to: nil)
        postClick(at: point, in: panel, app: app)
    }

    @MainActor private static func checkRestoredUsage(_ host: NSHostingController<Dashboard>, in dropdown: NSPanel) {
        precondition(dropdown.isVisible && host.rootView.page == .usage && host.rootView.detailsExpanded)
        precondition(host.rootView.display.windows.count == 2)
        checkContentFits(host, in: dropdown)
    }

    @MainActor private static func checkPageViewport(_ host: NSHostingController<Dashboard>, in panel: NSPanel) {
        guard let viewport = host.view.enclosingScrollView, let content = panel.contentView,
            let body = viewport.documentView, let screen = panel.screen
        else { preconditionFailure("Expected a scrollable page.") }
        let available = screen.visibleFrame.insetBy(dx: 4, dy: 4).height
        precondition(viewport.frame == content.bounds && viewport.documentVisibleRect.minY == 0)
        precondition(host.rootView.contentScale == 1 && abs(body.frame.height - host.view.frame.height) < 1)
        precondition(abs(viewport.frame.height - min(body.frame.height, available)) <= 1)
        precondition(viewport.hasVerticalScroller == (body.frame.height > available))
    }

    @MainActor private static func checkContentFits(_ host: NSHostingController<Dashboard>, in dropdown: NSPanel) {
        // Dismissal suspends countdowns and keeps the last visible frame for reopening.
        precondition(
            dropdown.isVisible && host.rootView.isPresented && !host.view.isHiddenOrHasHiddenAncestor,
            "The dropdown closed before its visible layout could be checked.")
        host.view.layoutSubtreeIfNeeded()
        let contentSize = host.view.bounds.size
        let fittingSize = host.sizeThatFits(in: NSSize(width: contentSize.width, height: .greatestFiniteMagnitude))
        precondition(host.view.window === dropdown && contentSize.width >= 300 && contentSize.height > 0)
        precondition(
            abs(contentSize.height - fittingSize.height) <= 1,
            "Hosting view height \(contentSize.height) differs from fitting height \(fittingSize.height).")
        guard let content = dropdown.contentView,
            let body = host.view.superview,
            let viewport = host.view.enclosingScrollView,
            let footer = content.subviews.compactMap({ $0 as? NSHostingView<AnyView> }).first
        else { preconditionFailure("The panel needs a scrollable body and a fixed footer.") }
        precondition(viewport.superview === content && viewport.documentView === body)
        precondition(host.rootView.contentScale == 1 && abs(body.frame.height - fittingSize.height) <= 1)
        precondition(viewport.hasVerticalScroller == (body.frame.height > viewport.frame.height))
        precondition(footer.window === dropdown && footer.frame.height > 0)
        precondition(abs(footer.frame.minY) <= 1 && abs(footer.frame.maxX - content.bounds.maxX) <= 1)
        precondition(abs(footer.frame.width - contentSize.width) <= 1)
        precondition(abs(viewport.frame.minY - footer.frame.maxY) <= 1)
        precondition(abs(viewport.frame.maxY - content.bounds.maxY) <= 1)
        guard let screen = dropdown.screen else { preconditionFailure("The dropdown needs a screen.") }
        let availableHeight = screen.visibleFrame.insetBy(dx: 4, dy: 4).height
        precondition(
            abs(dropdown.frame.height - min(ceil(contentSize.height) + footer.frame.height, availableHeight)) <= 1,
            "The panel must fit its body and fixed footer within the screen.")
        let frame = viewport.frame
        let footerFrame = footer.frame
        let bounds = host.view.bounds
        for delta: Int32 in [40, -40] {
            let wheel = CGEvent(
                scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: delta, wheel2: 0, wheel3: 0)!
            host.view.scrollWheel(with: NSEvent(cgEvent: wheel)!)
            precondition(viewport.frame == frame && footer.frame == footerFrame && host.view.bounds == bounds)
        }

    }

    @MainActor private static func checkPanelAnchor(_ dropdown: NSPanel, under button: NSStatusBarButton) {
        guard let window = button.window, let screen = window.screen else {
            preconditionFailure("The status button must remain on screen.")
        }
        // The menu bar can reposition the status item after a layout change or posted click.
        let anchor = window.convertToScreen(button.convert(button.bounds, to: nil))
        let limits = screen.visibleFrame.insetBy(dx: 4, dy: 4)
        let frame = dropdown.frame
        let x = min(max(anchor.midX - frame.width / 2, limits.minX), limits.maxX - frame.width)
        let y = max(limits.minY, min(anchor.minY, limits.maxY) - frame.height)
        precondition(
            abs(frame.minX - x) <= 1 && abs(frame.minY - y) <= 1,
            "Panel \(frame) must follow anchor \(anchor) within \(limits), expected origin \(NSPoint(x: x, y: y)).")
    }

    @MainActor private static func checkDisclosureSizing(
        _ host: NSHostingController<Dashboard>, compact: NSRect, in dropdown: NSPanel, under button: NSStatusBarButton
    ) {
        checkContentFits(host, in: dropdown)
        let expanded = dropdown.frame
        guard let footer = dropdown.contentView?.subviews.compactMap({ $0 as? NSHostingView<AnyView> }).first else {
            preconditionFailure("The dropdown footer must stay below its fixed body.")
        }
        let footerFrame = footer.frame
        let screenHeight = dropdown.screen!.visibleFrame.insetBy(dx: 4, dy: 4).height
        precondition(
            expanded.height > compact.height || (expanded.height == compact.height && compact.height == screenHeight))
        precondition(abs(expanded.maxY - compact.maxY) <= 1)
        precondition(host.rootView.detailsExpanded)

        func disclosureElement() -> NSButton {
            var elements: [NSButton] = []
            func visit(_ node: AnyObject) {
                if node.accessibilityIdentifier?() == "details-disclosure", let button = node as? NSButton {
                    elements.append(button)
                }
                for child in node.accessibilityChildren?() ?? [] { visit(child as AnyObject) }
            }
            visit(dropdown)
            precondition(elements.count == 1, "Usage must expose one Details disclosure.")
            return elements[0]
        }
        let disclosure = disclosureElement()
        precondition(disclosure.accessibilityRole() == .disclosureTriangle && disclosure.isAccessibilityExpanded())
        precondition(dropdown.makeFirstResponder(disclosure) && dropdown.firstResponder === disclosure)
        func checkTabNavigation() {
            let expanded = host.rootView.detailsExpanded
            guard expanded || NSApp.isFullKeyboardAccessEnabled else { return }
            sendKey("\t", code: 48, to: dropdown, in: .shared)
            precondition(dropdown.firstResponder !== disclosure)
            sendKey("\u{19}", code: 48, modifiers: .shift, to: dropdown, in: .shared)
            precondition(dropdown.firstResponder === disclosure, "Shift-Tab must return to the Details disclosure.")
            if expanded {
                sendKey("\u{19}", code: 48, modifiers: .shift, to: dropdown, in: .shared)
                precondition(dropdown.firstResponder !== disclosure)
                sendKey("\t", code: 48, to: dropdown, in: .shared)
                precondition(dropdown.firstResponder === disclosure, "Tab must return to the Details disclosure.")
            }
        }
        for keyboard in [true, false] {
            func activate() {
                if keyboard {
                    precondition(
                        dropdown.isKeyWindow,
                        "Another app took the keyboard, so this press can't reach Details. Rerun without using the Mac."
                    )
                    sendKey(" ", code: 49, to: dropdown, in: .shared)
                } else {
                    // VoiceOver invokes this action on the element it already holds.
                    precondition(disclosure.accessibilityPerformPress())
                }
            }
            activate()
            precondition(dropdown.firstResponder === disclosure && disclosureElement() === disclosure)
            precondition(!disclosure.isAccessibilityExpanded() && !host.rootView.detailsExpanded)
            checkContentFits(host, in: dropdown)
            precondition(dropdown.frame.size == compact.size && footer.frame.contains(disclosure.frame))
            checkPanelAnchor(dropdown, under: button)
            precondition(footer.frame.minY == footerFrame.minY && footer.frame.width == footerFrame.width)

            checkTabNavigation()
            activate()
            precondition(dropdown.firstResponder === disclosure && disclosureElement() === disclosure)
            precondition(disclosure.isAccessibilityExpanded() && host.rootView.detailsExpanded)
            checkContentFits(host, in: dropdown)
            precondition(dropdown.frame.size == expanded.size && footer.frame == footerFrame)
            let frame = disclosure.convert(disclosure.bounds, to: dropdown.contentView)
            precondition(frame.minY >= footer.frame.maxY && !frame.isEmpty)
            checkPanelAnchor(dropdown, under: button)
            checkTabNavigation()
        }
        print("Keyboard and accessibility presses preserved the Details disclosure and its focus across both layouts.")
        print("The refresh and settings footer stayed pinned while Details expanded and collapsed.")
        print("Details expanded all secondary information together and restored the compact panel geometry.")
    }

    @MainActor private static func finish(
        dropdown: NSPanel, scratch: URL, preferencesSuite: String, app: NSApplication
    ) {
        dropdown.cancelOperation(nil)
        try? FileManager.default.removeItem(at: scratch)
        UserDefaults(suiteName: preferencesSuite)?.removePersistentDomain(forName: preferencesSuite)
        app.terminate(nil)
    }
}
