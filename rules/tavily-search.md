# Tavily — the fallback web search

**Tavily is used only while DuckDuckGo is blocked.** Search with ddg-search first, always. Every Tavily search spends a paid credit; a ddg-search search does not.

**When Tavily is allowed — all three must hold:**

1. A ddg-search search returned "No results were found … DuckDuckGo's bot detection or the query returned no matches".
2. The one check search the ddg-search rule prescribes — 2 to 5 common words on the same topic, no quotes, no `site:` — also returned "No results". That is a DuckDuckGo block, not an empty answer.
3. You still need a search for the task.

A ddg-search answer that only looks poor is not a reason: rephrase the ddg-search query instead.

**Tool name per assistant — use the one for yours, exactly:**

| IDE | search |
|---|---|
| Claude Code | `mcp__tavily__tavily_search` |
| Opencode | `tavily_tavily_search` |
| Codex | `tavily_search` in namespace `mcp__tavily` |

`tavily_search` is the only Tavily tool. There is no extract, crawl, map or research tool here, and a call to one is refused.

**Never:**

- Tavily first, or "to compare" with ddg-search.
- Tavily and ddg-search in parallel, or several Tavily searches in parallel.
- Tavily to read a page. Open pages with ddg-search `fetch_content`: a DuckDuckGo block does not affect it, because it fetches the site directly. A PDF is still not opened that way — give the user the link.

**Query tactics — the same as for ddg-search:** 3 to 6 words built from the specific term (the argument name, the exception name, the version), not a description of it. No quotes, no `site:`; put the domain in as a plain word (`tomllib docs.python.org`). For an error, the exception name and two or three words of the message.

**What comes back:** at most 5 results, each with a title, a URL and a short excerpt. Asking for more results, images or raw page content changes nothing: the installer's proxy caps the search at 5 results and turns those options off, and the depth is always `basic`.

**When Tavily fails too** (an error, or no results for a common query): tell the user that web search is unavailable right now, then go on without it — `mcp__context7__query-docs` for library docs, what you already know marked as such, or ask the user for a URL.
