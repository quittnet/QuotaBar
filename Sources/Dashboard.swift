import AppKit
import SwiftUI

// Select the State property wrapper explicitly on command-line SDKs that also declare a State macro.
typealias LocalState<Value> = State<Value>

extension UsageProvider {
    var accentColor: NSColor {
        switch self {
        case .codex: return .systemBlue
        case .claude: return NSColor(srgbRed: 0xd9 / 255.0, green: 0x77 / 255.0, blue: 0x57 / 255.0, alpha: 1)
        }
    }
}

struct Dashboard: View {
    var isPresented = true
    var retainsClosedUsage = false
    var contentScale: CGFloat = 1
    var hostedSettingsSize: CGSize?

    enum Page {
        case usage, settings, help

        var parent: Self? {
            switch self {
            case .usage: return nil
            case .settings: return .usage
            case .help: return .settings
            }
        }
    }

    /// Settings is split into short tabs so each one fits without crowding.
    enum SettingsTab: CaseIterable {
        case dropdown, menuBar, more

        var title: String {
            switch self {
            case .dropdown: return "Dropdown"
            case .menuBar: return "Menu Bar"
            case .more: return "More"
            }
        }
    }

    struct Summary {
        let display: QuotaDisplay
        let failure: String?
        let missingCLI: Bool
        let tokens: TokenTotals?
        let countingTokens: Bool
        var accountIssue: QuotaError?
        var completedToolChecks: UInt64 = 0

        var lastReport: String? {
            guard let reading = display.reading, reading.fetchedAt <= display.now else { return nil }
            return display.reportTime(reading.fetchedAt)
        }

        var savedLimits: [String] {
            guard lastReport != nil, !missingCLI, accountIssue == nil, !display.restrictionUnconfirmed,
                display.reading?.ordinaryUsageAllowed != false
            else { return [] }
            return display.windows.filter { !display.hasReset($0) }.map { window in
                "Saved " + QuotaDisplay.name(window).lowercased() + " · " + display.formattedPercentage(for: window)
                    + (display.percentageMode == .remaining ? " left" : " used")
            }
        }

        /// Codex's account report with this Mac filling the days it doesn't cover yet. Nil means use local history.
        var codexUsage: CodexAccountUsage? {
            guard let usage = display.accountUsage else { return nil }
            guard let tokens, tokens.hasRetainedUsage else { return usage }
            // Without daily counts there is nothing to fill, and local history says more than a lifetime total.
            guard !usage.periods.isEmpty else { return nil }
            return usage.filled(fromThisMac: tokens.recentDays.map { ($0.date, $0.tokens) }, now: display.now)
        }

        func dailyUsage(mode: DailyUsageMode) -> String? {
            let unavailable: String
            switch mode {
            case .off: return nil
            case .tokens: unavailable = "Tokens unavailable"
            case .spend: unavailable = "Spend unavailable"
            case .both: unavailable = "Usage unavailable"
            }
            // The account's count for today covers more than this Mac, once OpenAI reports it.
            let reported = display.accountUsage?.tokens(on: display.now)
            guard let tokens, tokens.hasRetainedUsage else {
                if let reported, mode != .spend {
                    return HistoryText.tokens(reported) + (mode == .both ? " · Spend unavailable" : "")
                }
                return tokens == nil && countingTokens ? "Counting…" : unavailable
            }

            let usesReport = reported.map { $0 >= tokens.today } ?? false
            let count = HistoryText.tokens(max(tokens.today, reported ?? 0))
            let partialSuffix = " (partial)"
            let tokenSummary = count + (tokens.partial && !usesReport ? partialSuffix : "")
            if mode == .tokens { return tokenSummary }
            let today = tokens.spend.today
            guard let amount = today.formattedUSD(historyPartial: tokens.partial) else {
                return mode == .both ? tokenSummary + " · Spend unavailable" : "Spend unavailable"
            }
            let estimate = amount.hasPrefix("<") ? amount : "≈" + amount
            let values = mode == .both ? count + " · " + estimate : estimate
            return values + (tokens.partial || today.partial ? partialSuffix : "")
        }
    }

    private var updater: UpdateController { .shared }

    private(set) var display: QuotaDisplay
    var offline = false
    private(set) var summaries: [Summary]
    let nextAutoRefresh: Date?
    let selectProvider: @MainActor @Sendable (UsageProvider) -> Void
    let providerSelection: ProviderSelection
    let selectProviderSelection: @MainActor @Sendable (ProviderSelection) -> Void
    var toolSelections: [UsageProvider: ProviderExecutable.Configuration] = [:]
    let chooseCLI: (UsageProvider) -> Void
    let automaticCLI: (UsageProvider) -> Void
    let menuLayout: MenuBarLayout
    let selectLayout: @MainActor @Sendable (MenuBarLayout) -> Void
    let selectPercentageMode: @MainActor @Sendable (PercentageMode) -> Void
    var menuBarLimits: [UsageProvider: MenuBarLimits] = [:]
    /// Providers whose latest report includes a 5-hour window alongside another limit.
    var fiveHourChoices: [UsageProvider] = []
    var selectMenuBarLimits: (@MainActor @Sendable (MenuBarLimits, UsageProvider) -> Void)? = nil
    var compactLimits = false
    var setCompactLimits: (@MainActor @Sendable (Bool) -> Void)? = nil
    var smallText = false
    var setSmallText: (@MainActor @Sendable (Bool) -> Void)? = nil
    var paceForecast = true
    var setPaceForecast: (@MainActor @Sendable (Bool) -> Void)? = nil
    var dropdownAppearance = DropdownAppearance.glass
    var selectDropdownAppearance: (@MainActor @Sendable (DropdownAppearance) -> Void)? = nil
    var settingsTab = SettingsTab.dropdown
    var settingsVisit: UInt64 = 0
    /// Without this, Settings shows every section on one page.
    var selectSettingsTab: (@MainActor @Sendable (SettingsTab) -> Void)? = nil
    let page: Page
    let selectPage: @MainActor @Sendable (Page) -> Void
    let detailsExpanded: Bool
    let setDetailsExpanded: @MainActor @Sendable (Bool) -> Void
    let showSpend: Bool
    let setShowSpend: @MainActor @Sendable (Bool) -> Void
    private(set) var codexHistoryEnd: Date?
    let codexHistoryVisit: UInt64
    let selectCodexHistoryEnd: @MainActor @Sendable (Date?) -> Void
    let dailyUsageMode: DailyUsageMode
    let setDailyUsageMode: @MainActor @Sendable (DailyUsageMode) -> Void
    let claudeUsesLegacyReport: Bool
    let claudeConnectionStatus: ClaudeConnection.Status
    let connectingClaude: Bool
    private(set) var claudeSetupError: String?
    let connectClaude: () -> Void
    let canDisconnectClaude: Bool
    let disconnectClaude: () -> Void
    private(set) var claudeProfilePath: String
    let chooseClaudeProfile: () -> Void
    let useDefaultClaudeProfile: () -> Void
    private(set) var failure: String?
    private(set) var tokens: TokenTotals?
    private(set) var tokenFailure: String?
    let countingTokens: Bool
    let resetPhase: UsageResets.Phase
    private(set) var resetNotice: String?
    let resetBalanceUnconfirmed: Bool
    let resetRetry: Bool
    let canReviewReset: Bool
    let reviewReset: () -> Void
    let canUseReset: Bool
    let prepareReset: () -> Void
    let cancelReset: () -> Void
    let confirmReset: () -> Void
    let copyUsage: @MainActor () -> Bool
    let refresh: () -> Void
    let checkForUpdates: () -> Void
    let quit: () -> Void
    var settingsActionsEnabled: @MainActor () -> Bool = { true }

    /// Settings is cached across visits. Drop provider and profile data as soon as its host becomes hidden.
    mutating func discardHiddenSettingsData() {
        isPresented = false
        display = QuotaDisplay(
            reading: nil, now: display.now, failed: false, refreshing: false,
            provider: display.provider, percentageMode: display.percentageMode)
        summaries = []
        toolSelections = [:]
        failure = nil
        tokens = nil
        codexHistoryEnd = nil
        tokenFailure = nil
        resetNotice = nil
        claudeSetupError = nil
        claudeProfilePath = ""
    }

    var canRefresh: Bool {
        !(display.refreshing && countingTokens) && resetPhase != .confirming && resetPhase != .submitting
    }

