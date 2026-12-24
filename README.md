# Pinemeter

<p align="center">
  <img src="https://img.shields.io/badge/macOS-14%2B-black?logo=apple" alt="macOS 14 or later">
  <a href="https://github.com/PineIT-ca/pinemeter/releases/latest"><img src="https://img.shields.io/github/v/release/PineIT-ca/pinemeter" alt="Latest release"></a>
  <a href="LICENSE"><img src="https://img.shields.io/github/license/PineIT-ca/pinemeter" alt="MIT license"></a>
</p>

<h3 align="center">See which AI account can take the next job.</h3>

<p align="center">
  A native macOS quota dashboard for Claude, ChatGPT/Codex, and Gemini.<br>
  See every account, every blocking window, and every reset countdown in one glance.
</p>

<p align="center">
  <a href="https://github.com/PineIT-ca/pinemeter/releases/latest/download/Pinemeter.dmg"><strong>Download the latest signed DMG</strong></a>
  · Free and open source
  · No provider CLIs required
</p>

<p align="center">
  <img src="docs/popover.png" width="628" alt="Pinemeter comparing 5-hour, weekly, and API quotas across work and personal Claude accounts, ChatGPT, and Gemini">
</p>

Pinemeter is built around one practical question: **do I have enough quota left to finish the next job?**

Instead of hiding each provider behind a separate menu or reducing several accounts to one number, Pinemeter turns one status item into a compact capacity map. Up to 12 miniature meters mirror the dashboard columns in the same order, so you can compare your available headroom before starting a long coding run.

<p align="center">
  <img src="docs/menubar-icon.png" width="150" alt="Seven miniature quota meters visible directly in the macOS menu bar">
</p>

## Why Pinemeter feels different

Pinemeter chooses depth over catalog size. It deliberately focuses on Claude, ChatGPT/Codex, and Gemini so their accounts and quota windows can share one coherent visual language. One status item carries the whole picture instead of multiplying into a row of provider icons.

### The menu bar is the dashboard

Up to 12 quotas shown in the popover have matching miniature meters in the menu bar. Five-hour windows, weekly windows, model-specific allowances, and API quota all stay visible at once. Meters turn red at 90%; stale data turns gray instead of pretending to be current.

### Multiple Claude accounts are first-class

One browser scan can discover distinct Claude subscriptions across open Chrome, Safari, and Firefox profiles. Label them `Work`, `Personal`, or anything useful, then compare their five-hour, weekly, and optional Fable limits side by side. Duplicate sessions are collapsed, and unwanted accounts can be excluded from future scans.

### It tracks limits, not local guesses

Pinemeter reads the quota data reported for your signed-in provider account, including reset times. It does not estimate plan usage from local token logs. You see the limits that can actually stop the work.

### No account switching or CLI setup

Stay signed in to the provider websites you already use and choose **Scan for accounts**. Pinemeter imports the local sessions, validates them, and stores them in macOS Keychain. There is no Pinemeter account, hosted backend, browser extension, or provider CLI dependency.

### Private by architecture

There is no analytics or cloud sync. Credentials are stored in Keychain and sent to their providers. If you configure a remote broker host, Pinemeter can also push credentials and usage state to that host over SSH. ChatGPT access tokens remain in memory. Credential-like values are excluded from errors and logs, with the boundary enforced by security tests.

## What it tracks

| Provider | Quotas | Connection |
| --- | --- | --- |
| **Claude** | Five-hour, weekly, and optional Fable limits for every connected subscription | Existing browser sessions across multiple profiles |
| **ChatGPT / Codex** | Codex weekly limit plus per-model meters (e.g. Spark) and any additional plan limit rows | Existing ChatGPT browser sessions across multiple profiles |
| **Gemini** | API quota when Google's response exposes numeric usage | One or more Google AI Studio API keys |

The dashboard groups quotas by account, shows current percentages and reset countdowns, and keeps the same left-to-right order in the popover and menu bar.

## More reasons to keep it running

- **Alerts that are hard to miss**: configurable center-screen warning and critical alerts for primary Claude five-hour usage, plus native macOS banners when permission is granted
- **A reset worth noticing**: an optional fireworks overlay tells you when the tracked session quota is ready again
- **Fast, automatic refresh**: update every 1, 5, or 10 minutes, refresh manually with `⌘R`, and launch automatically at login
- **Credential health and recovery**: see which connections are healthy, expired, or unavailable; repair or reconnect without exposing the credential
- **A display that fits your menu bar**: choose monochrome meters or one of six Apple system-color palettes
- **Scriptable multi-provider data**: the current Claude, ChatGPT/Codex, and Gemini quota state is exported for shell prompts, status lines, and local dashboards
- **Signed in-app updates**: receive release notifications and install signed updates without replacing the app manually

## Model broker

