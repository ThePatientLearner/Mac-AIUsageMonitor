import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

private struct APITestFailure: Error, CustomStringConvertible {
    let description: String
}

private func apiExpect(_ condition: @autoclosure () -> Bool, _ message: String) throws {
    if !condition() { throw APITestFailure(description: message) }
}

private final class FakeAPITransport: OpenAIAPITransport {
    var requests: [URLRequest] = []
    var handler: (URLRequest) throws -> OpenAIAPIHTTPResponse
    init(_ handler: @escaping (URLRequest) throws -> OpenAIAPIHTTPResponse) { self.handler = handler }
    func send(_ request: URLRequest) throws -> OpenAIAPIHTTPResponse {
        requests.append(request)
        return try handler(request)
    }
}

private func apiResponse(_ json: String, status: Int = 200,
                         headers: [String: String] = [:]) -> OpenAIAPIHTTPResponse {
    OpenAIAPIHTTPResponse(status: status, headers: headers, body: Data(json.utf8))
}

private func apiQuery(_ request: URLRequest, _ name: String) -> String? {
    URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.queryItems?
        .first { $0.name == name }?.value
}

private func apiPage(_ rows: String, start: Int64 = 1796083200,
                     more: Bool = false, cursor: String? = nil) -> String {
    let next = cursor.map { "\"\($0)\"" } ?? "null"
    return """
    {"object":"page","data":[{"object":"bucket","start_time":\(start),"end_time":\(start + 86400),"results":[\(rows)]}],"has_more":\(more),"next_page":\(next)}
    """
}

private let apiEmptyPage = #"{"object":"page","data":[],"has_more":false,"next_page":null}"#
private let apiTextRow = #"{"object":"organization.usage.completions.result","input_tokens":100,"output_tokens":20,"input_cached_tokens":60,"num_model_requests":2}"#
private let apiCostRow = #"{"object":"organization.costs.result","amount":{"value":0.1,"currency":"usd"}}"#
private let apiTestKey = "test-administrator-key-never-real"
private let apiTestDate = Date(timeIntervalSince1970: 1796688000) // 2026-12-08 00:00 UTC

func runOpenAIAPIProviderTests() throws {
    try apiPaginationAndPrecision()
    try apiEmptyAndMissingFields()
    try apiPartialFailurePreservesCompleteData()
    try apiBackoffAndPermissionFailures()
    try apiScopeAndUTC()
    try apiTransportRestrictions()
}

