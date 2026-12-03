# tavily-search — design

Date: 2026-12-03. Status: approved 2026-12-03.

## Intent

An installer for the Tavily MCP server (`tavily-mcp` from npm) in Claude Code,
Codex and Opencode, built the way `/home/repos/ddg-search` is built. Tavily is
the **fallback** web search: a model uses it only while DuckDuckGo blocks this
machine's IP. Today (2026-12-03) DuckDuckGo answered a Hetzner IP with its bot
challenge page (HTTP 202, "anomaly", for both httpx and `curl_cffi`) for more
than 20 minutes after only 5 searches that day; Tavily answered the same
query at once.

The current hand-made setup has three faults this repository fixes:

1. `npx -y tavily-mcp` with no version: every start may fetch a new release.
2. `DEFAULT_PARAMETERS` = `max_results: 10, include_images: true`: each answer
   is long (10 results with page text and image URLs), and the model may
   override defaults anyway.
3. The API key is spread out. `~/.claude/mcp.json` and `~/.claude.json` hold
   the reference `${TAVILY_API_KEY}`, which Claude Code fills in from the
   shell's environment variable of that name (checked 2026-12-03: the value
   is exactly that string). `~/.codex/config.toml` holds a credential-shaped
   value: on 2026-12-03 `secrets-guard` refused to print the file because of
   it (its exact content was not printed). So the key lives in the shell
   profile's environment, where every process of the session sees it, and
   in plain text in the Codex config and its backups.

## Goals

- One command installs or updates Tavily in all three assistants, idempotent,
  with a backup of every file before it is changed (as ddg-search does).
- The server version is pinned in the repository and moves only through
  `./update.sh [VERSION]` plus a release.
- The model sees exactly one tool, `tavily_search`, and every search is cheap:
  at most 5 results, `search_depth: basic`, no images, no raw page content.
- The API key lives in one file, `~/.config/tavily-search/key`, mode 0600,
  and in no IDE configuration.
- A rule tells the model when Tavily may be used: only after the ddg-search
  check search has confirmed a DuckDuckGo block.

## Non-goals

- Tavily as the primary search, or as a peer of ddg-search.
- `tavily_extract`, `tavily_crawl`, `tavily_map`, `tavily_research`. Pages are
  fetched with ddg-search's `fetch_content`, which a DuckDuckGo block does not
  affect (it fetches the site directly).
- Tavily's remote MCP endpoint (it would put the key back into a URL in the
  IDE config).
- Windows.

## Anti-goals (a failure even if it works)

- The key printed in any output of `install.sh`, `release.sh check`, the
  tests, or written into any file other than the key file.
- A model that reaches for Tavily before ddg-search, spending credits on
  searches DuckDuckGo would have answered.
- A real Tavily search in the offline test suites (each one costs a credit).

## Constraints

- Same layout and conventions as ddg-search: `install.sh`, `uninstall.sh`,
  `update.sh`, `release.sh` (`check` and `tag`), `lib/wire.py`, `rules/`,
  `tests/`, `CHANGELOG.md` with `## Unreleased`, README in English and Russian
  (`README.md`, `README.RU.md`), `AGENTS.md` + `CLAUDE.md`.
- Bash for the scripts (bash 3.2 compatible, as ddg-search tests in Docker);
  Python 3.8+ standard library only for `lib/`.
- Needs `npx` (Node.js) on the machine; without it `install.sh` stops and says
  what to install, the way ddg-search stops without uv.
- The entry name stays `tavily`, so tool names stay `mcp__tavily__tavily_search`
  (Claude Code), `tavily_tavily_search` (Opencode), namespace `mcp__tavily`
  (Codex).
- The user's `mcp-tools` CLI parks servers by moving entries to
  `~/.claude/mcp-disabled.json` and `~/.codex/mcp-disabled.toml`. A parked
  `tavily` entry is updated in place and not re-enabled — the same rule
  ddg-search's `lib/wire.py` follows (`CLAUDE_PARKED`, `CODEX_PARKED`).

## Approaches considered

Repository shape:

- **A. Separate repository modelled on ddg-search — chosen.** Own release
  cycle, installs independently of ddg-search. Cost: the config-editing part
  of `lib/wire.py` is copied from ddg-search (only the server entry, without
  Codex's built-in-search handling); a fix in one has to be carried to the
  other by hand.
- B. Add Tavily to ddg-search — rejected: the user asked for a separate
  repository, and ddg-search would stop being about one server.
- C. Minimal repository (installer, wrapper, rule; no `update.sh`, no tests) —
  rejected: version moves and checks would be manual, which is what
  ddg-search exists to avoid.

Limiting the tools:

- **Filtering stdio proxy — chosen.** The wrapper that is needed anyway to
  read the key also filters `tools/list` and rewrites search arguments. One
  file, the same for all three assistants, and a guarantee rather than
  advice.
- Per-assistant tool switches (Claude Code permissions, Codex tool list,
  Opencode `tools`) — rejected: three mechanisms and three test sets, and
  none of them can cap `max_results`.
- Rule only — rejected: advice; a model could still call `tavily_research`.
- `tavily-mcp`'s own switch — its README documents none (only
  `DEFAULT_PARAMETERS` and `TAVILY_HUMAN_ID`); its source was not read.

## Design

### The proxy — `lib/proxy.py`, installed to `~/.local/share/tavily-search/proxy.py`

The IDE entry runs `python3 <proxy.py>`; the proxy starts
`npx -y tavily-mcp@<VERSION>` as its child and speaks MCP over stdio on both
sides, like ddg-search's `lib/throttle.py`.

- **Key:** read from `~/.config/tavily-search/key` (path overridable with
  `TAVILY_SEARCH_KEY_FILE` for tests) and passed to the child as
  `TAVILY_API_KEY` in its environment only. Missing or empty file → the
  proxy exits non-zero with one line on stderr naming the file; it never
  prints the key.
- **`tools/list` reply:** only `tavily_search` is kept.
- **`tools/call`:** any tool other than `tavily_search` gets a JSON-RPC error
  reply from the proxy and never reaches the child. For `tavily_search` the
  arguments are clamped before forwarding: `max_results` = min(requested, 5),
  `search_depth` = `basic`, `include_images`, `include_image_descriptions`,
  `include_raw_content`, `include_favicon` = false. Everything else
  (`query`, `time_range`, `topic`, dates, domains) passes unchanged.
- **Everything else** passes through unchanged; exit status is the child's.
- Robustness rules learned in ddg-search's `review-2026-11-17-throttle.md`:
  one malformed message must not kill a thread (catch per message), `params`
  that is not an object is passed on unchanged.

### `lib/wire.py`

Writes, updates and removes the `tavily` entry in:

| Assistant | Entry | Rule |
|---|---|---|
| Claude Code | `~/.claude.json` `mcpServers`; also `~/.claude/mcp.json` if it exists; `~/.claude/mcp-disabled.json` if parked there | `~/.claude/rules/tavily-search.md` |
| Codex | `~/.codex/config.toml` `[mcp_servers.tavily]` (or `~/.codex/mcp-disabled.toml` if parked), with `default_tools_approval_mode = "approve"` | `~/.codex/memories/tavily-search.md` + `@` line in `~/.codex/AGENTS.md` |
| Opencode | `opencode.json` `mcp.tavily`, `"codemode": false` | `~/.config/opencode/instructions/tavily-search.md`, listed in `instructions` |

The entry holds only the command and its arguments: no `env`, no key, no
`DEFAULT_PARAMETERS`. Other keys a user added to the entry are kept; other
servers are never touched. `VERSION` (the pinned `tavily-mcp`) lives here, as
in ddg-search.

### Migration of the existing setup

If `~/.config/tavily-search/key` does not exist, `install.sh` takes the key,
in this order, from: the `TAVILY_API_KEY` environment variable; the `env` of
an existing `tavily` entry in any of the files above; an interactive prompt
with no echo (`read -s`). It writes the file with mode 0600 (directory 0700),
then rewrites every `tavily` entry without `env`. The old files are backed up
first to `~/.local/state/tavily-search/backups/` — note these backups still
contain the key; `install.sh` says so in one line and gives the path.

### The rule — `rules/tavily-search.md`

- Use `tavily_search` only after ddg-search's check search (2–5 common words)
  came back "No results" — that is, DuckDuckGo is blocked.
- Never first, never in parallel with ddg-search, never for fetching pages
  (keep using ddg-search `fetch_content`).
- Same query tactics as the ddg-search rule (short, specific terms), since the
  rule may be read without the other one.
- Tool name per assistant, as the ddg-search rule lists them.

The ddg-search rule already says "another web search MCP, if one is
installed (Tavily, for example) — only when ddg-search is blocked"; the two
rules agree.

