"""Structured logs for AskDocs: one JSON line per request, model call and tool call (Lab 5).

Rules (Lecture 5.1):
- Log facts you can count and filter: who, which model or tool, ok or error, how long, how many tokens.
- Never log the question, the answer, the prompt or the tool output. They can hold personal data,
  and they make every log line large.
- Keep "user" and "session" as fields inside the JSON line. Loki labels stay few and fixed
  (namespace, pod, container, app), like Prometheus labels.
"""
import contextvars
import json
import sys
from datetime import datetime, timezone

from .tracing import current_trace_id

# Who and which session the current request belongs to. Set once per request in main.py,
# so the model and tool code can log them without passing them around.
USER = contextvars.ContextVar("user", default="anonymous")
SESSION = contextvars.ContextVar("session", default="")


def log_event(event: str, **fields) -> None:
    """Write one JSON log line to stdout. Kubernetes keeps it, Alloy sends it to Loki."""
    line = {
        "ts": datetime.now(timezone.utc).isoformat(timespec="milliseconds"),
        "level": "error" if fields.get("status") == "error" else "info",
        "event": event,  # request | model_call | tool_call
        "user": USER.get(),
        "session": SESSION.get(),
        **{k: v for k, v in fields.items() if v is not None},
    }
    # Lab 6, task 2: add the field "trace_id" to the line, from current_trace_id().
    # It returns None when tracing is off. Then leave the field out.
    print(json.dumps(line), file=sys.stdout, flush=True)
