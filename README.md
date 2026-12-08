# Mac-AIUsageMonitor

One small macOS menu bar app that shows how much of your **Claude** and **ChatGPT / Codex**
usage limits you have **left**, side by side:

```
✳︎ 85%  </> 2%
```

`✳︎` is Claude, `</>` is Codex. The number is the percentage still available in the tightest
limit (the 5-hour session or the weekly one), coloured green (≥ 40%) → orange (15–40%) →
red (< 15%). Click it for every limit, a bar, and when each one resets, plus your plan and extras
such as **Codex credits**. A separate **OpenAI API** section optionally reports organization
costs and Responses / Chat Completions activity. API spend never changes a Codex percentage.

No dependencies, no Xcode, no Dock icon: plain Swift/AppKit and a build script. Checking usage
never calls a model, so it **does not spend any of your usage**.

## How it reads usage

Claude and Codex reuse their existing CLI logins. Optional OpenAI API reporting uses a
separately configured, user-owned Admin API key in the local macOS Keychain.

| Service | Source |
| ------- | ------ |
| **Claude** | `GET https://api.anthropic.com/api/oauth/usage` (the same data as `/usage` in Claude Code), using the login that Claude Code keeps in your login Keychain (item `Claude Code-credentials`), read at runtime through `/usr/bin/security`. |
| **Codex** | Your own `codex` CLI: it starts `codex app-server`, sends `account/rateLimits/read` (the same as `/status` in Codex) and stops it. Uses the login you already have from `codex login`. |
| **OpenAI API — activity** | Official `GET https://api.openai.com/v1/organization/usage/completions`, for Responses and Chat Completions tokens and requests. Disabled until configured. |
| **OpenAI API — costs** | Official `GET https://api.openai.com/v1/organization/costs`, for reported organization costs this calendar month in UTC. |
| **OpenAI API — credit balance** | Open the organization's Billing page. No public balance endpoint was found in the official documentation reviewed on 2026-12-08; the app does not estimate it. |

The Claude access token lasts a few hours. When it expires the app renews it with the refresh
token and writes it back to the Keychain in the same format, so the `claude` command in your
terminal keeps working. If the server rejects the refresh token, the app stops trying and the
menu offers a button that opens Terminal with `claude auth login`.

The app does not log credentials or raw server responses. Claude communicates with Anthropic;
Codex uses its own app-server; API reporting communicates only with the fixed OpenAI HTTPS
endpoints above. The providers are independent: if one is not set up, the others still work.

> The Claude endpoint is not a documented public API. If Anthropic changes it,
> `Sources/ClaudeProvider.swift` will need adjusting.

## Codex credits, API costs, and API balance

These are different quantities:

- **Codex limits:** remaining percentages within the plan's quota windows. The `codex` bucket
  controls the menu bar; additional buckets are identified separately in the menu.
- **Codex credits:** the balance returned by app-server, with no invented currency. Zero,
  unavailable, available without a number, and unlimited are distinct. Earned quota resets
  appear separately and are never redeemed by this monitor.
- **API activity:** input/output tokens and requests for Responses and Chat Completions. Cached
  input is already part of input tokens, so the app does not add it again. Other API modalities
  are not included in these token counts.
- **API costs:** the organization's reported costs, grouped by currency with decimal arithmetic.
  These are not a remaining balance, a budget, or necessarily cash paid after credits.
- **API balance:** shown as **“Saldo API: no disponible por API”**, with a Billing button. No
  scraping, session cookies, internal dashboard endpoints, or `purchases − monthly cost` guess.

The API credits benefit linked to an eligible ChatGPT subscription belongs to the API
organization. It must not be inferred from Codex credits or quota percentages.

### Optional API reporting on your own Mac

1. In OpenAI Platform, select the API organization you want to monitor. Reporting covers the
   **whole organization**, not just your own requests or the project selected in a browser.
2. Obtain your own **Admin API key** using OpenAI's [Admin API documentation](https://developers.openai.com/api/docs/guides/admin-apis).
   A normal project key or Codex OAuth login is not a substitute. Admin keys have broad
   organization privileges; this app does not make the key read-only.
3. Open the menu and choose **Configurar API…**. Enter the `org-…` ID and the Admin key in the
   secure field. Never paste the key into a chat, a GitHub issue, a terminal command, or this repo.
4. The key is saved through Security.framework in the local login Keychain, without iCloud
   synchronization. Only the organization ID is saved in UserDefaults. The ad-hoc app uses the
   Keychain's normal access controls, not Data Protection / `ThisDeviceOnly` guarantees.
5. Use **Eliminar clave API y desactivar** to remove it. If macOS refuses deletion, reporting
   remains disabled and the menu tells you to retry. Deleting locally does not revoke the key
   at OpenAI; revoke it in Platform when no longer needed.

