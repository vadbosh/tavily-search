#!/usr/bin/env python3
"""Stand between an assistant and tavily-mcp; offer one cheap search tool.

  proxy.py <server command…>

Starts the server command (npx -y tavily-mcp@<version>) as a child and speaks
MCP over stdio on both sides. Everything passes through unchanged except:

  key        The API key is read once from the key file
             (TAVILY_SEARCH_KEY_FILE, default ~/.config/tavily-search/key),
             stripped, and handed to the child as TAVILY_API_KEY in its
             environment only. A missing or empty file stops the proxy with
             exit status 2 and one line naming the file. The key is never
             printed.
  tools/list The reply keeps only `tavily_search`, without the properties the
             proxy forces on every call, and with `max_results` capped at 5.
  tools/call Any other tool gets a JSON-RPC error reply and never reaches the
             child; so does a call whose params is not an object. For
             `tavily_search` the arguments are clamped before they are
             forwarded: max_results at most 5, search_depth basic, no images,
             image descriptions, raw page content or favicons. The rest
             (query, time_range, topic, dates, domains) is unchanged.

The schema rewrite only keeps the model from being offered what the clamp
would undo; the clamp is the guarantee, so a line from the client that cannot be
parsed (not JSON, not valid UTF-8, nested too deep), or that parses to something
other than one JSON object (a JSON-RPC batch), is dropped with one line on
stderr, never forwarded: the server may read what this proxy cannot, and a
tools/call would reach it unfiltered. A blank line is passed on. Replies of the
server are passed on as they came when they cannot be understood. A tools/list
reply with a nextCursor does not warn about a missing tool: it may be on a
later page.

Exit status is the child's; 127 when the command is not found, 126 when it
exists and cannot be executed; 2 when the key file is missing, empty or
unreadable.

Standard library only, Python 3.8 or newer.
"""
import json
import os
import subprocess
import sys
import threading

TOOL = "tavily_search"
MAX_RESULTS = 5
DROPPED = ("include_images", "include_image_descriptions", "include_raw_content", "include_favicon", "search_depth")
FORCED = {"search_depth": "basic", "include_images": False, "include_image_descriptions": False,
          "include_raw_content": False, "include_favicon": False}


def key_path():
    path = os.environ.get("TAVILY_SEARCH_KEY_FILE")
    if path:
        return path
    config = os.environ.get("XDG_CONFIG_HOME") or os.path.join(os.path.expanduser("~"), ".config")
    return os.path.join(config, "tavily-search", "key")


def read_key():
    """The key; None when the file is missing or empty. A file that exists and
    cannot be read raises OSError or ValueError (not UTF-8)."""
    try:
        with open(key_path(), encoding="utf-8") as fh:
            return fh.read().strip() or None
    except FileNotFoundError:
        return None


def id_key(msg_id):
    """The same key for ids a JSON-RPC peer treats as one: 1 and 1.0 (Node
    answers 1 to a request sent with 1.0)."""
    if isinstance(msg_id, float) and msg_id.is_integer():
        msg_id = int(msg_id)
    return json.dumps(msg_id)


def clamp_results(value):
    try:
        number = int(value)
    except (TypeError, ValueError, OverflowError):
        number = MAX_RESULTS
    return max(1, min(number, MAX_RESULTS))


def clamp_arguments(arguments):
    args = dict(arguments) if isinstance(arguments, dict) else {}
    args["max_results"] = clamp_results(args.get("max_results", MAX_RESULTS))
    args.update(FORCED)
    return args


def trim_tool(tool):
    """The advertised search tool without what the clamp overrides."""
    schema = tool.get("inputSchema")
    if not isinstance(schema, dict):
        return tool
    props = schema.get("properties")
    if isinstance(props, dict):
        for name in DROPPED:
            props.pop(name, None)
        if isinstance(props.get("max_results"), dict):
            props["max_results"]["maximum"] = MAX_RESULTS
    if isinstance(schema.get("required"), list):
        schema["required"] = [n for n in schema["required"] if n not in DROPPED]
    return tool