    var claudeSettingsAction: String? {
        switch claudeConnectionStatus {
        case .needsUpgrade: return "Upgrade Claude Code Connection"
        case .configured: return "Reconnect Claude Code"
        case .notConfigured: return nil
        }
    }

    func claudeSetupAction(for display: QuotaDisplay) -> String? {
        guard display.provider == .claude else { return nil }
        if claudeConnectionStatus == .needsUpgrade { return claudeSettingsAction }
        guard claudeUsesLegacyReport, !display.hasCurrentPercentage,
            claudeConnectionStatus == .notConfigured || claudeSetupError != nil
        else { return nil }
        return "Connect Claude Code"
    }

    var body: some View {
        if !isPresented && !(page == .usage && retainsClosedUsage) {
            EmptyView()
        } else if let hostedSettingsSize {
            Color.clear.frame(width: hostedSettingsSize.width, height: hostedSettingsSize.height)
                .allowsHitTesting(false).accessibilityHidden(true)
        } else if page == .settings && (settingsTab == .more || selectSettingsTab == nil) {
            // Swapping between two ViewThatFits branches can discard the disclosure state
            // just as the path becomes visible. Let the panel scroll a single tools view.
            settingsPage(compact: false).id(settingsVisit).scaleEffect(contentScale)
        } else if page == .settings {
            ViewThatFits(in: .vertical) {
                settingsPage(compact: false)
                settingsPage(compact: true)
            }
            .scaleEffect(contentScale)
        } else if let parent = page.parent {
            VStack(spacing: 0) {
                navigationHeader(backTo: parent)
                Divider()
                HelpView()
            }
            .frame(width: 316)
            .fixedSize(horizontal: false, vertical: true)
            .scaleEffect(contentScale)
        } else {
            usagePage.environment(\.onTintedGlass, dropdownAppearance == .glass)
                .accessibilityHidden(!isPresented)
        }
    }

    private var usagePage: some View {
        VStack(alignment: .leading, spacing: 0) {
            if offline {
                Label {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Offline").font(.headline)
                        Text("Limits will refresh when you reconnect.")
                            .font(.callout).foregroundStyle(.caption)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                } icon: {
                    Image(systemName: "wifi.slash").accessibilityHidden(true)
                }
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("offline-status")
                .padding(.bottom, 12)
            }
            ForEach(summaries, id: \.display.provider) { summary in
                if summary.display.provider != summaries.first?.display.provider {
                    if dropdownAppearance == .glass {
                        Spacer().frame(height: 8).accessibilityHidden(true)
                    } else {
                        Divider().padding(.vertical, 12)
                    }
                }
                VStack(alignment: .leading, spacing: 0) {
                    limitSection(summary)
                    dailySection(summary)
                }
                .padding(.horizontal, dropdownAppearance == .glass ? 4 : 0)
                .padding(.vertical, dropdownAppearance == .glass ? 10 : 0)
                .background {
                    if dropdownAppearance == .glass {
                        ProviderGlass(provider: summary.display.provider).padding(.horizontal, -8)
                    }
                }
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("quota-summary-" + summary.display.provider.rawValue)
            }

            if let version = updater.pendingUpdateVersion {
                Button("Update to QuotaBar \(version)…", action: checkForUpdates)
                    .padding(.top, 10)
            }

            Divider().opacity(dropdownAppearance == .glass ? 0 : 1)
                .padding(.top, dropdownAppearance == .glass ? 8 : 12)
            if detailsExpanded {
                VStack(alignment: .leading, spacing: 0) {
                    // The provider switch shares the Details row, directly above the Tokens/Spend switch.
                    HStack(spacing: 8) {
                        detailsDisclosure
                        detailsProviderPicker
                    }
                    details.padding(.top, 4)
                }
                // Match the provider cards, so every card starts its content on the same edge.
                .padding(.horizontal, dropdownAppearance == .glass ? 4 : 0)
                .background {
                    if dropdownAppearance == .glass {
                        ProviderGlass(provider: display.provider)
                            .padding(.horizontal, -8).padding(.top, -8).padding(.bottom, -11)
                    }
                }
                .padding(.top, 12)
            }
        }
        .padding(.horizontal, 17)
        .padding(.top, dropdownAppearance == .glass ? 9 : 17)
        .padding(.bottom, detailsExpanded ? 20 : 6)
        .frame(width: 316, alignment: .leading)
        .fixedSize(horizontal: false, vertical: true)
        .scaleEffect(contentScale)
    }