This is an explicit **personal BYOK option**, not a shared credential to bundle in a distributed
application. For team deployments, keep the administrative credential in a trusted backend and
give each authenticated client only authorized aggregates, following OpenAI's
[key-safety guidance](https://help.openai.com/en/articles/5112595-best-practices-for-api-key-safety).
Keychain reduces accidental exposure; it does not make an administrative credential immune to
local compromise or backups. macOS may ask for access after rebuilding/re-signing the app.

API requests use an ephemeral session, no cookies or persistent request cache, fixed HTTPS
host/path allowlists, and no redirects. Keys never go into subprocess arguments or URLs.
Both endpoints paginate completely before publishing a total. A failed page keeps the last
complete value with its original timestamp and a visible error; no partial total becomes zero.

## Requirements

- **Mac** — the build targets the machine's native architecture
- macOS 13 or later
- Xcode Command Line Tools (`xcode-select --install`) — **full Xcode is not needed**
- Claude Code (`claude auth login`) and/or the Codex CLI (`codex login`), signed in

The first time, macOS may ask whether `security` may use the *Claude Code-credentials*
Keychain item: choose **Always Allow**.

## Build and install

```bash
git clone https://github.com/ThePatientLearner/Mac-AIUsageMonitor.git
cd Mac-AIUsageMonitor
./build.sh
cp -R build/AIUsageMonitor.app "/Applications/AI Usage Monitor.app"
open "/Applications/AI Usage Monitor.app"
```

You can also drag `build/AIUsageMonitor.app` into *Applications* in Finder.

Check from the terminal that both logins work, without starting the menu bar app:

```bash
build/AIUsageMonitor.app/Contents/MacOS/AIUsageMonitor --print
```

### Gatekeeper

The app is not notarised (that needs a paid Apple developer account). If you **build it
yourself** there is nothing to do. If you download a zipped build from a release, macOS marks it
as quarantined; remove that once with

```bash
xattr -dr com.apple.quarantine "/Applications/AI Usage Monitor.app"
```

or use *System Settings → Privacy & Security → Open Anyway*.

## Behaviour

- Refreshes every 5 minutes, when the Mac wakes up, and when you open the menu (at least 60 s
  between checks). A 429 from Anthropic makes the renewal wait 15 minutes.
- API reporting refreshes at most every 15 minutes, including **Actualizar ahora**. Each API
  endpoint respects its own backoff and `Retry-After`; 401/403 wait for reconfiguration.
  Recent records can arrive late. The API section shows its own period and per-metric timestamps.
- If a number is grey, the last check failed or the data is more than 30 minutes old. Click to
  see why.
- **Mostrar … en la barra** lets you pin a specific limit (5 hours or weekly) per service instead
  of "the tightest one".
- Registers itself as a login item the first time it runs, once. Turn it off from the menu and
  that choice sticks.
- The icon is deliberately narrow: on Macs with a notch, macOS hides items that do not fit on the
  left. If it disappears, ⌘-drag it further right; the position is remembered.

## Layout

```
Sources/Support.swift         model, process and HTTP helpers
Sources/ClaudeProvider.swift  Claude usage (Keychain login + usage endpoint)
Sources/CodexProvider.swift   Codex usage (codex app-server)
Sources/CodexRateLimits.swift pure Codex parsing, credits and RPC handshake
Sources/OpenAIAPIProvider.swift official organization usage/costs, pagination and backoff
Sources/OpenAIAPISettings.swift opt-in metadata and local Keychain credential storage
Sources/OpenAIAPIMenu.swift   separate API menu, settings and safe CLI diagnostics
Sources/MenuBarApp.swift      the single menu bar item and its menu
Sources/MenuViews.swift       menu row rendering
Tests/                       offline protocol and API reporting regression tests
docs/OPENAI_USAGE_DESIGN.md   verified design, sources and concrete instructions for Codex
Tools/make-icon.swift         draws the app icon (used by build.sh)
```

Adding another service means implementing `UsageProvider` (see `Support.swift`) and adding it to
`states` in `MenuBarApp`.

### Tests and implementation instructions

```bash
./test.sh
./build.sh
```

The tests use synthetic responses and a fake transport: they do not read real Keychain entries,
contact an account, or call a model. GitHub Actions runs tests and the build on macOS.
`--print` is a **live diagnostic** that queries configured providers and prints aggregate usage
(which can include financial information), never keys or raw payloads. Do not run it in public CI.

See [the design and Codex handoff](docs/OPENAI_USAGE_DESIGN.md) for official sources,
implementation requirements, and the remaining manual Mac checks.

## Note on language

The user interface is in Spanish. Pull requests adding localisation are welcome. Not affiliated
with Anthropic or OpenAI.

## License

MIT
