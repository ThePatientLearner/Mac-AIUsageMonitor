import Foundation

enum SettingsTestFailure: Error { case invalidValidation }

do {
    try runCodexRateLimitsTests()
    try runOpenAIAPIProviderTests()
    guard OpenAIAPISettings.validOrganizationID("org-fixture"),
          !OpenAIAPISettings.validOrganizationID("org-fixture\r\nInjected: value"),
          !OpenAIAPISettings.validOrganizationID("https://example.test"),
          OpenAIAPISettings.validCredential("synthetic-test-value-only"),
          !OpenAIAPISettings.validCredential("synthetic-test-value\nheader") else {
        throw SettingsTestFailure.invalidValidation
    }
    print("OK: Codex parsing/handshake, API reporting and credential-input validation.")
    print("Offline fixtures only; no account, Keychain reads or live API calls.")
} catch {
    fputs("FAILED: \(error)\n", stderr)
    exit(1)
}