    @ViewBuilder
    private func dailySection(_ summary: Summary) -> some View {
        if let daily = summary.dailyUsage(mode: dailyUsageMode) {
            let label = Text("Today").foregroundStyle(.caption)
            let value = Text(verbatim: daily).monospacedDigit()
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) {
                    label
                    Spacer(minLength: 0)
                    value
                }
                VStack(alignment: .leading, spacing: 1) {
                    label
                    value
                }
            }
            .font(.callout)
            .padding(.top, 10)
            .help(
                summary.display.accountUsage == nil
                    ? "Usage recorded on this Mac since midnight. Spend is estimated in USD at standard API rates from \(TokenPricing.tableDate)."
                    : "Tokens show this Mac’s sessions until OpenAI reports a larger count for your whole account today. Spend covers this Mac only, estimated in USD at standard API rates from \(TokenPricing.tableDate)."
            )
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(
                summary.display.provider.name + " today, " + daily.replacingOccurrences(of: "≈", with: "estimated "))
        }
    }

    @ViewBuilder
    private func limitSection(_ summary: Summary) -> some View {
        let display = summary.display
        let failure = summary.failure
        HStack(spacing: 7) {
            if dropdownAppearance == .glass {
                let badge = RoundedRectangle(cornerRadius: 6, style: .continuous)
                let tint = Color(nsColor: display.provider.accentColor)
                Image(nsImage: ProviderLogo.image(for: display.provider))
                    .renderingMode(.template)
                    .resizable()
                    .frame(width: 15, height: 15)
                    .foregroundStyle(tint)
                    .frame(width: 24, height: 24)
                    .background(badge.fill(tint.opacity(0.12)))
                    .overlay(badge.strokeBorder(tint.opacity(0.38), lineWidth: 0.75))
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
            Text(display.provider.name)
                .font(.system(size: dropdownAppearance == .glass ? 16 : 15, weight: .semibold))
                .accessibilityAddTraits(.isHeader)
                .layoutPriority(1)
            Spacer()
            if offline, let time = summary.lastReport {
                Text(verbatim: "Last report " + time)
                    .font(.caption).foregroundStyle(.caption).monospacedDigit()
                    .multilineTextAlignment(.trailing)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.bottom, dropdownAppearance == .glass ? 8 : 12)

        if summary.missingCLI {
            VStack(alignment: .leading, spacing: 6) {
                if let failure {
                    Text(failure).fixedSize(horizontal: false, vertical: true)
                }
                Button("Choose Installed CLI…") { chooseCLI(display.provider) }
                Link(
                    display.provider == .codex ? "Codex CLI installation guide" : "Claude Code installation guide",
                    destination: display.provider == .codex
                        ? URL(string: "https://developers.openai.com/codex/cli/")!
                        : URL(string: "https://code.claude.com/docs/en/quickstart")!)
            }
            .font(.callout)
        } else if let restriction = display.restrictionMessage {
            Text(restriction).font(.callout).foregroundStyle(.caption)
        } else if offline {
            let saved = summary.savedLimits
            VStack(alignment: .leading, spacing: 4) {
                if display.reading?.ordinaryUsageAllowed == false || display.restrictionUnconfirmed {
                    Text("Last report showed a usage restriction.")
                } else if saved.isEmpty {
                    Text(summary.lastReport == nil ? "No saved limits" : "No unexpired limits in the last report")
                }
                ForEach(Array(saved.enumerated()), id: \.offset) { _, text in
                    Text(verbatim: text).monospacedDigit()
                        .accessibilityLabel(display.provider.name + ". " + text)
                }
            }
            .font(.callout)
            .fixedSize(horizontal: false, vertical: true)
        } else if let failure, !display.refreshing {
            Label(failure, systemImage: "exclamationmark.circle")
                .font(.callout)
                .foregroundStyle(.caption)
                .fixedSize(horizontal: false, vertical: true)
        } else if display.stale {
            Text(display.refreshing ? "Checking your limits…" : "Current limit unavailable")
                .font(.callout).foregroundStyle(.caption)
        } else if display.windows.isEmpty {
            Text(
                display.refreshing
                    ? "Checking your limits…"
                    : (display.provider == .claude && failure == nil
                        ? "No current Claude limit reported" : "Usage unavailable")
            )
            .font(.callout)
            .foregroundStyle(.caption)
        } else {
            ForEach(Array(display.windows.enumerated()), id: \.offset) { index, window in
                if index > 0 { Divider().padding(.vertical, 13) }
                quotaRow(window, display: display)
            }
        }

        let showLegacyHelp = display.provider == .claude && claudeUsesLegacyReport && !display.hasCurrentPercentage
        let action = claudeSetupAction(for: display)
        if display.provider == .claude && (showLegacyHelp || action != nil || claudeSetupError != nil) {
            VStack(alignment: .leading, spacing: 6) {
                if let claudeSetupError {
                    Text(claudeSetupError)
                } else if showLegacyHelp {
                    Text(
                        "This Claude Code client doesn’t support automatic usage checks. QuotaBar can read reports from an active Claude Code session."
                    )
                }
                if let action {
                    Button(connectingClaude ? "Connecting…" : action, action: connectClaude)
                        .disabled(connectingClaude)
                        .help("Set up quota reporting in your Claude Code user settings")
                }
            }
            .font(.callout)
            .padding(.top, 6)
        }

    }

    private var detailsDisclosure: some View {
        Color.clear
            .frame(height: 22)
            .overlay(DetailsDisclosureSlot())
            .accessibilityHidden(true)
    }

    @ViewBuilder private var detailsProviderPicker: some View {
        if providerSelection == .both {
            DetailsProviderPicker(
                provider: Binding(get: { display.provider }, set: selectProvider), appearance: dropdownAppearance
            )
            .fixedSize(horizontal: false, vertical: true)
            .frame(width: DetailsSwitch.width)
            .disabled(resetPhase == .submitting)
            .help(
                menuLayout.showsBoth
                    ? "Choose which provider’s details to view" : "Choose the provider shown in the menu bar")
        }
    }

    private var details: some View {
        VStack(alignment: .leading, spacing: 9) {
            // Token history comes first so its Tokens/Spend switch sits right under the provider switch.
            let usage = showSpend ? nil : summaries.first { $0.display.provider == display.provider }?.codexUsage
            TokenHistoryHeader(
                provider: display.provider, showSpend: Binding(get: { showSpend }, set: setShowSpend),
                appearance: dropdownAppearance, title: usage == nil ? "Tokens on this Mac" : "All Codex tokens")
            if let usage {
                CodexAccountHistory(
                    usage: usage, today: CodexAccountUsage.Day.key(for: display.now, in: .current),
                    localPartial: tokens?.partial == true, selectedEnd: codexHistoryEnd,
                    selectEnd: selectCodexHistoryEnd
                )
                .id(codexHistoryVisit)
                .padding(.top, 3)
                if let tokenFailure {
                    Text(tokenFailure).font(.caption).foregroundStyle(.caption)
                        .fixedSize(horizontal: false, vertical: true)
                }
            } else {
                tokenSection
                    .padding(.top, 3)
                    .help(
                        showSpend
                            ? "Estimated USD at standard API token rates for local \(display.provider.name) history. Excludes subscription charges and tool fees."
                            : "Includes input, output and cached tokens recorded in local \(display.provider.name) history. Day boundaries use your Mac’s time zone."
                    )
            }

            if !offline, display.stale || display.restrictionMessage != nil, !display.windows.isEmpty {
                Text(display.stale ? "Last reported limits" : "Reported quota windows").font(.headline)
                ForEach(Array(display.windows.enumerated()), id: \.offset) { _, window in
                    quotaRow(window, display: display)
                }
            }

            if !offline && failure == nil && display.windows.isEmpty && display.restrictionMessage == nil {
                Text(
                    display.provider == .claude
                        ? "API-billed sessions show local usage history."
                        : "Fetching the latest reading from Codex."
                )
                .font(.callout)
                .foregroundStyle(.caption)
                .fixedSize(horizontal: false, vertical: true)
            }

            if showsResetArea {
                Divider().padding(.top, 2)
                // The usual Use Reset button shares the heading's row to keep the section short.
                HStack(spacing: 8) {
                    Text("Usage resets").font(.headline).accessibilityAddTraits(.isHeader)
                    Spacer(minLength: 0)
                    if let resetCountText {
                        Text(resetCountText).font(.callout).foregroundStyle(.caption)
                            .help("Available Codex usage resets")
                    }
                    if showsUseResetButton {
                        Button("Use Reset", action: prepareReset).disabled(!canUseReset).controlSize(.small)
                    }
                }
                resetSection
            }
        }
    }

    /// Whether the Codex Usage resets section shows in Details.
    private var showsResetArea: Bool {
        isPresented && display.provider == .codex
            && (display.reading?.resetCredits != nil || resetPhase != .ready || resetNotice != nil
                || resetBalanceUnconfirmed || canReviewReset)
    }

    var footerControls: some View {
        HStack(spacing: 7) {
            if detailsExpanded {
                if let reading = display.reading,
                    !display.windows.isEmpty || (!display.stale && display.restrictionMessage == nil)
                {
                    readingStatus(reading).frame(maxWidth: .infinity, alignment: .leading)
                } else {
                    Spacer(minLength: 0)
                }
            } else {
                detailsDisclosure
            }
            if let nextAutoRefresh {
                TimelineView(RefreshCountdownSchedule(deadline: nextAutoRefresh)) { context in
                    let remaining = nextAutoRefresh.timeIntervalSince(context.date)
                    // The report time shares this row when Details is open.
                    Text(verbatim: QuotaDisplay.refreshCountdown(remaining, short: detailsExpanded))
                        .accessibilityLabel(QuotaDisplay.refreshCountdown(remaining))
                        .font(.caption)
                        .monospacedDigit()
                        .foregroundStyle(.caption)
                        .fixedSize()
                }
            }
            CopyUsageButton(copy: copyUsage)
            Button(action: refresh) {
                Image(systemName: "arrow.clockwise")
                    .frame(width: 22, height: 22)
            }
            .buttonStyle(.borderless)
            .help("Refresh now (⌘R)")
            .accessibilityLabel("Refresh limits and token totals")
            .disabled(!canRefresh)

            Button {
                selectPage(.settings)
            } label: {
                Image(systemName: "gearshape")
                    .frame(width: 22, height: 22)
            }
            .buttonStyle(.borderless)
            .help("Settings")
            .accessibilityLabel("Settings")
            .accessibilityIdentifier("open-settings")
        }
        .padding(.horizontal, dropdownAppearance == .glass ? 21 : 17)
        .padding(.bottom, 12)
        .environment(\.onTintedGlass, dropdownAppearance == .glass)
    }

    private func navigationHeader(backTo parent: Page) -> some View {
        ZStack(alignment: .leading) {
            Text(page == .help ? "Help" : "Settings")
                .font(.headline)
                .accessibilityAddTraits(.isHeader)
                .frame(maxWidth: .infinity)
            Button {
                selectPage(parent)
            } label: {
                Label("Back", systemImage: "chevron.backward")
            }
            .buttonStyle(.borderless)
            .accessibilityLabel(parent == .settings ? "Back to Settings" : "Back to usage")
            .accessibilityIdentifier(page == .help ? "help-back" : "settings-back")
        }
        .padding(.horizontal, 17)
        .padding(.vertical, 12)
    }

    private func settingsPage(compact: Bool) -> some View {
        let tabs = selectSettingsTab == nil ? SettingsTab.allCases : [settingsTab]
        return VStack(spacing: 0) {
            navigationHeader(backTo: .usage)
            Divider()
            VStack(alignment: .leading, spacing: compact ? 6 : 10) {
                if let selectSettingsTab {
                    Picker("Settings section", selection: Binding(get: { settingsTab }, set: selectSettingsTab)) {
                        ForEach(SettingsTab.allCases, id: \.self) { Text($0.title).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .frame(maxWidth: .infinity)
                    .accessibilityIdentifier("settings-tabs")
                }
                ForEach(tabs, id: \.self) { tab in
                    if tab != tabs.first { Divider() }
                    switch tab {
                    case .dropdown: dropdownSettings(compact: compact)
                    case .menuBar: menuBarSettings(compact: compact)
                    case .more: settingsToolsAndUpdates
                    }
                }
                Divider()
                HStack {
                    Button("Help") { selectPage(.help) }
                    Spacer()
                    Button("Quit QuotaBar", action: quit)
                        .keyboardShortcut("q")
                }
            }
            .controlSize(.small)
            .padding(.horizontal, 14)
            .padding(.vertical, compact ? 7 : 12)
        }
        .frame(width: 288)
        .fixedSize()
        .background {
            if dropdownAppearance == .glass {
                Color(nsColor: .windowBackgroundColor).opacity(0.47)
                    .overlay(Color.black.opacity(0.08))
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
    }

    @ViewBuilder
    private var settingsToolsAndUpdates: some View {
        if updater.supported {
            VStack(alignment: .leading, spacing: 7) {
                settingsHeading("Updates", systemImage: "arrow.down.circle")
                Toggle(
                    isOn: Binding(
                        get: { updater.automaticallyChecksForUpdates },
                        set: { if settingsActionsEnabled() { updater.automaticallyChecksForUpdates = $0 } })
                ) {
                    Text("Automatically Check for Updates").frame(maxWidth: .infinity, alignment: .leading)
                }
                .toggleStyle(.switch)
                Button("Check for Updates…", action: checkForUpdates)
                    .disabled(!updater.canCheckForUpdates)
            }
            Divider()
        }
        toolSettings
    }

    private func settingsHeading(_ title: String, systemImage: String) -> some View {
        HStack(spacing: 6) {
            Image(systemName: systemImage)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(.secondary)
                .frame(width: 15)
                .accessibilityHidden(true)
            Text(title).font(.headline).accessibilityAddTraits(.isHeader)
        }
    }

    private func settingsMenuRow<Control: View>(_ title: String, @ViewBuilder control: () -> Control) -> some View {
        HStack(spacing: 6) {
            Text(title).accessibilityHidden(true)
            Spacer(minLength: 0)
            control().labelsHidden()
        }
    }

    @ViewBuilder
    private func settingsChoice<Control: View>(
        _ title: String, compact: Bool, @ViewBuilder control: () -> Control
    ) -> some View {
        if compact {
            settingsMenuRow(title) { control().pickerStyle(.menu) }
        } else {
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(.callout.weight(.medium))
                control().labelsHidden().pickerStyle(.segmented)
            }
        }
    }

    private func dropdownSettings(compact: Bool) -> some View {
        VStack(alignment: .leading, spacing: compact ? 4 : 7) {
            if selectSettingsTab == nil { settingsHeading("Display", systemImage: "slider.horizontal.3") }
            if let selectDropdownAppearance {
                settingsMenuRow("Appearance") {
                    Picker(
                        "Appearance", selection: Binding(get: { dropdownAppearance }, set: selectDropdownAppearance)
                    ) {
                        ForEach(DropdownAppearance.allCases, id: \.self) { Text($0.title).tag($0) }
                    }
                    .accessibilityIdentifier("settings-appearance")
                }
                .help(
                    "Glass uses blue Codex and coral Claude panels. Classic uses a solid background."
                )
            }
            settingsMenuRow("Providers") {
                Picker("Providers", selection: Binding(get: { providerSelection }, set: selectProviderSelection)) {
                    ForEach(ProviderSelection.allCases, id: \.self) { Text($0.title).tag($0) }
                }
                .disabled(resetPhase == .submitting)
            }
            settingsChoice("Show Percentage As", compact: compact) {
                Picker(
                    "Show Percentage As", selection: Binding(get: { display.percentageMode }, set: selectPercentageMode)
                ) {
                    ForEach(PercentageMode.allCases, id: \.self) { Text($0.title).tag($0) }
                }
                .accessibilityIdentifier("settings-percentage-mode")
            }
            if let setPaceForecast {
                Toggle(isOn: Binding(get: { paceForecast }, set: setPaceForecast)) {
                    Text("Pace Forecast").frame(maxWidth: .infinity, alignment: .leading)
                }
                .toggleStyle(.switch)
                .help("Estimate when each limit runs out if you keep using it at your average pace so far.")
                .accessibilityIdentifier("settings-pace-forecast")
            }
            settingsChoice("Daily usage", compact: compact) {
                Picker("Daily usage", selection: Binding(get: { dailyUsageMode }, set: setDailyUsageMode)) {
                    ForEach(DailyUsageMode.allCases, id: \.self) { mode in
                        Text(mode.rawValue.capitalized).tag(mode)
                    }
                }
                .accessibilityIdentifier("settings-daily-usage")
            }
            .help("Choose what appears under each provider’s quota bars.")
        }
        .pickerStyle(.menu)
    }

    var previewReadings: [QuotaDisplay] {
        let readings = menuLayout.showsBoth ? summaries.map(\.display) : [display]
        return readings.map { reading in
            var value = reading
            value.menuBarLimits = menuBarLimits[value.provider] ?? value.menuBarLimits
            value.compactLimits = compactLimits
            value.percentageMode = display.percentageMode
            return value
        }
    }

    private func menuBarSettings(compact: Bool) -> some View {
        VStack(alignment: .leading, spacing: compact ? 4 : 7) {
            MenuBarPreview(readings: previewReadings, logos: menuLayout.showsLogos, small: smallText)
                .padding(.bottom, compact ? 0 : 3)
            if providerSelection == .both {
                settingsMenuRow("Menu Bar Shows") {
                    Picker(
                        "Menu Bar Shows",
                        selection: Binding(
                            get: { menuLayout.showsBoth }, set: { selectLayout(menuLayout.showing(both: $0)) })
                    ) {
                        Text("Both Providers").tag(true)
                        Text("Selected Provider").tag(false)
                    }
                }
            }
            Toggle(isOn: Binding(get: { menuLayout.showsLogos }, set: { selectLayout(menuLayout.showing(logos: $0)) }))
            {
                Text("Show Logos").frame(maxWidth: .infinity, alignment: .leading)
            }
            .toggleStyle(.switch)
            if let selectMenuBarLimits {
                ForEach(fiveHourChoices, id: \.self) { source in
                    settingsMenuRow("\(source.name) in Menu Bar") {
                        Picker(
                            "\(source.name) in Menu Bar",
                            selection: Binding(
                                get: { menuBarLimits[source] ?? .fiveHour }, set: { selectMenuBarLimits($0, source) })
                        ) {
                            ForEach(MenuBarLimits.allCases, id: \.self) { Text($0.title).tag($0) }
                        }
                    }
                }
            }
            if let setCompactLimits {
                Toggle(isOn: Binding(get: { compactLimits }, set: setCompactLimits)) {
                    Text("Compact Numbers").frame(maxWidth: .infinity, alignment: .leading)
                }
                .toggleStyle(.switch)
                .help(
                    "Show whole numbers in the menu bar, like 42 5:97 7:29, with short window labels and no percent signs."
                )
                .accessibilityIdentifier("settings-compact-limits")
            }
            if let setSmallText {
                Toggle(isOn: Binding(get: { smallText }, set: setSmallText)) {
                    Text("Small Menu Bar Text").frame(maxWidth: .infinity, alignment: .leading)
                }
                .toggleStyle(.switch)
                .help("Draw the menu bar readings in a smaller font.")
                .accessibilityIdentifier("settings-small-menu-bar-text")
            }
        }
        .pickerStyle(.menu)
    }

    @ViewBuilder
    private var toolSettings: some View {
        VStack(alignment: .leading, spacing: 7) {
            settingsHeading("Command-Line Tools", systemImage: "terminal")
            ForEach(UsageProvider.allCases, id: \.self) { source in
                ToolSettingsRow(
                    source: source, configuration: toolSelections[source] ?? .automatic,
                    summary: summaries.first { $0.display.provider == source }, offline: offline,
                    legacy: source == .claude && claudeUsesLegacyReport,
                    choose: { chooseCLI(source) }, automatic: { automaticCLI(source) },
                    refresh: canRefresh ? refresh : nil)
            }
        }
        if providerSelection != .codex {
            Divider()
            VStack(alignment: .leading, spacing: 6) {
                settingsHeading("Claude Configuration Folder", systemImage: "folder")
                Text(verbatim: claudeProfilePath)
                    .font(.system(.caption, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(claudeProfilePath)
                HStack {
                    Button("Choose Folder…", action: chooseClaudeProfile)
                    Button("Use Default Folder", action: useDefaultClaudeProfile)
                }
                if let action = claudeSettingsAction {
                    Button(action, action: connectClaude)
                }
                if canDisconnectClaude {
                    Button("Disconnect Claude Status Line", action: disconnectClaude)
                }
                if let claudeSetupError {
                    Text(claudeSetupError).font(.callout).foregroundStyle(.secondary)
                }
            }
            .disabled(connectingClaude)
        }
    }

    private func readingStatus(_ reading: QuotaReading) -> some View {
        let date = reading.fetchedAt
        let time = display.reportTime(date)
        let lastKnown = display.provider == .claude ? "Last known Claude limit" : "Last known limit"
        let status = display.stale ? lastKnown + " · " + time : "Limit updated " + time
        let shortStatus = display.stale ? "Last known" : "Updated"
        let includeDate = !Calendar.current.isDate(date, inSameDayAs: display.now)
        return HStack(spacing: 4) {
            Group {
                if isPresented && display.refreshing {
                    ProgressView().controlSize(.mini).accessibilityLabel("Refreshing limits")
                } else {
                    Image(systemName: display.stale ? "clock.badge.exclamationmark" : "clock")
                        .accessibilityHidden(true)
                }
            }
            .frame(width: 12, height: 12)
            ViewThatFits(in: .horizontal) {
                Text(verbatim: status)
                Text(verbatim: shortStatus + " " + time)
                VStack(alignment: .leading, spacing: 0) {
                    Text(verbatim: shortStatus)
                    if includeDate {
                        Text(date, format: Date.FormatStyle(date: .numeric, time: .omitted))
                    }
                    Text(date, format: Date.FormatStyle(date: .omitted, time: .shortened))
                }
            }
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityRepresentation {
                Text(verbatim: status).accessibilityIdentifier("limit-report-time")
            }
        }
        .font(.caption)
        .foregroundStyle(.caption)
        .help(status)
    }

    /// The available reset count shown on the Usage resets heading row, when the balance is current.
    private var resetCountText: String? {
        guard resetPhase == .ready, !resetBalanceUnconfirmed, !display.stale,
            let credits = display.reading?.resetCredits
        else { return nil }
        return "\(credits.availableCount(at: display.now)) available"
    }

    /// Whether the ordinary Use Reset button shows, beside the Usage resets heading.
    private var showsUseResetButton: Bool {
        guard resetPhase == .ready,
            let credits = display.reading?.resetCredits
        else { return false }
        return credits.canClaim(at: display.now)
    }

    private var resetSection: some View {
        VStack(alignment: .leading, spacing: 7) {
            if resetPhase == .confirming {
                Text(resetRetry ? "Retry the same reset?" : "Use one reset?")
                    .font(.headline)
                Text(
                    resetRetry
                        ? "QuotaBar will send the original request ID again. Check the outcome in Codex if you’re unsure whether it was applied."
                        : "This spends one reset if Codex can restore an eligible usage limit."
                )
                .font(.callout).foregroundStyle(.caption)
                .fixedSize(horizontal: false, vertical: true)
                HStack {
                    Spacer()
                    Button("Cancel", action: cancelReset)
                    Button(resetRetry ? "Retry Reset" : "Use 1 Reset", action: confirmReset)
                        .buttonStyle(.borderedProminent)
                }
            } else {
                if resetPhase != .storageUnavailable && resetPhase != .busy {
                    if resetBalanceUnconfirmed {
                        Text("Waiting for Codex to confirm the reset balance.").font(.callout).foregroundStyle(
                            .caption)
                    } else if display.stale && display.reading?.resetCredits != nil {
                        Text("Refresh to check your reset balance.").font(.callout).foregroundStyle(.caption)
                    } else if let nextExpiry = display.reading?.resetCredits?.nextExpiration(at: display.now) {
                        // The count sits beside Use Reset on the heading row; the expiry gets its own line.
                        Text("Next known expiry " + nextExpiry.formatted(.dateTime.month(.abbreviated).day()))
                            .font(.callout).foregroundStyle(.caption)
                            .help("Expires " + nextExpiry.formatted(date: .long, time: .shortened))
                    }
                }
                if let resetNotice {
                    Text(resetNotice).font(.callout).foregroundStyle(.caption)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let hint = disabledResetHint {
                    Text(hint).font(.callout).foregroundStyle(.caption)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if canReviewReset { Button("Review Saved Reset…", action: reviewReset) }
                if resetPhase == .submitting {
                    ProgressView().controlSize(.small).accessibilityLabel("Using reset")
                } else if resetPhase == .uncertain {
                    Button("Retry Same Reset…", action: prepareReset).disabled(!canUseReset)
                }
            }
        }
        .controlSize(.small)
    }

    private var disabledResetHint: String? {
        guard !canUseReset else { return nil }
        if resetPhase == .uncertain {
            if display.refreshing { return "Checking the reset balance…" }
            return display.stale ? "Refresh limits to retry this reset." : nil
        }
        guard !resetBalanceUnconfirmed, !display.stale, resetPhase == .ready, let reading = display.reading,
            let credits = reading.resetCredits, credits.canClaim(at: display.now)
        else { return nil }
        if display.refreshing { return "Checking the reset balance…" }
        if reading.resetOwner(for: credits.preferredCreditID(at: display.now)) == nil {
            return "Refresh limits so Codex can verify the account for this reset."
        }
        return "Waiting for Codex to update the reset balance."
    }

    private var tokenSection: some View {
        VStack(alignment: .leading, spacing: 9) {
            if let tokens {
                if tokens.partial && tokens.hasRetainedUsage {
                    Text(
                        "Partial history. Unreadable, oversized or conflicting records can leave gaps in these totals."
                    )
                    .font(.callout).foregroundStyle(.caption)
                    .fixedSize(horizontal: false, vertical: true)
                }
                if tokens.hasRetainedUsage || (!showSpend && tokens.claudeStatsLifetime != nil) {
                    TokenHistoryTable(totals: tokens, provider: display.provider, showSpend: showSpend)
                        // A closed dropdown or another provider must not leave a day selected in the chart.
                        .id(display.provider.rawValue + String(codexHistoryVisit))
                }
                if !tokens.hasRetainedUsage {
                    Text(
                        showSpend
                            ? "No retained usage available to estimate spend."
                            : tokens.partial
                                ? "Retained token history is unavailable or incomplete."
                                : "No token usage records found."
                    )
                    .font(.caption).foregroundStyle(.caption)
                }
            } else if isPresented && tokenFailure == nil {
                HStack(spacing: 7) {
                    ProgressView().controlSize(.mini)
                    Text("Counting local history…").font(.callout).foregroundStyle(.caption)
                }
            }
            if let tokenFailure {
                Text(tokenFailure).font(.callout).foregroundStyle(.caption)
            }
        }
    }

    private func quotaRow(_ window: QuotaWindow, display: QuotaDisplay) -> some View {
        let expired = display.hasReset(window)
        let name = QuotaDisplay.name(window)
        let accessibleName = display.provider.name + " " + name.lowercased()
        let percentage = display.percentage(for: window)
        return VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline) {
                Text(name).font(.system(size: 13, weight: .medium))
                    .accessibilityHidden(true)
                Spacer()
                if expired {
                    Text("Awaiting update").font(.callout).foregroundStyle(.caption)
                        .accessibilityLabel(name + ", awaiting update")
                } else {
                    let switchHint = display.percentageMode == .remaining ? "Show amount used" : "Show amount left"
                    Button {
                        selectPercentageMode(display.percentageMode.toggled)
                    } label: {
                        HStack(alignment: .firstTextBaseline, spacing: 4) {
                            Text(display.formattedPercentage(for: window))
                                .font(.system(size: 21, weight: .semibold)).monospacedDigit()
                            Text(display.percentageMode == .remaining ? "left" : "used")
                                .font(.callout).foregroundStyle(.caption)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help(switchHint)
                    .accessibilityLabel(accessibleName)
                    .accessibilityValue(display.accessibilityPercentage(for: window))
                    .accessibilityHint(switchHint)
                }
            }
            if !expired {
                if isPresented, let reset = window.resetsAt, !display.stale, display.restrictionMessage == nil {
                    let forecastChanges = paceForecast ? display.paceForecastChanges(for: window) : []
                    TimelineView(ResetCountdownSchedule(reset: reset, alsoAt: forecastChanges)) { context in
                        let forecast = paceForecast ? display.paceForecast(for: window, at: context.date) : nil
                        let remaining = reset.timeIntervalSince(context.date)
                        VStack(alignment: .leading, spacing: 6) {
                            quotaBar(
                                percentage, projected: forecast.map(display.projectedPercentage), display: display)
                            limitCaption(
                                countdown: QuotaDisplay.shortResetCountdown(remaining),
                                spokenCountdown: QuotaDisplay.resetCountdown(remaining),
                                forecast: forecast.map {
                                    QuotaDisplay.paceForecastText($0, now: context.date, mode: display.percentageMode)
                                },
                                warns: forecast?.exhausts ?? false,
                                accessibleName: accessibleName)
                        }
                    }
                } else {
                    quotaBar(percentage, projected: nil, display: display)
                }
            }
        }
    }

    /// Fill is always the reported amount. A contrasting tick marks the estimate at reset.
    private func quotaBar(_ percentage: Double, projected: Double?, display: QuotaDisplay) -> some View {
        let accent = Color(nsColor: display.provider.accentColor)
        func fraction(_ value: Double) -> CGFloat { CGFloat(min(max(value / 100, 0), 1)) }
        return GeometryReader { geometry in
            ZStack(alignment: .leading) {
                Capsule().fill(.quaternary).frame(height: 5)
                Capsule().fill(accent).frame(width: geometry.size.width * fraction(percentage), height: 5)
                if let projected {
                    let position = geometry.size.width * fraction(projected)
                    Capsule()
                        .fill(Color.primary)
                        .overlay(Capsule().strokeBorder(Color(nsColor: .windowBackgroundColor), lineWidth: 1))
                        .frame(width: 4, height: 11)
                        .offset(x: max(0, min(position - 2, geometry.size.width - 4)))
                }
            }
            .frame(maxHeight: .infinity)
        }
        .frame(height: 11)
        .accessibilityHidden(true)
    }

    /// One line under the bar: the countdown, then the forecast at the trailing edge.
    /// The visible text is short so both usually fit; the tooltip and VoiceOver keep the full sentences.
    private func limitCaption(
        countdown: String, spokenCountdown: String, forecast: String?, warns: Bool, accessibleName: String
    ) -> some View {
        let countdownText = Text(countdown)
            .font(.callout).monospacedDigit().foregroundStyle(.caption)
            .accessibilityLabel(accessibleName + ". " + spokenCountdown)
        let forecastText = forecast.map { text in
            Text(QuotaDisplay.shortPaceForecastText(text))
                .font(.callout.weight(warns ? .medium : .regular)).monospacedDigit()
                .foregroundStyle(warns ? AnyShapeStyle(.primary) : AnyShapeStyle(.caption))
                .help(text + ". This is an estimate.")
                .accessibilityLabel(accessibleName + ". " + text + ". Estimate.")
                .accessibilityIdentifier("pace-forecast")
        }
        return ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) {
                countdownText
                Spacer(minLength: 0)
                forecastText
            }
            VStack(alignment: .leading, spacing: 2) {
                countdownText
                forecastText
            }
        }
    }
}

struct ToolStatus {
    let label: String
    let guidance: String?

    init(summary: Dashboard.Summary?, offline: Bool, legacy: Bool) {
        guard let summary else {
            label = "Disabled"
            guidance = nil
            return
        }
        let display = summary.display
        if summary.missingCLI {
            label = "Setup needed"
            guidance = summary.failure
        } else if offline {
            label = "Offline"
            guidance = nil
        } else if display.refreshing {
            label = "Checking…"
            guidance = nil
        } else if let issue = summary.accountIssue {
            label = issue == .signInRequired ? "Sign-in needed" : "Switch account"
            guidance = summary.failure
        } else if let failure = summary.failure {
            label = "Check failed"
            guidance = failure
        } else if let restriction = display.restrictionMessage {
            label = "Restricted"
            guidance = restriction
        } else if legacy {
            label = "Status line"
            guidance = display.hasCurrentPercentage ? nil : "Open a Claude Code session to send a new report."
        } else if display.hasCurrentPercentage {
            label = "Connected"
            guidance = nil
        } else {
            label = display.stale ? "Out of date" : "No current limits"
            guidance = "Press ⌘R to check again."
        }
    }
}

private struct ToolSettingsRow: View {
    let source: UsageProvider
    let configuration: ProviderExecutable.Configuration
    let summary: Dashboard.Summary?
    let offline: Bool
    let legacy: Bool
    let choose: () -> Void
    let automatic: () -> Void
    let refresh: (() -> Void)?
    @LocalState private var revealingPath = false

    var body: some View {
        let status = ToolStatus(summary: summary, offline: offline, legacy: legacy)
        let mode = configuration == .automatic ? "Automatic" : "Selected file"
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Image(nsImage: ProviderLogo.image(for: source))
                    .renderingMode(.template)
                    .resizable()
                    .frame(width: 14, height: 14)
                    .foregroundStyle(Color(nsColor: source.accentColor))
                    .accessibilityHidden(true)
                Text(source.name).fontWeight(.medium)
                Spacer()
                Text(status.label).font(.callout).foregroundStyle(status.guidance == nil ? .secondary : .primary)
                if let summary, !summary.missingCLI, !offline, !summary.display.refreshing,
                    summary.failure != nil || summary.display.stale, let refresh
                {
                    Button("Refresh", action: refresh)
                        .help("Refresh enabled providers (⌘R)")
                        .accessibilityLabel("Refresh limits after \(source.name) check")
                }
            }
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("tool-status-" + source.rawValue)
            Text(verbatim: mode + (summary?.lastReport.map { " · Last report " + $0 } ?? ""))
                .font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if let guidance = status.guidance {
                Text(guidance).font(.callout).fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: 6) {
                Button("Choose…", action: choose)
                    .accessibilityLabel("Choose trusted \(source.name) executable")
                    .help("Choose a trusted \(source.name) executable")
                if configuration != .automatic {
                    Button("Use Automatic", action: automatic)
                        .accessibilityLabel("Use automatic \(source.name) detection")
                }
                Spacer(minLength: 0)
                Button(revealingPath ? "Hide Path" : "Show Path") { revealingPath.toggle() }
                    .buttonStyle(.link)
                    .accessibilityLabel((revealingPath ? "Hide " : "Show ") + source.name + " executable path")
                    .accessibilityIdentifier("tool-path-" + source.rawValue)
            }
            if revealingPath {
                Group {
                    switch configuration {
                    case .selected(let path):
                        Self.pathLabel(path ?? "The saved selection is unreadable. Choose the executable again.")
                    case .automatic:
                        AutomaticToolPath(source: source, check: summary?.completedToolChecks)
                    }
                }
                .accessibilityIdentifier("tool-location-" + source.rawValue)
            }
        }
        .onChange(of: configuration) { revealingPath = false }
    }

    private struct AutomaticToolPath: View {
        let source: UsageProvider
        let check: UInt64?
        @LocalState private var path: String?
        private struct Lookup: Hashable {
            let source: UsageProvider
            let check: UInt64?
        }
        @MainActor private static var inFlight: [Lookup: Task<String?, Never>] = [:]

        var body: some View {
            ToolSettingsRow.pathLabel(path ?? "Looking for a signed CLI…")
                .task(id: check) {
                    path = nil
                    guard !Task.isCancelled else { return }
                    let result = await resolve()
                    if !Task.isCancelled { path = result ?? "No signed CLI found. Choose a trusted file." }
                }
        }

        // Reopening the disclosure during signature verification can share the pending lookup.
        // Do not retain paths after completion or reuse one across a new provider check.
        @MainActor private func resolve() async -> String? {
            let key = Lookup(source: source, check: check)
            if let task = Self.inFlight[key] { return await task.value }
            let task = Task.detached(priority: .utility) { [source] in
                let paths = ProviderCLIPaths()
                let candidates =
                    source == .codex
                    ? QuotaSource.preferredCLIs(in: paths.home) : ClaudeUsageClient.preferredCLIs(in: paths.home)
                return paths.automaticExecutable(named: source.rawValue, preferred: candidates)?.path
            }
            Self.inFlight[key] = task
            defer { Self.inFlight[key] = nil }
            return await task.value
        }
    }

    private static func pathLabel(_ text: String) -> some View {
        Text(verbatim: text)
            .font(.system(.caption, design: .monospaced))
            .textSelection(.enabled)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct MenuBarPreview: View {
    let readings: [QuotaDisplay]
    let logos: Bool
    let small: Bool
    @Environment(\.colorScheme) private var scheme
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        let font = MenuBarBadges.font(small: small)
        let appearance = NSAppearance(named: scheme == .dark ? .darkAqua : .aqua)!
        VStack(spacing: 4) {
            if readings.count == 2 {
                let style = MenuBarBadges.Style(
                    codex: MenuBarBadges.title(readings[0]), claude: MenuBarBadges.title(readings[1]),
                    logos: logos, font: font, appearance: appearance, increaseContrast: contrast == .increased)
                let image = MenuBarBadges(style: style, loadingPhase: nil).image
                Text("Menu bar preview · \(Int(image.size.width)) pt wide")
                    .font(.caption).foregroundStyle(.secondary)
                if image.size.width <= 260 {
                    Image(nsImage: image).renderingMode(logos ? .template : .original)
                } else {
                    // Show both full-size readings even when the actual badge is wider than Settings.
                    VStack(alignment: .leading, spacing: 2) {
                        single(readings[0], font: font, appearance: appearance)
                        single(readings[1], font: font, appearance: appearance)
                    }
                }
            } else if let reading = readings.first {
                Text("Menu bar preview · \(reading.provider.name)")
                    .font(.caption).foregroundStyle(.secondary)
                single(reading, font: font, appearance: appearance)
            }
        }
        .padding(.vertical, 7)
        .frame(width: 260)
        .background(.quaternary.opacity(0.6), in: RoundedRectangle(cornerRadius: 8))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Menu bar preview")
        .accessibilityValue(readings.map(\.accessibilityTitle).joined(separator: ". "))
        .accessibilityIdentifier("menu-bar-preview")
    }

    private func single(_ reading: QuotaDisplay, font: NSFont, appearance: NSAppearance) -> some View {
        HStack(spacing: 3) {
            if logos {
                Image(nsImage: ProviderLogo.image(for: reading.provider)).renderingMode(.template)
            }
            let color = reading.provider.menuBarColor(in: appearance, increaseContrast: contrast == .increased)
            Text(verbatim: MenuBarBadges.title(reading)).font(Font(font))
                .foregroundStyle(logos ? Color.primary : Color(nsColor: color))
        }
        .frame(height: 18)
    }
}

private struct OnTintedGlassKey: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    var onTintedGlass: Bool {
        get { self[OnTintedGlassKey.self] }
        set { self[OnTintedGlassKey.self] = newValue }
    }
}

/// Gray supporting text in the dropdown. The system gray is too faint on tinted glass, so it is stronger there.
struct CaptionStyle: ShapeStyle {
    func resolve(in environment: EnvironmentValues) -> AnyShapeStyle {
        environment.onTintedGlass ? AnyShapeStyle(Color.primary.opacity(0.76)) : AnyShapeStyle(.secondary)
    }
}

extension ShapeStyle where Self == CaptionStyle {
    static var caption: CaptionStyle { .init() }
}

struct ProviderGlass: View {
    let provider: UsageProvider
    @Environment(\.colorScheme) private var scheme
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.displayScale) private var displayScale

    var body: some View {
        let tint = Color(nsColor: provider.accentColor)
        let shape = RoundedRectangle(cornerRadius: 11, style: .continuous)
        let dark = scheme == .dark
        let increased = contrast == .increased

        shape.fill(dark ? Color(white: 0.07).opacity(0.88) : .white.opacity(0.69))
            .overlay {
                shape.fill(
                    LinearGradient(
                        colors: [tint.opacity(dark ? 0.24 : 0.24), tint.opacity(dark ? 0.09 : 0.11)],
                        startPoint: .topLeading, endPoint: .bottomTrailing))
            }
            .overlay {
                shape.strokeBorder(
                    LinearGradient(
                        colors: [.white.opacity(dark ? 0.38 : 0.95), tint.opacity(increased ? 0.86 : 0.46)],
                        startPoint: .topLeading, endPoint: .bottomTrailing),
                    lineWidth: increased ? 1.5 : 1 / displayScale)
            }
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }
}

private struct CopyUsageButton: View {
    let copy: @MainActor () -> Bool
    @LocalState private var copied = false

    var body: some View {
        Button {
            copied = copy()
            if !copied { NSSound.beep() }
        } label: {
            Image(systemName: copied ? "checkmark" : "doc.on.doc")
                .frame(width: 22, height: 22)
        }
        .buttonStyle(.borderless)
        .help("Copy an image of all usage bars and expanded Details")
        .accessibilityLabel("Copy expanded usage image")
        .accessibilityIdentifier("copy-expanded-usage")
        .task(id: copied) {
            guard copied else { return }
            try? await Task.sleep(for: .seconds(1.5))
            if !Task.isCancelled { copied = false }
        }
    }
}

/// The refresh footer shows rounded-up minutes, then ticks on whole seconds through its deadline.
struct RefreshCountdownSchedule: TimelineSchedule {
    let deadline: Date

    func entries(from startDate: Date, mode: Mode) -> some Sequence<Date> {
        sequence(first: startDate) { current in
            let remaining = deadline.timeIntervalSince(current)
            guard remaining > 0 else { return nil }
            let unit: TimeInterval = remaining > 60 ? 60 : 1
            let next = deadline.addingTimeInterval((1 - ceil(remaining / unit)) * unit)
            return next > current ? next : deadline
        }
    }
}

/// Long countdowns display whole hours or minutes. Schedule the next change in the displayed unit.
struct ResetCountdownSchedule: TimelineSchedule {
    let reset: Date
    /// Extra moments to redraw, such as when a pace forecast changes. Ones at or after the reset are ignored.
    var alsoAt: [Date] = []

    func entries(from startDate: Date, mode: Mode) -> some Sequence<Date> {
        sequence(first: startDate) { current in
            guard let countdown = countdownEntry(after: current) else { return nil }
            // A hair after the moment, so a check like `date < validUntil` sees the new side of it.
            let extra = alsoAt.lazy.map { $0.addingTimeInterval(0.001) }.filter { $0 > current && $0 < reset }.min()
            return extra.map { min($0, countdown) } ?? countdown
        }
    }

    private func countdownEntry(after current: Date) -> Date? {
        let remaining = reset.timeIntervalSince(current)
        guard remaining > 0 else { return nil }
        if remaining < 60 {
            return reset.addingTimeInterval(1 - ceil(remaining))
        }
        let unit: TimeInterval = remaining >= 86_400 ? 3_600 : 60
        // The formatter rounds down, so the label changes just after the exact boundary.
        let next = current.addingTimeInterval(remaining.truncatingRemainder(dividingBy: unit) + 0.001)
        return next > current ? next : reset
    }
}

struct DetailsProviderPicker: View {
    @Binding var provider: UsageProvider
    let appearance: DropdownAppearance

    var body: some View {
        DetailsChoiceRow(
            choices: UsageProvider.allCases, selection: $provider, provider: provider, appearance: appearance,
            label: "Details provider", identifier: "details-provider-picker", title: \.name,
            choiceIdentifier: { "details-provider-" + $0.rawValue })
    }
}

private struct DetailsChoiceRow<Choice: Hashable>: View {
    let choices: [Choice]
    @Binding var selection: Choice
    let provider: UsageProvider
    let appearance: DropdownAppearance
    let label: LocalizedStringKey
    let identifier: String
    let title: (Choice) -> String
    let choiceIdentifier: (Choice) -> String
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.layoutDirection) private var layoutDirection
    @FocusState private var focusedChoice: Choice?

    var body: some View {
        HStack(spacing: 2) {
            ForEach(choices, id: \.self) { choice in
                DetailsChoiceButton(
                    title: title(choice), selected: selection == choice, provider: provider, appearance: appearance
                ) {
                    selection = choice
                }
                .focusable()
                .focused($focusedChoice, equals: choice)
                .onKeyPress(keys: [.leftArrow, .rightArrow, .space], phases: .down, action: handleKey)
                // A pointer click selects the choice without leaving keyboard focus on it.
                .simultaneousGesture(TapGesture().onEnded { focusedChoice = nil })
                .accessibilityIdentifier(choiceIdentifier(choice))
            }
        }
        .padding(2)
        .background(.quaternary, in: RoundedRectangle(cornerRadius: 7))
        .accessibilityElement(children: .contain)
        .accessibilityLabel(label)
        .accessibilityIdentifier(identifier)
    }

    private func handleKey(_ key: KeyPress) -> KeyPress.Result {
        guard isEnabled, key.modifiers.intersection([.command, .control, .option, .shift]).isEmpty,
            let focusedChoice, let index = choices.firstIndex(of: focusedChoice)
        else { return .ignored }
        if key.key == .space {
            selection = focusedChoice
            return .handled
        }
        let movesForward = (key.key == .rightArrow) == (layoutDirection == .leftToRight)
        let next = index + (movesForward ? 1 : -1)
        if choices.indices.contains(next) {
            self.focusedChoice = choices[next]
        }
        return .handled
    }
}

private struct DetailsChoiceButton: View {
    let title: String
    let selected: Bool
    let provider: UsageProvider
    let appearance: DropdownAppearance
    let action: () -> Void
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        Button(action: action) {
            // Keep titles as plain text, without native segmented-control title decoration.
            Text(verbatim: title)
                .font(.system(size: 12, weight: selected ? .semibold : .regular))
                .underline(false)
                .foregroundStyle(.primary)
                .frame(maxWidth: .infinity, minHeight: 22)
                .background {
                    if selected {
                        let shape = RoundedRectangle(cornerRadius: 5)
                        if appearance == .glass {
                            let tint = Color(nsColor: provider.accentColor)
                            shape.fill(Color(nsColor: .controlBackgroundColor).opacity(0.30))
                                .overlay {
                                    shape.fill(
                                        LinearGradient(
                                            colors: [tint.opacity(scheme == .dark ? 0.42 : 0.24), tint.opacity(0.13)],
                                            startPoint: .topLeading, endPoint: .bottomTrailing))
                                }
                        } else {
                            shape.fill(Color(nsColor: .controlBackgroundColor))
                        }
                    }
                }
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .opacity(isEnabled ? 1 : 0.5)
        .accessibilityAddTraits(selected ? [.isSelected] : [])
    }
}

/// The provider and Tokens/Spend switches stack in Details, so they share one width and line up as a column.
enum DetailsSwitch {
    static let width: CGFloat = 136
}

struct TokenHistoryHeader: View {
    let provider: UsageProvider
    @Binding var showSpend: Bool
    let appearance: DropdownAppearance
    var title = "Tokens on this Mac"

    var body: some View {
        HStack {
            Text(showSpend ? "Est. spend (USD)" : title)
                .font(.headline).accessibilityAddTraits(.isHeader)
            Spacer()
            DetailsChoiceRow(
                choices: [false, true], selection: $showSpend, provider: provider, appearance: appearance,
                label: "History metric", identifier: "history-metric-picker", title: { $0 ? "Spend" : "Tokens" },
                choiceIdentifier: { $0 ? "history-metric-spend" : "history-metric-tokens" }
            )
            .fixedSize(horizontal: false, vertical: true)
            .frame(width: DetailsSwitch.width)
            .help("Choose token counts or estimated API spend on this Mac.")
        }
    }
}

struct TokenHistoryTable: View {
    let totals: TokenTotals
    let provider: UsageProvider
    let showSpend: Bool
    @LocalState private var selectedDay: Date?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if totals.hasRetainedUsage {
                recentOverview
                HistoryStatGrid(stats: stats)
            } else if !showSpend, let lifetime = totals.claudeStatsLifetime {
                HistoryOverview(
                    title: "All time · Claude /stats", value: lifetime.formatted(.number),
                    unit: lifetime == 1 ? "token" : "tokens", spokenTitle: "All time · Claude /stats",
                    spokenValue: HistoryText.tokens(lifetime), identifier: "history-all-time",
                    help: Self.statsHelp, provider: provider, selection: .constant(nil)
                ) {}
            }
            if showSpend && totals.hasRetainedUsage {
                VStack(alignment: .leading, spacing: 3) {
                    Text("This Mac only. API rates from \(TokenPricing.tableDate).")
                    if totals.partial || totals.spend.hasPartialPeriod {
                        Text("* Partial estimate. A dash means cost is unavailable.")
                    }
                }
                .font(.caption).foregroundStyle(.caption)
                .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private static let statsHelp =
        "Claude Code’s lifetime total can include older or repeated activity. Cost estimates use retained sessions."

    private var recentOverview: some View {
        let month = amounts(count: totals.month, spend: totals.spend.month, exact: true)
        let days = showSpend || totals.month == 0 ? [] : totals.recentDays
        return HistoryOverview(
            title: "Last 30 days", value: month.shown,
            unit: showSpend ? nil : totals.month == 1 ? "token" : "tokens",
            spokenTitle: "Last 30 days", spokenValue: month.spoken, identifier: "history-month",
            help: "The last 30 days on this Mac, including today.", provider: provider,
            days: days.map { HistoryDay(date: $0.date, tokens: $0.tokens, label: $0.date.dayLabel(in: .current)) },
            firstDayLabel: days.first?.date.dayLabel(in: .current, omittingYearOf: days.last?.date) ?? "",
            lastDayLabel: "Today", chartLabel: "Daily tokens on this Mac, 30 days",
            chartIdentifier: "history-daily-chart", selection: $selectedDay
        ) {}
    }

    private var stats: [HistoryStat] {
        var stats = [
            stat("Today", count: totals.today, spend: totals.spend.today, identifier: "history-today"),
            stat("Yesterday", count: totals.yesterday, spend: totals.spend.yesterday, identifier: "history-yesterday"),
            stat("Last 7 days", count: totals.week, spend: totals.spend.week, identifier: "history-week"),
        ]
        if !showSpend, let peak = totals.peakDay {
            let exact = HistoryText.tokens(peak.tokens)
            stats.append(
                HistoryStat(
                    label: "Peak · " + peak.date.dayLabel(in: .current, omittingYearOf: .now),
                    value: HistoryText.compact(peak.tokens), spokenLabel: "Peak day",
                    spokenValue: peak.date.formatted(date: .long, time: .omitted) + ", " + exact,
                    identifier: "history-peak-day",
                    help: exact + ". The highest daily count in this provider’s retained local history."))
        }
        stats.append(
            stat(
                "All sessions", spokenLabel: "All retained sessions", count: totals.allTime,
                spend: totals.spend.allTime, identifier: "history-all-sessions",
                note: "Every session still stored on this Mac."))
        if !showSpend, provider == .claude, let lifetime = totals.claudeStatsLifetime {
            stats.append(
                HistoryStat(
                    label: "Claude /stats", value: HistoryText.compact(lifetime),
                    spokenLabel: "All time · Claude /stats", spokenValue: HistoryText.tokens(lifetime),
                    identifier: "history-all-time", help: HistoryText.tokens(lifetime) + ". " + Self.statsHelp))
        }
        return stats
    }

    private func stat(
        _ label: String, spokenLabel: String? = nil, count: Int64, spend: TokenSpendAmount, identifier: String,
        note: String? = nil
    ) -> HistoryStat {
        let amount = amounts(count: count, spend: spend, exact: false)
        let detail = showSpend ? nil : amount.spoken
        return HistoryStat(
            label: label, value: amount.shown, spokenLabel: spokenLabel ?? label, spokenValue: amount.spoken,
            identifier: identifier,
            help: note.map { note in detail.map { $0 + ". " + note } ?? note })
    }

    private func amounts(count: Int64, spend: TokenSpendAmount, exact: Bool) -> (shown: String, spoken: String) {
        guard showSpend else {
            return (exact ? count.formatted(.number) : HistoryText.compact(count), HistoryText.tokens(count))
        }
        guard let usd = spend.formattedUSD(historyPartial: totals.partial) else {
            return ("—", "estimated API cost unavailable")
        }
        let partial = totals.partial || spend.partial
        return partial
            ? (usd + "*", "partial estimated API cost, " + usd) : (usd, "estimated API cost, " + usd)
    }
}