The optional broker uses current quota readings to choose a model, account, and route for an agent task. It serves a local MCP endpoint and offers editable routing profiles, ranked fallback choices, and a record of recent decisions. Open **Broker** from the menu bar popover to enable it and configure agent setup. The quota dashboard works without the broker.

After a Mac restart, local T3 routes without a server URL override can appear unreachable until T3 writes its runtime file and answers the next scheduled probe. The broker probes on the app’s usage refresh schedule (1, 5, or 10 minutes, with 10 minutes the default). A probe can take longer to arrive if a refresh is still running or the Mac is asleep. In **Broker → Instances**, use **Probe again** to check sooner. A successful probe restores reachability without lifting a cooldown or route hold.

A provider can revoke a Codex login while T3 Code still records it as signed in. When Pinemeter's own request with the Codex CLI's token is answered `401` twice (the second time after reading the login again), the broker stops offering the `codex` route and the T3 `codex` instance, and says that a person has to sign in to Codex again. This is not a cooldown, so `up` does not clear it. The lanes come back after a request succeeds, after the Codex login file holds a new unexpired token, or after 24 hours without another confirmation. The `status` tool reports each login as `ok`, `refused` or `unknown`, with the reading it rests on (`cli_token_poll` or `t3_cache`) and its age.

Pinemeter cannot tell in these cases, and leaves the lanes as they were: no Codex CLI login or an expired one, a ChatGPT account that is hidden or left out of scans, and an access token that still works after its refresh token was revoked. A T3 instance that keeps its own login under a shared Codex home (a shadow home) looks the same to Pinemeter as the shared one: the `codex` instance then follows the CLI login's verdict, so it can be refused while its own login works, and a revoked login of its own is not detected. Other instances with the Codex driver are not checked. The reading is held in memory, so a restart checks again. Pinemeter Server (`pinemeterd`) does not yet detect a revoked Codex login: the login it polls with is not the login its Codex runs on, so it reports that login as `unknown` and routes as before.

On the Mac, a `pick` waits at most 15 seconds for a usage refresh. After that it answers from the last reading, with the same rules as for any other stale reading, and the refresh continues. `status` adds `stuckRefresh` (`startedAt`, `ageSeconds`, `limitSeconds`) while a refresh has run for more than 45 seconds. Pinemeter Server does not report this field: its refresh does not depend on a user interface, and each of its network requests has its own time limit.

In the Mac app's `status` answer, each account under `oracle.accounts`, and each ChatGPT account under `oracle.chatgptAccounts`, has `ageSeconds` (the age of its reading) and, after a usage check that gave no new reading, `lastFailedRead` (`at`, and `outcome` `failed` or `cancelled`). `lastFailedRead` stays after a later success, so compare the two times. A field is left out when there is nothing to report. Pinemeter Server does not report these fields.

On the Mac, a hold set by the broker's `down` tool lasts until its deadline or an `up` for the same cooldown key. Repeating `down` can extend the deadline. **Reset Degraded Paths** in Broker Activity and **Clear Automatic Cooldowns** in the degraded-route alert suppress the CLI cooldowns present at the time and request a health refresh. Local holds stay active. A CLI cooldown recorded later with a new expiry applies normally.

The Mac records the last 256 committed local releases, expiries and CLI suppressions in `broker-cooldowns.json` under `__pinemeter_cli_reset__.__pinemeter_cooldown_audit__`. Each event contains the target, source, caller or `unknown`, reason, prior expiry in Unix milliseconds, and an ISO 8601 timestamp. The two buttons record distinct sources.

For agents on another machine, **Broker → Remote hosts** can push this Mac's provider credentials and usage state over SSH to a host running Pinemeter Server (`pinemeterd`). Pinemeter Server is a separate commercial product that needs a license from Pine IT; contact [pineit.ca](https://pineit.ca) for licensing. This is an optional, one-way connection that you configure.

The Mac app, its local broker, and the Remote hosts client remain part of the free app.

## Install

Pinemeter requires macOS 14 Sonoma or later.

