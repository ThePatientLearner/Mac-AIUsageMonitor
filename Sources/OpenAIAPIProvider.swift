import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Statistics from the API organization, independent of the signed-in Codex plan.
/// A reported cost is not the prepaid balance or the amount paid after credits.
struct APICostTotals {
    /// Keep each currency separate and retain decimal precision.
    let amounts: [String: Decimal]
}

struct APIUsageTotals {
    let inputTokens: Int64
    let outputTokens: Int64
    /// Cached input is already included in inputTokens. Nil means unreported.
    let cachedInputTokens: Int64?
    let requests: Int64
}

struct APIEndpointSnapshot<Value> {
    var value: Value? = nil
    var fetchedAt: Date? = nil
    /// Exclusive end of the last successfully completed query, in UTC.
    var through: Date? = nil
    var error: String? = nil
    var nextAttemptAt: Date? = nil
}

struct OpenAIAPISnapshot {
    let organizationID: String
    let periodStart: Date
    let periodEnd: Date
    let costs: APIEndpointSnapshot<APICostTotals>
    let completions: APIEndpointSnapshot<APIUsageTotals>
}

struct OpenAIAPIHTTPResponse {
    let status: Int
    var headers: [String: String] = [:]
    let body: Data
}

/// Injection is for offline tests; production uses the restricted transport below.
protocol OpenAIAPITransport {
    func send(_ request: URLRequest) throws -> OpenAIAPIHTTPResponse
}

/// No credential is stored here or written to disk. The caller supplies its own
/// administrator key from Keychain for this one read. Calls are serialized and
/// all cached statistics are kept in memory, scoped to the key, organization and month.
final class OpenAIAPIProvider {
    static let minimumInterval: TimeInterval = 15 * 60
    private let transport: OpenAIAPITransport
    private let lock = NSLock()
    private var identity: ConfigurationIdentity?
    private var monthStart: Date?
    private var costs = EndpointState<APICostTotals>()
    private var completions = EndpointState<APIUsageTotals>()

    init(transport: OpenAIAPITransport = OpenAIAPIURLSessionTransport()) {
        self.transport = transport
    }

    /// Explicit reconfiguration permits a new check after a 401/403.
    func reset() {
        lock.lock()
        defer { lock.unlock() }
        clearCache()
    }

    func fetch(adminKey: String, organizationID: String, now: Date = Date()) -> OpenAIAPISnapshot {
        lock.lock()
        defer { lock.unlock() }
        let period = Self.period(containing: now)
        let key = adminKey.trimmingCharacters(in: .whitespacesAndNewlines)
        let organization = organizationID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard Self.validOrganizationID(organization), Self.validKey(key) else {
            clearCache()
            let message = "Configura una organización y una clave de administración válidas."
            return OpenAIAPISnapshot(organizationID: "", periodStart: period.start,
                periodEnd: period.end,
                costs: APIEndpointSnapshot(error: message),
                completions: APIEndpointSnapshot(error: message))
        }

        // A randomized, process-local hash is only a cache identity; it is not an
        // authentication check, is never logged and avoids retaining the key.
        let newIdentity = ConfigurationIdentity(organization: organization, keyHash: key.hashValue)
        if identity != newIdentity || monthStart != period.start {
            clearCache()
            identity = newIdentity
            monthStart = period.start
        }

        costs = refresh(costs, now: now, through: period.end) {
            try self.readCosts(key: key, organization: organization, period: period)
        }
        completions = refresh(completions, now: now, through: period.end) {
            try self.readCompletions(key: key, organization: organization, period: period)
        }
        return OpenAIAPISnapshot(organizationID: organization, periodStart: period.start,
            periodEnd: period.end, costs: costs.snapshot, completions: completions.snapshot)
    }

    static func validOrganizationID(_ value: String) -> Bool {
        (1...128).contains(value.utf8.count) && value.utf8.allSatisfy {
            (48...57).contains($0) || (65...90).contains($0)
                || (97...122).contains($0) || $0 == 45 || $0 == 95
        }
    }

