import AppKit

/// Menu bar icon. Always a template image, so macOS paints it like the other menu bar icons
/// (white on a dark menu bar). Connected = full opacity; anything else = faded.
enum StatusIcon {
    private static let fadedAlpha: CGFloat = 0.3

    static func image(for state: AuthState, refreshing: Bool) -> NSImage {
        let (symbol, alpha): (String, CGFloat) = {
            switch state {
            case .valid: return ("checkmark.icloud.fill", 1)
            case .checking: return ("icloud", fadedAlpha)
            case .expired, .notLoggedIn: return ("icloud.fill", fadedAlpha)
            case .cliMissing, .error: return ("exclamationmark.icloud.fill", fadedAlpha)
            }
        }()

        let config = NSImage.SymbolConfiguration(pointSize: 15, weight: .regular)
        guard let base = NSImage(systemSymbolName: symbol, accessibilityDescription: "Estado de sesiones cloud")?
            .withSymbolConfiguration(config) else { return NSImage() }

        // Template images use the alpha channel as a mask, so drawing at reduced opacity
        // gives a dimmed icon that still adapts to light/dark menu bars.
        let image = NSImage(size: base.size, flipped: false) { rect in
            base.draw(in: rect, from: .zero, operation: .sourceOver, fraction: alpha)
            return true
        }
        image.isTemplate = true
        return image
    }
}
