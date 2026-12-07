import AppKit
import SwiftUI

/// Keep one content host while switching between the translucent and solid backdrops.
private final class DropdownSurface: NSView {
    private let effect = NSVisualEffectView()
    var style = DropdownAppearance.glass {
        didSet {
            guard style != oldValue else { return }
            effect.isHidden = style == .classic
            needsDisplay = true
        }
    }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.cornerRadius = 18
        layer?.cornerCurve = .circular
        layer?.masksToBounds = true
        effect.material = .popover
        effect.blendingMode = .behindWindow
        effect.state = .active
        effect.frame = bounds
        effect.autoresizingMask = [.width, .height]
        // Mask the material too: clipping its parent alone can leave square backdrop corners.
        let mask = NSImage(size: NSSize(width: 37, height: 37), flipped: false) { rect in
            NSColor.black.setFill()
            NSBezierPath(roundedRect: rect, xRadius: 18, yRadius: 18).fill()
            return true
        }
        mask.capInsets = NSEdgeInsets(top: 18, left: 18, bottom: 18, right: 18)
        mask.resizingMode = .stretch
        effect.maskImage = mask
        addSubview(effect)
        updateBackdropOpacity()
        NSWorkspace.shared.notificationCenter.addObserver(
            self, selector: #selector(updateBackdropOpacity),
            name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    @objc private func updateBackdropOpacity(_ notification: Notification? = nil) {
        effect.alphaValue = NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency ? 1 : 0.8
    }

    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = (style == .classic ? NSColor.windowBackgroundColor : .clear).cgColor
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }
}

/// SwiftUI lays out the button's two possible locations. AppKit keeps its responder and AX element mounted.
struct DetailsDisclosureSlot: NSViewRepresentable {
    final class Slot: NSView {
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            (window as? DropdownPanel)?.placeDisclosure(in: self)
        }

        override func layout() {
            super.layout()
            (window as? DropdownPanel)?.placeDisclosure(in: self)
        }
    }

    func makeNSView(context: Context) -> Slot { Slot() }
    func updateNSView(_ view: Slot, context: Context) {}
}

@MainActor
final class DropdownPanel: NSPanel {
    private final class SettingsHost: NSHostingController<Dashboard> {
        override func viewDidLayout() {
            super.viewDidLayout()
            (view.window as? DropdownPanel)?.settingsDidLayout(self)
        }
    }

    private final class DetailsDisclosureButton: NSButton {
        // Keep the disclosure in the key-view loop with the SwiftUI Details choices.
        override var canBecomeKeyView: Bool { isEnabled && !isHiddenOrHasHiddenAncestor }

        override func accessibilityPerformPress() -> Bool {
            guard isEnabled, window?.isVisible == true, !isHiddenOrHasHiddenAncestor, let action else { return false }
            return sendAction(action, to: target)
        }
    }

    private let dashboard: NSHostingController<Dashboard>
    private let surface = DropdownSurface(frame: .zero)
    private var settingsDashboard: NSHostingController<Dashboard>?
    private let body = NSView()
    private let footer: NSHostingView<AnyView>
    private let disclosure = DetailsDisclosureButton(title: "Details", target: nil, action: nil)
    private weak var disclosureSlot: DetailsDisclosureSlot.Slot?
    private weak var anchor: NSStatusBarButton?
    private var anchorObservers: [NSObjectProtocol] = []
    private var fittedScreenSize: NSSize?
    private var isFittingDashboard = false
    private var globalClick: Any?
    private var localMonitor: Any?
    var onDismiss: (() -> Void)?

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    init(dashboard: NSHostingController<Dashboard>) {
        self.dashboard = dashboard
        footer = NSHostingView(rootView: AnyView(EmptyView()))
        super.init(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        title = "QuotaBar"
        level = .statusBar
        collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary, .transient]
        isReleasedWhenClosed = false
        hidesOnDeactivate = false
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true

        surface.style = dashboard.rootView.dropdownAppearance

        let container = NSViewController()
        container.view = surface
        container.addChild(dashboard)
        surface.addSubview(body)
        surface.addSubview(footer)
        disclosure.isBordered = false
        disclosure.alignment = .left
        disclosure.imagePosition = .imageLeading
        disclosure.imageHugsTitle = true
        disclosure.target = self
        disclosure.action = #selector(toggleDetails)
        disclosure.setAccessibilityElement(true)
        disclosure.setAccessibilityIdentifier("details-disclosure")
        disclosure.setAccessibilityLabel("Details")
        disclosure.setAccessibilityRole(.disclosureTriangle)
        disclosure.isHidden = true
        surface.addSubview(disclosure)
        body.addSubview(dashboard.view)
        contentViewController = container
    }

