import AppKit

/// Ancho común de las filas informativas del menú, para que barras y textos alineen.
enum MenuMetrics {
    static let width: CGFloat = 312
    static let inset: CGFloat = 14
}

/// Texto informativo del menú dibujado por nosotros. No usamos un `NSMenuItem`
/// desactivado: macOS lo atenuaría y el contraste se perdería en menús claros.
final class MenuTextView: NSView {
    init(text: String,
         font: NSFont,
         color: NSColor,
         height: CGFloat = 22,
         indent: CGFloat = MenuMetrics.inset) {
        super.init(frame: NSRect(x: 0, y: 0, width: MenuMetrics.width, height: height))
        let label = NSTextField(labelWithString: text)
        label.font = font
        label.textColor = color
        label.lineBreakMode = .byTruncatingTail
        // Long scope/error text remains available without widening the menu bar.
        toolTip = text
        label.translatesAutoresizingMaskIntoConstraints = false
        addSubview(label)
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: indent),
            label.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -MenuMetrics.inset),
            label.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
        setAccessibilityRole(.staticText)
        setAccessibilityLabel(text)
    }

    required init?(coder: NSCoder) { nil }
}

/// Fila de un límite: nombre, barra sólida con pista visible, y el porcentaje en negrita.
final class UsageRowView: NSView {
    init(name: String, remaining: Double, color: NSColor) {
        super.init(frame: NSRect(x: 0, y: 0, width: MenuMetrics.width, height: 28))

        let nameLabel = NSTextField(labelWithString: name)
        nameLabel.font = .systemFont(ofSize: 13, weight: .medium)
        nameLabel.textColor = .labelColor
        nameLabel.lineBreakMode = .byTruncatingTail
        nameLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let bar = UsageBarView(fraction: CGFloat(min(max(remaining / 100, 0), 1)), fill: color)

        let percent = Int(remaining.rounded())
        let percentLabel = NSTextField(labelWithString: "\(percent) % libre")
        percentLabel.font = .monospacedDigitSystemFont(ofSize: 13, weight: .bold)
        percentLabel.textColor = color
        percentLabel.setContentCompressionResistancePriority(.required, for: .horizontal)
        percentLabel.setContentHuggingPriority(.required, for: .horizontal)

        for view in [nameLabel, bar, percentLabel] {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
        }

        NSLayoutConstraint.activate([
            nameLabel.leadingAnchor.constraint(equalTo: leadingAnchor, constant: MenuMetrics.inset),
            nameLabel.centerYAnchor.constraint(equalTo: centerYAnchor),
            nameLabel.widthAnchor.constraint(equalToConstant: 78),

            bar.leadingAnchor.constraint(equalTo: nameLabel.trailingAnchor, constant: 8),
            bar.centerYAnchor.constraint(equalTo: centerYAnchor),
            bar.widthAnchor.constraint(equalToConstant: 118),
            bar.heightAnchor.constraint(equalToConstant: 10),

            percentLabel.leadingAnchor.constraint(equalTo: bar.trailingAnchor, constant: 10),
            percentLabel.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -MenuMetrics.inset),
            percentLabel.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])

        setAccessibilityRole(.staticText)
        setAccessibilityLabel("\(name): \(percent) por ciento libre")
    }

    required init?(coder: NSCoder) { nil }
}

/// Barra de progreso sólida: pista claramente visible y relleno del color de estado.
final class UsageBarView: NSView {
    private let fraction: CGFloat
    private let fill: NSColor

    init(fraction: CGFloat, fill: NSColor) {
        self.fraction = fraction
        self.fill = fill
        super.init(frame: .zero)
        wantsLayer = false
    }

    required init?(coder: NSCoder) { nil }

    override var isFlipped: Bool { false }

    override func draw(_ dirtyRect: NSRect) {
        let height: CGFloat = 10
        var track = bounds
        track.origin.y = (bounds.height - height) / 2
        track.size.height = height
        let radius = height / 2

        let trackPath = NSBezierPath(roundedRect: track, xRadius: radius, yRadius: radius)
        // Pista un poco más marcada que un gris de sistema, en claro y en oscuro.
        NSColor.labelColor.withAlphaComponent(0.20).setFill()
        trackPath.fill()

        guard fraction > 0.001 else { return }
        var filled = track
        filled.size.width = max(height, track.width * min(1, fraction))
        let fillPath = NSBezierPath(roundedRect: filled, xRadius: radius, yRadius: radius)
        fill.setFill()
        fillPath.fill()
    }
}

/// Verde / naranja / rojo saturados y más oscuros en modo claro, más claros en oscuro,
/// para que no se pierdan sobre un menú translúcido.
enum StatusColor {
    static func remaining(_ percent: Double) -> NSColor {
        let dark: (CGFloat, CGFloat, CGFloat)
        let light: (CGFloat, CGFloat, CGFloat)
        if percent >= 40 {
            light = (0.00, 0.48, 0.18)
            dark  = (0.38, 0.86, 0.50)
        } else if percent >= 15 {
            light = (0.78, 0.36, 0.00)
            dark  = (1.00, 0.68, 0.22)
        } else {
            light = (0.78, 0.08, 0.08)
            dark  = (1.00, 0.40, 0.36)
        }
        return NSColor(name: nil) { appearance in
            let useDark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            let c = useDark ? dark : light
            return NSColor(srgbRed: c.0, green: c.1, blue: c.2, alpha: 1)
        }
    }

    static let warning = NSColor(name: nil) { appearance in
        let useDark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        return useDark
            ? NSColor(srgbRed: 1.00, green: 0.68, blue: 0.22, alpha: 1)
            : NSColor(srgbRed: 0.78, green: 0.36, blue: 0.00, alpha: 1)
    }
}
