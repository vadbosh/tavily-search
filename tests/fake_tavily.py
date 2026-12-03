#!/usr/bin/env python3
"""A stand-in for tavily-mcp, for tests/test_proxy.sh.

Answers initialize, tools/list (five tools, as tavily-mcp offers them) and
every tools/call, which it answers with the arguments it received, as JSON in
one text item. Lines that are not JSON are ignored. Writes the value of its own
TAVILY_API_KEY to KEY_OUT when it starts and appends one line per received
request to LOG: `<method> <tool or -> <id>`. FAKE_TOOL_NAME renames the search
tool; FAKE_EXIT is the exit status once stdin closes.
"""
import json
import os
import sys

LOG = os.environ.get("FAKE_LOG")
KEY_OUT = os.environ.get("FAKE_KEY_OUT")
SEARCH = os.environ.get("FAKE_TOOL_NAME", "tavily_search")

if KEY_OUT:
    with open(KEY_OUT, "w") as fh:
        fh.write(os.environ.get("TAVILY_API_KEY", "<unset>"))
if LOG:
    open(LOG, "a").close()


def tool(name, properties):
    return {"name": name, "description": name,
            "inputSchema": {"type": "object", "properties": properties, "required": ["query"]}}


SEARCH_PROPS = {
    "query": {"type": "string"},
    "search_depth": {"type": "string", "enum": ["basic", "advanced"], "default": "basic"},
    "topic": {"type": "string"},
    "time_range": {"type": "string"},
    "max_results": {"type": "number", "default": 5, "minimum": 1, "maximum": 20},
    "include_images": {"type": "boolean", "default": False},
    "include_image_descriptions": {"type": "boolean", "default": False},
    "include_raw_content": {"type": "boolean", "default": False},
    "include_favicon": {"type": "boolean", "default": False},
    "include_domains": {"type": "array", "items": {"type": "string"}},
}
TOOLS = [tool(SEARCH, SEARCH_PROPS)] + [
    tool(name, {"url": {"type": "string"}, "query": {"type": "string"}})
    for name in ("tavily_extract", "tavily_crawl", "tavily_map", "tavily_research")
]


def reply(msg_id, result):
    sys.stdout.write(json.dumps({"jsonrpc": "2.0", "id": msg_id, "result": result}) + "\n")
    sys.stdout.flush()


for line in sys.stdin:
    try:
        msg = json.loads(line)
    except ValueError:
        continue
    if not isinstance(msg, dict):
        continue
    params = msg.get("params")
    name = params.get("name", "-") if isinstance(params, dict) else "-"
    if LOG:
        with open(LOG, "a") as fh:
            fh.write(f"{msg.get('method')} {name} {msg.get('id', '-')}\n")
    if "id" not in msg:
        continue
    method = msg.get("method")
    if method == "tools/list":
        reply(msg["id"], {"tools": TOOLS})
    elif method == "tools/call":
        args = params.get("arguments", {}) if isinstance(params, dict) else {}
        reply(msg["id"], {"content": [{"type": "text", "text": json.dumps(args)}]})
    else:
        reply(msg["id"], {})
sys.exit(int(os.environ.get("FAKE_EXIT", "0")))