    /// The primary dashboard remains the mounted page model and keeps its view/controller identity.
    /// The Settings controls stay in one native host. Hidden hosts do not enter fitting or event routing.
    func presentPage(_ model: Dashboard) {
        surface.style = model.dropdownAppearance
        guard model.page == .settings else {
            hideSettings()
            dashboard.rootView = model
            return
        }
        let renderer: NSHostingController<Dashboard>
        if let settingsDashboard {
            renderer = settingsDashboard
            renderer.rootView = model
        } else {
            renderer = SettingsHost(rootView: model)
            renderer.sizingOptions = []
            settingsDashboard = renderer
            contentViewController?.addChild(renderer)
        }
        if renderer.view.superview == nil {
            body.addSubview(renderer.view, positioned: .above, relativeTo: dashboard.view)
        }
        renderer.view.isHidden = false
        var page = model
        page.hostedSettingsSize = renderer.view.bounds.size
        dashboard.rootView = page
    }

    /// Whether keyboard focus is on the Settings tabs.
    var settingsTabsHaveFocus: Bool {
        guard let control = firstResponder as? NSSegmentedControl else { return false }
        return Self.isSettingsTabs(control)
    }

    /// A tab change rebuilds the Settings page, which can drop keyboard focus. Put it back on the tabs.
    func refocusSettingsTabs() {
        guard let view = settingsDashboard?.view, !view.isHidden else { return }
        view.layoutSubtreeIfNeeded()
        guard !settingsTabsHaveFocus, let control = Self.settingsTabs(in: view) else { return }
        makeFirstResponder(control)
    }

    private static func isSettingsTabs(_ control: NSSegmentedControl) -> Bool {
        let tabs = Dashboard.SettingsTab.allCases
        return control.segmentCount == tabs.count
            && tabs.indices.allSatisfy { control.label(forSegment: $0) == tabs[$0].title }
    }

    private static func settingsTabs(in view: NSView) -> NSSegmentedControl? {
        for subview in view.subviews where !subview.isHidden {
            if let control = subview as? NSSegmentedControl, isSettingsTabs(control) { return control }
            if let control = settingsTabs(in: subview) { return control }
        }
        return nil
    }

    private func hideSettings() {
        guard let renderer = settingsDashboard, !renderer.view.isHidden else { return }
        if let responder = firstResponder as? NSView, responder.isDescendant(of: renderer.view) {
            makeFirstResponder(nil)
        }
        renderer.view.isHidden = true
        renderer.view.removeFromSuperview()
        renderer.rootView.discardHiddenSettingsData()
    }

    @MainActor struct AnchorGeometry {
        let window: NSWindow
        let buttonRect: NSRect
        let limits: NSRect

        init?(_ button: NSStatusBarButton) {
            guard let window = button.window, let screen = window.screen else { return nil }
            self.window = window
            buttonRect = window.convertToScreen(button.convert(button.bounds, to: nil))
            limits = screen.visibleFrame.insetBy(dx: 4, dy: 4)
        }
    }

