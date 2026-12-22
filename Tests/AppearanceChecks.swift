import AppKit
import Observation
import SwiftUI
import os

@MainActor
@Observable
private final class DetailsSelection {
    var provider = UsageProvider.codex
    var showSpend = false
    var alternateBackdrop = false
    var usesProviderCard = false
    var keyboardProbeText = ""
}

private struct DetailsRows: View {
    @Bindable var selection: DetailsSelection
    let appearance: DropdownAppearance
    static let size = CGSize(width: 340, height: 72)

    var body: some View {
        VStack(alignment: .trailing, spacing: 5) {
            HStack {
                Text("Details").font(.headline)
                Spacer()
                DetailsProviderPicker(provider: $selection.provider, appearance: appearance)
                    .frame(width: DetailsSwitch.width)
            }
            TokenHistoryHeader(provider: selection.provider, showSpend: $selection.showSpend, appearance: appearance)
        }
        .padding(.horizontal, 12)
        .frame(width: Self.size.width, height: Self.size.height)
        .background {
            if selection.usesProviderCard {
                ProviderGlass(provider: selection.provider)
            }
        }
        .background(selection.alternateBackdrop ? Color(white: 0.5) : Color(nsColor: .windowBackgroundColor))
    }
}

@MainActor
private final class AppearanceTestApplication: NSApplication {
    static var keyboardNavigation = true
    override var isFullKeyboardAccessEnabled: Bool { Self.keyboardNavigation }
}

@MainActor
private final class DetailsKeyboardPanel: NSPanel {
    override var canBecomeKey: Bool { true }
}

@main
@MainActor
enum AppearanceChecks {
    static func main() throws {
        let app = AppearanceTestApplication.shared
        app.setActivationPolicy(.accessory)
        app.finishLaunching()
        // Enable this process's own accessibility tree, as in the native menu checks.
        var appRole: CFTypeRef?
        _ = AXUIElementCopyAttributeValue(
            AXUIElementCreateApplication(getpid()), kAXRoleAttribute as CFString, &appRole)

        let captureDirectory = CommandLine.arguments.dropFirst().first.map {
            URL(fileURLWithPath: $0, isDirectory: true)
        }
        if let captureDirectory {
            try FileManager.default.createDirectory(at: captureDirectory, withIntermediateDirectories: true)
        }
        for (appearanceName, mode) in [(NSAppearance.Name.aqua, "light"), (.darkAqua, "dark")] {
            let appearance = NSAppearance(named: appearanceName)!
            for style in DropdownAppearance.allCases {
                try checkRows(
                    style: style, appearance: appearance, mode: mode,
                    destination: style == .glass ? captureDirectory : nil)
            }
            print("Details rows matched for both providers in Glass and Classic in \(mode) mode.")
        }
        for appearance in DropdownAppearance.allCases {
            checkKeyboard(appearance: appearance)
        }
        print("Arrow keys moved focus in both Details rows. Space selected the focused option in Glass and Classic.")
        print("Pointer clicks changed both Details rows without leaving keyboard focus on the clicked choice.")
        try checkCompactScreen(destination: captureDirectory)
        checkOfflineExpiry()
        for selection in ["both", "codex"] {
            for keyboardNavigation in [false, true] {
                try checkOpeningFocus(selection: selection, keyboardNavigation: keyboardNavigation)
            }
        }
        print("Opening Details or clicking its chart left no focus ring. Tab and keyboard navigation still worked.")
    }

