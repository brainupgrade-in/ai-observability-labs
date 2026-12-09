"""Simulated AskDocs traffic: a few human users plus one automated status bot."""
import json
import os
import random
import threading
import time
import urllib.error
import urllib.request

URL = os.environ.get("ASKDOCS_URL", "http://localhost:8080") + "/ask"
USERS = int(os.environ.get("USERS", "5"))
USER_INTERVAL = float(os.environ.get("USER_INTERVAL_SECONDS", "60"))
BOT_INTERVAL = float(os.environ.get("STATUS_BOT_INTERVAL_SECONDS", "30"))
BOT_MODEL = os.environ.get("STATUS_BOT_MODEL")  # empty: use AskDocs' default model
# Lab 8: the cost spike. This many "batch-job" agents ask question after question with no pause, on the
# expensive "large" model, in one long chat session each. 0 = off. `make spike-on` sets it to 2, `make spike-off` to 0.
SPIKE_JOBS = int(os.environ.get("SPIKE_JOBS", "0"))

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
# Lab 9: each user and agent has its own gateway key, in the Secret gateway-keys (mounted here as one file per name).
# Before Lab 9 there are no files, so no key is sent and AskDocs uses its own.
KEYS_DIR = "/etc/gateway-keys"


def gateway_key(user: str) -> str | None:
    try:
        with open(f"{KEYS_DIR}/{user}") as f:
            return f.read().strip()
    except OSError:
        return None


def post(payload: dict) -> None:
    headers = {"content-type": "application/json"}
    key = gateway_key(payload["user"])
    if key:
        headers["authorization"] = f"Bearer {key}"  # AskDocs passes it on to the gateway
    req = urllib.request.Request(URL, json.dumps(payload).encode(), headers)
    started = time.time()
    try:
        with urllib.request.urlopen(req, timeout=300) as r:
            body = json.load(r)
        print(f"{payload['user']:<11} {time.time() - started:5.1f}s in={body['tokens_in']:<6} "
              f"out={body['tokens_out']:<4} tools={body['tool_calls']}", flush=True)
    except urllib.error.HTTPError as e:
        # Lab 9: the gateway refused the call (budget used up, model not allowed). Print its reason.
        try:
            detail = json.load(e).get("detail", "")
        except Exception:
            detail = ""
        print(f"{payload['user']:<11} REFUSED {e.code} {str(detail)[:160]}" if e.code in (401, 403, 422, 429)
              else f"{payload['user']:<11} ERROR {e}", flush=True)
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
        # Lab 9, task 4: the bot runs every check in the same chat session ("session_id"). So AskDocs re-sends the
        # whole history of earlier checks with every new check, and the prompt grows by about 150 tokens per run.
        # Fix it: give each check its own, new session_id. A check needs no history.
        payload = {"user": "status-bot", "session_id": "status-bot",
                   "question": "Status check: has anything changed in the docs? Reply OK if nothing changed."}
        if BOT_MODEL:
            payload["model"] = BOT_MODEL
        post(payload)
        time.sleep(BOT_INTERVAL)


def batch_job(n: int) -> None:
    # A badly written agent: no pause between calls, an expensive model and a chat history that keeps growing.
    while True:
        post({"user": "batch-job", "session_id": f"batch-job-{n}", "model": "large",
              "question": random.choice(QUESTIONS)})


if __name__ == "__main__":
    print(f"loadgen: {USERS} users every ~{USER_INTERVAL:.0f}s, status-bot every {BOT_INTERVAL:.0f}s -> {URL}", flush=True)
    for name in NAMES[:USERS]:
        threading.Thread(target=human, args=(name,), daemon=True).start()
    threading.Thread(target=status_bot, daemon=True).start()
    for n in range(SPIKE_JOBS):
        print(f"loadgen: cost spike on, batch-job {n + 1} of {SPIKE_JOBS} started", flush=True)
        threading.Thread(target=batch_job, args=(n + 1,), daemon=True).start()
    while True:
        time.sleep(3600)
