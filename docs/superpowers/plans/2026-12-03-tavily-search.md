# tavily-search Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** An installer that puts the Tavily MCP server into Claude Code, Codex and Opencode as a fallback web search: pinned version, one filtered tool, cheap searches, the API key in one 0600 file.

**Architecture:** Modelled on `/home/repos/ddg-search`. The IDE entry runs `python3 ~/.local/share/tavily-search/proxy.py npx -y tavily-mcp@<VERSION>`; the proxy reads the key file, starts the server with the key in its environment, filters `tools/list` to `tavily_search` with a trimmed schema, and clamps search arguments. `lib/wire.py` edits the three IDE configs; bash scripts install, uninstall, update and release.

**Tech Stack:** bash (3.2-compatible), Python 3.8+ standard library only, `npx` from Node.js, `tavily-mcp` 0.2.22 from npm.

**Spec:** `docs/superpowers/specs/2026-12-03-tavily-search-design.md` — read it first; this plan argues from it. The model project is `/home/repos/ddg-search` (read-only for this work).

## Global Constraints

- Entry name `tavily`; tool kept: `tavily_search`; package pin `tavily-mcp@0.2.22`.
- Key file `${XDG_CONFIG_HOME:-~/.config}/tavily-search/key`, mode 0600, directory 0700; override for tests: `TAVILY_SEARCH_KEY_FILE`.
- Proxy installed to `${XDG_DATA_HOME:-~/.local/share}/tavily-search/proxy.py`; state and backups in `${XDG_STATE_HOME:-~/.local/state}/tavily-search/` (`backups/` inside, 0700).
- Clamp: `max_results` ≤ 5 (default 5); `search_depth` = `basic`; `include_images`, `include_image_descriptions`, `include_raw_content`, `include_favicon` = false. Schema: those five properties removed, `max_results.maximum` = 5.
- No real Tavily call in `tests/test_*.sh` (each costs a credit). The key string never appears in stdout/stderr of any script or test.
- No `env.TAVILY_API_KEY` or `env.DEFAULT_PARAMETERS` left in any `tavily` entry after install; other `env` keys and other entry keys are kept; other servers are never touched.
- A parked entry (`~/.claude/mcp-disabled.json`, `~/.codex/mcp-disabled.toml`) is updated in place and not re-enabled.
- Idempotent: a second `./install.sh` changes nothing. Every file is copied to `backups/` before it is overwritten.
- First version `0.1.0`. `CHANGELOG.md` keeps `## Unreleased`; README in English and Russian say the same.

## Review Focus

1. A new `tavily-mcp` version renames `tavily_search` → the filter would leave zero tools: the proxy must say so on stderr (Task 1 test `renamed tool warns`).
2. A key file with a trailing newline or CRLF (`echo key > file` on any OS) → the key is stripped before use (Task 1 test `key whitespace stripped`).
3. `max_results` sent as a string (`"10"`) or float → clamped to 5, never forwarded raw, never a crash (Task 1 test `max_results non-int`).
4. `npx` not on the IDE's PATH → exit 127, one line naming `npx` and the PATH searched (Task 1 test `missing npx`).
5. An entry whose `env.TAVILY_API_KEY` is `${TAVILY_API_KEY}` and no variable set → migration finds no key, `install.sh` exits 2 before writing anything (Task 3 test `reference is not a key`).

---

### Task 1: The filtering proxy

