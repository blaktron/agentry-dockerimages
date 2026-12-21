"""Ask a signal-cli daemon's JSON-RPC socket a few questions, for scripts/check.sh.

    python3 -I rpc.py <socket path> <wait seconds>

Waits up to <wait seconds> for the socket to accept a connection, then sends
`version`, `listAccounts` and an unknown method, one JSON-RPC request per
line, and prints `version <text>`, `accounts <count>` and `unknown <code>`
for the three answers. Exits 1 when the socket never answers, an answer is
not the JSON-RPC response to its request, or an answer lacks its field.
"""

import json
import socket
import sys
import time


def connect(path, wait):
    deadline = time.monotonic() + wait
    while True:
        s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        s.settimeout(10)
        try:
            s.connect(path)
            return s
        except OSError as e:
            s.close()
            if time.monotonic() >= deadline:
                sys.exit("no connection to %s: %s" % (path, e))
            time.sleep(0.5)


def main():
    path, wait = sys.argv[1], float(sys.argv[2])
    s = connect(path, wait)
    f = s.makefile("rw", encoding="utf-8", newline="\n")
    asked = [(1, "version"), (2, "listAccounts"), (3, "noSuchMethod")]
    answers = {}
    for ident, method in asked:
        f.write(json.dumps({"jsonrpc": "2.0", "id": ident, "method": method}) + "\n")
        f.flush()
        # The daemon may also send notifications (no id); skip those.
        while True:
            line = f.readline()
            if not line:
                sys.exit("the daemon closed the connection before answering %s" % method)
            msg = json.loads(line)
            if msg.get("id") == ident:
                answers[ident] = msg
                break
    v = answers[1].get("result", {}).get("version")
    a = answers[2].get("result")
    e = answers[3].get("error", {}).get("code")
    if not isinstance(v, str) or not isinstance(a, list) or not isinstance(e, int):
        sys.exit("unexpected answers: %r" % answers)
    print("version", v)
    print("accounts", len(a))
    print("unknown", e)


main()
