"""A stdio peer that keeps notifying a subscription after it was cancelled.

It acknowledges subscriptions/listen, sends 300 notifications for the
subscription once it reads the cancellation, and answers every tools/call. It
answers the tool "after-cancellation" only once it read a cancellation.
"""

import json
import sys


def send(message):
    print(json.dumps(message), flush=True)


def notify(method, subscription, params):
    meta = {"io.modelcontextprotocol/subscriptionId": subscription}
    send({"jsonrpc": "2.0", "method": method, "params": {"_meta": meta, **params}})


def answer(request_id):
    content = [{"type": "text", "text": "answered"}]
    result = {"resultType": "complete", "content": content}
    send({"jsonrpc": "2.0", "id": request_id, "result": result})


held = []
for line in sys.stdin:
    request = json.loads(line)
    method = request["method"]
    if method == "subscriptions/listen":
        notify(
            "notifications/subscriptions/acknowledged",
            request["id"],
            {"notifications": {"toolsListChanged": True}},
        )
    elif method == "notifications/cancelled":
        for _ in range(300):
            notify(
                "notifications/tools/list_changed",
                request["params"]["requestId"],
                {},
            )
        while held:
            answer(held.pop())
    elif method == "tools/call":
        if request["params"]["name"] == "after-cancellation":
            held.append(request["id"])
        else:
            answer(request["id"])
