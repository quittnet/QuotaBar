import AppKit

/// Keeps both readings together and lets macOS tint the layout with logos.
struct MenuBarBadges {
    static let loadingDots = "···"
    static func font(small: Bool) -> NSFont {
        NSFont.monospacedDigitSystemFont(ofSize: NSFont.systemFontSize - (small ? 2 : 0), weight: .regular)
    }

    static func title(_ value: QuotaDisplay, showMode: Bool = false) -> String {
        if showMode && value.hasCurrentPercentage {
            return value.menuBarTitle + (value.percentageMode == .remaining ? " left" : " used")
        }
        return value.refreshing && !value.hasCurrentPercentage && value.restrictionMessage == nil
            ? loadingDots : value.menuBarTitle
    }

    let loadingPhase: Int?
    struct Style: Equatable {
        let codex: String
        let claude: String
        let logos: Bool
        let font: NSFont
        let appearance: NSAppearance
        let increaseContrast: Bool
    }
    let style: Style
    let image: NSImage
    private let split: CGFloat

    static func label(_ value: String, font: NSFont, color: NSColor, loadingPhase: Int?) -> NSAttributedString {
        let text = NSMutableAttributedString(string: value, attributes: [.font: font, .foregroundColor: color])
        if value == loadingDots, let loadingPhase {
            for dot in 0..<3 where dot != loadingPhase {
                text.addAttribute(
                    .foregroundColor, value: color.withAlphaComponent(0.45), range: NSRange(location: dot, length: 1))
            }
        }
        return text
    }

    init(style: Style, loadingPhase: Int?) {
        self.style = style
        self.loadingPhase = loadingPhase
        let logos = style.logos
        // Without logos, Codex stays on the left in the menu bar's text color and Claude on the right in coral.
        let logoSide = logos ? ProviderLogo.menuBarSize : 0
        let innerGap: CGFloat = logos ? 3 : 0
        let pairGap: CGFloat = 10
        let height: CGFloat = 18
        func color(_ provider: UsageProvider) -> NSColor {
            logos ? .black : provider.menuBarColor(in: style.appearance, increaseContrast: style.increaseContrast)
        }
        let first = Self.label(style.codex, font: style.font, color: color(.codex), loadingPhase: loadingPhase)
        let second = Self.label(style.claude, font: style.font, color: color(.claude), loadingPhase: loadingPhase)
        let firstWidth = logoSide + innerGap + ceil(first.size().width)
        let secondStart = firstWidth + pairGap
        let width = secondStart + logoSide + innerGap + ceil(second.size().width)
        split = firstWidth + pairGap / 2
        let codexLogo = ProviderLogo.image(for: .codex)
        let claudeLogo = ProviderLogo.image(for: .claude)
        image = NSImage(size: NSSize(width: width, height: height), flipped: false) { _ in
            func draw(_ logo: NSImage, _ text: NSAttributedString, x: CGFloat) {
                if logos { logo.draw(in: NSRect(x: x, y: (height - logoSide) / 2, width: logoSide, height: logoSide)) }
                text.draw(at: NSPoint(x: x + logoSide + innerGap, y: floor((height - text.size().height) / 2)))
            }
            draw(codexLogo, first, x: 0)
            draw(claudeLogo, second, x: secondStart)
            return true
        }
        // A template is drawn in one menu bar color, so colored percentages need an ordinary image.
        image.isTemplate = logos
    }

    @MainActor func provider(at point: NSPoint, in button: NSStatusBarButton) -> UsageProvider {
        let imageRect = button.cell?.imageRect(forBounds: button.bounds) ?? .zero
        let x =
            imageRect.width > 0
            ? (point.x - imageRect.minX) * image.size.width / imageRect.width
            : point.x - button.bounds.midX + image.size.width / 2
        return x < split ? .codex : .claude
    }
}

extension UsageProvider {
    /// The status item's appearance can differ from the app's appearance on a translucent menu bar.
    func menuBarColor(in appearance: NSAppearance, increaseContrast: Bool) -> NSColor {
        guard self == .claude else { return .labelColor }
        // The button supplies light or dark. Increase Contrast is a separate workspace display option.
        switch appearance.bestMatch(from: [.aqua, .darkAqua, .vibrantLight, .vibrantDark]) {
        case .aqua, .vibrantLight:
            if increaseContrast {
                return NSColor(srgbRed: 0x59 / 255.0, green: 0x24 / 255.0, blue: 0x14 / 255.0, alpha: 1)
            }
            return NSColor(srgbRed: 0x87 / 255.0, green: 0x38 / 255.0, blue: 0x1f / 255.0, alpha: 1)
        case .darkAqua, .vibrantDark:
            if increaseContrast {
                return NSColor(srgbRed: 1, green: 0xd9 / 255.0, blue: 0xc7 / 255.0, alpha: 1)
            }
            return NSColor(srgbRed: 0xf6 / 255.0, green: 0xa0 / 255.0, blue: 0x80 / 255.0, alpha: 1)
        default:
            return .labelColor
        }
    }
}