private func apiPaginationAndPrecision() throws {
    let transport = FakeAPITransport { request in
        if request.url!.path.hasSuffix("/costs") {
            if apiQuery(request, "page") == nil {
                return apiResponse(apiPage(apiCostRow, more: true, cursor: "cost-page-2"))
            }
            return apiResponse(apiPage(#"{"object":"organization.costs.result","amount":{"value":0.2,"currency":"usd"}},{"object":"organization.costs.result","amount":{"value":1.25,"currency":"eur"}}"#, start: 1796169600))
        }
        if apiQuery(request, "page") == nil {
            return apiResponse(apiPage(apiTextRow, more: true, cursor: "usage-page-2"))
        }
        return apiResponse(apiPage(apiTextRow, start: 1796169600))
    }
    let provider = OpenAIAPIProvider(transport: transport)
    let snapshot = provider.fetch(adminKey: apiTestKey, organizationID: "org-test", now: apiTestDate)
    try apiExpect(snapshot.costs.value?.amounts["USD"] == Decimal(string: "0.3"), "Money must add as Decimal without binary rounding")
    try apiExpect(snapshot.costs.value?.amounts["EUR"] == Decimal(string: "1.25"), "Currencies must stay separate")
    try apiExpect(snapshot.completions.value?.inputTokens == 200, "Cached tokens must not be added to input again")
    try apiExpect(snapshot.completions.value?.cachedInputTokens == 120, "Cached token subset must be retained")
    try apiExpect(snapshot.completions.value?.outputTokens == 40 && snapshot.completions.value?.requests == 4, "All usage pages must be added")
    try apiExpect(transport.requests.count == 4, "Both endpoints must exhaust pagination")
    for request in transport.requests {
        try apiExpect(request.httpMethod == "GET" && request.url?.host == "api.openai.com", "Only official read requests are permitted")
        try apiExpect(request.value(forHTTPHeaderField: "Authorization") == "Bearer \(apiTestKey)", "Credential belongs in its header")
        try apiExpect(request.value(forHTTPHeaderField: "OpenAI-Organization") == "org-test", "Organization must be explicit")
        try apiExpect(!(request.url?.absoluteString.contains(apiTestKey) ?? true), "Credential must never appear in a URL")
        try apiExpect(apiQuery(request, "start_time") == String(Int64(snapshot.periodStart.timeIntervalSince1970)), "Start filter must persist on every page")
        try apiExpect(apiQuery(request, "end_time") == "1796688000", "Exclusive end filter must remain fixed across pages")
        try apiExpect(apiQuery(request, "bucket_width") == "1d", "Both sources use daily UTC buckets")
    }
    _ = provider.fetch(adminKey: apiTestKey, organizationID: "org-test", now: apiTestDate.addingTimeInterval(60))
    try apiExpect(transport.requests.count == 4, "Repeated refresh must respect the 15 minute interval")
}

private func apiEmptyAndMissingFields() throws {
    let transport = FakeAPITransport { _ in apiResponse(apiEmptyPage) }
    let provider = OpenAIAPIProvider(transport: transport)
    let empty = provider.fetch(adminKey: apiTestKey, organizationID: "org-test", now: apiTestDate)
    try apiExpect(empty.costs.value?.amounts.isEmpty == true, "Valid empty costs must remain known empty without inventing currency")
    try apiExpect(empty.completions.value?.inputTokens == 0, "Valid empty usage is zero")

    provider.reset()
    transport.handler = { request in
        if request.url!.path.hasSuffix("/costs") {
            return apiResponse(apiPage(#"{"object":"organization.costs.result","amount":{"value":null,"currency":"usd"}}"#))
        }
        return apiResponse(apiPage(#"{"object":"organization.usage.completions.result","input_tokens":15,"output_tokens":4,"num_model_requests":1}"#))
    }
    let optional = provider.fetch(adminKey: apiTestKey, organizationID: "org-test", now: apiTestDate)
    try apiExpect(optional.costs.value == nil && optional.costs.error != nil, "Missing cost is not zero")
    try apiExpect(optional.completions.value?.inputTokens == 15 && optional.completions.value?.cachedInputTokens == nil, "Missing optional cached tokens must remain unknown")

    provider.reset()
    transport.handler = { _ in apiResponse(#"{"object":"page","data":null,"has_more":false}"#) }
    let malformed = provider.fetch(adminKey: apiTestKey, organizationID: "org-test", now: apiTestDate)
    try apiExpect(malformed.costs.value == nil && malformed.completions.value == nil, "Malformed data must never become zero totals")

    provider.reset()
    transport.handler = { request in
        request.url!.path.hasSuffix("/costs") ? apiResponse(apiEmptyPage)
            : apiResponse(apiPage(#"{"object":"organization.usage.completions.result","input_tokens":-1,"output_tokens":0,"num_model_requests":0}"#))
    }
    let negative = provider.fetch(adminKey: apiTestKey, organizationID: "org-test", now: apiTestDate)
    try apiExpect(negative.completions.value == nil, "Negative token counts must be rejected")

    provider.reset()
    transport.handler = { request in
        apiResponse(apiPage(request.url!.path.hasSuffix("/costs") ? apiCostRow : apiTextRow,
                            start: 1795996800)) // A bucket ending before the requested month.
    }
    let wrongPeriod = provider.fetch(adminKey: apiTestKey, organizationID: "org-test", now: apiTestDate)
    try apiExpect(wrongPeriod.costs.value == nil && wrongPeriod.completions.value == nil,
                  "Out-of-period buckets must not appear as this month's totals")
}

private func apiPartialFailurePreservesCompleteData() throws {
    let transport = FakeAPITransport { request in
        apiResponse(apiPage(request.url!.path.hasSuffix("/costs") ? apiCostRow : apiTextRow))
    }
    let provider = OpenAIAPIProvider(transport: transport)
    let first = provider.fetch(adminKey: apiTestKey, organizationID: "org-test", now: apiTestDate)
    transport.handler = { request in
        guard request.url!.path.hasSuffix("/costs") else { return apiResponse(apiPage(apiTextRow)) }
        if apiQuery(request, "page") == nil {
            return apiResponse(apiPage(#"{"object":"organization.costs.result","amount":{"value":999,"currency":"usd"}}"#, more: true, cursor: "second"))
        }
        return apiResponse("sensitive server body should not escape", status: 500)
    }
    let later = apiTestDate.addingTimeInterval(901)
    let failed = provider.fetch(adminKey: apiTestKey, organizationID: "org-test", now: later)
    try apiExpect(failed.costs.value?.amounts["USD"] == first.costs.value?.amounts["USD"], "A failed page must not publish partial sums")
    try apiExpect(failed.costs.fetchedAt == apiTestDate && failed.costs.through == apiTestDate, "Retained totals must retain their old freshness")
    try apiExpect(failed.completions.fetchedAt == later && failed.completions.error == nil, "A cost failure must not discard fresh usage")
    try apiExpect(!(failed.costs.error?.contains("sensitive") ?? true), "Raw error bodies must never appear in the model")

    provider.reset()
    transport.handler = { request in
        guard request.url!.path.hasSuffix("/costs") else { return apiResponse(apiEmptyPage) }
        return apiResponse(apiPage(apiCostRow, more: true, cursor: "repeated"))
    }
    let cycle = provider.fetch(adminKey: apiTestKey, organizationID: "org-test", now: apiTestDate)
    try apiExpect(cycle.costs.value == nil && cycle.costs.error != nil, "Repeated cursor/bucket must fail instead of double counting")
}

private func apiBackoffAndPermissionFailures() throws {
    let transport = FakeAPITransport { request in
        if request.url!.path.hasSuffix("/costs") {
            return apiResponse("do not show this key: \(apiTestKey)", status: 429, headers: ["Retry-After": "3600"])
        }
        return apiResponse(apiEmptyPage)
    }
    let provider = OpenAIAPIProvider(transport: transport)
    let limited = provider.fetch(adminKey: apiTestKey, organizationID: "org-test", now: apiTestDate)
    try apiExpect(limited.costs.nextAttemptAt == apiTestDate.addingTimeInterval(3600), "429 must honor Retry-After")
    _ = provider.fetch(adminKey: apiTestKey, organizationID: "org-test", now: apiTestDate.addingTimeInterval(1000))
    try apiExpect(transport.requests.filter { $0.url!.path.hasSuffix("/costs") }.count == 1, "Manual refresh must not bypass backoff")
    try apiExpect(limited.costs.error?.contains(apiTestKey) == false, "A malicious upstream body must never leak a credential")
    let dateHeader = "Tue, 08 Dec 2026 01:00:00 GMT"
    try apiExpect(OpenAIAPIProvider.retryDate(dateHeader, now: apiTestDate) == apiTestDate.addingTimeInterval(3600), "Retry-After HTTP dates must be understood")

    provider.reset()
    transport.requests.removeAll()
    transport.handler = { _ in apiResponse("forbidden payload", status: 403) }
    let forbidden = provider.fetch(adminKey: apiTestKey, organizationID: "org-test", now: apiTestDate)
    try apiExpect(forbidden.costs.value == nil && forbidden.costs.error != nil, "403 is unknown usage with a permission error")
    _ = provider.fetch(adminKey: apiTestKey, organizationID: "org-test", now: apiTestDate.addingTimeInterval(86400))
    try apiExpect(transport.requests.count == 2, "401/403 must not loop automatically")
    transport.handler = { _ in apiResponse(apiEmptyPage) }
    _ = provider.fetch(adminKey: apiTestKey + "-replacement", organizationID: "org-test", now: apiTestDate.addingTimeInterval(86400))
    try apiExpect(transport.requests.count == 4, "A new credential must permit a new check")
}

private func apiScopeAndUTC() throws {
    let transport = FakeAPITransport { request in
        apiResponse(apiPage(request.url!.path.hasSuffix("/costs") ? apiCostRow : apiTextRow))
    }
    let provider = OpenAIAPIProvider(transport: transport)
    let snapshot = provider.fetch(adminKey: apiTestKey, organizationID: "org-first", now: apiTestDate)
    try apiExpect(snapshot.periodStart.timeIntervalSince1970 == 1796083200, "Month must start on December 1 in UTC")
    transport.handler = { _ in apiResponse("unavailable", status: 503) }
    let changed = provider.fetch(adminKey: apiTestKey, organizationID: "org-second", now: apiTestDate)
    try apiExpect(changed.costs.value == nil && changed.completions.value == nil, "Switching organization must never reuse another organization's totals")

    transport.handler = { _ in apiResponse(apiEmptyPage) }
    _ = provider.fetch(adminKey: apiTestKey, organizationID: "org-second", now: apiTestDate.addingTimeInterval(901))
    transport.handler = { _ in apiResponse("unavailable", status: 503) }
    let january = Date(timeIntervalSince1970: 1798761601) // 2027-01-01 + 1 second UTC
    let newMonth = provider.fetch(adminKey: apiTestKey, organizationID: "org-second", now: january)
    try apiExpect(newMonth.costs.value == nil && newMonth.completions.value == nil, "A new month must not display last month's total as current")
    let count = transport.requests.count
    let invalid = provider.fetch(adminKey: apiTestKey, organizationID: "org-test\r\nAuthorization: bad", now: apiTestDate)
    try apiExpect(invalid.costs.value == nil && transport.requests.count == count, "Invalid header input must fail before networking")

    let exactMidnight = Date(timeIntervalSince1970: 1798761600)
    let midnight = provider.fetch(adminKey: apiTestKey, organizationID: "org-test", now: exactMidnight)
    try apiExpect(midnight.completions.value?.inputTokens == 0 && transport.requests.count == count, "Zero-length interval must not send an invalid request")
}

private func apiTransportRestrictions() throws {
    let transport = OpenAIAPIURLSessionTransport()
    for address in ["https://example.com/v1/organization/costs", "http://api.openai.com/v1/organization/costs", "https://api.openai.com/v1/responses"] {
        var request = URLRequest(url: URL(string: address)!)
        request.httpMethod = "GET"
        do {
            _ = try transport.send(request)
            throw APITestFailure(description: "Transport accepted a forbidden endpoint")
        } catch is APITestFailure {
            throw APITestFailure(description: "Transport accepted a forbidden endpoint")
        } catch { /* Rejected before a network request. */ }
    }
    let session = URLSession(configuration: .ephemeral)
    defer { session.invalidateAndCancel() }
    let original = URL(string: "https://api.openai.com/v1/organization/costs")!
    let task = session.dataTask(with: original)
    defer { task.cancel() }
    let response = HTTPURLResponse(url: original, statusCode: 302, httpVersion: nil,
                                  headerFields: ["Location": "https://example.com/"])!
    var blocked = false
    transport.urlSession(session, task: task, willPerformHTTPRedirection: response,
                         newRequest: URLRequest(url: URL(string: "https://example.com/")!)) { request in
        blocked = request == nil
    }
    try apiExpect(blocked, "Even redirects from the official host must be denied")
}
