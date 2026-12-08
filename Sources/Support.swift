import Foundation

// MARK: - Modelo

/// Una ventana de límite: «5 horas», «Semanal»…
struct UsageWindow {
    let name: String
    let usedPercent: Double   // 0...100
    let resetsAt: Date?
    let isWeekly: Bool

    var remainingPercent: Double { min(100, max(0, 100 - usedPercent)) }

    /// En una barra de cuota libre, la referencia baja del 100 % al 0 % durante la semana.
    func weeklyTargetRemaining(at now: Date) -> Double? {
        guard isWeekly, let resetsAt else { return nil }
        let secondsLeft = resetsAt.timeIntervalSince(now)
        let week: TimeInterval = 7 * 24 * 60 * 60
        guard secondsLeft > 0, secondsLeft <= week else { return nil }
        return 100 * secondsLeft / week
    }
}

struct UsageSnapshot {
    var windows: [UsageWindow]
    var plan: String?
    var notes: [String] = []

    /// La ventana que antes se agota es la que manda en la barra.
    var tightest: UsageWindow? { windows.min { $0.remainingPercent < $1.remainingPercent } }
}

struct UsageError: Error {
    let message: String
    var fixTitle: String? = nil
    /// Comando que se abre en Terminal para arreglarlo (p. ej. iniciar sesión).
    var fixCommand: String? = nil
}

protocol UsageProvider {
    var name: String { get }
    /// SF Symbol para la barra: así el icono ocupa poco junto al notch.
    var symbol: String { get }
    /// Se llama en una cola en segundo plano; puede bloquear.
    func fetch() throws -> UsageSnapshot
}

// MARK: - Procesos

enum Shell {
    static let home = FileManager.default.homeDirectoryForCurrentUser.path

    /// Las apps lanzadas desde el Finder no heredan el PATH de la terminal,
    /// así que buscamos en los sitios habituales de Homebrew, npm y el
    /// instalador nativo de Claude.
    static let searchPaths = [
        "/opt/homebrew/bin", "/usr/local/bin",
        "\(home)/.local/bin", "\(home)/.npm-global/bin", "\(home)/.bun/bin",
        "/usr/bin", "/bin",
    ]

    static var environment: [String: String] {
        var env = ProcessInfo.processInfo.environment
        let current = env["PATH"].map { [$0] } ?? []
        env["PATH"] = (searchPaths + current).joined(separator: ":")
        return env
    }

    static func find(_ command: String) -> String? {
        searchPaths
            .map { "\($0)/\(command)" }
            .first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    @discardableResult
    static func run(_ path: String, _ arguments: [String], input: Data? = nil,
                    timeout: TimeInterval = 20) throws -> (status: Int32, output: Data) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = arguments
        process.environment = environment
        let out = Pipe()
        process.standardOutput = out
        process.standardError = FileHandle.nullDevice
        let inPipe = Pipe()
        process.standardInput = inPipe
        try process.run()
        if let input { inPipe.fileHandleForWriting.write(input) }
        try? inPipe.fileHandleForWriting.close()

        let watchdog = DispatchWorkItem { if process.isRunning { process.terminate() } }
        DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: watchdog)
        let data = out.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        watchdog.cancel()
        return (process.terminationStatus, data)
    }

    /// Abre Terminal con un comando, sin pedir permisos de automatización:
    /// basta con abrir un archivo .command.
    static func openInTerminal(_ command: String) {
        let url = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("usage-fix-\(UUID().uuidString.prefix(8)).command")
        let script = "#!/bin/zsh -l\n\(command)\necho\necho 'Listo. Ya puedes cerrar esta ventana.'\n"
        try? script.write(to: url, atomically: true, encoding: .utf8)
        try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        _ = try? run("/usr/bin/open", [url.path])
    }
}

// MARK: - HTTP síncrono (siempre desde la cola de fondo)

enum HTTP {
    static func send(_ request: URLRequest) throws -> (status: Int, body: Data) {
        let semaphore = DispatchSemaphore(value: 0)
        var result: Result<(Int, Data), Error> = .failure(UsageError(message: "Sin respuesta"))
        let task = URLSession.shared.dataTask(with: request) { data, response, error in
            if let error {
                result = .failure(error)
            } else {
                result = .success(((response as? HTTPURLResponse)?.statusCode ?? 0, data ?? Data()))
            }
            semaphore.signal()
        }
        task.resume()
        if semaphore.wait(timeout: .now() + 25) == .timedOut {
            task.cancel()
            throw UsageError(message: "El servidor no respondió a tiempo.")
        }
        switch result {
        case .success(let value): return value
        case .failure(let error as UsageError): throw error
        case .failure(let error):
            throw UsageError(message: "Sin conexión: \(error.localizedDescription)")
        }
    }
}

// MARK: - Utilidades JSON

func number(_ value: Any?) -> Double? {
    (value as? NSNumber)?.doubleValue ?? (value as? String).flatMap(Double.init)
}

func windowName(minutes: Int) -> String {
    switch minutes {
    case 300: return "5 horas"
    case 10080: return "Semanal"
    case let m where m % 1440 == 0: return "\(m / 1440) días"
    case let m where m % 60 == 0: return "\(m / 60) horas"
    default: return "\(minutes) min"
    }
}
