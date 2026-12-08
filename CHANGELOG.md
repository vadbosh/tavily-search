# Changelog

## 0.3.1 — 2026-12-08

- The rule now says how to write the second query: the subject plus the
  names of the mechanism as terms, not a question. A control search on
  2026-12-08 found the answer with the terms (3 results of 5) and missed it
  with the same terms inside a question (0 of 5).

## 0.3.0 — 2026-12-08

- The proxy sets `search_depth: basic` again. A comparison on 2026-12-08, six
  questions × `basic`/`advanced` × keywords/complete question, found the
  answer no more often with `advanced`, which costs 2 credits instead of 1.
- The rule adds a second query: when the results repeat advice already tried,
  search for the component or setting behind the problem instead of
  rephrasing the question. The first query stays a complete question.

## 0.2.0 — 2026-12-08

- The proxy now sets `search_depth: advanced` on every search instead of
  `basic`. A search costs 2 credits instead of 1.
- The rule no longer asks for 3 to 6 keywords, as for ddg-search. It asks for
  one complete question with its context: product, version, what exactly is
  wanted, the specific term. One topic per query, under 1500 characters.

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
