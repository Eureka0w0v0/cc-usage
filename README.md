<div align="center">

# CC Usage

**Real-time Claude Code / Codex / Gemini usage in your macOS menu bar**

A native companion app derived from the Usage dashboard of [cc-switch](https://github.com/farion1231/cc-switch)

English | [简体中文](README.zh-CN.md)

<img src="docs/screenshots/menu-bar.png" alt="Menu bar chips" width="420">

</div>

---

## What is this

The Usage dashboard in [cc-switch](https://github.com/farion1231/cc-switch) is great, but it lives inside a tab of the main app. CC Usage makes it **always visible**:

- **Menu bar chips**: today's tokens & cost plus your official 5H / Weekly subscription quota, refreshed every 5 seconds;
- **A standalone main window** embedding cc-switch's **real frontend** (not a lookalike) — numbers, charts and interactions are pixel-identical to upstream.

<div align="center">
<img src="docs/screenshots/main-window.png" alt="Main window" width="720">
<br><br>
<img src="docs/screenshots/menu-bar-panel.png" alt="Menu bar panel" width="340">
</div>

## Features

- ⚡ **Composable menu bar chips**: Tokens & cost for today / last 7 days / last 30 days (D/W/M — whole calendar days counting today, the same windows as the main window's 7d / 30d), plus official 5H / Weekly quota percentages — pick any combination; per-AI groups (Claude / Codex / Gemini / OpenCode / Grok / Pi / MiniMax Code / Antigravity / Kimi Code / Oh My Pi / DeepSeek Harness / Copilot CLI / WorkBuddy / CodeBuddy CLI / ZCode / Qoder CLI)
- 🧩 **Grok group**: Tokens/Cost chips for `grokbuild` usage; xAI has **no public remaining/utilization API**, so Quota shows `No quota API` like Gemini/OpenCode (no fabricated percentages)
- 📊 **The real dashboard, 1:1**: the main window runs the actual frontend build of cc-switch's Usage page (v4.0.57 plus the per-request reasoning effort merged right after it; the exact commit is in `scripts/build-embed.sh`) — a metric strip that picks what the genuine Recharts trend chart plots (bars or area, hover tooltips identical to upstream), an always-on 53-week heatmap (click a day to open its breakdown below, Shift-click another to select a range, and apply it to the filters in one click), a scope bar with date ranges including "All", app chips (following the visibility and order of cc-switch's Apps page) and one cascading provider → model menu, and the Request Logs / Providers / Models tabs with counts, cache hit rate, success rate, output speed and first-token time (≈ marks values estimated from session logs); both statistics tables sort by any column header, and reasoning-effort tiers priced exactly like their base model are folded into its row, as upstream does. Choose which request-log columns to show (cache write, hit rate, total time, status code…) and 10 / 20 / 50 rows per page; your date range, tab, metric and page size are remembered. Click any request for its full breakdown and copy its request ID in one click; the reasoning effort each request used (low / high / max…, when the log records it) is in that breakdown and in the tooltip on the model name. It is read-only: everything that would write to cc-switch (sync, rebuild, pricing edits, its usage settings) is left out
- 🔄 **5-second live refresh**: choose 5/10/30/60s or off; the choice persists, and the menu bar and main window share one refresh cadence so they never disagree
- 🔋 **Official subscription quota**: queries Anthropic's `/api/oauth/usage` with your local Claude Code OAuth credentials, throttled to once per 5 minutes with a shared cache, and the last values survive restarts; reading and refreshing work the way CC Switch does them: if the Claude Code login has expired (say you mostly use Claude Desktop, which doesn't refresh the terminal Claude Code's login) — the endpoint rejected it (401/403), or it has expired locally and this query didn't get through (a rate limit included) — it runs `claude -p /usage` once — answered by Claude Code itself without a model call, at most once per 10 minutes — so Claude Code refreshes its own login, and shows the quota Claude Code caches; network hiccups, server errors (5xx) and rate limits keep the last values, while a definite failure — Claude Code signed out, a login that couldn't be refreshed, an unexpected response — clears them (the chip reads `7D:—`) and the menu bar panel says why and what to do, the same split CC Switch makes; while the Mac sleeps or its display is off (including the few-second maintenance wakes during sleep) it neither queries nor asks Claude Code to refresh, so sleep can't cut a refresh off halfway; shown from the very first paint. The quota bars in the main window carry a marker showing where even use over the window would be by now: a fill that stops short of it has room to spare, and the part past it turns orange, or red once you are 20 points over
- 🛰️ **Antigravity quota**: like cc-switch, asks only agy's own `/usage` (runs `agy --print /usage --output-format json` locally, no model call) for the Gemini and Claude/GPT groups' 5-hour and weekly windows, plus Pro plans' Gemini 4 Argon weekly window (whichever ones your plan reports); needs agy installed and signed in
- 🔌 **Live even with cc-switch closed**: a built-in read-only overlay incrementally parses Claude Code session logs and prices them with cc-switch's own pricing table; when cc-switch imports those rows later the overlay drains via exact request-id dedup — verified seamless handoff, zero double counting
- 🧬 **OMP usage, live and counted once**: [Oh My Pi](https://github.com/sst/omp) writes its sessions to `~/.omp/agent/sessions`; cc-switch imports that usage as its own app since v4.0.22. CC Usage overlays whatever cc-switch hasn't imported yet, parsed with the same rules, request ids and costing as cc-switch's importer, so the numbers don't move when the import happens, and rows cc-switch already holds are dropped (even after their details are rolled up). With an older cc-switch, the overlay is the only source of OMP usage. OMP has its own group
- 🪟 **Well-behaved windowing**: a single unique main window; closing it keeps the menu bar resident

## Prerequisites (read this)

> [!IMPORTANT]
>
> 1. **macOS 14 (Sonoma) or later**;
> 2. [cc-switch](https://github.com/farion1231/cc-switch) (≥ 3.16 recommended) installed — it owns the local database, history and pricing table; this app reads its database **read-only** (including the WAL-mode database cc-switch uses since v4.0.40, even while cc-switch is closed).
>    **cc-switch does NOT need to be running**: while it's closed, the app incrementally parses Claude Code's session logs (`~/.claude/projects`) itself and overlays the not-yet-imported usage in real time; when cc-switch comes back and imports those rows, the overlay deduplicates by request id and hands off seamlessly with no double counting (importing **new** Codex / Gemini / Antigravity / Kimi Code / DeepSeek Harness usage still requires cc-switch to run — Antigravity, Kimi Code and DeepSeek Harness need cc-switch v4.0.18 / v4.0.19 / v4.0.22 or later);
>    If you use [OMP](https://github.com/sst/omp), its usage likewise needs no cc-switch — see "How it works" below;
> 3. The Claude quota chips/badges require a Claude Code login on this machine (OAuth credentials are read from the Keychain — your macOS account's entry first — or `~/.claude/.credentials.json`); refreshing an expired login needs the `claude` command (looked up in `~/.local/bin`, `~/.claude/local`, Homebrew, then your login shell). Antigravity quota needs the agy CLI installed and signed in (looked up on `PATH`, in `~/.local/bin`, Homebrew and `~/.gemini/bin`, then your login shell).

## Install

### Option 1: download a Release (recommended)

1. Grab `CC.Usage.app.zip` from [Releases](https://github.com/Eureka0w0v0/cc-usage/releases) and unzip;
2. Drag `CC Usage.app` into Applications;
3. The app is ad-hoc signed (personal open-source project, no paid developer certificate), so clear the quarantine flag before first launch:

```bash
xattr -d com.apple.quarantine "/Applications/CC Usage.app"
```

### Option 2: build from source

Requires full Xcode 26 or later (the app icon is an Icon Composer file) and [XcodeGen](https://github.com/yonaskolb/XcodeGen) (`brew install xcodegen`):

```bash
git clone https://github.com/Eureka0w0v0/cc-usage.git
cd cc-usage
bash scripts/build.sh   # generate project → Release build → install to /Applications and launch
```

## Usage notes

- **Menu bar chips**: click CC Usage's item in the menu bar → expand "Menu Bar Display" → open an AI group (All / Claude / Codex / …) and tick what you want (Tokens/Cost each offer Day/Week/Month; Quota offers 5H/Week, and Antigravity's offers Gemini / Claude × 5H / 7D plus Argon 7D). The label renders like `D:154.9M 5H:8% 7D:45%`, behind each AI's icon;
- **Refresh interval**: the ⟳ dropdown in the main-window header; it applies to both the panel and the menu bar, and persists across restarts;
- **Chart style and columns**: the chart dropdown beside it switches the trend chart between bars and area; which request-log columns show is set in the columns menu at the right end of the Request Logs tab bar. Both persist. The menu bar panel's hourly chart for today follows the same style and plots whichever metric is selected in the main window's metric strip; hover it for that hour's value;
- **Quota update cadence**: the 5H/Week percentages change **at most once per 5 minutes** — the official endpoint is throttled like cc-switch does; after a 429 it, like cc-switch, simply asks again 5 minutes later (the rate limit sits on the login token in use at the time, so once Claude Code refreshes the token the quota reads again). Tokens/cost from the local database are the truly-every-5-seconds numbers;
- **Claude plan**: your plan (e.g. `Ultra`) sits to the left of the main window's quota badges and at the end of the Claude group's Quota row. Like Claude Code itself, it uses the plan name Anthropic's servers report (cached by Claude Code in `~/.claude.json`), so renamed plans show up without an app update; without it, the plan is worked out from the credentials (since 2026-10-30 Max 20x is called Ultra and Max 5x just Max). It is read together with the quota, so it shows up once the quota has been loaded;
- Date/provider/model filters and the three stats tabs behave exactly like upstream cc-switch; the Providers / Models tables include daily rollups, so their rows add up to the totals at the top. Requests that cc-switch hasn't imported yet get the same speed and first-token estimates (marked ≈) that cc-switch computes from the session logs, so the values don't change when it imports them; OMP requests use the duration OMP measures for each reply and, like cc-switch, have no first-token time. As in cc-switch, replies under 200 output tokens get no speed, and only replies that open with a thinking block get a first-token time.

## How it works

```mermaid
flowchart TB
    subgraph app["CC Usage.app"]
        menubar["Menu bar chips + panel<br/>(SwiftUI)"]
        panel["Main window (WKWebView)<br/>cc-switch real-frontend bundle<br/>invoke(cmd, args) bridge"]
        subgraph layer["Swift data layer"]
            UsageStore["UsageStore<br/>read-only SQLite"]
            SessionOverlay["SessionOverlay<br/>pending rows · in-memory overlay"]
            OmpOverlay["OmpOverlay<br/>OMP usage · same rules as cc-switch's import"]
            QuotaCache["QuotaCache<br/>5-min throttle + in-flight dedup<br/>paused while asleep · expired login → claude -p /usage"]
            AgyQuota["AntigravityQuota<br/>results reused 20 s / 5 min · paused while asleep"]
        end
        menubar --> layer
        panel --> layer
    end
    db[("~/.cc-switch/cc-switch.db")]
    jsonl[("~/.claude/projects<br/>session JSONL")]
    ompjsonl[("~/.omp/agent/sessions<br/>OMP session JSONL")]
    api(["api.anthropic.com<br/>/api/oauth/usage"])
    agycli(["agy --print /usage<br/>(Antigravity CLI)"])
    ccswitch["cc-switch itself<br/>(history archive + Codex/Gemini/Antigravity/Kimi/OMP/DSH/Copilot/WorkBuddy/CodeBuddy/ZCode/Qoder import)"]

    UsageStore -->|"read-only"| db
    SessionOverlay -->|"read-only tail parsing"| jsonl
    OmpOverlay -->|"read-only tail parsing"| ompjsonl
    QuotaCache -->|"OAuth credentials"| api
    AgyQuota -->|"local process"| agycli
    jsonl -->|"parsed while running"| ccswitch
    ccswitch -->|"the only writer"| db
```

- The main window is not a re-implementation: cc-switch's frontend source plus a thin `invoke` bridge (`embed/`) is compiled by Vite into a single-file `index.html` running in a WKWebView. Tauri `invoke` calls from the frontend are intercepted in Swift and answered straight from the local SQLite database — aggregation semantics faithfully reimplement cc-switch's `usage_stats.rs`;
- While cc-switch is closed, `SessionOverlay` resumes from the line offsets cc-switch recorded in `session_log_sync` and read-only parses the session JSONL tails, mirroring its importer (`session_usage.rs`) rule by rule — parsing, dedup and pricing alike (model ids match pricing rows case-insensitively, as in cc-switch). Pricing follows the cc-switch version you have installed: from v4.0.7 on, Claude's 1-hour cache writes cost 1.6× the 5-minute rate and the overlay bills them the same way; with an older cc-switch (e.g. 3.20.x), which bills every cache write at the 5-minute rate, the overlay does too, so the numbers don't jump when the rows get imported. Request duration and first-token time are estimated the way cc-switch v4.0.12 does it — from timestamps along the conversation chain (kept across reads, plus the same 256 KB look-behind before cc-switch's cursor) — and match cc-switch's own import row for row. The pending rows are merged into every query in memory and drain to zero via exact `request_id` dedup once cc-switch imports them: nothing is ever written, nothing is ever counted twice;
- OMP usage works the same way since cc-switch v4.0.22, which imports `~/.omp/agent/sessions` as its own app (`omp`). `OmpOverlay` produces exactly the rows a full import by cc-switch would produce right now — the file discovery, per-entry parsing, request ids (`omp_session:<sha256>`), cross-file dedup and costing are ported line by line from cc-switch's importer and checked against it on real session data — then drops every row whose id is already in `proxy_request_logs` or in cc-switch's `session_usage_dedup` ledger (which outlives rolled-up details). Interrupted or failed requests count as requests with status 499 / 500, as in cc-switch; a reply whose own cost is 0 is priced from cc-switch's pricing table, falling back to the built-in table. With a cc-switch older than 4.0.22 nothing gets imported and the overlay is the only source;
- Subscription quota uses your local Claude Code OAuth credentials; results live in one in-process shared cache read by both the menu bar and the panel, which is why the two always agree. Antigravity quota comes only from agy's own `/usage`: CC Usage never takes agy's tokens or borrows Antigravity's OAuth client to ask Google (Google's terms treat that as a breach; cc-switch made the same change on 2026-11-27).

## Rebuilding the panel frontend (optional)

A prebuilt `Sources/App/web-panel/index.html` ships with the repo, so normal builds **don't need this**. To track upstream cc-switch updates:

```bash
git clone https://github.com/farion1231/cc-switch ../cc-switch   # or point to your existing clone
CC_SWITCH_DIR=../cc-switch bash scripts/build-embed.sh
```

The script copies the bridge files under `embed/` into the cc-switch tree (all additive — no upstream source file is modified; `pnpm add` does update its package.json/lockfile to pull in the bundling plugin), builds the single-file panel with pnpm + Vite and writes it back into this repo.

> [!NOTE]
> The bridge layer is verified against a **specific cc-switch commit** (see `CC_SWITCH_REF` in the script). If your checkout is on a different commit the script warns; set `CC_SWITCH_CHECKOUT=1` to switch automatically, or bump `CC_SWITCH_REF` after verifying a newer upstream.

Two more read-only scripts round out an upstream sync — neither writes to cc-switch:

```bash
CC_SWITCH_DIR=../cc-switch bash scripts/sync-pricing.sh      # rebuild the built-in pricing fallback
CC_SWITCH_DIR=../cc-switch bash scripts/check-app-types.sh   # diff app types / session provider names
```

`check-app-types.sh` cross-checks three truth sources that upstream touches whenever it adds a harness — the usage app set (`KNOWN_APP_TYPES`), the session placeholder `provider_id` → display-name map, and the cache-inclusive app whitelist. Nothing used to flag a drift here, which is exactly how `pi` and `mcode` each went a release without being picked up.

## Development

```bash
bash scripts/test.sh    # unit tests: pricing candidates / rollup bounds / two-table
                        # merge without double counting / overlay parsing /
                        # OMP parsing / ids / dedup aligned with cc-switch, etc.
                        # All run against temp sqlite + temp dirs — real data untouched.
```

Pushes and PRs trigger a GitHub Actions smoke build + tests (`.github/workflows/build.yml`).

`Sources/App` is the app shell: views, the WebView bridge, network and keychain access. `Sources/Shared` is compiled into the app, the widget and the tests, split by domain: `Usage/` (read-only query layer), `Overlay/` (pending rows from session logs), `Pricing/`, `Quota/` (parsing and the display type), `Chart/`, `MenuBar/` (width state machine, chip keys, data loading) and `Bridge/` (the JSON contract with the frontend). Dependencies run one way: `App → Usage → Overlay → Pricing → SQLite helpers`.

Three tools catch what unit tests can't, none of them touch the installed app or real data beyond read-only copies:

- `Tools/dump`: run every query against a frozen copy of your data and diff old vs new code byte by byte; replays session logs tick by tick, including cc-switch importing midway;
- `Tools/smoke`: real frontend + real bridge in headless Chrome, clicking through each tab;
- `Tools/render`: offscreen diff of the menu bar image and the settings panel.

## Privacy

- All usage data stays **on your machine**: the app reads cc-switch's SQLite database, the app visibility in its `settings.json`, local session logs (`~/.claude/projects`, `~/.omp/agent/sessions`) and, from `~/.claude.json`, the plan name, the signed-in account id and the quota Claude Code caches there (those fields only) read-only, writes to none of them, and uploads nothing;
- Network requests: Anthropic's official quota endpoint `api.anthropic.com/api/oauth/usage` (only while a Claude quota chip is on or the main window — whose header shows the quota badges — is open; at most once per 5 minutes); and an anonymous check of this repo's latest GitHub release (at most every 6 hours);
- Local commands: when Anthropic rejects the Claude Code login, or the login has expired and this query didn't get through, CC Usage runs `claude -p /usage` in your home folder with a minimal environment (at most once per 10 minutes, 45-second limit, never while the Mac sleeps or its display is off). Claude Code answers it itself without asking a model — refreshing its login and querying the quota as it normally does, and updating its own files; CC Usage itself never refreshes or issues tokens. While an Antigravity quota chip is ticked or its settings group is open, it runs `agy --print /usage --output-format json` in the temp folder (results reused for 20 seconds to 5 minutes, 30-second limit after which it and any child processes it started are ended, never while the Mac sleeps; not at all when the Keychain holds no usable agy login, so agy can't pop up an interactive sign-in), only to read the quota;
- OAuth credentials are read locally, never persisted elsewhere, and only ever sent to their own provider.

## Credits & License

- This project is a derivative work of [cc-switch](https://github.com/farion1231/cc-switch) (MIT, © [@farion1231](https://github.com/farion1231)): the main-window panel is built directly from its frontend source, and the statistics semantics mirror its backend line by line. Huge thanks to the original author;
- Released under the [MIT License](LICENSE); see [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md) for bundled third-party code.