    func show(under button: NSStatusBarButton, fallback: AnchorGeometry? = nil) {
        // Updating the badge can briefly detach its screen after AppKit has delivered the click.
        guard let geometry = AnchorGeometry(button) ?? fallback else {
            if !isVisible { dashboard.rootView.isPresented = false }
            return
        }
        if !dashboard.rootView.isPresented { dashboard.rootView.isPresented = true }
        dashboard.view.isHidden = false
        stopTrackingAnchor()
        anchor = button
        fitToDashboard(at: geometry)
        makeKeyAndOrderFront(nil)
        button.highlight(true)
        installEventMonitors()
        let events: [(Notification.Name, AnyObject)] = [
            (NSWindow.didMoveNotification, geometry.window), (NSWindow.didResizeNotification, geometry.window),
            (NSWindow.didChangeScreenNotification, geometry.window),
            (NSApplication.didChangeScreenParametersNotification, NSApp),
        ]
        for (name, object) in events {
            let token = NotificationCenter.default.addObserver(forName: name, object: object, queue: .main) {
                [weak self] _ in MainActor.assumeIsolated { self?.anchorGeometryChanged() }
            }
            anchorObservers.append(token)
        }
    }

    private func anchorGeometryChanged() {
        guard isVisible, let anchor, let geometry = AnchorGeometry(anchor) else { return }
        if fittedScreenSize != geometry.limits.size {
            fitToDashboard(at: geometry)
        } else {
            place(size: frame.size, at: geometry)
        }
    }

    func fitToDashboard() {
        guard let anchor, let geometry = AnchorGeometry(anchor) else { return }
        fitToDashboard(at: geometry)
    }

    func expandedUsagePNG() -> Data? {
        guard isVisible, dashboard.rootView.page == .usage, dashboard.rootView.detailsExpanded,
            let content = contentView, let anchor, let geometry = AnchorGeometry(anchor)
        else { return nil }
        fitToDashboard(at: geometry)
        content.layoutSubtreeIfNeeded()
        content.displayIfNeeded()
        let bounds = content.bounds
        guard !bounds.isEmpty, let bitmap = content.bitmapImageRepForCachingDisplay(in: bounds) else { return nil }
        content.cacheDisplay(in: bounds, to: bitmap)

        // The popover material normally blends with the desktop. Give the copied image its own backdrop.
        guard let graphics = NSGraphicsContext(bitmapImageRep: bitmap) else { return nil }
        content.effectiveAppearance.performAsCurrentDrawingAppearance {
            let context = graphics.cgContext
            context.setBlendMode(.destinationOver)
            context.setFillColor(NSColor.windowBackgroundColor.cgColor)
            context.fill(CGRect(x: 0, y: 0, width: bitmap.pixelsWide, height: bitmap.pixelsHigh))
            context.flush()
        }
        return bitmap.representation(using: .png, properties: [:])
    }

    private func settingsDidLayout(_ host: SettingsHost) {
        guard !isFittingDashboard, isVisible, !host.view.isHidden,
            let previousSize = dashboard.rootView.hostedSettingsSize,
            let anchor, let geometry = AnchorGeometry(anchor)
        else { return }
        // AppKit switches can adopt their small control size after the gear's click handler returns.
        if host.sizeThatFits(in: geometry.limits.size) != previousSize {
            fitToDashboard(at: geometry)
        }
    }

