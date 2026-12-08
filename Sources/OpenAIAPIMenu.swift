import AppKit

/// API reporting is deliberately separate from subscription quota percentages.
/// All UI state is main-thread confined; credential/network work uses its own queue.
final class OpenAIAPIMenu: NSObject {
    var onChange: (() -> Void)?
    private(set) var fetching = false
    private var snapshot: OpenAIAPISnapshot?
    private var configurationError: String?
    private var lastAttempt: Date?
    private var generation = 0
    private let provider = OpenAIAPIProvider()
    private let queue = DispatchQueue(label: "aiusage.openai-api", qos: .utility)

    private static let billingURL = "https://platform.openai.com/settings/organization/billing/overview"
    private static let usageURL = "https://platform.openai.com/usage"

    func refresh() {
        guard let organizationID = OpenAIAPISettings.organizationID, !fetching else { return }
        let changedMonth = snapshot.map { !Self.isCurrentMonth($0.periodStart) } ?? false
        if !changedMonth, let lastAttempt, Date().timeIntervalSince(lastAttempt) < 15 * 60 { return }
        if changedMonth { snapshot = nil }
        lastAttempt = Date()
        fetching = true
        let currentGeneration = generation
        queue.async { [weak self] in
            guard let self else { return }
            let result: Result<OpenAIAPISnapshot, UsageError>
            do {
                let key = try OpenAIAPIKeychain.read(organizationID: organizationID)
                result = .success(self.provider.fetch(adminKey: key, organizationID: organizationID))
            } catch let error as UsageError {
                result = .failure(error)
            } catch {
                result = .failure(UsageError(message: "No se pudo leer la configuración API."))
            }
            DispatchQueue.main.async { [weak self] in
                guard let self, self.generation == currentGeneration else { return }
                self.fetching = false
                switch result {
                case .success(let value):
                    self.snapshot = value
                    self.configurationError = nil
                case .failure(let error):
                    self.configurationError = error.message
                }
                self.onChange?()
            }
        }
    }

