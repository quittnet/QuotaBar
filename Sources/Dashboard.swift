import AppKit
import SwiftUI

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

        func dailyUsage(mode: DailyUsageMode) -> String? {
            let unavailable: String
            switch mode {
            case .off: return nil
            case .tokens: unavailable = "Tokens unavailable"
            case .spend: unavailable = "Spend unavailable"
            case .both: unavailable = "Usage unavailable"
            }
            guard let tokens else { return countingTokens ? "Counting…" : unavailable }
            guard tokens.hasRetainedUsage else { return unavailable }

            let count = tokens.today.formatted(.number) + (tokens.today == 1 ? " token" : " tokens")
            let partialSuffix = " (partial)"
            let tokenSummary = count + (tokens.partial ? partialSuffix : "")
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
    private(set) var summaries: [Summary]
    let nextAutoRefresh: Date?
    let selectProvider: @MainActor @Sendable (UsageProvider) -> Void
    let providerSelection: ProviderSelection
    let selectProviderSelection: @MainActor @Sendable (ProviderSelection) -> Void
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
    /// Without this, Settings shows every section on one page.
    var selectSettingsTab: (@MainActor @Sendable (SettingsTab) -> Void)? = nil
    let page: Page
    let selectPage: @MainActor @Sendable (Page) -> Void
    let detailsExpanded: Bool
    let setDetailsExpanded: @MainActor @Sendable (Bool) -> Void
    let showSpend: Bool
    let setShowSpend: @MainActor @Sendable (Bool) -> Void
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
        display = QuotaDisplay(
            reading: nil, now: display.now, failed: false, refreshing: false,
            provider: display.provider, percentageMode: display.percentageMode)
        summaries = []
        failure = nil
        tokens = nil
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
            usagePage.accessibilityHidden(!isPresented)
        }
    }

    private var usagePage: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(summaries, id: \.display.provider) { summary in
                if summary.display.provider != summaries.first?.display.provider {
                    if dropdownAppearance == .glass {
                        Spacer().frame(height: 8).accessibilityHidden(true)
                    } else {
                        Divider().padding(.vertical, 12)
                    }
                }
                VStack(alignment: .leading, spacing: 0) {
                    limitSection(summary.display, failure: summary.failure, missingCLI: summary.missingCLI)
                    if let daily = summary.dailyUsage(mode: dailyUsageMode) {
                        Text(verbatim: "Today · " + daily)
                            .font(.callout).foregroundStyle(.secondary).monospacedDigit()
                            .fixedSize(horizontal: false, vertical: true)
                            .padding(.top, 8)
                            .help(
                                "Usage recorded on this Mac since midnight. Spend is estimated in USD at standard API rates from \(TokenPricing.tableDate)."
                            )
                            .accessibilityLabel(
                                summary.display.provider.name + " today, "
                                    + daily.replacingOccurrences(of: "≈", with: "estimated "))
                    }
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
                .background {
                    if dropdownAppearance == .glass {
                        ProviderGlass(provider: display.provider)
                            .padding(.horizontal, -8).padding(.vertical, -6)
                    }
                }
                .padding(.top, 12)
            }
        }
        .padding(.horizontal, 17)
        .padding(.top, dropdownAppearance == .glass ? 9 : 17)
        .padding(.bottom, detailsExpanded ? 17 : 6)
        .frame(width: 316, alignment: .leading)
        .fixedSize(horizontal: false, vertical: true)
        .scaleEffect(contentScale)
    }

    @ViewBuilder
    private func limitSection(_ display: QuotaDisplay, failure: String?, missingCLI: Bool) -> some View {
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
            Spacer()
        }
        .padding(.bottom, dropdownAppearance == .glass ? 8 : 12)

        if missingCLI {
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
            Text(restriction).font(.callout).foregroundStyle(.secondary)
        } else if let failure, !display.refreshing {
            Label(failure, systemImage: "exclamationmark.circle")
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        } else if display.stale {
            Text(display.refreshing ? "Checking your limits…" : "Current limit unavailable")
                .font(.callout).foregroundStyle(.secondary)
        } else if display.windows.isEmpty {
            Text(
                display.refreshing
                    ? "Checking your limits…"
                    : (display.provider == .claude && failure == nil
                        ? "No current Claude limit reported" : "Usage unavailable")
            )
            .font(.callout)
            .foregroundStyle(.secondary)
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
            TokenHistoryHeader(
                provider: display.provider, showSpend: Binding(get: { showSpend }, set: setShowSpend),
                appearance: dropdownAppearance)
            tokenSection
                .help(
                    showSpend
                        ? "Estimated USD at standard API token rates for local \(display.provider.name) history. Excludes subscription charges and tool fees."
                        : "Includes input, output and cached tokens recorded in local \(display.provider.name) history. Day boundaries use your Mac’s time zone."
                )

            if display.stale || display.restrictionMessage != nil, !display.windows.isEmpty {
                Text(display.stale ? "Last reported limits" : "Reported quota windows").font(.headline)
                ForEach(Array(display.windows.enumerated()), id: \.offset) { _, window in
                    quotaRow(window, display: display)
                }
            }

            if failure == nil && display.windows.isEmpty && display.restrictionMessage == nil {
                Text(
                    display.provider == .claude
                        ? "API-billed sessions show local usage history."
                        : "Fetching the latest reading from Codex."
                )
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            }

            if showsResetArea {
                Divider().padding(.top, 2)
                // The usual Use Reset button shares the heading's row to keep the section short.
                HStack(spacing: 8) {
                    Text("Usage resets").font(.headline).accessibilityAddTraits(.isHeader)
                    Spacer(minLength: 0)
                    if let resetCountText {
                        Text(resetCountText).font(.callout).foregroundStyle(.secondary)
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
                    Text(verbatim: QuotaDisplay.refreshCountdown(nextAutoRefresh.timeIntervalSince(context.date)))
                        .font(.caption)
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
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
        .padding(.horizontal, 17)
        .padding(.bottom, 12)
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
                Color(nsColor: .windowBackgroundColor).opacity(0.35)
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

    private func menuBarSettings(compact: Bool) -> some View {
        VStack(alignment: .leading, spacing: compact ? 4 : 7) {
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
                HStack(spacing: 6) {
                    Image(nsImage: ProviderLogo.image(for: source))
                        .renderingMode(.template)
                        .resizable()
                        .frame(width: 14, height: 14)
                        .foregroundStyle(Color(nsColor: source.accentColor))
                        .accessibilityHidden(true)
                    Text(source.name)
                    Spacer()
                    Button("Choose…") { chooseCLI(source) }
                        .accessibilityLabel("Choose trusted \(source.name) executable")
                        .help("Choose a trusted \(source.name) executable")
                    Button("Use Automatic") { automaticCLI(source) }
                        .accessibilityLabel("Use automatic \(source.name) detection")
                }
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
        .foregroundStyle(.secondary)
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
                .font(.callout).foregroundStyle(.secondary)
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
                            .secondary)
                    } else if display.stale && display.reading?.resetCredits != nil {
                        Text("Refresh to check your reset balance.").font(.callout).foregroundStyle(.secondary)
                    } else if let nextExpiry = display.reading?.resetCredits?.nextExpiration(at: display.now) {
                        // The count sits beside Use Reset on the heading row; the expiry gets its own line.
                        Text("Next known expiry " + nextExpiry.formatted(.dateTime.month(.abbreviated).day()))
                            .font(.callout).foregroundStyle(.secondary)
                            .help("Expires " + nextExpiry.formatted(date: .long, time: .shortened))
                    }
                }
                if let resetNotice {
                    Text(resetNotice).font(.callout).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let hint = disabledResetHint {
                    Text(hint).font(.callout).foregroundStyle(.secondary)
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
                    Text("Partial history · Totals cover the readable records.")
                        .font(.callout).foregroundStyle(.secondary)
                }
                if tokens.hasRetainedUsage || (!showSpend && tokens.claudeStatsLifetime != nil) {
                    TokenHistoryTable(totals: tokens, provider: display.provider, showSpend: showSpend)
                }
                if !tokens.hasRetainedUsage {
                    Text(
                        showSpend
                            ? "No retained usage available to estimate spend."
                            : tokens.partial
                                ? "Retained token history is unavailable or incomplete."
                                : "No token usage records found."
                    )
                    .font(.caption).foregroundStyle(.secondary)
                }
            } else if isPresented && tokenFailure == nil {
                HStack(spacing: 7) {
                    ProgressView().controlSize(.mini)
                    Text("Counting local history…").font(.callout).foregroundStyle(.secondary)
                }
            }
            if let tokenFailure {
                Text(tokenFailure).font(.callout).foregroundStyle(.secondary)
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
                    Text("Awaiting update").font(.callout).foregroundStyle(.secondary)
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
                                .font(.callout).foregroundStyle(.secondary)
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

    /// The usage bar. With a forecast, a lighter stretch shows the change projected by the reset.
    private func quotaBar(_ percentage: Double, projected: Double?, display: QuotaDisplay) -> some View {
        let accent = Color(nsColor: display.provider.accentColor)
        func fraction(_ value: Double) -> CGFloat { CGFloat(min(max(value / 100, 0), 1)) }
        let solid = min(percentage, projected ?? percentage)
        let reach = max(percentage, projected ?? percentage)
        return GeometryReader { geometry in
            ZStack(alignment: .leading) {
                Capsule().fill(.quaternary)
                if reach > solid {
                    Capsule().fill(accent.opacity(0.35)).frame(width: geometry.size.width * fraction(reach))
                }
                Capsule().fill(accent).frame(width: geometry.size.width * fraction(solid))
            }
        }
        .frame(height: 5)
        .accessibilityHidden(true)
    }

    /// One line under the bar: the countdown, then the forecast at the trailing edge.
    /// The visible text is short; VoiceOver keeps the full sentences.
    private func limitCaption(
        countdown: String, spokenCountdown: String, forecast: String?, warns: Bool, accessibleName: String
    ) -> some View {
        let countdownText = Text(countdown)
            .font(.callout).monospacedDigit().foregroundStyle(.secondary)
            .accessibilityLabel(accessibleName + ". " + spokenCountdown)
        let forecastText = forecast.map { text in
            Text(QuotaDisplay.shortPaceForecastText(text))
                .font(.callout.weight(warns ? .medium : .regular)).monospacedDigit()
                .foregroundStyle(warns ? .primary : .secondary)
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

        shape.fill(dark ? Color(white: 0.11).opacity(0.84) : .white.opacity(0.69))
            .overlay {
                shape.fill(
                    LinearGradient(
                        colors: [tint.opacity(dark ? 0.28 : 0.17), tint.opacity(dark ? 0.09 : 0.055)],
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
    // Select the State property wrapper explicitly on command-line SDKs that also declare a State macro.
    private typealias CopyFeedbackState = State<Bool>
    let copy: @MainActor () -> Bool
    @CopyFeedbackState private var copied = false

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
                                .overlay {
                                    shape.strokeBorder(.white.opacity(scheme == .dark ? 0.16 : 0.70), lineWidth: 0.5)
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

    var body: some View {
        HStack {
            Text(showSpend ? "Est. spend (USD)" : "Tokens on this Mac")
                .font(.headline).accessibilityAddTraits(.isHeader)
            Spacer()
            DetailsChoiceRow(
                choices: [false, true], selection: $showSpend, provider: provider, appearance: appearance,
                label: "History metric", identifier: "history-metric-picker", title: { $0 ? "Spend" : "Tokens" },
                choiceIdentifier: { $0 ? "history-metric-spend" : "history-metric-tokens" }
            )
            .fixedSize(horizontal: false, vertical: true)
            .frame(width: DetailsSwitch.width)
            .help("Choose token counts or estimated spend at standard API rates.")
        }
    }
}

struct TokenHistoryTable: View {
    let totals: TokenTotals
    let provider: UsageProvider
    let showSpend: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            Grid(alignment: .trailing, horizontalSpacing: 8, verticalSpacing: 9) {
                if !showSpend, provider == .claude, let lifetime = totals.claudeStatsLifetime {
                    row("All time · Claude /stats", count: lifetime, spend: nil)
                        .help(
                            "Claude Code’s lifetime total can include older or repeated activity. Cost estimates use retained sessions."
                        )
                }
                if totals.hasRetainedUsage {
                    row("All retained sessions", count: totals.allTime, spend: totals.spend.allTime)
                    row("Last 30 days", count: totals.month, spend: totals.spend.month)
                    row("Last 7 days", count: totals.week, spend: totals.spend.week)
                    row("Yesterday", count: totals.yesterday, spend: totals.spend.yesterday)
                    row("Today", count: totals.today, spend: totals.spend.today)
                }
            }
            if !showSpend, totals.hasRetainedUsage, let peak = totals.peakDay {
                Divider().padding(.vertical, 3)
                HStack(alignment: .firstTextBaseline) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Peak day").font(.callout.weight(.medium))
                        Text(peak.date, format: .dateTime.year().month(.abbreviated).day())
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 6)
                    Text(peak.tokens, format: .number)
                        .font(.callout.weight(.semibold))
                        .monospacedDigit()
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("Peak day")
                .accessibilityValue(
                    peak.date.formatted(date: .long, time: .omitted) + ", " + peak.tokens.formatted(.number)
                        + (peak.tokens == 1 ? " token" : " tokens")
                )
                .accessibilityIdentifier("history-peak-day")
                .help("The highest daily token count in this provider’s retained local history.")
            }
            if showSpend && totals.hasRetainedUsage {
                Text("All periods use API rates from \(TokenPricing.tableDate).")
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if totals.partial || totals.spend.hasPartialPeriod {
                    Text("* Partial estimate. A dash means cost is unavailable.")
                        .font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    private func row(_ period: String, count: Int64, spend: TokenSpendAmount?) -> some View {
        GridRow(alignment: .firstTextBaseline) {
            Text(period).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityHidden(true)
            if showSpend {
                let amount = spend?.formattedUSD(historyPartial: totals.partial)
                let partial = totals.partial || spend?.partial == true
                Text(verbatim: amount.map { partial ? $0 + "*" : $0 } ?? "—")
                    .accessibilityLabel(
                        period + ", "
                            + (amount.map { (partial ? "partial estimated API cost, " : "estimated API cost, ") + $0 }
                                ?? "estimated API cost unavailable"))
            } else {
                Text(verbatim: count.formatted(.number))
                    .accessibilityLabel(period + ", " + count.formatted(.number) + (count == 1 ? " token" : " tokens"))
            }
        }
        .font(.callout)
        .monospacedDigit()
    }
}