    private func fitToDashboard(at geometry: AnchorGeometry) {
        isFittingDashboard = true
        defer { isFittingDashboard = false }
        let limits = geometry.limits
        let showsFooter = dashboard.rootView.page == .usage
        let renderer = dashboard.rootView.hostedSettingsSize == nil ? dashboard : settingsDashboard ?? dashboard
        renderer.view.layoutSubtreeIfNeeded()
        // Give Settings the screen height so it can compact its controls within the same column.
        let proposedHeight = renderer.rootView.page == .settings ? limits.height : CGFloat.greatestFiniteMagnitude
        let proposal = CGSize(width: limits.width, height: proposedHeight)
        var size = renderer.sizeThatFits(in: proposal)
        if renderer !== dashboard, renderer.view.frame.size != size {
            // ViewThatFits mounts different native controls once Settings has real bounds.
            renderer.view.setFrameSize(size)
            renderer.view.layoutSubtreeIfNeeded()
            size = renderer.sizeThatFits(in: proposal)
        }
        if renderer !== dashboard, dashboard.rootView.hostedSettingsSize != size {
            dashboard.rootView.hostedSettingsSize = size
        }
        let width = min(ceil(size.width), limits.width)
        if showsFooter {
            // Measure at the displayed width so a wrapped timestamp has room in the panel and its copied image.
            footer.rootView = AnyView(dashboard.rootView.footerControls.frame(width: width))
        } else if !footer.isHidden {
            footer.rootView = AnyView(EmptyView())
        }
        footer.isHidden = !showsFooter
        let footerHeight = showsFooter ? ceil(footer.fittingSize.height) : 0
        let bodyHeight = ceil(size.height)
        let widthScale = min(1, width / max(1, size.width))
        let height = min(ceil(bodyHeight * widthScale) + footerHeight, limits.height)
        guard width > 0, height > 0 else { return }
        fittedScreenSize = limits.size
        place(size: NSSize(width: width, height: height), at: geometry)
        footer.frame = NSRect(x: 0, y: 0, width: width, height: footerHeight)
        let availableHeight = max(0, height - footerHeight)
        let scale = min(widthScale, availableHeight / max(1, bodyHeight))
        // Scale the rendered SwiftUI content, keeping AppKit's event coordinates in window points.
        // Scaling an ancestor's bounds leaves hosted control frames and pointer routing out of sync.
        if renderer.rootView.contentScale != scale { renderer.rootView.contentScale = scale }
        body.frame = NSRect(x: 0, y: footerHeight, width: width, height: availableHeight)
        if showsFooter {
            // Usage exposes its full intrinsic height even when the screen constrains its viewport.
            dashboard.view.frame = NSRect(x: 0, y: (availableHeight - bodyHeight) / 2, width: width, height: bodyHeight)
        } else {
            dashboard.view.frame = body.bounds
        }
        if renderer !== dashboard { renderer.view.frame = dashboard.view.frame }
        disclosure.isHidden = !showsFooter
        if showsFooter {
            let expanded = dashboard.rootView.detailsExpanded
            let host = expanded ? dashboard.view : footer
            host.layoutSubtreeIfNeeded()
            if let disclosureSlot { placeDisclosure(in: disclosureSlot) }
            if disclosure.image == nil || disclosure.isAccessibilityExpanded() != expanded {
                let symbol = expanded ? "chevron.down" : "chevron.right"
                let config = NSImage.SymbolConfiguration(pointSize: 10, weight: .semibold)
                disclosure.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
                    .withSymbolConfiguration(config)
                disclosure.setAccessibilityExpanded(expanded)
                disclosure.setAccessibilityValue(NSNumber(value: expanded))
                recalculateKeyViewLoop()
                NSAccessibility.post(element: disclosure, notification: .valueChanged)
            }
        }
    }

    fileprivate func placeDisclosure(in slot: DetailsDisclosureSlot.Slot) {
        let model = dashboard.rootView
        let host = model.detailsExpanded ? dashboard.view : footer
        guard model.page == .usage, slot.window === self, slot.isDescendant(of: host) else { return }
        disclosureSlot = slot
        // Keep the hit target in the scaled body's coordinates on smaller screens.
        disclosure.frame = slot.convert(slot.bounds, to: contentView)
        disclosure.bounds.size = slot.bounds.size
    }

    @objc private func toggleDetails() {
        let model = dashboard.rootView
        guard isVisible, model.page == .usage, model.isPresented else { return }
        model.setDetailsExpanded(!model.detailsExpanded)
    }