    func appendSection(to menu: NSMenu) {
        menu.addItem(text("API OpenAI", bold: true))
        if let organizationID = OpenAIAPISettings.organizationID {
            menu.addItem(text("Organización: \(organizationID)", secondary: true))
            if let snapshot, Self.isCurrentMonth(snapshot.periodStart) {
                menu.addItem(text("Mes calendario · desde \(Self.utc(snapshot.periodStart))", secondary: true))
                if let costs = snapshot.costs.value {
                    if costs.amounts.isEmpty {
                        menu.addItem(text("Gasto informado: sin cargos registrados"))
                    } else {
                        for currency in costs.amounts.keys.sorted() {
                            if let amount = costs.amounts[currency] {
                                menu.addItem(text("Gasto informado: \(Self.money(amount)) \(currency.uppercased())"))
                            }
                        }
                    }
                } else {
                    menu.addItem(text("Gasto API: sin datos", secondary: true))
                }
                appendStatus(snapshot.costs, title: "Costes", to: menu)

                menu.addItem(text("Consumo · Responses y Chat Completions", secondary: true))
                if let usage = snapshot.completions.value {
                    menu.addItem(text("Tokens entrada: \(Self.count(usage.inputTokens))"))
                    menu.addItem(text("Tokens salida: \(Self.count(usage.outputTokens))"))
                    if let cached = usage.cachedInputTokens {
                        menu.addItem(text("Caché incluida en entrada: \(Self.count(cached))", secondary: true))
                    }
                    menu.addItem(text("Peticiones: \(Self.count(usage.requests))"))
                } else {
                    menu.addItem(text("Consumo API: sin datos", secondary: true))
                }
                appendStatus(snapshot.completions, title: "Consumo", to: menu)
                menu.addItem(text("Los datos recientes pueden llegar con retraso.", secondary: true))
            } else {
                menu.addItem(text(fetching ? "Consultando consumo y costes…" : "Consumo y costes: sin datos", secondary: true))
            }
        } else {
            menu.addItem(text("Consumo y costes: consulta opcional sin configurar", secondary: true))
        }
        if let configurationError {
            menu.addItem(text("⚠︎ \(configurationError)", warning: true))
        }
        menu.addItem(text("Saldo API: no disponible por API"))
        menu.addItem(text("Consulta créditos y caducidad en Billing.", secondary: true))
        menu.addItem(action("Consultar saldo y créditos API…", #selector(openBilling)))
        menu.addItem(action("Abrir consumo API…", #selector(openUsage)))
        menu.addItem(action("Configurar API…", #selector(configure)))
        // Keep deletion available even if a previous Keychain deletion was declined.
        menu.addItem(action("Eliminar clave API y desactivar", #selector(removeCredential)))
    }

    private func appendStatus<T>(_ metric: APIEndpointSnapshot<T>, title: String, to menu: NSMenu) {
        if let fetchedAt = metric.fetchedAt {
            let old = configurationError != nil || metric.error != nil
                || Date().timeIntervalSince(fetchedAt) > 30 * 60
            let prefix = old ? "Dato anterior" : "Consultado"
            menu.addItem(text("\(prefix): \(Self.utc(fetchedAt))", secondary: true))
            if let through = metric.through {
                menu.addItem(text("\(title) hasta \(Self.utc(through))", secondary: true))
            }
        }
        if let error = metric.error {
            menu.addItem(text("⚠︎ \(title): \(error)", warning: true))
        }
    }

    private func text(_ value: String, bold: Bool = false,
                      secondary: Bool = false, warning: Bool = false) -> NSMenuItem {
        let item = NSMenuItem()
        item.isEnabled = true
        item.view = MenuTextView(text: value,
                                 font: .systemFont(ofSize: bold ? 13 : 12, weight: bold ? .semibold : .regular),
                                 color: warning ? StatusColor.warning : (secondary ? .secondaryLabelColor : .labelColor),
                                 height: bold ? 24 : 22)
        return item
    }

    private func action(_ title: String, _ selector: Selector) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: selector, keyEquivalent: "")
        item.target = self
        return item
    }

    private func reloadConfiguration() {
        generation += 1
        snapshot = nil
        configurationError = nil
        lastAttempt = nil
        fetching = false
        // Never block the UI while an earlier network operation finishes.
        queue.async { [weak self] in self?.provider.reset() }
        refresh()
        onChange?()
    }

    @objc private func configure() {
        let alert = NSAlert()
        alert.messageText = "Consultar consumo de la API de OpenAI"
        alert.informativeText = "Opcional, para tu propio Mac. Usa una clave Admin propia: tiene privilegios de organización, no solo de consulta. Se guarda en el Llavero de este Mac y se envía únicamente a OpenAI. Una clave normal de proyecto no basta."
        alert.addButton(withTitle: "Guardar en el Llavero")
        alert.addButton(withTitle: "Cancelar")

        let view = NSView(frame: NSRect(x: 0, y: 0, width: 410, height: 110))
        let orgLabel = NSTextField(labelWithString: "ID de organización (org-…)")
        orgLabel.frame = NSRect(x: 0, y: 89, width: 410, height: 18)
        let orgField = NSTextField(frame: NSRect(x: 0, y: 61, width: 410, height: 24))
        orgField.stringValue = OpenAIAPISettings.organizationID ?? ""
        orgField.placeholderString = "org-…"
        let keyLabel = NSTextField(labelWithString: "Clave Admin (no se vuelve a mostrar)")
        keyLabel.frame = NSRect(x: 0, y: 32, width: 410, height: 18)
        let keyField = NSSecureTextField(frame: NSRect(x: 0, y: 3, width: 410, height: 24))
        for field in [orgLabel, orgField, keyLabel, keyField] { view.addSubview(field) }
        alert.accessoryView = view
        alert.window.initialFirstResponder = orgField.stringValue.isEmpty ? orgField : keyField
        NSApp.activate(ignoringOtherApps: true)
        let response = alert.runModal()
        defer { keyField.stringValue = "" }
        guard response == .alertFirstButtonReturn else { return }
        do {
            try OpenAIAPISettings.enable(
                organizationID: orgField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines),
                adminKey: keyField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines))
            reloadConfiguration()
        } catch let error as UsageError {
            showError(error.message)
        } catch {
            showError("No se pudo guardar la configuración API.")
        }
    }

    @objc private func removeCredential() {
        do {
            try OpenAIAPISettings.disable()
            reloadConfiguration()
        } catch let error as UsageError {
            reloadConfiguration()
            configurationError = error.message
            onChange?()
            showError(error.message)
        } catch {
            reloadConfiguration()
            showError("No se pudo eliminar la clave del Llavero.")
        }
    }

    @objc private func openBilling() { Self.open(Self.billingURL) }
    @objc private func openUsage() { Self.open(Self.usageURL) }

    private static func open(_ address: String) {
        if let url = URL(string: address) { NSWorkspace.shared.open(url) }
    }

    private func showError(_ message: String) {
        let alert = NSAlert()
        alert.messageText = "Configuración API"
        alert.informativeText = message
        NSApp.activate(ignoringOtherApps: true)
        alert.runModal()
    }

    private static func isCurrentMonth(_ start: Date) -> Bool {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        return calendar.isDate(start, equalTo: Date(), toGranularity: .month)
    }

    private static func utc(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "es_ES")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "d MMM HH:mm 'UTC'"
        return formatter.string(from: date)
    }

    private static func money(_ amount: Decimal) -> String {
        // Preserve the reported decimal, including sub-cent costs and adjustments.
        NSDecimalNumber(decimal: amount).stringValue.replacingOccurrences(of: ".", with: ",")
    }

    private static func count(_ value: Int64) -> String {
        let formatter = NumberFormatter()
        formatter.locale = Locale(identifier: "es_ES")
        formatter.numberStyle = .decimal
        return formatter.string(from: NSNumber(value: value)) ?? String(value)
    }

    /// Diagnostics print aggregates, never credentials, headers or raw responses.
    static func printStatus() -> Bool {
        print("OpenAI API · organización · mes calendario UTC")
        print("  Saldo API: no disponible por API; consultar \(billingURL)")
        guard let organizationID = OpenAIAPISettings.organizationID else {
            print("  Consulta de consumo y costes no configurada.")
            return true
        }
        do {
            let key = try OpenAIAPIKeychain.read(organizationID: organizationID)
            let snapshot = OpenAIAPIProvider().fetch(adminKey: key, organizationID: organizationID)
            print("  Organización: \(organizationID)")
            print("  Período: \(utc(snapshot.periodStart)) – \(utc(snapshot.periodEnd)) (fin exclusivo)")
            if let costs = snapshot.costs.value {
                if costs.amounts.isEmpty { print("  Gasto informado: sin cargos registrados") }
                for currency in costs.amounts.keys.sorted() {
                    if let amount = costs.amounts[currency] { print("  Gasto informado: \(money(amount)) \(currency.uppercased())") }
                }
            }
            if let usage = snapshot.completions.value {
                print("  Responses y Chat Completions: \(usage.inputTokens) tokens entrada, \(usage.outputTokens) salida, \(usage.requests) peticiones")
                if let cached = usage.cachedInputTokens { print("  Caché ya incluida en entrada: \(cached)") }
            }
            if let error = snapshot.costs.error { print("  Costes: \(error)") }
            if let error = snapshot.completions.error { print("  Consumo: \(error)") }
            return snapshot.costs.error == nil && snapshot.completions.error == nil
        } catch let error as UsageError {
            print("  \(error.message)")
        } catch {
            print("  No se pudo consultar la API.")
        }
        return false
    }
}