**Files:**
- Create: `lib/proxy.py`, `tests/fake_tavily.py`, `tests/test_proxy.sh`, `.gitignore` (copy ddg-search's first block: `__pycache__/`, `*.py[cod]`, `*.bak.*`, `/review-*.md`, `/kb/`)

**Interfaces:**
- Produces: `lib/proxy.py <server command…>` — exit status is the child's; 127 when the command is not found; 2 when the key file is missing or empty. Module constants `TOOL = "tavily_search"`, `MAX_RESULTS = 5`, `DROPPED = ("include_images", "include_image_descriptions", "include_raw_content", "include_favicon", "search_depth")`, `FORCED = {"search_depth": "basic", "include_images": False, "include_image_descriptions": False, "include_raw_content": False, "include_favicon": False}`, function `key_path() -> str` (honours `TAVILY_SEARCH_KEY_FILE`, else XDG path above).
- `tests/fake_tavily.py`: answers `tools/list` with five tools (`tavily_search` with all properties above plus `query`, `max_results` max 20; `tavily_extract`, `tavily_crawl`, `tavily_map`, `tavily_research`); answers every `tools/call` with `{"content":[{"type":"text","text":<json of the arguments it received>}]}`; writes its own `TAVILY_API_KEY` env value to `$FAKE_KEY_OUT`; `FAKE_TOOL_NAME` overrides the search tool's name.

- [ ] **Step 1: Write `tests/test_proxy.sh`** (style of ddg-search `tests/test_throttle.sh`: `ok`/`no`/`check`, temp dir, `-q`), cases:
  - `tools/list filtered`: reply lists exactly `["tavily_search"]`.
  - `schema trimmed`: none of `DROPPED` in its `inputSchema.properties`; `max_results.maximum == 5`.
  - `other tool refused`: `tools/call` of `tavily_research` gets an `error` reply and the fake server's log has no such call.
  - `arguments clamped`: call with `max_results: 20, search_depth: "advanced", include_images: true` → fake echoes `max_results 5, search_depth "basic", include_images false`; `query` and `time_range` unchanged.
  - `max_results non-int`: `"10"` → 5; `2.0` → 2; absent → 5.
  - `key passed`: `$FAKE_KEY_OUT` holds the key; the key string is in neither the proxy's stdout nor stderr.
  - `key whitespace stripped`: key file `"abc\r\n"` → child sees `abc`.
  - `missing key`: no file → exit 2, stderr names the path, fake never started.
  - `missing npx`: command `/nonexistent/npx` → exit 127, one stderr line.
  - `renamed tool warns`: `FAKE_TOOL_NAME=tavily-search` → stderr line containing `tavily_search` and `not offered`.
  - `malformed message survives`: `params` as an array, then `tools/list` → still answered.
  - `exit status passed through`.
- [ ] **Step 2: Run** `bash tests/test_proxy.sh` → fails (no `lib/proxy.py`).
- [ ] **Step 3: Implement `lib/proxy.py`.** Same thread layout as ddg-search `lib/throttle.py` (reader of client, reader of child, `out_lock`/`in_lock`), minus the queue. Record ids of client `tools/list` requests; rewrite the matching child reply. Every per-message handler catches its own exceptions and passes the raw line on. The key is read once at start, `.strip()`-ed, set as `TAVILY_API_KEY` in the child's env only.
- [ ] **Step 4: Run** `bash tests/test_proxy.sh -q` → `0 failed`; `shellcheck tests/test_proxy.sh` → exit 0; `python3 -c "import ast;ast.parse(open('lib/proxy.py').read(),feature_version=(3,8))"`.
- [ ] **Step 5: Commit** `proxy: one tool, clamped arguments, key from a 0600 file`.

### Task 2: Config wiring and install/uninstall

**Files:**
- Create: `lib/wire.py`, `install.sh`, `uninstall.sh`, `tests/test_install.sh`, `rules/tavily-search.md` (minimal placeholder text; Task 4 writes the real rule)
- Model: ddg-search `lib/wire.py` (`backup`, `atomic_write`, `load_json`, `dump_json`, `claude_entry`, `opencode_entry`, `wire_claude`, `wire_opencode`, the TOML helpers through `wire_codex`, `wire_codex_agents`); leave out `codex_web_search` and everything about `--keep-codex-search` and search backends.

**Interfaces:**
- Consumes: `lib/proxy.py` from Task 1.
- Produces: `lib/wire.py` constants `NAME = "tavily"`, `PACKAGE = "tavily-mcp"`, `VERSION = "0.2.22"`, `PROXY`, `KEY_FILE`, `STATE`, `BACKUPS`, `RULE = "tavily-search.md"`, `COMMAND = ["python3", PROXY, "npx", "-y", f"{PACKAGE}@{VERSION}"]`. CLI: `wire.py <claude|codex|opencode> [--no-rule] [--remove] [--dry-run] [--check]` (exit 0 done, 3 nothing to do, 4 with `--check` when something would change — as ddg-search); `wire.py proxy` prints `PROXY`; `wire.py package` prints `tavily-mcp@0.2.22`.
- `install.sh` options: `--dry-run`, `--ide NAME`, `--no-rule`. `uninstall.sh` options: `--dry-run`, `--ide NAME`, `--purge-key`.

- [ ] **Step 1: Write `tests/test_install.sh`** (temp HOME, style of ddg-search's), with `TAVILY_API_KEY=test-key-123` and an existing key file prepared by the test (Task 3 adds the key path), cases:
  - fresh install: entries in `~/.claude.json` and `~/.claude/mcp.json` (when present), `~/.codex/config.toml`, `opencode.json` equal `COMMAND`; Codex section has `default_tools_approval_mode = "approve"`; Opencode has `"codemode": false`; rule in all three places; `@` line in `~/.codex/AGENTS.md`; proxy installed, identical to `lib/proxy.py`.
  - second run changes nothing (byte-identical files, no new backups).
  - entry with `env: {TAVILY_API_KEY: "x", DEFAULT_PARAMETERS: "{}", OTHER: "1"}` → only `OTHER` left; `startup_timeout_sec` kept; another server untouched.
  - parked entry in `~/.claude/mcp-disabled.json` / `~/.codex/mcp-disabled.toml` → updated there, not added to the active file.
  - uninstall: entries, rules, `@` line and proxy gone; key file kept; `--purge-key` removes it; an edited rule is backed up first.
- [ ] **Step 2: Run** → fails.
- [ ] **Step 3: Implement** `lib/wire.py`, `install.sh` (checks `python3` ≥ 3.8 and `command -v npx`, else stops and names Node.js; installs the proxy with `install -m 0644`; calls `wire.py` per IDE found), `uninstall.sh`.
- [ ] **Step 4: Run** `bash tests/test_install.sh -q` and `bash tests/test_proxy.sh -q` → `0 failed`; `shellcheck install.sh uninstall.sh tests/test_install.sh` → exit 0.
- [ ] **Step 5: Commit** `install: tavily entry in Claude Code, Codex and Opencode`.

### Task 3: The key file and migration

**Files:**
- Modify: `lib/wire.py` (subcommands below), `install.sh`, `tests/test_install.sh`

**Interfaces:**
- Produces: `wire.py key` — if `KEY_FILE` exists and is non-empty: exit 3 (nothing to do). Else find the key in this order: env `TAVILY_API_KEY`; the `env.TAVILY_API_KEY` of any `tavily` entry (active or parked, all IDE files) whose value is not of the form `${NAME}`; write it with dir 0700 / file 0600 (`os.open(..., 0o600)`), exit 0; none found → exit 2. Prints only the source it used (`from TAVILY_API_KEY`, `from ~/.codex/config.toml`), never the value. `wire.py key-status` prints `present 0600` / `present <mode>` / `missing`; exit 0 only for `present 0600`.
- `install.sh`: runs `wire.py key` **before** any entry is written. Exit 2 and a TTY on stdin → `read -rs` the key, export it as `TAVILY_API_KEY`, run `wire.py key` again. Exit 2 and no TTY → stop with exit 2: "set TAVILY_API_KEY or create <KEY_FILE>". After wiring, when a backup made this run holds the old key, print one line naming the backup directory. When `TAVILY_API_KEY` was the source, print one line that it can now be removed from the shell profile (the script never edits the profile).

- [ ] **Step 1: Add cases to `tests/test_install.sh`:**
  - `key from env`: file created, mode 0600, dir 0700, content `test-key-123`.
  - `key from codex entry`: no env var, plain value in `[mcp_servers.tavily.env]` → file holds it; after install no entry holds it.
  - `reference is not a key`: only `${TAVILY_API_KEY}` in entries, no env var, stdin not a TTY → exit 2, no IDE file changed, no key file.
  - `existing key file wins`: file present → untouched, exit of `wire.py key` is 3.
  - `key never printed`: the key string is absent from the captured stdout+stderr of every install/uninstall run in the suite.
  - `key-status`: `present 0600` after install; `chmod 644` → `present 644`, exit non-zero.
- [ ] **Step 2: Run** → the new cases fail.
- [ ] **Step 3: Implement** as in Interfaces.
- [ ] **Step 4: Run** all suites → `0 failed`; `shellcheck install.sh` → exit 0.
- [ ] **Step 5: Commit** `install: the API key moves into one 0600 file`.

### Task 4: Rule and documentation

**Files:**
- Modify: `rules/tavily-search.md`
- Create: `README.md`, `README.RU.md`, `CHANGELOG.md`, `AGENTS.md`, `CLAUDE.md` (`@AGENTS.md`), `LICENSE` (same as ddg-search)

- [ ] **Step 1: Write the rule** (English, for the model; ddg-search `rules/disable-broken-google-search.md` is the style): Tavily only after the ddg-search check search (2–5 common words) also said "No results"; never first, never in parallel with ddg-search; pages through ddg-search `fetch_content`, not Tavily; query tactics: 3–6 words, no quotes, no `site:`; tool names: Claude Code `mcp__tavily__tavily_search`, Opencode `tavily_tavily_search`, Codex `tavily_search` in namespace `mcp__tavily`; the proxy caps results at 5 — asking for more changes nothing.
- [ ] **Step 2: Write README (EN), then README.RU.md** from it (run the user's docs-techwriter checks: `python3 ~/.claude/skills/docs-techwriter/scripts/docs_check.py README.md README.RU.md` → exit 0). Sections: what it is and why (fallback while DuckDuckGo blocks the IP), Important note on the key file and on what the proxy changes in messages, Requirements (python3 ≥ 3.8, Node.js `npx`), Install (options), What goes where (table as in the spec), Key (sources and order, how to rotate: overwrite the file), Uninstall, Tests, Updating the server, Release, License. `CHANGELOG.md`: `## Unreleased` with the first entry. `AGENTS.md`: Commands, "A task is done when" (as ddg-search's).
- [ ] **Step 3: Run** `bash tests/test_install.sh -q` (the rule is installed) → `0 failed`.
- [ ] **Step 4: Commit** `rule and docs`.

### Task 5: release.sh and update.sh

**Files:**
- Create: `release.sh`, `update.sh`, `lib/upstream.py`, `tests/test_update.sh`, `tests/live_probe.py`
- Model: ddg-search `release.sh`, `update.sh`, `lib/upstream.py`, `tests/test_update.sh`, `tests/mcp_probe.py`

**Interfaces:**
- `release.sh check` lines: `version`, `git tag`, `unreleased`, `working tree`, `installed` (proxy + rule copies identical), `server entry: <ide> current`, `key file: present 0600` (via `wire.py key-status`, never the content), `upstream` (`lib/upstream.py`: `npm view tavily-mcp version` vs `VERSION`). Exit 0 / 3 as ddg-search; last line `everything agrees on <version>`.
- `update.sh [VERSION] [--no-live]`: dirty tree → refuse; `npm view tavily-mcp@<v> version` must answer; move `VERSION`; run `tests/test_*.sh`; unless `--no-live`, run `tests/live_probe.py --check-schema` against a temporary entry with the new version; append to `## Unreleased`; any failure restores the old `VERSION`.
- `tests/live_probe.py [--check-schema]`: starts the installed `claude` entry (or, with `--check-schema`, the proxy with the given package spec), lists tools, does one search, exits 0 only when it got ≥ 1 URL. `--check-schema` also exits 1 when the **unfiltered** server's `tavily_search` lacks any name in `DROPPED` or `max_results` (it reads the child's raw `tools/list` by running the server without the proxy). Costs one credit; never called by `tests/test_*.sh`.

- [ ] **Step 1: Write `tests/test_update.sh`** with `npm view` replaced by a stub on PATH (as ddg-search replaces PyPI by a file): unknown version → refuse, pin unchanged; failing suite → pin restored; success with `--no-live` → `VERSION` moved and `## Unreleased` gained a line.
- [ ] **Step 2: Run** → fails.
- [ ] **Step 3: Implement** `release.sh`, `update.sh`, `lib/upstream.py`, `tests/live_probe.py`.
- [ ] **Step 4: Run** all three offline suites → `0 failed`; `shellcheck release.sh update.sh tests/test_update.sh` → exit 0.
- [ ] **Step 5: Commit** `release and update`.

### Task 6: Install on this machine and release 0.1.0

Not delegated: it touches the user's real configuration and an external remote.

The user's order (2026-12-03): remove the old setup first, then a clean install, and do not lose the key.

- [ ] **Step 0 (done 2026-12-03, before any task ran):** the key was saved to `~/.config/tavily-search/key` (0600, dir 0700) from `$TAVILY_API_KEY`; its hash matched the plain key in `~/.codex/config.toml`. The canon `~/ai-config-source` has no Tavily (`rg -i --no-ignore --hidden tavily` → 0 files), so `sync.sh` cannot bring the old entry back. `TAVILY_API_KEY` stays in the shell profile until Step 3 passes.
- [ ] **Step 0b (final review M3, M5):** before Step 1, by name only, never values. (a) What the old entries hold besides the key, so that a setting such as `startup_timeout_sec` can be put back on purpose after Step 2 (uninstall then install drops it): `jq '.mcpServers.tavily | keys, (.env // {} | keys)' ~/.claude.json ~/.claude/mcp.json`, and for Codex `awk '/^\[mcp_servers\.tavily/{f=1;next} /^\[/{f=0} f{sub(/[ \t]*=.*/,""); print}' ~/.codex/config.toml`. (b) Entries the installer does not read: `jq '[.projects[]?.mcpServers.tavily // empty] | length' ~/.claude.json` and `.mcp.json` files of projects that use Tavily; a non-zero count is handled by hand. (c) Codex's startup timeout is 10 s unless set; the first `npx -y tavily-mcp@<version>` fetch plus the proxy start must fit in it, so run `python3 ~/.local/share/tavily-search/proxy.py npx -y tavily-mcp@<version> < /dev/null` once after Step 2 to warm npx's cache (unverified for the installed Codex).
- [ ] **Step 1:** `./uninstall.sh --dry-run`, then `./uninstall.sh` (never `--purge-key`). It removes the old hand-made `tavily` entries from `~/.claude.json`, `~/.claude/mcp.json` and `~/.codex/config.toml`. Verify with `jq` that no `mcpServers.tavily` and no `[mcp_servers.tavily]` remain, and that the key file is still there with the same hash. `projects./AI_P/statusline.disabledMcpServers` in `~/.claude.json` lists `tavily`: that project's own choice, left as it is.
- [ ] **Step 1b:** `./install.sh --dry-run`, show the output to the user.
- [ ] **Step 2:** `./install.sh`; then `wire.py key-status` → `present 0600`; `rg -c TAVILY_API_KEY ~/.claude.json ~/.claude/mcp.json` → no matches in the `tavily` entries (check with `jq`, not by printing the files); `secrets-redact --filter < ~/.codex/config.toml | rg -n 'mcp_servers.tavily' -A4` shows no key line.
- [ ] **Step 3:** restart the assistant, then `python3 tests/live_probe.py` → ≥ 1 URL, exit 0 (one credit).
- [ ] **Step 4:** tell the user that `TAVILY_API_KEY` can be removed from the shell profile, and that the backups in `~/.local/state/tavily-search/backups/` hold the old key.
- [ ] **Step 5:** `CHANGELOG.md` `## Unreleased` → `## 0.1.0 — <date +%F>`, commit, `./release.sh tag`. Ask the user whether to create `vadbosh/tavily-search` on GitHub (public?) and push; only on a yes. Then `./release.sh check` → `everything agrees on 0.1.0`, exit 0.