### `uninstall.sh`

Removes the entries, the rule and its references, and the proxy. The key file
stays unless `--purge-key` is given (it is the user's secret, and reinstalling
should not ask for it again).

### `update.sh [VERSION]`

As in ddg-search: refuses a dirty tree, checks the version exists on npm
(`npm view tavily-mcp@<v> version`), moves `VERSION`, runs the offline
suites, then one real search through the proxy (one credit; skipped with
`--no-live`), and adds the change to `## Unreleased`. Any failure restores the
old pin.

### `release.sh`

`check`: version from `CHANGELOG.md`, tag, installed copies (proxy and rule)
identical to the checkout, entries current in all three assistants, key file
present with mode 0600 (presence and mode only, never content), upstream line
(`npm view tavily-mcp version` against the pin). `tag`: as in ddg-search.

### Tests (offline, no credits)

- `tests/test_install.sh`: a temporary HOME; fresh install, re-run is a no-op,
  migration from a plain-text entry (key lands in the key file, no `env` left
  in any entry), parked entries updated not enabled, uninstall, `--purge-key`.
  Assertion that the test key string appears in no file except the key file
  and the backups.
- `tests/test_proxy.sh` with a fake MCP server: `tools/list` filtered to one
  tool; other tools refused without reaching the child; arguments clamped;
  key passed in the child's environment and nowhere in stdout/stderr;
  missing key file → exit non-zero with the path in the message.
- `tests/live_probe.py`: one real search through the installed entry, like
  ddg-search's `tests/mcp_probe.py`; never run by the suites.

## Settled after the builder check (the author's calls, open to correction)

- **`env` in an existing entry, whatever the key file's state:** `wire.py`
  always removes `env.TAVILY_API_KEY` and `env.DEFAULT_PARAMETERS` from every
  `tavily` entry and keeps any other `env` keys. Otherwise a second run, or a
  key copied by hand, would leave the key in an IDE config.
- **The advertised schema is rewritten, not only filtered.** In the
  `tools/list` reply the proxy removes the `include_images`,
  `include_image_descriptions`, `include_raw_content`, `include_favicon` and
  `search_depth` properties from `tavily_search`, and sets `max_results`
  maximum to 5, so the model is not offered what will be clamped. Clamping on
  call stays as the guarantee. `update.sh`'s live step reads the real
  `tools/list` of the new version and fails if any of those property names
  is missing (the clamp would silently stop applying).
- **`npx` is found by the proxy at start, from `PATH`**, and not recorded in
  the entry. On this machine `npx` is
  `/root/.nvm/versions/node/v24.19.0/bin/npx`: an absolute path would break on
  the next Node upgrade. The existing entry runs a bare `npx` and works, so
  the IDEs' `PATH` has it. Not found → the proxy exits non-zero with one line
  naming `npx` and the `PATH` it searched.
- **No TTY and no key anywhere:** `install.sh` stops before writing anything,
  exit 2, and says to set `TAVILY_API_KEY` or create the key file. The tests
  give the key through `TAVILY_API_KEY`. No `--key-file` option.
- **Opencode:** no `tools` entry; the proxy's filter covers it.
- **Repository:** `git init` locally; first version `0.1.0`, as ddg-search
  started.
- **A `${...}` value is not a key.** When migration reads the `env` of an
  existing entry, a value of the form `${NAME}` is a reference and is
  skipped; the key then comes from that environment variable (first in the
  order anyway). Moving the key out of the shell profile is the user's step:
  `install.sh` says once that `TAVILY_API_KEY` can be removed from the
  profile, and does not edit the profile itself.
- **`search_depth` stays forced to `basic`** — measured 2026-12-03 on the six
  ddg-search measurement topics, 5 results each, judged by titles: basic
  better in 1 topic, advanced slightly better in 2, 3 ties. Tavily's own
  `usage` field reported 1 credit for basic and 2 for advanced; basic
  answered in 1.3–3.5 s, advanced in 1.9–4.1 s. No consistent gain for twice
  the credits.

## Left to the builder

- Internal structure of `lib/wire.py` and how much to copy from ddg-search.
- Exact wording of messages and README prose (README in both languages, and
  the docs-techwriter checks the user runs on docs).
- Whether Docker stages are worth it here (they need Node in the image).

## Open for the user

- Repository name `tavily-search` and its remote (GitHub `vadbosh/tavily-search`,
  public like ddg-search?) — proposed, not confirmed.