    private static func validKey(_ value: String) -> Bool {
        (16...1024).contains(value.utf8.count) && value.utf8.allSatisfy { (33...126).contains($0) }
    }

    /// Calendar months and query timestamps must not depend on the Mac's timezone.
    static func period(containing now: Date) -> (start: Date, end: Date) {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let components = calendar.dateComponents([.year, .month], from: now)
        let start = calendar.date(from: components)!
        // Unix seconds: the API's end_time is exclusive, including on every page.
        return (start, Date(timeIntervalSince1970: floor(now.timeIntervalSince1970)))
    }

    private func clearCache() {
        identity = nil
        monthStart = nil
        costs = EndpointState()
        completions = EndpointState()
    }

    private func refresh<Value>(_ previous: EndpointState<Value>, now: Date, through: Date,
                                load: () throws -> Value) -> EndpointState<Value> {
        guard !previous.blocked,
              previous.snapshot.nextAttemptAt.map({ now >= $0 }) ?? true else { return previous }
        var updated = previous
        do {
            let value = try load()
            updated.snapshot = APIEndpointSnapshot(value: value, fetchedAt: now, through: through,
                nextAttemptAt: now.addingTimeInterval(Self.minimumInterval))
            updated.failures = 0
        } catch {
            let failure = (error as? APIReadError) ?? .transport
            updated.failures = min(previous.failures + 1, 4)
            updated.snapshot.error = failure.message
            switch failure {
            case .http(let status, _) where status == 401 || status == 403:
                updated.blocked = true
                updated.snapshot.nextAttemptAt = .distantFuture
            case .http(429, let retryAfter):
                let backoff = Self.minimumInterval * pow(2, Double(updated.failures - 1))
                updated.snapshot.nextAttemptAt = max(now.addingTimeInterval(min(backoff, 3600)),
                    Self.retryDate(retryAfter, now: now) ?? now)
            default:
                let backoff = min(Self.minimumInterval * pow(2, Double(updated.failures - 1)), 3600)
                updated.snapshot.nextAttemptAt = now.addingTimeInterval(backoff)
            }
            // Preserve a previous complete result and its original timestamps.
        }
        return updated
    }

    private func readCosts(key: String, organization: String,
                           period: (start: Date, end: Date)) throws -> APICostTotals {
        var amounts: [String: Decimal] = [:]
        try readPages(path: "/v1/organization/costs", key: key, organization: organization,
                      period: period, limit: 180, row: CostRow.self) { rows in
            for row in rows {
                guard row.object == "organization.costs.result",
                      row.amount.currency.utf8.count == 3,
                      row.amount.currency.utf8.allSatisfy({ (65...90).contains($0) || (97...122).contains($0) }),
                      !row.amount.value.isNaN else { throw APIReadError.schema }
                let currency = row.amount.currency.uppercased()
                var existing = amounts[currency] ?? .zero
                var addition = row.amount.value
                var sum = Decimal()
                guard NSDecimalAdd(&sum, &existing, &addition, .plain) == .noError else {
                    throw APIReadError.schema
                }
                amounts[currency] = sum
            }
        }
        return APICostTotals(amounts: amounts)
    }

    private func readCompletions(key: String, organization: String,
                                 period: (start: Date, end: Date)) throws -> APIUsageTotals {
        var input: Int64 = 0, output: Int64 = 0, requests: Int64 = 0
        var cached: Int64? = 0
        try readPages(path: "/v1/organization/usage/completions", key: key, organization: organization,
                      period: period, limit: 31, row: CompletionsRow.self) { rows in
            for row in rows {
                guard row.object == "organization.usage.completions.result" else { throw APIReadError.schema }
                input = try Self.add(input, row.inputTokens)
                output = try Self.add(output, row.outputTokens)
                requests = try Self.add(requests, row.requests)
                if let reported = row.cachedInputTokens {
                    guard reported >= 0, reported <= row.inputTokens else { throw APIReadError.schema }
                    if let subtotal = cached { cached = try Self.add(subtotal, reported) }
                } else {
                    cached = nil
                }
            }
        }
        return APIUsageTotals(inputTokens: input, outputTokens: output,
                              cachedInputTokens: cached, requests: requests)
    }

