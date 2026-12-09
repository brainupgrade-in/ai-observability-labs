"""Langfuse for AskDocs (Lab 7): prompt versions and scores.

The spans reach Langfuse through the OpenTelemetry Collector (k8s/langfuse/collector-values.yaml),
so this file sends no spans. It uses the Langfuse public API for 2 things:
- choose_prompt(): the system prompt, from Langfuse prompt management, by label
- send_score():    a score on one trace, for example "cites_doc" = 1

Settings (k8s/base/30-askdocs.yaml):
  LANGFUSE_HOST            the Langfuse address. Empty until Lab 7: then AskDocs uses its built-in prompt
                           and sends no scores. `make langfuse` sets it.
  LANGFUSE_PUBLIC_KEY      the project API keys, from the Secret langfuse-keys (created by `make langfuse`)
  LANGFUSE_SECRET_KEY
  PROMPT_CANDIDATE_SHARE   the share of one-off questions that get the "candidate" prompt version (0.5 = half)

It uses urllib, not httpx: httpx calls are traced (Lab 6), and these calls are not part of the answer.
"""
import base64
import json
import os
import random
import threading
import time
import urllib.request

HOST = os.environ.get("LANGFUSE_HOST", "").rstrip("/")
_KEYS = f'{os.environ.get("LANGFUSE_PUBLIC_KEY", "")}:{os.environ.get("LANGFUSE_SECRET_KEY", "")}'
_AUTH = "Basic " + base64.b64encode(_KEYS.encode()).decode()
PROMPT_NAME = "askdocs-system"
CANDIDATE_SHARE = float(os.environ.get("PROMPT_CANDIDATE_SHARE", "0.5"))
CACHE_SECONDS = 30  # fetch each prompt label at most every 30 seconds

_cache: dict[str, tuple[float, dict | None]] = {}


def enabled() -> bool:
    return bool(HOST)


def _call(method: str, path: str, body: dict | None = None) -> dict | None:
    req = urllib.request.Request(
        HOST + path, method=method, data=json.dumps(body).encode() if body else None,
        headers={"authorization": _AUTH, "content-type": "application/json"},
    )
    try:
        with urllib.request.urlopen(req, timeout=3) as r:
            return json.load(r)
    except Exception:  # Langfuse is down or the prompt does not exist: carry on without it
        return None


def _get_prompt(label: str) -> dict | None:
    now = time.time()
    hit = _cache.get(label)
    if hit and now - hit[0] < CACHE_SECONDS:
        return hit[1]
    prompt = _call("GET", f"/api/public/v2/prompts/{PROMPT_NAME}?label={label}")
    _cache[label] = (now, prompt)
    return prompt


def choose_prompt(in_session: bool) -> dict | None:
    """Pick the prompt version for one question: a Langfuse prompt (name, version, prompt...), or None for the
    built-in prompt. One-off questions (the users) get "production", or "candidate" with the chance
    PROMPT_CANDIDATE_SHARE. Questions in a chat session (the status bot) keep the built-in prompt: its long chat
    history and its "premium" model would make the prompt versions hard to compare."""
    if not enabled() or in_session:
        return None
    if random.random() < CANDIDATE_SHARE:
        prompt = _get_prompt("candidate")
        if prompt:
            return prompt
    return _get_prompt("production")


def send_score(trace_id: str, name: str, value: float, comment: str | None = None) -> None:
    """Add a score to a trace. Runs in the background, so the user does not wait for it."""
    if not enabled() or not trace_id:
        return
    body = {"traceId": trace_id, "name": name, "value": value, "dataType": "NUMERIC", "comment": comment}
    threading.Thread(target=_call, args=("POST", "/api/public/scores", body), daemon=True).start()
