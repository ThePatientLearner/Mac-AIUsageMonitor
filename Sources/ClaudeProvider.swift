import Foundation

/// Lee la sesión de Claude Code del Llavero (la misma que crea
/// `claude auth login`) y consulta el endpoint que usa `/usage`.
/// Es una consulta de estado: no llama al modelo y no gasta uso.
///
/// El token de acceso dura unas horas. Si ha caducado lo renueva con el
/// refresh token y lo vuelve a guardar en el Llavero con el mismo formato,
/// de modo que el `claude` de la terminal sigue funcionando.
struct ClaudeProvider: UsageProvider {
    let name = "Claude"
    let symbol = "asterisk"

    private let service = "Claude Code-credentials"
    private let clientID = "9d1c250a-e61b-44d9-88ed-5944d1962f5e"
    private let tokenURL = URL(string: "https://platform.claude.com/v1/oauth/token")!
    private let usageURL = URL(string: "https://api.anthropic.com/api/oauth/usage")!
    private let security = "/usr/bin/security"

    private var loginError: UsageError {
        UsageError(message: "La sesión de Claude Code ha caducado o no existe.",
                   fixTitle: "Iniciar sesión en Terminal…",
                   fixCommand: "claude auth login")
    }

    func fetch() throws -> UsageSnapshot {
        var credentials = try readCredentials()
        guard var oauth = credentials["claudeAiOauth"] as? [String: Any] else { throw loginError }

        let expiresAt = (number(oauth["expiresAt"]) ?? 0) / 1000
        if expiresAt < Date().timeIntervalSince1970 + 300 {
            oauth = try refresh(oauth)
            credentials["claudeAiOauth"] = oauth
            try writeCredentials(credentials)
        }

        switch try requestUsage(token: oauth["accessToken"] as? String ?? "") {
        case .success(let snapshot):
            return decorate(snapshot, oauth: oauth)
        case .failure:
            // El token pudo revocarse antes de tiempo: renovamos una vez y reintentamos.
            oauth = try refresh(oauth)
            credentials["claudeAiOauth"] = oauth
            try writeCredentials(credentials)
            switch try requestUsage(token: oauth["accessToken"] as? String ?? "") {
            case .success(let snapshot): return decorate(snapshot, oauth: oauth)
            case .failure: throw loginError
            }
        }
    }

    private func decorate(_ snapshot: UsageSnapshot, oauth: [String: Any]) -> UsageSnapshot {
        var snapshot = snapshot
        if snapshot.plan == nil, let plan = oauth["subscriptionType"] as? String {
            snapshot.plan = plan
        }
        return snapshot
    }

    // MARK: Llavero