    /// macOS outlines the focused control, so nothing may hold focus until a key or keyboard navigation asks for it.
    private static func checkOpeningFocus(selection: String, keyboardNavigation: Bool) throws {
        AppearanceTestApplication.keyboardNavigation = keyboardNavigation
        defer { AppearanceTestApplication.keyboardNavigation = true }
        let suite = testPreferencesDomain()
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(selection, forKey: "providerSelection")
        defaults.set("codex", forKey: "selectedProvider")
        defaults.set(["details"], forKey: "expandedDashboardSections")
        let now = Date()
        var fixture = QuotaReading(
            fetchedAt: now, windows: [QuotaWindow(minutes: 10080, remaining: 80, resetsAt: now + 300_000)])
        let usage = #"{"summary":{},"dailyUsageBuckets":[{"startDate":"2026-04-02","tokens":215}]}"#
        fixture.accountUsage = try JSONDecoder().decode(CodexAccountUsage.self, from: Data(usage.utf8))
        let reading = fixture
        let controller = AppDelegate(
            resetStore: UsageResets(file: URL(fileURLWithPath: suite + ".reset")), defaults: defaults,
            monitorNetwork: false, readCodex: { _ in reading }, readClaude: { reading },
            readClaudeConnectionStatus: { (.notConfigured, false) })
        controller.applicationDidFinishLaunching(Notification(name: NSApplication.didFinishLaunchingNotification))
        defer {
            controller.applicationWillTerminate(Notification(name: NSApplication.willTerminateNotification))
            NSStatusBar.system.removeStatusItem(controller.item)
        }
        let deadline = Date().addingTimeInterval(5)
        while controller.makePanel().summaries.contains(where: { $0.display.refreshing || $0.countingTokens })
            && Date() < deadline
        { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
        let panel = controller.dropdown!
        let content = panel.contentView!
        panel.alphaValue = 0
        defer { panel.dismiss() }
        func element(where matches: (AnyObject) -> Bool) -> AnyObject? {
            func visit(_ node: AnyObject) -> AnyObject? {
                if matches(node) { return node }
                for child in node.accessibilityChildren?() ?? [] {
                    if let match = visit(child as AnyObject) { return match }
                }
                return nil
            }
            return visit(panel)
        }
        func focused() -> String? {
            element { $0.isAccessibilityFocused?() == true && $0.accessibilityIdentifier?()?.isEmpty == false }?
                .accessibilityIdentifier?()
        }
        func open() {
            controller.handleClick(on: controller.item.button!, at: nil)
            settle(content)
            precondition(panel.isKeyWindow, "The focus check requires a graphical session.")
        }
        open()
        guard !keyboardNavigation else {
            precondition(panel.firstResponder !== content, "Keyboard navigation must start on a control.")
            return
        }
        precondition(focused() == nil && panel.firstResponder === content, "Opening focused \(focused() ?? "a view").")

        let resting = snapshot(content).representation(using: .png, properties: [:])
        guard let chart = element(where: { $0.accessibilityIdentifier?() == "account-daily-chart" }),
            let frame = chart.accessibilityFrame?()
        else { preconditionFailure("Missing the daily chart.") }
        let center = panel.convertPoint(fromScreen: NSPoint(x: frame.midX, y: frame.midY))
        func mouse(_ type: NSEvent.EventType) -> NSEvent {
            NSEvent.mouseEvent(
                with: type, location: center, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: panel.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
        }
        NSApp.postEvent(mouse(.leftMouseUp), atStart: true)
        panel.sendEvent(mouse(.leftMouseDown))
        if let mouseUp = NSApp.nextEvent(matching: .leftMouseUp, until: .distantPast, inMode: .default, dequeue: true) {
            panel.sendEvent(mouseUp)
        }
        settle(content)
        precondition(
            snapshot(content).representation(using: .png, properties: [:]) == resting,
            "Clicking the chart changed how it looks.")

        for _ in 0..<8 where focused() != "history-metric-tokens" {
            for type in [NSEvent.EventType.keyDown, .keyUp] {
                panel.sendEvent(
                    NSEvent.keyEvent(
                        with: type, location: .zero, modifierFlags: [],
                        timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: panel.windowNumber, context: nil,
                        characters: "\t", charactersIgnoringModifiers: "\t", isARepeat: false, keyCode: 48)!)
            }
            settle(content)
        }
        precondition(focused() == "history-metric-tokens", "Tab did not reach the Tokens choice.")
        panel.dismiss()
        open()
        precondition(focused() == nil, "Reopening kept the ring on \(focused() ?? "a view").")
    }

    private static func checkOfflineExpiry() {
        let suite = testPreferencesDomain()
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set("codex", forKey: "providerSelection")
        let controller = AppDelegate(
            resetStore: UsageResets(file: URL(fileURLWithPath: suite + ".reset")),
            defaults: defaults, monitorNetwork: false,
            readCodex: { _ in
                let now = Date()
                return QuotaReading(
                    fetchedAt: now,
                    windows: [
                        QuotaWindow(minutes: 300, remaining: 65, resetsAt: now + 1.5),
                        QuotaWindow(minutes: 10080, remaining: 80, resetsAt: now + 2.5),
                    ])
            })
        controller.applicationDidFinishLaunching(Notification(name: NSApplication.didFinishLaunchingNotification))
        defer {
            controller.applicationWillTerminate(Notification(name: NSApplication.willTerminateNotification))
            NSStatusBar.system.removeStatusItem(controller.item)
        }
        let deadline = Date().addingTimeInterval(6)
        while controller.display.refreshing && Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
        controller.dropdown.alphaValue = 0
        controller.networkChanged(available: false)
        controller.handleClick(on: controller.item.button!, at: nil)
        func saved() -> [String] { controller.dashboard.rootView.summaries[0].savedLimits }
        precondition(saved().count == 2 && controller.nextRefreshDate == nil)
        for count in [1, 0] {
            while saved().count > count && Date() < deadline {
                RunLoop.main.run(until: Date().addingTimeInterval(0.02))
            }
            precondition(saved().count == count && controller.nextRefreshDate == nil)
            precondition(controller.dashboard.rootView.summaries[0].completedToolChecks == 1)
        }
        print("An open offline dropdown retired both saved windows at reset without polling.")
    }

    private static func checkCompactScreen(destination: URL?) throws {
        let suite = testPreferencesDomain()
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set("both", forKey: "providerSelection")
        defaults.set("both", forKey: "menuBarLayout")
        defaults.set("codex", forKey: "selectedProvider")
        let now = Date()
        var fixture = QuotaReading(
            fetchedAt: now,
            windows: [
                QuotaWindow(minutes: 300, remaining: 65, resetsAt: now + 7200),
                QuotaWindow(minutes: 10080, remaining: 80, resetsAt: now + 300_000),
            ])
        var rows = (1...30).map { day in
            let date = String(format: "2026-04-%02d", day)
            let tokens = (day * 17 % 31) * 35_000_000
            return #"{"startDate":"\#(date)","tokens":\#(tokens)}"#
        }
        rows.append(#"{"startDate":"2026-03-31","tokens":215}"#)
        func profile() throws -> CodexAccountUsage {
            let json = """
                {"summary":{"lifetimeTokens":23456789012,"peakDailyTokens":1050000000,
                "currentStreakDays":38,"longestStreakDays":72},"dailyUsageBuckets":[\(rows.joined(separator: ","))]}
                """
            return try JSONDecoder().decode(CodexAccountUsage.self, from: Data(json.utf8))
        }
        fixture.accountUsage = try profile()
        let reading = fixture
        let codex = OSAllocatedUnfairLock(initialState: reading)
        let controller = AppDelegate(
            resetStore: UsageResets(file: URL(fileURLWithPath: suite + ".reset")), defaults: defaults,
            monitorNetwork: false, readCodex: { _ in codex.withLock { $0 } }, readClaude: { reading },
            readClaudeConnectionStatus: { (.notConfigured, false) })
        controller.networkChanged(available: false)
        controller.networkChanged(available: true)
        let deadline = Date().addingTimeInterval(5)
        while controller.makePanel().summaries.contains(where: { $0.display.refreshing }) && Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
        precondition(controller.makePanel().summaries.filter { $0.display.hasCurrentPercentage }.count == 2)
        let item = NSStatusBar.system.statusItem(withLength: 1)
        defer { NSStatusBar.system.removeStatusItem(item) }
        let host = NSHostingController(rootView: controller.makePanel())
        host.sizingOptions = []
        let panel = DropdownPanel(dashboard: host, maximumHeight: 310)
        panel.alphaValue = 0
        panel.animationBehavior = .none
        panel.show(under: item.button!)
        defer { panel.dismiss() }
        let content = panel.contentView!
        func present() {
            panel.presentPage(controller.makePanel())
            panel.fitToDashboard()
            settle(content)
        }
        func elements(_ id: String) -> [AnyObject] {
            var matches: [AnyObject] = []
            func visit(_ node: AnyObject) {
                if node.accessibilityIdentifier?() == id { matches.append(node) }
                for child in node.accessibilityChildren?() ?? [] { visit(child as AnyObject) }
            }
            visit(panel)
            return matches
        }
        present()
        guard let viewport = host.view.enclosingScrollView, let body = viewport.documentView,
            let footer = content.subviews.compactMap({ $0 as? NSHostingView<AnyView> }).first,
            let disclosure = elements("details-disclosure").first as? NSButton
        else { preconditionFailure("Missing scroll view, footer or disclosure.") }
        precondition(viewport.hasVerticalScroller && viewport.documentVisibleRect.minY == 0)
        precondition(elements("pace-forecast").count == 4)
        precondition(host.rootView.contentScale == 1 && body.frame.height > 310 && panel.frame.height == 310)
        precondition(panel.makeFirstResponder(disclosure) && disclosure.accessibilityPerformPress())
        present()
        precondition(disclosure.isAccessibilityExpanded() && panel.firstResponder === disclosure)
        precondition(disclosure.superview === body && viewport.documentVisibleRect.intersects(disclosure.frame))
        let bottom = viewport.documentVisibleRect.minY
        let pinned = footer.frame
        precondition(bottom > 0 && pinned.maxY == viewport.frame.minY)
        present()
        precondition(viewport.documentVisibleRect.minY == bottom)
        precondition(panel.isVisible && host.rootView.isPresented, "Dismissed before checking short-screen export.")
        guard let data = panel.expandedUsagePNG(), let bitmap = NSBitmapImageRep(data: data) else {
            preconditionFailure("Copy failed on a short screen.")
        }
        let fullHeight = (body.frame.height + pinned.height) * panel.backingScaleFactor
        precondition(
            bitmap.pixelsHigh == Int(fullHeight) && CGFloat(bitmap.pixelsHigh) > 310 * panel.backingScaleFactor)
        precondition(panel.firstResponder === disclosure && viewport.documentVisibleRect.minY == bottom)
        precondition(elements("account-lifetime").count == 1 && elements("account-daily-chart").count == 1)
        if let destination {
            try data.write(to: destination.appendingPathComponent("account-details.png"))
        }
        func key(_ string: String, _ code: UInt16) {
            let event = NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: .function,
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: panel.windowNumber, context: nil,
                characters: string, charactersIgnoringModifiers: string, isARepeat: false, keyCode: code)!
            NSApp.sendEvent(event)
            settle(content)
        }
        key("\u{f729}", 115)
        precondition(
            viewport.documentVisibleRect.minY == 0 && !viewport.documentVisibleRect.intersects(disclosure.frame))
        key("\u{f72d}", 121)
        precondition(viewport.documentVisibleRect.minY > 0 && footer.frame == pinned)
        key("\u{f72b}", 119)
        precondition(viewport.documentVisibleRect.maxY == body.bounds.height && footer.frame == pinned)
        key("\u{f72c}", 116)
        precondition(viewport.documentVisibleRect.maxY < body.bounds.height)

        func press(_ identifier: String) {
            precondition(elements(identifier).first?.accessibilityPerformPress?() == true, identifier)
            present()
        }
        precondition(elements("account-earlier").count == 1 && elements("account-later").count == 1)
        press("account-earlier")
        precondition(host.rootView.codexHistoryEnd == reading.accountUsage!.periods[1].end)
        precondition(elements("account-earlier")[0].isAccessibilityEnabled?() == false)
        precondition(elements("account-later")[0].isAccessibilityEnabled?() == true)
        precondition(
            elements("account-daily-chart").first?.accessibilityValueDescription?()?.contains("215 tokens") == true)
        for days in [7, 30] {
            let total = elements("account-total-\(days)")[0]
            let text = (total.accessibilityLabel?() ?? "") + ", " + (total.accessibilityValueDescription?() ?? "")
            precondition(text.contains("1 of \(days) days") && text.contains("215"), text)
        }
        func chartValue() -> String { elements("account-daily-chart")[0].accessibilityValueDescription?() ?? "" }
        let selected = chartValue()
        precondition(elements("account-daily-chart")[0].accessibilityPerformDecrement?() == true)
        settle(content)
        precondition(chartValue().contains("No report"))
        precondition(elements("account-daily-chart")[0].accessibilityPerformIncrement?() == true)
        settle(content)
        precondition(chartValue() == selected)
        rows.append(#"{"startDate":"2026-05-01","tokens":326}"#)
        let nextDay = try profile()
        codex.withLock { $0.accountUsage = nextDay }
        controller.makePanel().refresh()
        let refreshDeadline = Date().addingTimeInterval(5)
        while controller.makePanel().summaries.contains(where: { $0.display.refreshing }) && Date() < refreshDeadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
        present()
        precondition(host.rootView.display.accountUsage?.latestDay?.tokens == 326)
        precondition(chartValue() == selected, "A new report changed the selected date to \(chartValue())")
        press("account-later")
        precondition(host.rootView.codexHistoryEnd == nil && chartValue().contains("326 tokens"))
        precondition(elements("history-daily-chart").isEmpty, "Codex must show one combined history.")
        press("history-metric-spend")
        precondition(elements("account-lifetime").isEmpty && elements("account-daily-chart").isEmpty)
        precondition(elements("history-daily-chart").isEmpty, "An empty local history must not draw a chart.")
        press("history-metric-tokens")
        precondition(elements("account-lifetime").count == 1)

        controller.networkChanged(available: false)
        present()
        precondition(elements("offline-status").count == 1 && elements("pace-forecast").isEmpty)
        precondition(
            elements("account-lifetime").count == 1 && chartValue().contains("326 tokens"),
            "Reported history must stay readable offline.")
        controller.makePanel().selectPage(.settings)
        controller.makePanel().selectSettingsTab?(.menuBar)
        present()
        precondition(elements("menu-bar-preview").count == 1 && viewport.documentVisibleRect.minY == 0)
        let tool = URL(fileURLWithPath: suite + "-" + String(repeating: "example-", count: 12) + "codex")
        try Data("#!/bin/sh\nexit 1\n".utf8).write(to: tool)
        defer { try? FileManager.default.removeItem(at: tool) }
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: tool.path)
        try ProviderExecutable.choose(tool, name: "codex", defaults: defaults)
        controller.makePanel().selectSettingsTab?(.more)
        present()
        precondition(elements("menu-bar-preview").isEmpty && elements("tool-path-codex").count == 1)
        precondition(elements("tool-path-claude").count == 1)
        precondition(elements("tool-location-codex").isEmpty)
        let initialHeight = body.frame.height
        precondition(elements("tool-path-codex").first?.accessibilityPerformPress?() == true)
        settle(content)
        settle(content)
        precondition(elements("tool-location-codex").count == 1)
        precondition(
            body.frame.height > initialHeight && panel.frame.width == 288, "The path must wrap and resize Settings.")
        let location = elements("tool-location-codex")[0]
        let readValue: (() -> Any?)? = location.accessibilityValue
        precondition(readValue?() as? String == tool.path || location.accessibilityLabel?() == tool.path)
        controller.makePanel().selectPage(.help)
        present()
        precondition(viewport.hasVerticalScroller && host.rootView.contentScale == 1)
        precondition(elements("tool-path-codex").isEmpty)
        controller.makePanel().selectPage(.settings)
        present()
        precondition(
            elements("tool-location-codex").isEmpty, "A new Settings visit must hide the previously revealed path.")
        print("Short screen retained text size, focus, fixed footer, keyboard scrolling and full-height PNG export.")
    }

    private static func checkRows(
        style: DropdownAppearance, appearance: NSAppearance, mode: String, destination: URL?
    ) throws {
        let selection = DetailsSelection()
        let host = NSHostingView(rootView: DetailsRows(selection: selection, appearance: style))
        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: DetailsRows.size), styleMask: .borderless,
            backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.appearance = appearance
        window.contentView = host
        window.orderBack(nil)
        precondition(host.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == appearance.name)

        let states: [(provider: UsageProvider, spend: Bool)] = [
            (.codex, false), (.codex, true), (.claude, true), (.claude, false), (.codex, false),
        ]
        for (index, state) in states.enumerated() {
            settle(host)
            precondition(
                selection.provider == state.provider && selection.showSpend == state.spend,
                "An accessibility press failed to change the Details selection.")
            let codex = ButtonTarget(
                "Codex", id: "details-provider-codex", in: window, selected: state.provider == .codex)
            let claude = ButtonTarget(
                "Claude", id: "details-provider-claude", in: window, selected: state.provider == .claude)
            let tokens = ButtonTarget("Tokens", id: "history-metric-tokens", in: window, selected: !state.spend)
            let spend = ButtonTarget("Spend", id: "history-metric-spend", in: window, selected: state.spend)
            for (upper, lower) in [(codex, tokens), (claude, spend)] {
                precondition(
                    abs(upper.frame.minX - lower.frame.minX) < 0.75
                        && abs(upper.frame.width - lower.frame.width) < 0.75
                        && abs(upper.frame.height - lower.frame.height) < 0.75
                        && upper.frame.minY > lower.frame.maxY,
                    "The two Details rows must have equal, vertically aligned controls.")
            }
            precondition(codex.frame.maxX <= claude.frame.minX && tokens.frame.maxX <= spend.frame.minX)

            let currentProvider = state.provider == .codex ? codex : claude
            let currentMetric = state.spend ? spend : tokens
            let bitmap = snapshot(host)
            let fill = matchingFill(
                provider: currentProvider, metric: currentMetric, from: bitmap, host: host, window: window)
            checkTint(fill, provider: state.provider, style: style)
            if let destination, index < states.count - 1 {
                let metric = state.spend ? "spend" : "tokens"
                let file = destination.appendingPathComponent("\(state.provider.rawValue)-\(mode)-\(metric).png")
                selection.usesProviderCard = true
                settle(host)
                try snapshot(host).representation(using: .png, properties: [:])!.write(to: file)
                selection.usesProviderCard = false
                settle(host)
            }

            guard states.indices.contains(index + 1) else {
                if style == .glass {
                    selection.alternateBackdrop = true
                    settle(host)
                    let alternate = matchingFill(
                        provider: currentProvider, metric: currentMetric, from: snapshot(host),
                        host: host, window: window)
                    precondition(
                        fill.difference(from: alternate) > 0.05, "The selected glass fill must show the backdrop.")
                }
                break
            }
            let next = states[index + 1]
            if next.provider != state.provider {
                (next.provider == .codex ? codex : claude).press()
            } else {
                (next.spend ? spend : tokens).press()
            }
        }
    }

    private static func checkKeyboard(appearance: DropdownAppearance) {
        let selection = DetailsSelection()
        @Bindable var editableSelection = selection
        let fixture = VStack {
            TextField("Outside Details", text: $editableSelection.keyboardProbeText)
                .accessibilityIdentifier("outside-details")
                .padding(.horizontal, 12)
            DetailsRows(selection: selection, appearance: appearance)
        }
        let host = NSHostingView(rootView: fixture)
        let panel = DetailsKeyboardPanel(
            contentRect: NSRect(x: 100, y: 100, width: 340, height: 120), styleMask: [.titled, .nonactivatingPanel],
            backing: .buffered, defer: false)
        panel.isReleasedWhenClosed = false
        defer { panel.close() }
        panel.contentView = host
        panel.makeKeyAndOrderFront(nil)
        settle(host)
        precondition(panel.isKeyWindow, "The Details keyboard fixture requires a graphical session.")

        func focusedIdentifier(_ element: AnyObject) -> String? {
            for child in element.accessibilityChildren?() ?? [] {
                if let focused = focusedIdentifier(child as AnyObject) { return focused }
            }
            guard element.isAccessibilityFocused?() == true else { return nil }
            return element.accessibilityIdentifier?()
        }

        func send(_ characters: String, code: UInt16, modifiers: NSEvent.ModifierFlags = []) {
            for type in [NSEvent.EventType.keyDown, .keyUp] {
                guard
                    let event = NSEvent.keyEvent(
                        with: type, location: .zero, modifierFlags: modifiers,
                        timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: panel.windowNumber, context: nil,
                        characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code
                    )
                else { preconditionFailure("Could not create a Details keyboard event.") }
                panel.sendEvent(event)
            }
            settle(host)
        }

        func tabTo(_ id: String) {
            for _ in 0..<6 {
                if focusedIdentifier(panel) == id { return }
                send("\t", code: 48)
            }
            precondition(focusedIdentifier(panel) == id, "Tab did not reach \(id).")
        }

        func click(_ label: String, id: String) {
            let button = ButtonTarget(label, id: id, in: panel, selected: false)
            let center = panel.convertPoint(fromScreen: NSPoint(x: button.frame.midX, y: button.frame.midY))
            func event(_ type: NSEvent.EventType) -> NSEvent {
                NSEvent.mouseEvent(
                    with: type, location: center, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                    windowNumber: panel.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
            }
            let app = NSApplication.shared
            // AppKit may consume the mouse-up while it is tracking the mouse-down.
            app.postEvent(event(.leftMouseUp), atStart: true)
            panel.sendEvent(event(.leftMouseDown))
            if let mouseUp = app.nextEvent(matching: .leftMouseUp, until: .distantPast, inMode: .default, dequeue: true)
            {
                panel.sendEvent(mouseUp)
            }
            settle(host)
            _ = ButtonTarget(label, id: id, in: panel, selected: true)
            precondition(focusedIdentifier(panel) != id, "Clicking \(label) left keyboard focus on the choice.")
        }

        func right() { send("\u{f703}", code: 124, modifiers: [.numericPad, .function]) }
        func left() { send("\u{f702}", code: 123, modifiers: [.numericPad, .function]) }
        func space() { send(" ", code: 49) }

        click("Claude", id: "details-provider-claude")
        click("Spend", id: "history-metric-spend")
        click("Codex", id: "details-provider-codex")
        click("Tokens", id: "history-metric-tokens")

        tabTo("details-provider-codex")
        right()
        precondition(focusedIdentifier(panel) == "details-provider-claude" && selection.provider == .codex)
        space()
        _ = ButtonTarget("Claude", id: "details-provider-claude", in: panel, selected: true)
        precondition(selection.provider == .claude && !selection.showSpend)
        left()
        precondition(focusedIdentifier(panel) == "details-provider-codex" && selection.provider == .claude)
        space()
        _ = ButtonTarget("Codex", id: "details-provider-codex", in: panel, selected: true)
        precondition(selection.provider == .codex && !selection.showSpend)

        tabTo("history-metric-tokens")
        right()
        precondition(focusedIdentifier(panel) == "history-metric-spend" && !selection.showSpend)
        space()
        _ = ButtonTarget("Spend", id: "history-metric-spend", in: panel, selected: true)
        precondition(selection.showSpend && selection.provider == .codex)
        left()
        precondition(focusedIdentifier(panel) == "history-metric-tokens" && selection.showSpend)
        space()
        _ = ButtonTarget("Tokens", id: "history-metric-tokens", in: panel, selected: true)
        precondition(!selection.showSpend && selection.provider == .codex)

        tabTo("outside-details")
        right()
        precondition(!selection.showSpend && selection.provider == .codex)
    }

    private static func settle(_ host: NSView) {
        // SwiftUI commits accessibility and display updates on the AppKit run loop.
        RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.02))
        host.layoutSubtreeIfNeeded()
    }

