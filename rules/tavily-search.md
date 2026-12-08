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

**Query tactics — not the ddg-search ones.** The ddg-search limit of 7 words does not apply here. Write the first query as one complete question with its context:

- the product and its version, what exactly you want to know, and the specific term — the argument name, the exception name, the setting;
- one topic per query. A question with two topics is two searches, one after the other;
- under 1500 characters; in practice one or two sentences;
- no quotes, no `site:`. To limit the search to a site, pass `include_domains`;
- for an error: the tool, the exception name and the key part of the message.

Too short: `claude code date format`. Good: `Claude Code statusline settings.json: how to change the date format shown in the status line`.

**The second query names the mechanism, as terms, not as a question.** The results repeat advice that was already tried, or answer a more general question: five pages about the same toggle, generic instructions for date formats. Then do not rephrase the same question. Form a hypothesis of what causes it, and write the second query as the subject plus the names it gives you: the component, process, registry value or setting. Do not wrap those names into a question again: the question words pull the search back to the generic pages.

Measured on 2026-12-08, two real misses: "solid color behind the password box although the lock screen picture toggle is on" and "date as YYYY-MM-DD on the lock screen". For each, the keyword query and the complete question returned the same generic pages, with `basic` and with `advanced`.

- For the second miss, the terms `change date format shown on Windows lock screen LockApp sLongDate MonthDay pattern` returned 3 results of 5 with the answer: the lock screen has its own date pattern and ignores the regional formats. The same terms inside a question ("which format does it use … can it show YYYY-MM-DD") returned 0 of 5.
- The first miss was solved by testing hypotheses, not by a search: the cause was the acrylic blur on the sign-in screen.

**What comes back:** at most 5 results, each with a title, a URL and a short excerpt. Asking for more results, images or raw page content changes nothing: the installer's proxy caps the search at 5 results and turns those options off. The depth is always `basic`: `advanced` costs twice as much and found the answer no more often.

**When Tavily fails too** (an error, or no results for a common query): tell the user that web search is unavailable right now, then go on without it — `mcp__context7__query-docs` for library docs, what you already know marked as such, or ask the user for a URL.
