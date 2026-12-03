# Changelog

## 0.1.2 — 2026-12-03

- The design spec and the implementation plan (`docs/superpowers/`) are no
  longer part of the repository; `.gitignore` lists the directory.

## 0.1.1 — 2026-12-03

- `.gitignore` is now the same file as ddg-search's: it also keeps assistant
  artifacts (`.claude/`, `.codex/`, `.memsearch/` and others), local notes and
  editor and OS noise out of git.

## 0.1.0 — 2026-12-03

- First release. Installs the Tavily MCP server (`tavily-mcp` 0.2.22,
  pinned) into Claude Code, Codex and Opencode as the fallback web search,
  behind a proxy. The proxy offers one tool, `tavily_search`, caps a search
  at 5 results with `search_depth: basic` and no images or raw content, and
  refuses every other tool.
- The API key moves into one file, `~/.config/tavily-search/key` (0600). It
  is taken from `TAVILY_API_KEY` or an existing `tavily` entry and removed
  from every user-level entry. A different key in an entry stops the install
  before anything is written, and so does `uninstall.sh`; it also saves a key
  the key file lacks before it removes the entry that holds it.
  `TAVILY_SEARCH_KEY_FILE` at install is recorded in each entry.
- A rule tells the model to use Tavily only after the ddg-search check
  search has confirmed a DuckDuckGo block.
- `update.sh` moves the pin and checks that the new version still has the
  schema properties the proxy removes or caps; `release.sh check` reports
  the key file's presence and mode.