    private static func snapshot(_ host: NSView) -> NSBitmapImageRep {
        guard let bitmap = host.bitmapImageRepForCachingDisplay(in: host.bounds) else {
            preconditionFailure("The Details rows could not be captured.")
        }
        host.cacheDisplay(in: host.bounds, to: bitmap)
        return bitmap
    }

    private static func matchingFill(
        provider: ButtonTarget, metric: ButtonTarget, from bitmap: NSBitmapImageRep, host: NSView, window: NSWindow
    ) -> Pixel {
        let bounds = window.convertToScreen(host.convert(host.bounds, to: nil))
        let providerFill = Pixel(from: bitmap, in: provider.frame, bounds: bounds)
        let metricFill = Pixel(from: bitmap, in: metric.frame, bounds: bounds)
        precondition(
            providerFill.difference(from: metricFill) < 0.015,
            "Selected Details buttons must have matching fills. Provider \(providerFill), metric \(metricFill).")
        return providerFill
    }

    private static func checkTint(_ fill: Pixel, provider: UsageProvider, style: DropdownAppearance) {
        if style == .classic {
            precondition(fill.chroma < 0.025, "Classic selection must stay neutral.")
        } else if provider == .codex {
            precondition(
                fill.blue > fill.green + 0.025 && fill.blue > fill.red + 0.035, "Codex must tint both rows blue.")
        } else {
            precondition(
                fill.red > fill.green + 0.025 && fill.red > fill.blue + 0.035, "Claude must tint both rows orange.")
        }
    }