1. [Download the latest `Pinemeter.dmg`](https://github.com/PineIT-ca/pinemeter/releases/latest/download/Pinemeter.dmg).
2. Open the DMG and drag Pinemeter into Applications.
3. Launch Pinemeter. The release is signed with Developer ID and notarized by Apple.
4. Sign in to `claude.ai` and, optionally, `chatgpt.com` in your browser.
5. Click the Pinemeter icon and choose **Scan for accounts**. It also finds a local Antigravity CLI and shows its Google AI Pro quota.
6. Optionally add Google AI Studio keys in Settings for Gemini.

Pinemeter can reconnect sessions with **Scan for accounts** when they expire. Safari import requires Full Disk Access; the app links directly to the correct System Settings pane when access is needed.

### Build from source

Requires Xcode 16 or later.

```bash
git clone https://github.com/PineIT-ca/pinemeter.git
cd pinemeter
xcodebuild clean build \
  -project Pinemeter.xcodeproj \
  -scheme Pinemeter \
  -configuration Release
```

Copy `Pinemeter.app` from the build products directory into `/Applications`.

## Privacy and browser access

Pinemeter is not App-Sandboxed because browser cookie databases live outside app containers. It asks macOS for only the local access needed to import sessions:

- Browser credentials are read from local browser stores and saved in **macOS Keychain**, never in preferences or plaintext files
- Provider credentials are sent to `claude.ai`, `chatgpt.com`, or Google's API, as applicable. If you configure a remote broker host, Pinemeter can also push credentials to that host over SSH
- GitHub is contacted for signed release checks and downloads. Pinemeter also contacts the configured HTTPS preset-manifest URL while the local broker is enabled, or after an explicit manifest refresh
- Logs and errors are sanitized against credential leakage, verified in [`SecurityInvariantTests.swift`](PinemeterTests/SecurityInvariantTests.swift)

The source is available here so the entire credential path can be audited.

## JSON export

Pinemeter atomically updates `~/.pinemeter/usage.json` from its in-memory refresh results. Reading this file makes no provider request. It always has `schema_version: 1`, an ISO-8601 `generated_at`, ordered `claude_accounts`, `chatgpt`, and `gemini`:

```json
{
  "schema_version": 1,
  "generated_at": "2026-08-04T15:00:00Z",
  "claude_accounts": [{
    "id": "org-123",
    "label": "Work",
    "is_primary": true,
    "state": "fresh",
    "usage": { "session_usage": { "utilization": 42, "reset_at": "2026-08-04T19:00:00Z" }, "weekly_usage": { "utilization": 10, "reset_at": "2026-08-10T15:00:00Z" }, "last_updated": "2026-08-04T14:59:00Z" }
  }],
  "chatgpt": { "label": "ChatGPT", "state": "fresh", "last_updated": "2026-08-04T14:59:00Z", "rows": [{ "label": "Codex 5h", "used_percent": 33, "reset_at": "2026-08-04T19:00:00Z" }] },
  "gemini": { "label": "Gemini", "state": "unavailable", "quota": null },
  "session_usage": { "utilization": 42, "reset_at": "2026-08-04T19:00:00Z" },
  "weekly_usage": { "utilization": 10, "reset_at": "2026-08-10T15:00:00Z" },
  "last_updated": "2026-08-04T14:59:00Z"
}
```

`claude_accounts` keeps the primary account first, then the connected account order. `chatgpt.rows` keeps the provider row order. `usage`, `last_updated`, `reset_at`, and `gemini.quota` are nullable where applicable.

Every provider/account has one `state`:

- `fresh`: data is within Pinemeter's refresh staleness threshold.
- `stale`: data exists but is older than that threshold.
- `error`: Pinemeter has a current refresh error, even if it retains last-known data.
- `unavailable`: no normalized quota data is available.

Existing primary-Claude consumers remain compatible: when primary Claude usage exists, the top-level `weekly_usage`, optional `sonnet_usage` and `fable_usage`, and `last_updated` fields are unchanged. `session_usage` is present only when the plan has a 5-hour session window; Claude plans without one omit it and a `UsageData` decoder can ignore the new fields. The snapshot contains normalized labels, percentages, reset times, and timestamps only. It never includes credentials, credential diagnostics, raw provider responses, or error text.

Read a quota with one local operation:

```bash
jq '.chatgpt.rows[] | select(.label == "Codex 5h") | .used_percent' \
  ~/.pinemeter/usage.json
```

## Development

Run the test suite:

```bash
xcodebuild test \
  -project Pinemeter.xcodeproj \
  -scheme Pinemeter \
  -configuration Debug
```

Debug builds include synthetic demo modes for screenshots and UI work without real credentials:

```bash
Pinemeter.app/Contents/MacOS/Pinemeter \
  --demo multiProvider \
  --open-popover-after-launch
```

Available modes: `safeUsage`, `warningUsage`, `criticalUsage`, `exceededUsage`, `withFable`, `multiProvider`, `loading`, `error`, and `setupWizard`. Add `--render-screenshots <dir>` to write popover and menu bar PNGs and exit.

## Project

Pinemeter is a [Pineit](https://pineit.ca) project, released under the [MIT License](LICENSE).

It began with [ClaudeMeter by Edd Mann](https://github.com/eddmann/ClaudeMeter), also MIT licensed. Multi-account support, browser-wide discovery, ChatGPT and Gemini tracking, the multi-provider quota dashboard, and Pineit branding were added by Pineit.

Pinemeter is not affiliated with Anthropic, OpenAI, or Google. Provider usage endpoints and the quota fields they expose can change.
