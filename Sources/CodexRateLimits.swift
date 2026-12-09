import Foundation

/// Créditos del producto Codex/ChatGPT. Su contrato no declara una moneda:
/// no deben tratarse como USD ni mezclarse con los créditos de API Platform.
struct CodexCreditsSnapshot: Decodable {
    let hasCredits: Bool?
    let unlimited: Bool?
    let balance: String?

    var decimalBalance: Decimal? {
        guard let balance, balance.count <= 128,
              balance.range(of: #"^[+-]?[0-9]+(?:\.[0-9]+)?$"#, options: .regularExpression) != nil,
              let value = Decimal(string: balance, locale: Locale(identifier: "en_US_POSIX")),
              !value.isNaN else { return nil }
        return value
    }

    var presentation: String {
        if unlimited == true { return "Créditos de Codex: ilimitados" }
        // Mostrar el string original validado evita el redondeo de Double.
        if decimalBalance != nil, let balance { return "Créditos de Codex: \(balance)" }
        if hasCredits == false { return "Créditos de Codex: sin créditos" }
        if hasCredits == true { return "Créditos de Codex: disponibles (sin cifra)" }
        return "Créditos de Codex: no informados"
    }

    static let unknown = CodexCreditsSnapshot(hasCredits: nil, unlimited: nil, balance: nil)
}

private struct CodexLimitWindow: Decodable {
    let usedPercent: Double
    let windowDurationMins: Int?
    let resetsAt: Double?

    func usageWindow(fallbackName: String) -> UsageWindow? {
        guard usedPercent.isFinite else { return nil }
        let name = windowDurationMins.flatMap { $0 > 0 ? windowName(minutes: $0) : nil } ?? fallbackName
        let resets = resetsAt.flatMap { $0.isFinite ? Date(timeIntervalSince1970: $0) : nil }
        return UsageWindow(name: name, usedPercent: min(100, max(0, usedPercent)),
                           resetsAt: resets, isWeekly: windowDurationMins == 7 * 24 * 60)
    }
}

private struct CodexLimitBucket: Decodable {
    let limitId: String?
    let limitName: String?
    let primary: CodexLimitWindow?
    let secondary: CodexLimitWindow?
    let credits: CodexCreditsSnapshot?
    let planType: String?
    let rateLimitReachedType: String?

    var windows: [UsageWindow] {
        var result = [primary?.usageWindow(fallbackName: "Límite principal"),
                      secondary?.usageWindow(fallbackName: "Límite secundario")].compactMap { $0 }
        if result.count == 2, result[0].name == result[1].name {
            result = result.enumerated().map { index, window in
                UsageWindow(name: "\(window.name) · \(index == 0 ? "principal" : "secundario")",
                            usedPercent: window.usedPercent, resetsAt: window.resetsAt,
                            isWeekly: window.isWeekly)
            }
        }
        return result
    }
}

private struct CodexRateLimitRead: Decodable {
    let ordinaryUsageAllowed: Bool?
    let rateLimits: CodexLimitBucket?
    let rateLimitsByLimitId: [String: CodexLimitBucket?]?
    let rateLimitResetCredits: ResetCredits?