class Relay:
    def __init__(self, argv, key):
        env = dict(os.environ)
        env["TAVILY_API_KEY"] = key
        # The defaults of the parent's shell would add what the clamp does not
        # know of (include_answer, country, include_domains…).
        env.pop("DEFAULT_PARAMETERS", None)
        self.child = subprocess.Popen(argv, stdin=subprocess.PIPE, stdout=subprocess.PIPE, bufsize=0, env=env)
        self.out_lock = threading.Lock()     # our stdout: replies from the child
        self.in_lock = threading.Lock()      # the child's stdin: requests from the client
        self.list_ids = set()                # ids of tools/list requests not yet answered
        self.list_lock = threading.Lock()
        self.client_gone = False             # our stdout is closed: stop relaying

    # ------------------------------------------------------------ to the child
    def to_child(self, raw):
        with self.in_lock:
            try:
                self.child.stdin.write(raw)
                self.child.stdin.flush()
            except (BrokenPipeError, ValueError):
                pass

    def from_client(self):
        stdin = sys.stdin.buffer
        for raw in iter(stdin.readline, b""):
            try:
                out = self.route(raw)
            except Exception as exc:         # one odd message must not stop the relay
                # Fail closed: a line this relay could not parse is not
                # forwarded at all. Testing its bytes for "tools/call" is not
                # enough: JSON escapes (tools\/call, \u0074ools/call) spell
                # the same method, and the filter is the guarantee.
                print(f"tavily-search proxy: dropped a message it could not parse ({type(exc).__name__})",
                      file=sys.stderr)
                out = None
            if out is not None:
                self.to_child(out)
        with self.in_lock:                   # EOF: the child ends when it has answered
            try:
                self.child.stdin.close()
            except (BrokenPipeError, ValueError):
                pass

    def route(self, raw):
        """The bytes to send to the child, or None when the proxy dealt with
        the message itself."""
        if not raw.strip():
            return raw
        # No try: a line that does not parse (bad UTF-8 included) raises, and
        # from_client drops it.
        msg = json.loads(raw)
        if not isinstance(msg, dict):
            # A JSON-RPC batch is an array, and its tools/call would pass the
            # filter unseen. MCP messages are objects; fail closed.
            print("tavily-search proxy: dropped a message that is not a JSON object", file=sys.stderr)
            return None
        method = msg.get("method")
        if method == "tools/list" and "id" in msg:
            with self.list_lock:
                self.list_ids.add(id_key(msg["id"]))
            return raw
        if method != "tools/call":
            return raw
        params = msg.get("params")
        if not isinstance(params, dict):
            if "id" in msg:
                self.reply_error(msg["id"], "proxy.py: tools/call params must be an object")
            return None
        if params.get("name") != TOOL:
            if "id" in msg:
                self.reply_error(msg["id"], f"proxy.py: only {TOOL} is offered")
            return None
        params["arguments"] = clamp_arguments(params.get("arguments"))
        return json.dumps(msg).encode() + b"\n"

    def reply_error(self, msg_id, text):
        reply = {"jsonrpc": "2.0", "id": msg_id, "error": {"code": -32601, "message": text}}
        self.to_client(json.dumps(reply).encode() + b"\n")

    # ------------------------------------------------------------ to the client
    def to_client(self, raw):
        if self.client_gone:
            return
        with self.out_lock:
            try:
                sys.stdout.buffer.write(raw)
                sys.stdout.buffer.flush()
            except (OSError, ValueError):    # the client closed its end
                self.client_gone = True
                try:                         # so the exit-time flush has nowhere to fail
                    os.dup2(os.open(os.devnull, os.O_WRONLY), sys.stdout.fileno())
                except OSError:
                    pass
                self.child.kill()            # nobody reads its answers any more

    def from_child(self):
        for raw in iter(self.child.stdout.readline, b""):
            try:
                out = self.rewrite(raw)
            except Exception as exc:
                print(f"proxy.py: passed on unchanged: {exc!r}", file=sys.stderr)
                out = raw
            self.to_client(out)

    def rewrite(self, raw):
        """The reply to a tools/list, filtered; any other line as it is."""
        with self.list_lock:
            if not self.list_ids:
                return raw
        try:
            msg = json.loads(raw)
        except ValueError:
            return raw
        if not isinstance(msg, dict) or "id" not in msg or "method" in msg:
            return raw
        key = id_key(msg["id"])
        with self.list_lock:
            if key not in self.list_ids:
                return raw
            self.list_ids.discard(key)
        result = msg.get("result")
        tools = result.get("tools") if isinstance(result, dict) else None
        if not isinstance(tools, list):
            return raw
        kept = [trim_tool(t) for t in tools if isinstance(t, dict) and t.get("name") == TOOL]
        if not kept and "nextCursor" not in result:
            names = ", ".join(str(t.get("name")) for t in tools if isinstance(t, dict))
            print(f"proxy.py: {TOOL} not offered by the server (it offers: {names or 'nothing'})", file=sys.stderr)
        result["tools"] = kept
        return json.dumps(msg).encode() + b"\n"

    def run(self):
        threading.Thread(target=self.from_client, daemon=True).start()
        reader = threading.Thread(target=self.from_child, daemon=True)
        reader.start()
        code = self.child.wait()
        reader.join(5)
        return 128 - code if code < 0 else code


def main(argv):
    if not argv or argv[0] in ("-h", "--help"):
        print(__doc__.strip())
        return 0 if argv else 2
    try:
        key = read_key()
    except (OSError, ValueError) as exc:
        reason = exc.strerror if isinstance(exc, OSError) and exc.strerror else "not valid UTF-8"  # never the bytes
        print(f"proxy.py: cannot read {key_path()}: {reason}", file=sys.stderr)
        return 2
    if key is None:
        print(f"proxy.py: no API key: {key_path()} is missing or empty", file=sys.stderr)
        return 2
    try:
        relay = Relay(argv, key)
    except OSError as exc:
        where = "" if os.sep in argv[0] else f" (PATH searched: {os.environ.get('PATH', '')})"
        print(f"proxy.py: cannot start {argv[0]}: {exc.strerror or exc}{where}", file=sys.stderr)
        return 126 if isinstance(exc, PermissionError) else 127
    return relay.run()


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