    private func account() -> String {
        guard let result = try? Shell.run(security, ["find-generic-password", "-s", service]),
              let text = String(data: result.output, encoding: .utf8),
              let range = text.range(of: #""acct"<blob>="([^"]*)""#, options: .regularExpression)
        else { return NSUserName() }
        let match = String(text[range])
        return String(match.dropFirst(#""acct"<blob>=""#.count).dropLast())
    }

    private func readCredentials() throws -> [String: Any] {
        let result = try Shell.run(security, ["find-generic-password", "-s", service, "-w"])
        guard result.status == 0,
              let object = try? JSONSerialization.jsonObject(with: result.output) as? [String: Any]
        else { throw loginError }
        return object
    }

    private func writeCredentials(_ credentials: [String: Any]) throws {
        let data = try JSONSerialization.data(withJSONObject: credentials)
        let hex = data.map { String(format: "%02x", $0) }.joined()
        // Por stdin (`security -i`) para que el secreto no aparezca en la lista
        // de procesos. Es el mismo formato que escribe Claude Code.
        let command = "add-generic-password -U -a \"\(account())\" -s \"\(service)\" -X \(hex)\n"
        let result = try Shell.run(security, ["-i"], input: Data(command.utf8))
        if result.status != 0 {
            throw UsageError(message: "No pude guardar la sesión renovada en el Llavero.")
        }
    }

    // MARK: Red

    /// Refresh token que el servidor ya rechazó: no se reintenta hasta que
    /// cambie (es decir, hasta que vuelvas a iniciar sesión).
    private static var rejectedRefreshToken: String?
    /// Tras un 429 en la renovación, esperamos antes de volver a intentarlo.
    private static var refreshBlockedUntil = Date.distantPast

    private func refresh(_ oauth: [String: Any]) throws -> [String: Any] {
        guard let refreshToken = oauth["refreshToken"] as? String,
              refreshToken != Self.rejectedRefreshToken
        else { throw loginError }
        if Date() < Self.refreshBlockedUntil {
            throw UsageError(message: "Anthropic pide esperar antes de renovar la sesión; lo reintento solo.")
        }
        var request = URLRequest(url: tokenURL)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: [
            "grant_type": "refresh_token",
            "refresh_token": refreshToken,
            "client_id": clientID,
        ])
        let (status, body) = try HTTP.send(request)
        if status == 429 {
            Self.refreshBlockedUntil = Date().addingTimeInterval(15 * 60)
            throw UsageError(message: "Anthropic pide esperar antes de renovar la sesión; lo reintento solo.")
        }
        if status >= 500 || status == 0 {
            throw UsageError(message: "Anthropic no responde (HTTP \(status)); lo reintento solo.")
        }
        guard status == 200,
              let json = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
              let access = json["access_token"] as? String
        else {
            // 400/401: el refresh token ya no vale. Hace falta iniciar sesión.
            Self.rejectedRefreshToken = refreshToken
            throw loginError
        }

        var updated = oauth
        updated["accessToken"] = access
        if let newRefresh = json["refresh_token"] as? String { updated["refreshToken"] = newRefresh }
        let lifetime = number(json["expires_in"]) ?? 3600
        updated["expiresAt"] = Int64((Date().timeIntervalSince1970 + lifetime) * 1000)
        if let scope = json["scope"] as? String {
            updated["scopes"] = scope.split(separator: " ").map(String.init)
        }
        return updated
    }

    private func requestUsage(token: String) throws -> Result<UsageSnapshot, UsageError> {
        var request = URLRequest(url: usageURL)
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("oauth-2025-04-20", forHTTPHeaderField: "anthropic-beta")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("claude-usage-menubar/1.0", forHTTPHeaderField: "User-Agent")

        let (status, body) = try HTTP.send(request)
        if status == 401 || status == 403 { return .failure(loginError) }
        if status == 429 {
            throw UsageError(message: "Demasiadas consultas; lo reintento en unos minutos.")
        }
        guard status == 200,
              let json = try? JSONSerialization.jsonObject(with: body) as? [String: Any]
        else { throw UsageError(message: "Respuesta inesperada de Anthropic (HTTP \(status)).") }
        return .success(parse(json))
    }

    private func parse(_ json: [String: Any]) -> UsageSnapshot {
        let known: [(String, String)] = [
            ("five_hour", "5 horas"),
            ("seven_day", "Semanal"),
            ("seven_day_sonnet", "Semanal · Sonnet"),
            ("seven_day_opus", "Semanal · Opus"),
        ]
        var keys = known.map(\.0)
        // Ventanas nuevas que Anthropic añada en el futuro también se muestran.
        keys += json.keys.filter { key in
            !keys.contains(key) && key != "extra_usage"
                && (json[key] as? [String: Any])?["utilization"] != nil
        }.sorted()

        var windows: [UsageWindow] = []
        for key in keys {
            guard let window = json[key] as? [String: Any],
                  let used = number(window["utilization"]) else { continue }
            let name = known.first { $0.0 == key }?.1
                ?? key.replacingOccurrences(of: "_", with: " ").capitalized
            windows.append(UsageWindow(name: name, usedPercent: used,
                                       resetsAt: parseDate(window["resets_at"]),
                                       isWeekly: key == "seven_day" || key.hasPrefix("seven_day_")))
        }

        var snapshot = UsageSnapshot(windows: windows)
        if let extra = json["extra_usage"] as? [String: Any], extra["is_enabled"] as? Bool == true {
            if let used = number(extra["utilization"]) {
                snapshot.notes.append("Uso extra activado · \(Int(used.rounded())) % del tope mensual")
            } else {
                snapshot.notes.append("Uso extra activado")
            }
        }
        return snapshot
    }

    private func parseDate(_ value: Any?) -> Date? {
        guard var text = value as? String else { return nil }
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = formatter.date(from: text) { return date }
        // Quita fracciones de más de 3 dígitos ("…59.943648+00:00").
        text = text.replacingOccurrences(of: #"\.\d+"#, with: "", options: .regularExpression)
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.date(from: text)
    }
}
