import Foundation

do {
    try runCodexRateLimitsTests()
    print("OK: Codex quota parsing and app-server handshake.")
} catch {
    fputs("FAILED: \(error)\n", stderr)
    exit(1)
}
