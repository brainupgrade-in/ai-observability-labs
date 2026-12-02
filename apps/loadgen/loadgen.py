"""Simulated AskDocs traffic: a few human users plus one automated status bot."""
import json
import os
import random
import threading
import time
import urllib.request

URL = os.environ.get("ASKDOCS_URL", "http://localhost:8080") + "/ask"
USERS = int(os.environ.get("USERS", "5"))
USER_INTERVAL = float(os.environ.get("USER_INTERVAL_SECONDS", "60"))
BOT_INTERVAL = float(os.environ.get("STATUS_BOT_INTERVAL_SECONDS", "30"))

QUESTIONS = [
    "How do I change my billing plan?",
    "How much does the Team plan cost?",
    "Can I get a refund?",
    "Which regions do you support?",
    "Can I move my project to another region?",
    "What does severity 1 mean?",
    "How fast does support reply on the Business plan?",
    "What happens when I hit the API rate limit?",
    "How many API keys can I create?",
    "Where can I download old invoices?",
]
NAMES = ["asha", "ben", "chen", "dina", "eli", "farah", "gopal", "hana"]


def post(payload: dict) -> None:
    req = urllib.request.Request(URL, json.dumps(payload).encode(), {"content-type": "application/json"})
    started = time.time()
    try:
        with urllib.request.urlopen(req, timeout=300) as r:
            body = json.load(r)
        print(f"{payload['user']:<11} {time.time() - started:5.1f}s in={body['tokens_in']:<6} "
              f"out={body['tokens_out']:<4} tools={body['tool_calls']}", flush=True)
    except Exception as e:  # keep the generator running whatever happens
        print(f"{payload['user']:<11} ERROR {e}", flush=True)


def human(name: str) -> None:
    time.sleep(random.uniform(0, USER_INTERVAL))
    while True:
        post({"user": name, "question": random.choice(QUESTIONS)})
        time.sleep(random.uniform(0.5, 1.5) * USER_INTERVAL)


def status_bot() -> None:
    # An "agent" that wakes up on a timer to check whether anything changed.
    while True:
        post({"user": "status-bot", "session_id": "status-bot",
              "question": "Status check: has anything changed in the docs? Reply OK if nothing changed."})
        time.sleep(BOT_INTERVAL)


if __name__ == "__main__":
    print(f"loadgen: {USERS} users every ~{USER_INTERVAL:.0f}s, status-bot every {BOT_INTERVAL:.0f}s -> {URL}", flush=True)
    for name in NAMES[:USERS]:
        threading.Thread(target=human, args=(name,), daemon=True).start()
    threading.Thread(target=status_bot, daemon=True).start()
    while True:
        time.sleep(3600)