    private static func add(_ a: Int64, _ b: Int64) throws -> Int64 {
        let (sum, overflow) = a.addingReportingOverflow(b)
        guard b >= 0, !overflow else { throw APIReadError.schema }
        return sum
    }

    /// No result is published until every page has been decoded successfully.
    private func readPages<Row: Decodable>(path: String, key: String, organization: String,
        period: (start: Date, end: Date), limit: Int, row: Row.Type,
        receive: ([Row]) throws -> Void) throws {
        // At exactly 00:00:00 UTC on day one the interval is empty, with no usage.
        guard period.end > period.start else { return }
        var cursor: String?
        var seenCursors = Set<String>()
        var seenBuckets = Set<String>()
        let began = ProcessInfo.processInfo.systemUptime
        for _ in 0..<64 {
            guard ProcessInfo.processInfo.systemUptime - began < 45 else { throw APIReadError.timeout }
            var components = URLComponents()
            components.scheme = "https"
            components.host = "api.openai.com"
            components.path = path
            components.queryItems = [
                URLQueryItem(name: "start_time", value: String(Int64(period.start.timeIntervalSince1970))),
                URLQueryItem(name: "end_time", value: String(Int64(period.end.timeIntervalSince1970))),
                URLQueryItem(name: "bucket_width", value: "1d"),
                URLQueryItem(name: "limit", value: String(limit)),
            ]
            if let cursor { components.queryItems?.append(URLQueryItem(name: "page", value: cursor)) }
            guard let url = components.url else { throw APIReadError.schema }
            var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20)
            request.httpMethod = "GET"
            request.httpShouldHandleCookies = false
            request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
            request.setValue(organization, forHTTPHeaderField: "OpenAI-Organization")
            request.setValue("application/json", forHTTPHeaderField: "Accept")
            let response = try transport.send(request)
            guard response.status == 200 else {
                let retry = response.headers.first { $0.key.lowercased() == "retry-after" }?.value
                throw APIReadError.http(response.status, retry)
            }
            guard response.body.count <= 4 * 1024 * 1024 else { throw APIReadError.schema }
            let page: APIPage<Row>
            do { page = try JSONDecoder().decode(APIPage<Row>.self, from: response.body) }
            catch { throw APIReadError.schema }
            guard page.object == "page" else { throw APIReadError.schema }
            for bucket in page.data {
                guard bucket.object == "bucket", bucket.endTime > bucket.startTime,
                      bucket.endTime > Int64(period.start.timeIntervalSince1970),
                      bucket.startTime < Int64(period.end.timeIntervalSince1970),
                      seenBuckets.insert("\(bucket.startTime):\(bucket.endTime)").inserted else {
                    throw APIReadError.schema
                }
                try receive(bucket.results)
            }
            guard page.hasMore else { return }
            guard let next = page.nextPage, !next.isEmpty, next.utf8.count <= 2048,
                  seenCursors.insert(next).inserted else { throw APIReadError.pagination }
            cursor = next
        }
        throw APIReadError.pagination
    }

    static func retryDate(_ value: String?, now: Date) -> Date? {
        guard let value, value.utf8.count <= 128 else { return nil }
        let text = value.trimmingCharacters(in: .whitespacesAndNewlines)
        if let seconds = TimeInterval(text), seconds.isFinite, seconds >= 0 {
            return min(now.addingTimeInterval(seconds), .distantFuture)
        }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "EEE',' dd MMM yyyy HH':'mm':'ss 'GMT'"
        return formatter.date(from: text)
    }
}

private struct ConfigurationIdentity: Equatable {
    let organization: String
    let keyHash: Int
}

private struct EndpointState<Value> {
    var snapshot = APIEndpointSnapshot<Value>()
    var failures = 0
    var blocked = false
}

private struct APIPage<Row: Decodable>: Decodable {
    let object: String
    let data: [APIBucket<Row>]
    let hasMore: Bool
    let nextPage: String?
    enum CodingKeys: String, CodingKey {
        case object, data
        case hasMore = "has_more", nextPage = "next_page"
    }
}

