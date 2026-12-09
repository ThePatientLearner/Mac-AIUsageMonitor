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
    init(name: String, remaining: Double, color: NSColor, targetRemaining: Double?) {
        super.init(frame: NSRect(x: 0, y: 0, width: MenuMetrics.width, height: 28))

        let nameLabel = NSTextField(labelWithString: name)
        nameLabel.font = .systemFont(ofSize: 13, weight: .medium)
        nameLabel.textColor = .labelColor
        nameLabel.lineBreakMode = .byTruncatingTail
        nameLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let pace = targetRemaining.map { WeeklyPace(remaining: remaining, target: $0) }
        let paceColor = pace?.color
        let bar = UsageBarView(fraction: CGFloat(remaining / 100), fill: paceColor ?? color,
                               targetFraction: targetRemaining.map { CGFloat($0 / 100) },
                               targetColor: paceColor)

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
            bar.heightAnchor.constraint(equalToConstant: 24),

            percentLabel.leadingAnchor.constraint(equalTo: bar.trailingAnchor, constant: 10),
            percentLabel.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -MenuMetrics.inset),
            percentLabel.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])

        setAccessibilityRole(.staticText)
        var description = "\(name): \(percent) por ciento libre"
        if let targetRemaining, let pace {
            let target = Int(targetRemaining.rounded())
            description += ". Referencia: \(target) por ciento libre. \(pace.description)"
        }
        setAccessibilityLabel(description)
    }

    required init?(coder: NSCoder) { nil }
}

/// Barra de progreso sólida: pista claramente visible y relleno del color de estado.
final class UsageBarView: NSView {
    private let fraction: CGFloat
    private let fill: NSColor
    private let targetFraction: CGFloat?

    private let targetColor: NSColor?

    init(fraction: CGFloat, fill: NSColor, targetFraction: CGFloat?, targetColor: NSColor?) {
        self.fraction = fraction
        self.fill = fill
        self.targetFraction = targetFraction
        self.targetColor = targetColor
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

        if fraction > 0 {
            var filled = track
            filled.size.width *= fraction
            let fillRadius = min(radius, filled.width / 2)
            let fillPath = NSBezierPath(roundedRect: filled, xRadius: fillRadius, yRadius: fillRadius)
            fill.setFill()
            fillPath.fill()
        }

        if let targetFraction, let targetColor {
            // Borde oscuro y centro claro para distinguir la marca sobre la pista y el relleno.
            let x = min(max(track.minX + track.width * targetFraction, track.minX + 5), track.maxX - 5)
            let marker = NSRect(x: x - 2, y: track.minY + 1, width: 4, height: track.height - 2)
            NSColor.black.setFill()
            marker.fill()
            NSColor.white.setFill()
            marker.insetBy(dx: 1, dy: 1).fill()

            let arrow = NSBezierPath()
            arrow.move(to: NSPoint(x: x, y: track.maxY - 1))
            arrow.line(to: NSPoint(x: x - 4, y: track.maxY + 6))
            arrow.line(to: NSPoint(x: x + 4, y: track.maxY + 6))
            arrow.close()
            targetColor.setFill()
            arrow.fill()
            NSColor.white.setStroke()
            arrow.lineWidth = 1
            arrow.lineJoinStyle = .round
            arrow.stroke()
        }
    }
}

enum WeeklyPace {
    case ahead, onTrack, recoverable, behind

    init(remaining: Double, target: Double) {
        let margin = remaining - target
        if margin >= 10 {
            self = .ahead
        } else if margin >= 0 {
            self = .onTrack
        } else if margin >= -7 {
            self = .recoverable
        } else {
            self = .behind
        }
    }

    var color: NSColor {
        switch self {
        case .ahead: return .systemBlue
        case .onTrack: return NSColor(srgbRed: 0.06, green: 0.45, blue: 0.23, alpha: 1)
        case .recoverable: return StatusColor.warning
        case .behind: return StatusColor.remaining(0)
        }
    }

    var description: String {
        switch self {
        case .ahead: return "Al menos 10 puntos por encima de la cuota libre de referencia"
        case .onTrack: return "Al ritmo previsto o con margen"
        case .recoverable: return "Hasta 7 puntos por debajo de la cuota libre de referencia"
        case .behind: return "Más de 7 puntos por debajo de la cuota libre de referencia"
        }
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