    private struct ButtonTarget {
        let element: AnyObject
        let frame: NSRect
        let label: String

        @MainActor init(_ label: String, id: String, in window: NSWindow, selected: Bool) {
            var matches: [AnyObject] = []
            func visit(_ node: AnyObject) {
                if node.accessibilityIdentifier?() == id { matches.append(node) }
                for child in node.accessibilityChildren?() ?? [] { visit(child as AnyObject) }
            }
            visit(window)
            precondition(matches.count == 1, "Expected one accessible \(label) control.")
            let element = matches[0]
            precondition(element.accessibilityRole?() == .button && element.accessibilityLabel?() == label)
            precondition(
                (element.isAccessibilitySelected?() ?? false) == selected,
                "\(label) has the wrong accessible selection state.")
            guard let frame = element.accessibilityFrame?(), frame.width > 40, frame.height > 16 else {
                preconditionFailure("\(label) must have a visible button-sized target.")
            }
            self.element = element
            self.frame = frame
            self.label = label
        }

        @MainActor func press() {
            precondition(element.accessibilityPerformPress?() == true, "\(label) has no working accessibility press.")
        }
    }

    private struct Pixel {
        let red: CGFloat
        let green: CGFloat
        let blue: CGFloat

        var chroma: CGFloat { max(red, green, blue) - min(red, green, blue) }

        @MainActor init(from bitmap: NSBitmapImageRep, in frame: NSRect, bounds: NSRect) {
            precondition(bounds.contains(frame), "The Details row must fit within the snapshot.")
            // Sample inside the rounded fill, outside centered button text. AX screen coordinates start at bottom left.
            let x = Int((frame.minX + 8 - bounds.minX) * CGFloat(bitmap.pixelsWide) / bounds.width)
            let y = Int((bounds.maxY - frame.midY) * CGFloat(bitmap.pixelsHigh) / bounds.height)
            guard let color = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else {
                preconditionFailure("The Details control contains an unreadable pixel.")
            }
            red = color.redComponent
            green = color.greenComponent
            blue = color.blueComponent
        }

        func difference(from other: Pixel) -> CGFloat {
            max(abs(red - other.red), abs(green - other.green), abs(blue - other.blue))
        }
    }
}
