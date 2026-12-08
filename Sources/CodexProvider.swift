import Foundation

/// Pregunta a `codex app-server` (el mismo servidor que usa la app de Codex)
/// por los límites actuales. Es una consulta de estado: no llama al modelo
/// y no gasta uso.
struct CodexProvider: UsageProvider {
    let name = "Codex"
    let symbol = "chevron.left.forwardslash.chevron.right"

    func fetch() throws -> UsageSnapshot {
        guard let codex = Shell.find("codex") else {
            throw UsageError(message: "No encuentro el comando codex.",
                             fixTitle: "Instalar Codex en Terminal…",
                             fixCommand: "npm install -g @openai/codex")
        }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: codex)
        process.arguments = ["app-server"]
        process.environment = Shell.environment
        let input = Pipe(), output = Pipe()
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        try process.run()

        let watchdog = DispatchWorkItem { if process.isRunning { process.terminate() } }
        DispatchQueue.global().asyncAfter(deadline: .now() + 25, execute: watchdog)
        defer {
            watchdog.cancel()
            try? input.fileHandleForWriting.close()
            if process.isRunning { process.terminate() }
        }

        let messages = [
            #"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"clientInfo":{"name":"codex-usage-menubar","version":"1.0"}}}"#,
            #"{"jsonrpc":"2.0","method":"initialized"}"#,
            #"{"jsonrpc":"2.0","id":2,"method":"account/rateLimits/read"}"#,
        ]
        for message in messages {
            input.fileHandleForWriting.write(Data((message + "\n").utf8))
        }

        var plan: String?
        var buffer = Data()
        let reader = output.fileHandleForReading
        while true {
            let chunk = reader.availableData
            if chunk.isEmpty { break }  // fin: el proceso terminó o lo cortó el watchdog
            buffer.append(chunk)
            while let newline = buffer.firstIndex(of: 0x0A) {
                let line = buffer.subdata(in: buffer.startIndex..<newline)
                buffer.removeSubrange(buffer.startIndex...newline)
                guard let object = try? JSONSerialization.jsonObject(with: line) as? [String: Any]
                else { continue }

                if object["method"] as? String == "account/updated",
                   let params = object["params"] as? [String: Any] {
                    plan = params["planType"] as? String
                }
                if number(object["id"]) == 2 {
                    return try parse(object, plan: plan)
                }
            }
        }
        throw UsageError(message: "Codex no respondió a tiempo.")
    }

    private func parse(_ response: [String: Any], plan: String?) throws -> UsageSnapshot {
        if let error = response["error"] as? [String: Any] {
            let message = error["message"] as? String ?? "Error desconocido"
            throw UsageError(message: "Codex: \(message)",
                             fixTitle: "Iniciar sesión en Codex…",
                             fixCommand: "codex login")
        }
        guard let result = response["result"] as? [String: Any],
              let limits = result["rateLimits"] as? [String: Any]
        else {
            throw UsageError(message: "Codex no devolvió límites. ¿Has iniciado sesión?",
                             fixTitle: "Iniciar sesión en Codex…",
                             fixCommand: "codex login")
        }

        var windows: [UsageWindow] = []
        for key in ["primary", "secondary"] {
            guard let window = limits[key] as? [String: Any],
                  let used = number(window["usedPercent"]) else { continue }
            let minutes = Int(number(window["windowDurationMins"]) ?? 0)
            let resets = number(window["resetsAt"]).map { Date(timeIntervalSince1970: $0) }
            windows.append(UsageWindow(name: windowName(minutes: minutes),
                                       usedPercent: used, resetsAt: resets,
                                       isWeekly: minutes == 7 * 24 * 60))
        }

        var snapshot = UsageSnapshot(windows: windows,
                                     plan: (limits["planType"] as? String) ?? plan)
        if result["ordinaryUsageAllowed"] as? Bool == false {
            snapshot.notes.append("Has llegado al límite de uso.")
        }
        if let credits = limits["credits"] as? [String: Any],
           credits["hasCredits"] as? Bool == true,
           let balance = credits["balance"] {
            snapshot.notes.append("Créditos: \(balance)")
        }
        if windows.isEmpty {
            snapshot.notes.append("Tu plan no informa de límites.")
        }
        return snapshot
    }
}
