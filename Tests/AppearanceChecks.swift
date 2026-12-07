import AppKit
import Observation
import SwiftUI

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
    override var isFullKeyboardAccessEnabled: Bool { true }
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
