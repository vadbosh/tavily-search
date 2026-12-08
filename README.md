# tavily-search

An installer for the Tavily MCP server
([tavily-mcp](https://www.npmjs.com/package/tavily-mcp)) in Claude Code,
Codex and Opencode, on Linux and macOS. Tavily is the **fallback** web
search. The rule it installs lets a model use Tavily only while DuckDuckGo
blocks the machine's IP, after the ddg-search check search has confirmed the
block. The primary search is
[ddg-search](https://github.com/vadbosh/ddg-search).

[Русская версия](README.RU.md)

> [!IMPORTANT]
> The API key lives in one file, `~/.config/tavily-search/key`, mode 0600.
> No assistant configuration holds it. The installer takes it from
> `TAVILY_API_KEY` or from an existing `tavily` entry. It removes the key
> from every user-level entry, in the files listed under "What goes where".
> Entries of a single project (`projects` in `~/.claude.json`, a project's
> `.mcp.json`) are neither read nor changed. The backups it makes first still
> hold the old key; the installer prints where they are.
>
> The server runs behind a proxy that changes messages on purpose. The model
> sees one tool, `tavily_search`. A search returns at most 5 results, with
> `search_depth: basic` and no images or raw page content, whatever the model
> asks for. Calls to any other Tavily tool are refused.

## Why a proxy

Every Tavily search costs a credit, and the server offers four more tools
(extract, crawl, map, research) that cost more. Settings in each assistant
could hide some of them, but in three different ways, and none of them can cap
the number of results. The proxy does all of it in one place, for all three
assistants:

- in the reply to `tools/list` it keeps only `tavily_search` and removes the
  `include_images`, `include_image_descriptions`, `include_raw_content`,
  `include_favicon` and `search_depth` properties from its schema, and sets
  the `max_results` maximum to 5;
- on a call it sets `max_results` to at most 5, `search_depth` to `basic`
  and the four `include_*` options to false;
- it refuses a call to any other tool, and it never forwards a message it
  cannot parse, or a batch of several messages in one array;
- it reads the key file and hands the key to the server in its environment,
  nowhere else.

`search_depth` is always `basic`. On 2026-12-08 six questions were searched in
four ways: `basic` or `advanced`, a few keywords or a complete question. For
each result we checked whether its text held the answer. `advanced` did not
find the answer more often. It costs 2 credits instead of 1 and takes longer
to answer. For two of the questions none of the four ways returned the
answer. For one of them, a second query that named the component and setting
behind the problem as plain terms found it. That is why the rule asks the
model for one such second query when the first one misses.

## Requirements

- python3, version 3.8 or newer: the proxy and the configuration editing use
  it
- npx (Node.js): the assistants start the server with
  `npx -y tavily-mcp@<version>`. The proxy finds `npx` on `PATH` when it
  starts, so a Node upgrade under nvm does not break the entry
- a Tavily API key

## Install

```bash
git clone https://github.com/vadbosh/tavily-search ~/src/tavily-search
cd ~/src/tavily-search
./install.sh
```

Then restart the assistants that are running: they read the list of MCP
servers only at start.

| Option | What it does |
|---|---|
| `--dry-run` | print the changes, write nothing |
| `--ide NAME` | install into one assistant: `claude`, `codex` or `opencode` |
| `--no-rule` | install the MCP server only, without the rule |

The installer is idempotent: a second run changes nothing. Before it
overwrites a file, it copies the file to
`~/.local/state/tavily-search/backups/`. It writes nothing outside `$HOME`.

## The key

`install.sh` looks for the key in this order, and stops at the first one it
finds:

1. the key file, if it exists and is not empty;
2. the `TAVILY_API_KEY` environment variable;
3. the `env` of an existing `tavily` entry in any assistant. A value of the
   form `${NAME}` is a reference to a variable, not a key, and is skipped;
4. a prompt on the terminal, without echo.

With none of them, and no terminal, it stops with exit 2 before it writes
anything. If an entry holds a key that differs from the one it would use,
it also stops with exit 2. It names the files, never the keys, and leaves
the choice to you. Put the right key in the key file, or remove the other
key from that entry by hand, then run the installer again.

A key that came from `TAVILY_API_KEY` can be removed from the shell profile
afterwards; the installer says so and does not edit the profile.

To rotate the key, write the new one into the file. The file must not be a
symbolic link; a key directory managed as a link is refused as well. Set
`TAVILY_SEARCH_KEY_FILE` when you run `install.sh` to use another path. The
installer records the absolute path in every `tavily` entry, as
`env.TAVILY_SEARCH_KEY_FILE`. It is a path, not a secret. The server then
finds the file without the variable in the environment of the assistant. Run the
installer again without the variable, and the entries go back to the default
path. `python3 lib/wire.py keyfile` prints the path in use.

## What goes where

| Assistant | Server entry | Rule |
|---|---|---|
| Claude Code | `~/.claude.json`, key `mcpServers`; also `~/.claude/mcp.json` if that file exists | `~/.claude/rules/tavily-search.md` |
| Codex | `~/.codex/config.toml`, section `[mcp_servers.tavily]`, with `default_tools_approval_mode = "approve"` | `~/.codex/memories/tavily-search.md`, and an `@` line in `~/.codex/AGENTS.md` |
| Opencode | `opencode.json`, key `mcp`, with `"codemode": false` | `~/.config/opencode/instructions/tavily-search.md`, listed in `instructions` |

An entry runs `python3 ~/.local/share/tavily-search/proxy.py npx -y
tavily-mcp@<version>` (the version is `VERSION` in `lib/wire.py`) and holds no key and no `DEFAULT_PARAMETERS`.
The only variable it adds to `env` is `TAVILY_SEARCH_KEY_FILE`, and only when
you set it at install. The installer owns only the entry named `tavily`; it keeps other keys of that
entry and never touches other servers. An entry parked in
`~/.claude/mcp-disabled.json` or `~/.codex/mcp-disabled.toml` is updated
there and stays parked.

## Uninstall

```bash
./uninstall.sh
```

It removes the entries (active or parked), the rule and the references to it,
and the proxy. The key file stays, so that installing again does not ask for
it; `--purge-key` deletes it too. Files it changes are backed up first.

Removing an entry takes its key out of the configuration, so `uninstall.sh`
checks the key before it removes anything, as the installer does. If an entry
holds a key and the key file does not exist, it saves the key to the key file
first and says so. If an entry holds a different key than the key file, it
stops with exit 2 and removes nothing; `--purge-key` does not skip this
check. `TAVILY_API_KEY` is not read.

## Tests

```bash
bash tests/test_proxy.sh     # the proxy against a fake server
bash tests/test_install.sh   # in a temporary HOME; the real configuration is not touched
bash tests/test_update.sh    # update.sh on a copy of the checkout, npm replaced by a stub
```

None of them calls Tavily. `python3 tests/live_probe.py` does one real search
through the installed entry and costs one credit.

The test assertions parse TOML and JSON with `CHECK_PY` (default `python3`).
To run the code under Python 3.10, which has no `tomllib`, put it first on
`PATH` and point `CHECK_PY` at a newer Python.

## Updating the server

The server version is pinned in `VERSION` in `lib/wire.py`. `./update.sh`
moves it:

1. It stops if the working tree has uncommitted changes.
2. It stops if npm does not have that version.
3. It changes `VERSION` and runs `tests/test_proxy.sh` and
   `tests/test_install.sh`.
4. Unless `--no-live` is given, it reads the real `tools/list` of the new
   version and stops if `tavily_search` lost a property the proxy removes or
   caps, then makes one real search (one credit).
5. It adds the change to `## Unreleased` in `CHANGELOG.md`.

Any failure puts the old version back. It does not commit, tag or install.

## Release

`./release.sh check` reports whether the changelog, the tag, the installed
copies, the server entries and the key file agree, and whether npm has a
newer `tavily-mcp`. `./release.sh tag` creates the missing tag.

## License

MIT, see [LICENSE](LICENSE).