    private func place(size: NSSize, at geometry: AnchorGeometry) {
        let limits = geometry.limits
        let buttonRect = geometry.buttonRect
        let x = max(limits.minX, min(buttonRect.midX - size.width / 2, limits.maxX - size.width))
        let y = max(limits.minY, min(buttonRect.minY, limits.maxY) - size.height)
        let target = NSRect(origin: NSPoint(x: x, y: y), size: size)
        if frame != target {
            setFrame(target, display: true)
            invalidateShadow()
        }
    }

    override func cancelOperation(_ sender: Any?) {
        if let parent = dashboard.rootView.page.parent {
            dashboard.rootView.selectPage(parent)
        } else {
            dismiss()
        }
    }

    func dismiss() {
        stopTrackingAnchor()
        guard isVisible else { return }
        // AppKit can retain a closing animation and its rendered contents when this panel reopens.
        let openingAnimation = animationBehavior
        animationBehavior = .none
        orderOut(nil)
        animationBehavior = openingAnimation
        hideSettings()
        if dashboard.rootView.hostedSettingsSize != nil { dashboard.rootView.discardHiddenSettingsData() }
        // Retain a previously opened Usage page with its timers and actions suspended.
        var inactive = dashboard.rootView
        inactive.isPresented = false
        inactive.retainsClosedUsage = inactive.page == .usage
        dashboard.view.isHidden = true
        dashboard.rootView = inactive
        footer.rootView = AnyView(EmptyView())
        disclosure.isHidden = true
        onDismiss?()
    }

    private func stopTrackingAnchor() {
        for observer in anchorObservers { NotificationCenter.default.removeObserver(observer) }
        anchorObservers.removeAll()
        if let globalClick { NSEvent.removeMonitor(globalClick) }
        if let localMonitor { NSEvent.removeMonitor(localMonitor) }
        globalClick = nil
        localMonitor = nil
        anchor?.highlight(false)
        anchor = nil
    }

    override func close() {
        dismiss()
        super.close()
    }

    private func installEventMonitors() {
        let buttons: NSEvent.EventTypeMask = [.leftMouseDown, .rightMouseDown, .otherMouseDown]
        globalClick = NSEvent.addGlobalMonitorForEvents(matching: buttons) { [weak self] event in
            MainActor.assumeIsolated { self?.handleGlobalClick(event) }
        }
        localMonitor = NSEvent.addLocalMonitorForEvents(matching: buttons.union(.keyDown)) { [weak self] event in
            let consumed = MainActor.assumeIsolated { self?.handleLocalEvent(event) ?? false }
            return consumed ? nil : event
        }
    }

    func handleGlobalClick(_ event: NSEvent) {
        guard let button = anchor, let window = button.window else { return }
        let location = event.locationInWindow
        // Windowless events already use AppKit screen coordinates.
        let screenPoint = event.window?.convertPoint(toScreen: location) ?? location
        let buttonRect = window.convertToScreen(button.convert(button.bounds, to: nil))
        if !buttonRect.contains(screenPoint) { dismiss() }
    }

    private func handleLocalEvent(_ event: NSEvent) -> Bool {
        if event.type == .keyDown {
            guard event.window === self || (event.window == nil && isKeyWindow) else { return false }
            let modifiers = event.modifierFlags.intersection([.command, .control, .option, .shift])
            if modifiers == .command {
                switch event.charactersIgnoringModifiers?.lowercased() {
                case "r":
                    if !event.isARepeat && dashboard.rootView.canRefresh { dashboard.rootView.refresh() }
                    return true
                case "q":
                    if !event.isARepeat { dashboard.rootView.quit() }
                    return true
                default: return false
                }
            }
            guard event.charactersIgnoringModifiers == "\u{1b}", modifiers.isEmpty else { return false }
            if !event.isARepeat { cancelOperation(nil) }
            return true
        }
        if let target = event.window, target !== self, target !== anchor?.window,
            target.parent !== self, target.level.rawValue < NSWindow.Level.popUpMenu.rawValue
        {
            dismiss()
        }
        return false
    }
}
