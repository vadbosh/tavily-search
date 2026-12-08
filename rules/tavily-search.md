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

Example: `Claude Code statusline settings.json: how to change the date format shown in the status line`. The complete question is a chosen style, not a measured gain: in a comparison on 2026-12-08, keywords and complete questions found the answer about equally often.

**When the results miss, write one second query, as terms.** The results miss when they repeat advice that was already tried, answer a more general question, or are off-topic. Do not rephrase the same question. Form a hypothesis of what causes it, and write the subject plus the names the hypothesis gives you: the component, process, registry value or setting, and what was already ruled out. Write them as a list of terms, not inside a question. If the second query misses too, stop and tell the user what was searched; do not keep rephrasing. The DuckDuckGo check above is done once per task, not before every Tavily query.

Why, measured on 2026-12-08 in one control pair, so a lead rather than a law: for "date as YYYY-MM-DD on the Windows lock screen", the bare terms `change date format shown on Windows lock screen LockApp sLongDate MonthDay pattern` returned the answer in 3 results of 5, and similar terms inside a question returned it in 0 of 5. For another miss, terms naming the cause put the fix first, once the cause was known.

**What comes back:** at most 5 results, each with a title, a URL and a short excerpt. Asking for more results, images or raw page content changes nothing: the installer's proxy caps the search at 5 results and turns those options off. The depth is always `basic`: `advanced` costs twice as much and found the answer no more often.

**When Tavily fails too** (an error, or no results for a common query): tell the user that web search is unavailable right now, then go on without it — `mcp__context7__query-docs` for library docs, what you already know marked as such, or ask the user for a URL.