private struct APIBucket<Row: Decodable>: Decodable {
    let object: String
    let startTime: Int64
    let endTime: Int64
    let results: [Row]
    enum CodingKeys: String, CodingKey {
        case object, results
        case startTime = "start_time", endTime = "end_time"
    }
}

private struct CostRow: Decodable {
    let object: String
    let amount: Amount
    struct Amount: Decodable {
        let value: Decimal
        let currency: String
    }
}

private struct CompletionsRow: Decodable {
    let object: String
    let inputTokens: Int64
    let outputTokens: Int64
    let cachedInputTokens: Int64?
    let requests: Int64
    enum CodingKeys: String, CodingKey {
        case object
        case inputTokens = "input_tokens", outputTokens = "output_tokens"
        case cachedInputTokens = "input_cached_tokens", requests = "num_model_requests"
    }
}

private enum APIReadError: Error {
    case http(Int, String?)
    case schema, pagination, transport, timeout

    var message: String {
        switch self {
        case .http(401, _): return "Clave no válida. Revisa la configuración de API."
        case .http(403, _): return "Sin permiso para consultar la organización. Revisa la clave Admin."
        case .http(429, _): return "OpenAI limita las consultas. Se esperará antes de reintentar."
        case .http(let status, _) where (300..<400).contains(status):
            return "OpenAI devolvió una redirección; la consulta se ha bloqueado."
        case .http(let status, _) where (500..<600).contains(status):
            return "OpenAI no está disponible. Se reintentará más tarde."
        case .http: return "No se pudo consultar la API de uso de OpenAI."
        case .schema: return "Respuesta de uso incompleta o no compatible."
        case .pagination: return "La consulta no devolvió todas las páginas; se conserva el último dato completo."
        case .transport: return "No se pudo conectar con OpenAI."
        case .timeout: return "La consulta a OpenAI ha tardado demasiado."
        }
    }
}

/// Credentials stay in headers sent to the two official, fixed HTTPS endpoints.
/// Ephemeral sessions do not use disk caches or cookies; all redirects are denied.
final class OpenAIAPIURLSessionTransport: NSObject, OpenAIAPITransport, URLSessionTaskDelegate {
    func send(_ request: URLRequest) throws -> OpenAIAPIHTTPResponse {
        guard let url = request.url, url.scheme == "https", url.host == "api.openai.com",
              url.port == nil, url.user == nil, url.password == nil, request.httpMethod == "GET",
              ["/v1/organization/costs", "/v1/organization/usage/completions"].contains(url.path) else {
            throw APIReadError.transport
        }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.urlCredentialStorage = nil
        configuration.timeoutIntervalForRequest = 20
        configuration.timeoutIntervalForResource = 25
        let session = URLSession(configuration: configuration, delegate: self, delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let semaphore = DispatchSemaphore(value: 0)
        let box = APIResponseBox()
        let task = session.dataTask(with: request) { data, response, error in
            if error == nil, let response = response as? HTTPURLResponse {
                let headers = response.allHeaderFields.reduce(into: [String: String]()) { result, item in
                    if let key = item.key as? String, let value = item.value as? String { result[key] = value }
                }
                box.set(.success(OpenAIAPIHTTPResponse(status: response.statusCode,
                    headers: headers, body: data ?? Data())))
            } else {
                // Never expose error descriptions, response bodies, headers or URLs.
                box.set(.failure(APIReadError.transport))
            }
            semaphore.signal()
        }
        task.resume()
        guard semaphore.wait(timeout: .now() + 30) == .success else {
            task.cancel()
            throw APIReadError.timeout
        }
        return try box.get().get()
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

private final class APIResponseBox: @unchecked Sendable {
    private let lock = NSLock()
    private var result: Result<OpenAIAPIHTTPResponse, Error> = .failure(APIReadError.transport)
    func set(_ value: Result<OpenAIAPIHTTPResponse, Error>) {
        lock.lock()
        defer { lock.unlock() }
        result = value
    }
    func get() -> Result<OpenAIAPIHTTPResponse, Error> {
        lock.lock()
        defer { lock.unlock() }
        return result
    }
}
