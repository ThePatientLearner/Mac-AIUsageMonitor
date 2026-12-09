import AppKit
import ServiceManagement

/// Estado de un proveedor (Claude o Codex) dentro de la app única.
final class ProviderState {
    let provider: UsageProvider
    var snapshot: UsageSnapshot?
    var lastError: UsageError?
    var lastSuccess: Date?
    var fetching = false

    init(_ provider: UsageProvider) { self.provider = provider }

    /// "auto" (el que antes se agota) o el nombre de una ventana: "5 horas", "Semanal"…
    static let autoChoice = "auto"
    private var choiceKey: String { "barWindow.\(provider.name.lowercased())" }
    var barChoice: String {
        get { UserDefaults.standard.string(forKey: choiceKey) ?? Self.autoChoice }
        set { UserDefaults.standard.set(newValue, forKey: choiceKey) }
    }

    var displayedWindow: UsageWindow? {
        guard let snapshot else { return nil }
        if barChoice != Self.autoChoice,
           let chosen = snapshot.windows.first(where: { $0.name == barChoice }) {
            return chosen
        }
        return snapshot.tightest
    }

    var isStale: Bool {
        lastSuccess.map { Date().timeIntervalSince($0) > 30 * 60 } ?? true
    }
}

/// Un único icono de barra de menús con el uso restante de Claude y de Codex
/// y, al hacer clic, el detalle de cada límite.
final class MenuBarApp: NSObject, NSApplicationDelegate, NSMenuDelegate {
    /// Cada 5 minutos basta para límites de 5 horas y semanales, y no molesta
    /// a los servidores. Al abrir el menú se refresca si han pasado más de 60 s.
    static let interval: TimeInterval = 300
    static let minimumGap: TimeInterval = 60

    private let states = [ProviderState(ClaudeProvider()), ProviderState(CodexProvider())]
    private let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private let menu = NSMenu()
    private let queue = DispatchQueue(label: "aiusage.fetch", qos: .utility, attributes: .concurrent)
    private var timer: Timer?
    private var lastAttempt: Date?
    private var menuIsOpen = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Con autosaveName macOS recuerda dónde lo pusiste (⌘ + arrastrar)
        // aunque la app se reinicie.
        statusItem.autosaveName = "io.github.thepatientlearner.aiusagemonitor"
        statusItem.button?.imagePosition = .noImage
        statusItem.button?.setAccessibilityLabel("Uso restante de Claude y Codex")
        menu.autoenablesItems = false
        menu.delegate = self
        statusItem.menu = menu
        render()
        enableLaunchAtLoginOnce()

