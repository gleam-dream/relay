"""A stdio peer for the stdio client's ownership tests.

Tools, all returning one text block:
- hold {"ms": n}: answers after n milliseconds; the peer reads nothing meanwhile.
- late: answers only after its notifications/cancelled arrives.
- mutate: counts the call and answers.
- count: the number of mutate calls received.
- cancels: the number of notifications/cancelled received.
- exit: exits without answering.
- keep: is not answered, also when it is cancelled.
- flush: answers every kept call, then itself.
- flood {"ms": n}: sends n notifications for the first stream, then one for
  the last, then answers.
- hold-notify {"ms": n}: as hold, and notifies the first stream before it
  answers.
- deaf {"ms": n}: reads nothing for n milliseconds, and notifies the first
  stream after one second; then answers.
- flood-exit {"ms": n}: sends n notifications for the first stream and exits.
Any other cancelled request is answered late. subscriptions/listen is
acknowledged and never notified; with the argument "silent" it is not
acknowledged either, and with "quiet" its cancellation is not answered,
and with "refuse" it is answered with an error.
"""

import json
import sys
import time

mutations = 0
cancels = 0
kept = []
streams = set()
silent = "silent" in sys.argv
quiet = "quiet" in sys.argv
refuse = "refuse" in sys.argv
opened = []


def send(message):
    print(json.dumps(message), flush=True)


def notify(subscription, method="notifications/tools/list_changed"):
    meta = {"io.modelcontextprotocol/subscriptionId": subscription}
    send({"jsonrpc": "2.0", "method": method, "params": {"_meta": meta}})


def text(request_id, value):
    send(
        {
            "jsonrpc": "2.0",
            "id": request_id,
            "result": {
                "resultType": "complete",
                "content": [{"type": "text", "text": str(value)}],
            },
        }
    )


for line in sys.stdin:
    request = json.loads(line)
    method = request["method"]
    params = request.get("params", {})
    if method == "notifications/cancelled":
        cancels += 1
        if params["requestId"] not in kept and params["requestId"] not in streams:
            text(params["requestId"], "late")
    elif method == "subscriptions/listen" and silent:
        pass
    elif method == "subscriptions/listen" and refuse:
        error = {"code": -32601, "message": "no streams here"}
        send({"jsonrpc": "2.0", "id": request["id"], "error": error})
    elif method == "subscriptions/listen":
        opened.append(request["id"])
        if quiet:
            streams.add(request["id"])
        send(
            {
                "jsonrpc": "2.0",
                "method": "notifications/subscriptions/acknowledged",
                "params": {
                    "_meta": {"io.modelcontextprotocol/subscriptionId": request["id"]},
                    "notifications": {"toolsListChanged": True},
                },
            }
        )
    elif method == "tools/call":
        name = params["name"]
        if name == "hold":
            time.sleep(params["arguments"]["ms"] / 1000)
            text(request["id"], "held")
        elif name == "mutate":
            mutations += 1
            text(request["id"], "mutated")
        elif name == "count":
            text(request["id"], mutations)
        elif name == "cancels":
            text(request["id"], cancels)
        elif name == "keep":
            kept.append(request["id"])
        elif name == "flush":
            for request_id in kept:
                text(request_id, "kept")
            text(request["id"], "flushed")
        elif name == "flood":
            for _ in range(params["arguments"]["ms"]):
                notify(opened[0])
            notify(opened[-1], "notifications/prompts/list_changed")
            text(request["id"], "flooded")
        elif name == "hold-notify":
            time.sleep(params["arguments"]["ms"] / 1000)
            notify(opened[0])
            text(request["id"], "held")
        elif name == "deaf":
            time.sleep(1)
            if opened:
                notify(opened[0])
            time.sleep(params["arguments"]["ms"] / 1000 - 1)
            text(request["id"], "heard")
        elif name == "flood-exit":
            for _ in range(params["arguments"]["ms"]):
                notify(opened[0])
            sys.exit(0)
        elif name == "exit":
            sys.exit(0)
