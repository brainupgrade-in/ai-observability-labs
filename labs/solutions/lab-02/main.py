"""AskDocs HTTP API."""
import time
from collections import defaultdict

from fastapi import FastAPI
from langchain_core.messages import AIMessage, HumanMessage
from prometheus_client import make_asgi_app
from pydantic import BaseModel

from .agent import build_graph
from .metrics import LATENCY, MODEL_CALLS, REQUESTS, TOOL_CALLS

app = FastAPI(title="AskDocs")
app.mount("/metrics", make_asgi_app())

# Chat history per session, kept in memory. Each new question re-sends the whole history
# to the model, which is the main reason chat apps get expensive (Section 9).
HISTORY: dict[str, list] = defaultdict(list)
MAX_HISTORY = 30


class Ask(BaseModel):
    question: str
    user: str = "anonymous"
    session_id: str | None = None


@app.get("/healthz")
def healthz():
    return {"ok": True}


@app.post("/ask")
def ask(req: Ask):
    started = time.time()
    session = req.session_id or f"{req.user}-{time.time_ns()}"
    history = HISTORY[session]
    try:
        result = build_graph(req.user).invoke({"messages": [*history, HumanMessage(req.question)]})
    except Exception:
        REQUESTS.labels(status="error").inc()
        raise
    finally:
        LATENCY.observe(time.time() - started)
    REQUESTS.labels(status="ok").inc()
    messages = result["messages"]

    new = messages[len(history):]
    HISTORY[session] = messages[-MAX_HISTORY:]
    if not req.session_id:
        HISTORY.pop(session, None)  # one-off question: keep nothing

    ai = [m for m in new if isinstance(m, AIMessage)]
    tokens_in = sum((m.usage_metadata or {}).get("input_tokens", 0) for m in ai)
    tokens_out = sum((m.usage_metadata or {}).get("output_tokens", 0) for m in ai)
    tool_calls = [tc["name"] for m in ai for tc in m.tool_calls]
    for name in tool_calls:
        TOOL_CALLS.labels(tool=name).inc()
    MODEL_CALLS.inc(len(ai))
    return {
        "answer": messages[-1].content,
        "user": req.user,
        "model_calls": len(ai),
        "tool_calls": tool_calls,
        "tokens_in": tokens_in,
        "tokens_out": tokens_out,
        "seconds": round(time.time() - started, 2),
    }