        refresh(force: true)
        let timer = Timer(timeInterval: Self.interval, repeats: true) { [weak self] _ in
            self?.refresh()
        }
        timer.tolerance = 30
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer

        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            // Tras despertar, la red tarda unos segundos en volver.
            DispatchQueue.main.asyncAfter(deadline: .now() + 10) { self?.refresh(force: true) }
        }
    }

    // MARK: - Datos

    private var anyFetching: Bool { states.contains { $0.fetching } }

    private func refresh(force: Bool = false) {
        if !force, let lastAttempt, Date().timeIntervalSince(lastAttempt) < Self.minimumGap { return }
        lastAttempt = Date()
        // Cada servicio va a su aire: si Codex tarda, Claude no espera.
        for state in states where !state.fetching {
            state.fetching = true
            let provider = state.provider
            queue.async { [weak self] in
                let result: Result<UsageSnapshot, UsageError>
                do {
                    result = .success(try provider.fetch())
                } catch let error as UsageError {
                    result = .failure(error)
                } catch {
                    result = .failure(UsageError(message: error.localizedDescription))
                }
                DispatchQueue.main.async { self?.apply(result, to: state) }
            }
        }
        if menuIsOpen { rebuildMenu() }
    }

    private func apply(_ result: Result<UsageSnapshot, UsageError>, to state: ProviderState) {
        state.fetching = false
        switch result {
        case .success(let value):
            state.snapshot = value
            state.lastError = nil
            state.lastSuccess = Date()
        case .failure(let error):
            state.lastError = error
        }
        render()
        if menuIsOpen { rebuildMenu() }
    }

    // MARK: - Barra

    /// Un símbolo corto por servicio (como en las apps sueltas): así el icono
    /// ocupa poco junto al notch.
    private func glyph(_ state: ProviderState) -> String {
        state.provider.name == "Claude" ? "✳︎" : "</>"
    }

    private func render() {
        guard let button = statusItem.button else { return }
        // El ancho no cambia con los errores: un fallo se ve en gris (y en el
        // menú), no añadiendo caracteres.
        let font = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        let text = NSMutableAttributedString()
        var problems: [String] = []
        for (index, state) in states.enumerated() {
            if index > 0 { text.append(NSAttributedString(string: "  ", attributes: [.font: font])) }
            text.append(NSAttributedString(string: "\(glyph(state)) ", attributes: [
                .font: font, .foregroundColor: NSColor.labelColor,
            ]))
            let value: String
            let color: NSColor
            if let window = state.displayedWindow {
                value = "\(Int(window.remainingPercent.rounded()))%"
                color = (state.isStale || state.lastError != nil) ? .secondaryLabelColor
                                                                  : self.color(remaining: window.remainingPercent)
            } else {
                // A completed account read can legitimately have no quota windows
                // (for example Codex authenticated with an API key).
                value = state.snapshot == nil && state.lastError == nil ? "…" : "—"
                color = .secondaryLabelColor
            }
            text.append(NSAttributedString(string: value, attributes: [.font: font, .foregroundColor: color]))
            if let error = state.lastError { problems.append("\(state.provider.name): \(error.message)") }
        }
        button.attributedTitle = text
        button.toolTip = problems.isEmpty ? "Claude y Codex: uso restante" : problems.joined(separator: "\n")
    }

    /// El color va por lo que *queda*: verde con margen, naranja cuando
    /// conviene ir con cuidado, rojo cuando está casi agotado. Colores
    /// saturados que se leen bien en menú claro y en oscuro.
    private func color(remaining: Double) -> NSColor {
        StatusColor.remaining(remaining)
    }

    // MARK: - Menú

    func menuWillOpen(_ menu: NSMenu) {
        menuIsOpen = true
        rebuildMenu()
        refresh()
    }

    func menuDidClose(_ menu: NSMenu) {
        menuIsOpen = false
    }

    private func rebuildMenu() {
        menu.removeAllItems()

        let now = Date()
        for (index, state) in states.enumerated() {
            if index > 0 { menu.addItem(.separator()) }
            addSection(for: state, now: now)
        }

        menu.addItem(.separator())
        if states.contains(where: { state in
            state.snapshot?.windows.contains { $0.weeklyTargetRemaining(at: now) != nil } == true
        }) {
            menu.addItem(info("Flecha semanal · Cuota libre a ritmo uniforme",
                              font: .systemFont(ofSize: 12), color: .secondaryLabelColor, height: 22))
            menu.addItem(.separator())
        }
        addBalanceLink("Saldo API · Claude", url: URL(string: "https://platform.claude.com/spending/billing")!)
        addBalanceLink("Saldo API · GPT", url: URL(string: "https://platform.openai.com/settings/organization/billing/overview")!)

        menu.addItem(.separator())
        let status: String
        if anyFetching {
            status = "Actualizando…"
        } else if let latest = states.compactMap(\.lastSuccess).max() {
            status = "Actualizado \(ago(latest)) · cada 5 min"
        } else {
            status = "Sin datos todavía"
        }
        menu.addItem(info(status, font: .systemFont(ofSize: 12), color: .secondaryLabelColor, height: 22))

        let refreshItem = NSMenuItem(title: "Actualizar ahora", action: #selector(refreshNow), keyEquivalent: "r")
        refreshItem.target = self
        menu.addItem(refreshItem)

        let loginItem = NSMenuItem(title: "Iniciar al arrancar sesión",
                                   action: #selector(toggleLaunchAtLogin), keyEquivalent: "")
        loginItem.target = self
        loginItem.state = SMAppService.mainApp.status == .enabled ? .on : .off
        menu.addItem(loginItem)

        menu.addItem(.separator())
        let quit = NSMenuItem(title: "Salir", action: #selector(quit), keyEquivalent: "q")
        quit.target = self
        menu.addItem(quit)
    }

    private func addBalanceLink(_ title: String, url: URL) {
        let item = NSMenuItem(title: title, action: #selector(openBalance(_:)), keyEquivalent: "")
        item.target = self
        item.representedObject = url
        menu.addItem(item)
    }

    @objc private func openBalance(_ item: NSMenuItem) {
        guard let url = item.representedObject as? URL else { return }
        NSWorkspace.shared.open(url)
    }

    private func addSection(for state: ProviderState, now: Date) {
        let name = state.provider.name
        var title = name == "Codex" ? "Codex · límites del plan" : name
        if let plan = state.snapshot?.plan, !plan.isEmpty { title += " · plan \(plan)" }
        menu.addItem(header(title))

        if let snapshot = state.snapshot {
            for window in snapshot.windows {
                let remaining = window.remainingPercent
                menu.addItem(row(UsageRowView(name: window.name,
                                              remaining: remaining,
                                              color: color(remaining: remaining),
                                              targetRemaining: window.weeklyTargetRemaining(at: now))))
                if let resets = window.resetsAt {
                    menu.addItem(info("se reinicia \(relative(resets)) · \(absolute(resets))",
                                      font: .systemFont(ofSize: 12),
                                      color: .secondaryLabelColor,
                                      height: 18,
                                      indent: 22))
                }
            }
            for note in snapshot.notes {
                menu.addItem(info(note, font: .systemFont(ofSize: 12), color: .labelColor, height: 22))
            }

            if snapshot.windows.count > 1 {
                let choices = NSMenu()
                let options = [(ProviderState.autoChoice, "Automático · el que antes se agota")]
                    + snapshot.windows.map { ($0.name, "Límite \($0.name.lowercased())") }
                for (value, title) in options {
                    let item = NSMenuItem(title: title, action: #selector(chooseBarWindow(_:)), keyEquivalent: "")
                    item.target = self
                    item.representedObject = [name, value]
                    item.state = state.barChoice == value ? .on : .off
                    choices.addItem(item)
                }
                // Si la ventana elegida ya no existe, se ve como automático.
                if !options.contains(where: { $0.0 == state.barChoice }) {
                    choices.items.first?.state = .on
                }
                let shown = NSMenuItem(title: "Mostrar \(name) en la barra", action: nil, keyEquivalent: "")
                shown.submenu = choices
                menu.addItem(shown)
            }
        } else if state.lastError == nil {
            menu.addItem(info("Cargando…", font: .systemFont(ofSize: 12), color: .secondaryLabelColor, height: 22))
        }

        if let lastError = state.lastError {
            menu.addItem(info("⚠︎ " + lastError.message, font: .systemFont(ofSize: 12), color: StatusColor.warning, height: 22))
            if let fixTitle = lastError.fixTitle, let command = lastError.fixCommand {
                let item = NSMenuItem(title: fixTitle, action: #selector(runFix(_:)), keyEquivalent: "")
                item.target = self
                item.representedObject = command
                menu.addItem(item)
            }
        }
    }

    /// Ítem informativo con vista propia: así macOS no lo trata como
    /// desactivado y no atenúa colores ni texto.
    private func row(_ view: NSView) -> NSMenuItem {
        let item = NSMenuItem()
        item.isEnabled = true
        item.view = view
        return item
    }

    private func header(_ title: String) -> NSMenuItem {
        row(MenuTextView(text: title,
                         font: .systemFont(ofSize: 13, weight: .semibold),
                         color: .labelColor,
                         height: 24))
    }

    private func info(_ text: String, font: NSFont, color: NSColor,
                      height: CGFloat, indent: CGFloat = MenuMetrics.inset) -> NSMenuItem {
        row(MenuTextView(text: text, font: font, color: color, height: height, indent: indent))
    }

    // MARK: - Formato

    private func relative(_ date: Date) -> String {
        let seconds = Int(date.timeIntervalSinceNow)
        if seconds <= 60 { return "ya" }
        let minutes = seconds / 60, hours = minutes / 60, days = hours / 24
        if days > 0 { return "en \(days) d \(hours % 24) h" }
        if hours > 0 { return "en \(hours) h \(minutes % 60) min" }
        return "en \(minutes) min"
    }

    private func absolute(_ date: Date) -> String {
        let calendar = Calendar.current
        let time = DateFormatter()
        time.locale = Locale(identifier: "es_ES")
        time.dateFormat = "HH:mm"
        if calendar.isDateInToday(date) { return "hoy \(time.string(from: date))" }
        if calendar.isDateInTomorrow(date) { return "mañana \(time.string(from: date))" }
        let day = DateFormatter()
        day.locale = Locale(identifier: "es_ES")
        day.dateFormat = "EEE d 'a las' HH:mm"
        return day.string(from: date)
    }

    private func ago(_ date: Date) -> String {
        let seconds = Int(-date.timeIntervalSinceNow)
        if seconds < 60 { return "ahora mismo" }
        if seconds < 3600 { return "hace \(seconds / 60) min" }
        return "hace \(seconds / 3600) h"
    }

    // MARK: - Acciones

    @objc private func refreshNow() { refresh(force: true) }

    @objc private func chooseBarWindow(_ sender: NSMenuItem) {
        guard let pair = sender.representedObject as? [String], pair.count == 2,
              let state = states.first(where: { $0.provider.name == pair[0] }) else { return }
        state.barChoice = pair[1]
        render()
        rebuildMenu()
    }

    @objc private func runFix(_ sender: NSMenuItem) {
        guard let command = sender.representedObject as? String else { return }
        Shell.openInTerminal(command)
    }

    /// La primera vez que se abre, se apunta sola al inicio de sesión.
    private func enableLaunchAtLoginOnce() {
        let key = "didEnableLaunchAtLogin"
        guard !UserDefaults.standard.bool(forKey: key) else { return }
        UserDefaults.standard.set(true, forKey: key)
        try? SMAppService.mainApp.register()
    }

    @objc private func toggleLaunchAtLogin() {
        let service = SMAppService.mainApp
        do {
            if service.status == .enabled { try service.unregister() } else { try service.register() }
        } catch {
            let alert = NSAlert()
            alert.messageText = "No se pudo cambiar el inicio automático"
            alert.informativeText = error.localizedDescription
            NSApp.activate(ignoringOtherApps: true)
            alert.runModal()
        }
    }

    @objc private func quit() { NSApp.terminate(nil) }

    // MARK: - Arranque

    static func run() -> Never {
        // `--print`: consulta una vez y lo escribe en la terminal (diagnóstico).
        if CommandLine.arguments.contains("--print") {
            var failed = false
            for provider in [ClaudeProvider(), CodexProvider()] as [UsageProvider] {
                do {
                    let snapshot = try provider.fetch()
                    print("\(provider.name) · plan \(snapshot.plan ?? "?")")
                    for window in snapshot.windows {
                        let resets = window.resetsAt.map { " · reinicia \($0)" } ?? ""
                        print("  \(window.name): \(Int(window.remainingPercent.rounded())) % libre\(resets)")
                    }
                    snapshot.notes.forEach { print("  \($0)") }
                } catch let error as UsageError {
                    failed = true
                    print("\(provider.name): \(error.message)"
                          + (error.fixCommand.map { " → ejecuta: \($0)" } ?? ""))
                } catch {
                    failed = true
                    print("\(provider.name): \(error)")
                }
            }
            exit(failed ? 1 : 0)
        }

        let app = NSApplication.shared
        let delegate = MenuBarApp()
        app.delegate = delegate
        app.setActivationPolicy(.accessory)
        app.run()
        exit(0)
    }
}
