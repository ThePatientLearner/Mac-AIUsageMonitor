# Mac-AIUsageMonitor

One small macOS menu bar app that shows how much of your **Claude** and **ChatGPT / Codex**
usage limits you have **left**, side by side:

```
✳︎ 85%  </> 2%
```

`✳︎` is Claude, `</>` is Codex. The number is the percentage still available in the tightest
limit (the 5-hour session or the weekly one), coloured green (≥ 40%) → orange (15–40%) →
red (< 15%). Click it for every limit, a bar, and when each one resets, plus your plan and extras
such as **Codex credits**.

No dependencies, no Xcode, no Dock icon: plain Swift/AppKit and a build script. Checking usage
never calls a model, so it **does not spend any of your usage**.

## How it reads usage

Claude and Codex reuse their existing CLI logins.

| Service | Source |
| ------- | ------ |
| **Claude** | `GET https://api.anthropic.com/api/oauth/usage` (the same data as `/usage` in Claude Code), using the login that Claude Code keeps in your login Keychain (item `Claude Code-credentials`), read at runtime through `/usr/bin/security`. |
| **Codex** | Your own `codex` CLI: it starts `codex app-server`, sends `account/rateLimits/read` (the same as `/status` in Codex) and stops it. Uses the login you already have from `codex login`. |

The Claude access token lasts a few hours. When it expires the app renews it with the refresh
token and writes it back to the Keychain in the same format, so the `claude` command in your
terminal keeps working. If the server rejects the refresh token, the app stops trying and the
menu offers a button that opens Terminal with `claude auth login`.

The app does not log credentials or raw server responses. Claude communicates with Anthropic;
Codex uses its own app-server. Each provider works independently.

> The Claude endpoint is not a documented public API. If Anthropic changes it,
> `Sources/ClaudeProvider.swift` will need adjusting.

## API credit balances

The menu opens each provider’s billing page in your default browser. Sign in there to see
the API credits for your organization.

- **Saldo API · Claude** opens [Claude Console billing](https://platform.claude.com/spending/billing).
- **Saldo API · GPT** opens [OpenAI Platform billing](https://platform.openai.com/settings/organization/billing/overview).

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
Sources/MenuBarApp.swift      the single menu bar item and its menu
Sources/MenuViews.swift       menu row rendering
Tests/                       offline Codex protocol regression tests
Tools/make-icon.swift         draws the app icon (used by build.sh)
```

Adding another service means implementing `UsageProvider` (see `Support.swift`) and adding it to
`states` in `MenuBarApp`.

### Tests

```bash
./test.sh
./build.sh
```

The tests use synthetic Codex responses. GitHub Actions runs the tests and builds the app on macOS.

## Note on language

The user interface is in Spanish. Pull requests adding localisation are welcome. Not affiliated
with Anthropic or OpenAI.

## License

MIT
