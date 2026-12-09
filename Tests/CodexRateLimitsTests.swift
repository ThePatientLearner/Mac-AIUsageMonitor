import Foundation

private struct CodexTestFailure: Error {
    let message: String
}

private func codexExpect(_ condition: @autoclosure () -> Bool, _ message: String) throws {
    if !condition() { throw CodexTestFailure(message: message) }
}

private func codexJSON(_ text: String) -> Data { Data(text.utf8) }

/// Fixtures sintéticas. No ejecuta Codex, no lee archivos de sesión ni usa red.
func runCodexRateLimitsTests() throws {
    let legacy = try CodexRateLimits.parse(codexJSON(#"{"result":{"rateLimits":{"primary":{"usedPercent":25,"windowDurationMins":300,"resetsAt":1730947200},"secondary":null,"credits":{"hasCredits":true,"unlimited":false,"balance":"12.500"},"planType":"pro"}}}"#))
    try codexExpect(legacy.windows.count == 1, "Compatibilidad con rateLimits histórico")
    try codexExpect(legacy.windows[0].remainingPercent == 75, "Porcentaje restante correcto")
    try codexExpect(legacy.windows[0].name == "5 horas", "Duración conocida")
    try codexExpect(legacy.windows[0].resetsAt == Date(timeIntervalSince1970: 1730947200), "Reset Unix en segundos")
    try codexExpect(legacy.plan == "pro", "Plan del bucket")
    try codexExpect(legacy.notes.contains("Créditos de Codex: 12.500"), "No convierte créditos en USD")

    let multiple = try CodexRateLimits.parse(codexJSON(#"{"result":{"rateLimits":{"limitId":"codex","primary":{"usedPercent":99,"windowDurationMins":300}},"rateLimitsByLimitId":{"codex":{"limitId":"codex","primary":{"usedPercent":20,"windowDurationMins":300},"secondary":{"usedPercent":40,"windowDurationMins":10080,"resetsAt":1730947200}},"codex_other":{"limitId":"codex_other","limitName":"Otro modelo","primary":{"usedPercent":99,"windowDurationMins":60}}},"rateLimitResetCredits":{"availableCount":2,"credits":[]}}}"#))
    try codexExpect(multiple.windows.count == 2, "No duplica rateLimits y rateLimitsByLimitId")
    try codexExpect(multiple.tightest?.remainingPercent == 60, "Otro bucket no reemplaza el porcentaje de Codex")
    let midweek = Date(timeIntervalSince1970: 1730947200 - 7 * 24 * 60 * 60 / 2)
    try codexExpect(multiple.windows[0].weeklyTargetRemaining(at: midweek) == nil,
                    "El límite de cinco horas no recibe referencia semanal")
    try codexExpect(multiple.windows[1].weeklyTargetRemaining(at: midweek) == 50,
                    "El parser conserva la referencia de ritmo semanal de Codex")
    try codexExpect(multiple.notes.contains("Otro modelo · 1 horas: 1 % libre"), "Conserva otros buckets identificados")
    try codexExpect(multiple.notes.contains("Reinicios de límite disponibles: 2"), "Los reinicios usan availableCount, sin sumarlos a créditos")

    let unknownBucket = try CodexRateLimits.parse(codexJSON(#"{"result":{"rateLimits":{"limitId":"other","primary":{"usedPercent":10}},"rateLimitsByLimitId":{"other":{"limitId":"other","primary":{"usedPercent":10}}}}}"#))
    try codexExpect(unknownBucket.windows.isEmpty, "Un bucket desconocido nunca se convierte en el límite principal")

    let explicitFallback = try CodexRateLimits.parse(codexJSON(#"{"result":{"rateLimits":{"limitId":"codex","primary":{"usedPercent":15}},"rateLimitsByLimitId":{"other":{"limitId":"other","primary":{"usedPercent":90}}}}}"#))
    try codexExpect(explicitFallback.tightest?.remainingPercent == 85, "Fallback solo cuando el bucket histórico identifica Codex")
    try codexExpect(explicitFallback.windows[0].name == "Límite principal", "Duración desconocida no se presenta como cero días")

    let nulls = try CodexRateLimits.parse(codexJSON(#"{"result":{"ordinaryUsageAllowed":null,"rateLimits":null,"rateLimitsByLimitId":{"codex":null},"rateLimitResetCredits":null}}"#))
    try codexExpect(nulls.windows.isEmpty, "Tolera ventanas y buckets null")
    try codexExpect(nulls.notes.contains("Créditos de Codex: no informados"), "Datos ausentes no equivalen a saldo cero")
    try codexExpect(!nulls.notes.contains("Codex: uso incluido no disponible"), "ordinaryUsageAllowed null no se interpreta como falso")

    let zero = CodexCreditsSnapshot(hasCredits: false, unlimited: false, balance: "0")
    try codexExpect(zero.decimalBalance == Decimal(0), "Cero es un importe informado")
    try codexExpect(zero.presentation == "Créditos de Codex: 0", "Cero visible aunque hasCredits sea false")
    let absent = CodexCreditsSnapshot(hasCredits: nil, unlimited: nil, balance: nil)
    try codexExpect(absent.decimalBalance == nil && absent.presentation.contains("no informados"), "Ausencia distinta de cero")
    let noCredits = CodexCreditsSnapshot(hasCredits: false, unlimited: false, balance: nil)
    try codexExpect(noCredits.presentation == "Créditos de Codex: sin créditos", "Distingue que no hay créditos")
    let unquantified = CodexCreditsSnapshot(hasCredits: true, unlimited: false, balance: nil)
    try codexExpect(unquantified.presentation.contains("disponibles (sin cifra)"), "Disponibilidad sin importe no inventa saldo")
    let unlimited = CodexCreditsSnapshot(hasCredits: true, unlimited: true, balance: nil)
    try codexExpect(unlimited.presentation == "Créditos de Codex: ilimitados", "Respeta unlimited sin número")
    let exact = CodexCreditsSnapshot(hasCredits: true, unlimited: false, balance: "9007199254740993.0000001")
    try codexExpect(exact.decimalBalance == Decimal(string: "9007199254740993.0000001"), "Créditos conservan precisión decimal")
    try codexExpect(exact.presentation.contains("9007199254740993.0000001"), "No pasa créditos por Double")
    let malformed = CodexCreditsSnapshot(hasCredits: nil, unlimited: nil, balance: "12 SECRET_REMOTE_TEXT")
    try codexExpect(malformed.decimalBalance == nil && !malformed.presentation.contains("SECRET_REMOTE_TEXT"), "Rechaza balances no numéricos")

    let denied = try CodexRateLimits.parse(codexJSON(#"{"result":{"ordinaryUsageAllowed":false,"rateLimits":{"primary":{"usedPercent":0},"rateLimitReachedType":"workspace_owner_credits_depleted"}}}"#))
    try codexExpect(denied.notes.contains("Codex: uso incluido no disponible"), "No deduce permiso a partir de porcentajes")
    try codexExpect(denied.notes.contains("Créditos del espacio de Codex agotados"), "Explica límite de créditos del espacio")

    do {
        _ = try CodexRateLimits.parse(codexJSON(#"{"error":{"code":401,"message":"SECRET_REMOTE_TEXT"}}"#))
        throw CodexTestFailure(message: "Debe rechazar error de app-server")
    } catch let error as UsageError {
        try codexExpect(!error.message.contains("SECRET_REMOTE_TEXT"), "No muestra mensajes remotos sin filtrar")
        try codexExpect(error.fixCommand == nil, "Un fallo de consulta no fuerza a cambiar de autenticación")
    }

    // Orden JSON-RPC: initialize -> initialized + account/read -> rateLimits.
    var exchange = CodexAppServerExchange()
    if case .none = try exchange.receive(codexJSON(#"{"id":2,"result":{"account":{"type":"chatgpt"}}}"#)) {} else {
        throw CodexTestFailure(message: "No debe procesar account/read antes de initialize")
    }
    if case .send(let messages) = try exchange.receive(codexJSON(#"{"id":1,"result":{"userAgent":"test"}}"#)) {
        try codexExpect(messages.count == 2, "Envia initialized y account/read tras inicialización")
        try codexExpect(messages[0].contains("initialized") && messages[1].contains("account/read"), "Orden del handshake")
        try codexExpect(!messages.contains(where: { $0.contains("rateLimits/read") }), "Espera tipo de cuenta antes de pedir límites")
    } else { throw CodexTestFailure(message: "Falta handshake") }
    if case .send(let messages) = try exchange.receive(codexJSON(#"{"id":2,"result":{"account":{"type":"chatgpt","planType":"plus","email":"private@example.invalid"},"requiresOpenaiAuth":true}}"#)) {
        try codexExpect(messages.count == 1 && messages[0].contains("account/rateLimits/read"), "Consulta límites para sesión ChatGPT")
    } else { throw CodexTestFailure(message: "Falta petición de límites") }
    if case .complete(let snapshot) = try exchange.receive(codexJSON(#"{"id":3,"result":{"rateLimits":{"primary":{"usedPercent":25}}}}"#)) {
        try codexExpect(snapshot.plan == "plus", "Obtiene plan de account/read")
        try codexExpect(!snapshot.notes.joined().contains("private@example.invalid"), "Nunca muestra email de account/read")
    } else { throw CodexTestFailure(message: "Falta resultado de límites") }

    var apiKeyExchange = CodexAppServerExchange()
    _ = try apiKeyExchange.receive(codexJSON(#"{"id":1,"result":{}}"#))
    if case .complete(let snapshot) = try apiKeyExchange.receive(codexJSON(#"{"id":2,"result":{"account":{"type":"apiKey"},"requiresOpenaiAuth":true}}"#)) {
        try codexExpect(snapshot.windows.isEmpty && snapshot.notes.contains("Codex está conectado con una clave API"), "API key no dispara consulta de límites del plan ni exige otro login")
    } else { throw CodexTestFailure(message: "El modo API key debe terminar sin rateLimits/read") }

    var loggedOut = CodexAppServerExchange()
    _ = try loggedOut.receive(codexJSON(#"{"id":1,"result":{}}"#))
    do {
        _ = try loggedOut.receive(codexJSON(#"{"id":2,"result":{"account":null,"requiresOpenaiAuth":true}}"#))
        throw CodexTestFailure(message: "Detecta sesión no iniciada")
    } catch let error as UsageError {
        try codexExpect(error.fixCommand == "codex login", "Ofrece login solo cuando no hay sesión")
    }
}