    struct ResetCredits: Decodable {
        let availableCount: Int?
    }
}

/// Parser puro: fallos de formato y del servidor producen mensajes fijos.
/// Nunca muestra el error remoto, identificadores de cuenta ni cuerpos JSON.
enum CodexRateLimits {
    static func parse(_ data: Data, plan: String? = nil) throws -> UsageSnapshot {
        struct Envelope: Decodable {
            let result: CodexRateLimitRead?
            let error: RPCError?
            struct RPCError: Decodable { let code: Int? }
        }
        let envelope: Envelope
        do { envelope = try JSONDecoder().decode(Envelope.self, from: data) }
        catch { throw UsageError(message: "Codex devolvió un formato de límites no compatible.") }
        guard envelope.error == nil else {
            throw UsageError(message: "No se pudieron consultar los límites de Codex.")
        }
        guard let result = envelope.result else {
            throw UsageError(message: "Codex no devolvió datos de límites.")
        }

        let buckets = (result.rateLimitsByLimitId ?? [:]).compactMapValues { $0 }
        let main: CodexLimitBucket?
        if let codex = buckets["codex"], codex.limitId == nil || codex.limitId == "codex" {
            main = codex
        } else if let legacy = result.rateLimits,
                  legacy.limitId == "codex" || (buckets.isEmpty && legacy.limitId == nil) {
            main = legacy
        } else {
            main = nil
        }
        var snapshot = UsageSnapshot(windows: main?.windows ?? [], plan: main?.planType ?? plan)
        snapshot.notes.append((main?.credits ?? .unknown).presentation)
        if result.ordinaryUsageAllowed == false {
            snapshot.notes.append("Codex: uso incluido no disponible")
        }
        if let reached = main?.rateLimitReachedType {
            switch reached {
            case "rate_limit_reached": snapshot.notes.append("Límite de Codex alcanzado")
            case "workspace_owner_credits_depleted", "workspace_member_credits_depleted":
                snapshot.notes.append("Créditos del espacio de Codex agotados")
            case "workspace_owner_usage_limit_reached", "workspace_member_usage_limit_reached":
                snapshot.notes.append("Límite del espacio de Codex alcanzado")
            default: snapshot.notes.append("Codex informa de una restricción de uso")
            }
        }
        if snapshot.windows.isEmpty {
            snapshot.notes.append("Límites del plan de Codex: no informados")
        }
        // Los límites de otro producto/modelo no cambian el porcentaje Codex.
        for key in buckets.keys.sorted() where key != "codex" {
            guard let bucket = buckets[key] else { continue }
            let label = safeLabel(bucket.limitName ?? bucket.limitId ?? key)
            for window in bucket.windows {
                snapshot.notes.append("\(label) · \(window.name): \(Int(window.remainingPercent.rounded())) % libre")
            }
        }
        // Un reinicio obtenido no es una cantidad de créditos de pago.
        if let count = result.rateLimitResetCredits?.availableCount, count >= 0 {
            snapshot.notes.append("Reinicios de límite disponibles: \(count)")
        }
        return snapshot
    }

    private static func safeLabel(_ text: String) -> String {
        String(text.components(separatedBy: .controlCharacters).joined().prefix(60))
    }
}

/// Máquina de estados comprobable sin lanzar Codex ni acceder a sus credenciales.
struct CodexAppServerExchange {
    enum Action {
        case none
        case send([String])
        case complete(UsageSnapshot)
    }
    private enum Stage { case initialize, account, limits, finished }
    private var stage = Stage.initialize
    private var plan: String?
    private var authMode: String?

    static let initializeMessage = #"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"clientInfo":{"name":"codex-usage-menubar","title":"AI Usage Monitor","version":"1.1"}}}"#
    private static let accountReadMessage = #"{"jsonrpc":"2.0","id":2,"method":"account/read","params":{"refreshToken":false}}"#
    private static let limitsReadMessage = #"{"jsonrpc":"2.0","id":3,"method":"account/rateLimits/read"}"#

    mutating func receive(_ data: Data) throws -> Action {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return .none }
        if object["method"] as? String == "account/updated",
           let params = object["params"] as? [String: Any] {
            plan = params["planType"] as? String
            authMode = params["authMode"] as? String
            return .none
        }
        guard let id = object["id"] as? Int else { return .none }
        switch (stage, id) {
        case (.initialize, 1):
            guard object["error"] == nil, object["result"] is [String: Any] else {
                throw UsageError(message: "No se pudo inicializar Codex. Comprueba la versión del CLI.")
            }
            stage = .account
            return .send([#"{"jsonrpc":"2.0","method":"initialized"}"#, Self.accountReadMessage])
        case (.account, 2):
            guard object["error"] == nil, let result = object["result"] as? [String: Any] else {
                throw UsageError(message: "No se pudo consultar la sesión de Codex.")
            }
            let account = result["account"] as? [String: Any]
            let type = account?["type"] as? String
            plan = (account?["planType"] as? String) ?? plan
            if type == "chatgpt" || (type == nil && ["chatgpt", "chatgptAuthTokens", "agentIdentity", "personalAccessToken"].contains(authMode ?? "")) {
                stage = .limits
                return .send([Self.limitsReadMessage])
            }
            stage = .finished
            if type == "apiKey" {
                return .complete(UsageSnapshot(windows: [], plan: nil, notes: [
                    "Codex está conectado con una clave API",
                    "Límites del plan: no disponibles en este modo",
                    "Créditos de Codex: no informados",
                ]))
            }
            if type == nil && result["requiresOpenaiAuth"] as? Bool == true {
                throw UsageError(message: "No hay una sesión de Codex iniciada.",
                                 fixTitle: "Iniciar sesión en Codex…", fixCommand: "codex login")
            }
            return .complete(UsageSnapshot(windows: [], plan: nil, notes: [
                "El proveedor activo no informa límites de ChatGPT",
                "Créditos de Codex: no informados",
            ]))
        case (.limits, 3):
            stage = .finished
            return .complete(try CodexRateLimits.parse(data, plan: plan))
        default: return .none
        }
    }
}
