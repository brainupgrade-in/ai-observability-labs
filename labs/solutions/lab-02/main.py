"""AskDocs HTTP API."""
import os
import time
from collections import defaultdict

import openai
from fastapi import FastAPI, Header
from fastapi.responses import JSONResponse
from langchain_core.messages import AIMessage, HumanMessage
from opentelemetry.semconv._incubating.attributes import gen_ai_attributes as gen_ai
from prometheus_client import make_asgi_app
from pydantic import BaseModel

from . import langfuse_api
from .agent import build_graph
from .evals import cites_doc, says_no_answer
from .logs import SESSION, USER, log_event
from .metrics import ANSWERS, LATENCY, MODEL_CALLS, REQUESTS, TOOL_CALLS
from .tools import DOCS
from .tracing import current_trace_id, setup_tracing, tracer

app = FastAPI(title="AskDocs")
app.mount("/metrics", make_asgi_app())
setup_tracing(app)  # Lab 6: traces (off until OTEL_SDK_DISABLED is "false")

# Chat history per session, kept in memory. Each new question re-sends the whole history
# to the model, which is the main reason chat apps get expensive (Section 9).
HISTORY: dict[str, list] = defaultdict(list)
MAX_HISTORY = 30
# Follow-up questions: remember the last FOLLOW_UP_TURNS questions of each user (with their tool calls and answers),
# so a user can ask "and on the Team plan?". "0" = off: each one-off question starts with no history.
FOLLOW_UP_TURNS = int(os.environ.get("FOLLOW_UP_TURNS", "0"))


class Ask(BaseModel):
    question: str
    user: str = "anonymous"
    session_id: str | None = None
    model: str | None = None  # a model name on the gateway; empty means the default (LLM_MODEL)


@app.get("/healthz")
def healthz():
    return {"ok": True}


@app.post("/ask")
def ask(req: Ask, authorization: str | None = Header(default=None)):
    started = time.time()
    # A one-off question gets a new session, or with follow-ups on, the user's own session (the user name).
    session = req.session_id or (req.user if FOLLOW_UP_TURNS else f"{req.user}-{time.time_ns()}")
    USER.set(req.user)
    SESSION.set(session)
    history = HISTORY[session]
    # Lab 7: the prompt version for this question (None: the built-in prompt, before Lab 7).
    prompt = langfuse_api.choose_prompt(in_session=bool(req.session_id))
    # Lab 9: a caller can send its own gateway key ("Authorization: Bearer sk-..."). AskDocs passes it on to the
    # gateway, so the gateway counts the spend per key. Without one, AskDocs uses its own key.
    api_key = authorization.removeprefix("Bearer ").strip() if authorization else None
    try:
        # One span for the whole agent run (Lab 6). The graph step, model call and tool call spans nest inside it.
        with tracer.start_as_current_span("invoke_agent AskDocs") as span:
            span.set_attribute(gen_ai.GEN_AI_OPERATION_NAME, "invoke_agent")
            span.set_attribute(gen_ai.GEN_AI_PROVIDER_NAME, "openai")
            span.set_attribute(gen_ai.GEN_AI_AGENT_NAME, "AskDocs")
            span.set_attribute(gen_ai.GEN_AI_CONVERSATION_ID, session)
            span.set_attribute("user.id", req.user)
            if langfuse_api.enabled():
                # Lab 7: for Langfuse only (the Collector removes the text for Tempo). The question and the answer
                # become the trace's input and output, and the prompt version becomes a tag you can filter on.
                span.set_attribute("langfuse.trace.name", "AskDocs")
                span.set_attribute("langfuse.trace.tags", [f"prompt-v{prompt['version']}" if prompt else "prompt-builtin"])
                span.set_attribute("langfuse.observation.input", req.question)
            result = build_graph(req.user, req.model, prompt, api_key).invoke({"messages": [*history, HumanMessage(req.question)]})
            if langfuse_api.enabled():
                span.set_attribute("langfuse.observation.output", result["messages"][-1].content)
    except Exception as e:
        # Lab 9: the gateway refused the call: no budget left (422), model not allowed or bad key (401), too many
        # calls (429). That is a decision of the gateway, not a fault in AskDocs: count it as "refused", not "error".
        if isinstance(e, openai.APIStatusError) and e.status_code in (401, 403, 422, 429):
            REQUESTS.labels(status="refused").inc()
            log_event("request", status="refused", duration_ms=round((time.time() - started) * 1000),
                      error=type(e).__name__)
            detail = e.body.get("message") if isinstance(e.body, dict) else str(e)
            return JSONResponse({"error": "refused by the gateway", "detail": detail}, status_code=e.status_code)
        REQUESTS.labels(status="error").inc()
        log_event("request", status="error", duration_ms=round((time.time() - started) * 1000),
                  error=type(e).__name__)
        raise
    finally:
        # Exemplar (Lab 6): keep the trace ID next to this measurement, so Grafana can jump
        # from a point on the latency graph to the trace of that exact question.
        trace_id = current_trace_id()  # also used for the Langfuse score below
        LATENCY.observe(time.time() - started, exemplar={"trace_id": trace_id} if trace_id else None)
    REQUESTS.labels(status="ok").inc()
    messages = result["messages"]

    new = messages[len(history):]
    HISTORY[session] = messages[-MAX_HISTORY:]
    if not req.session_id:
        if FOLLOW_UP_TURNS:
            # Keep only the last FOLLOW_UP_TURNS questions, each with its tool calls and answer.
            starts = [i for i, m in enumerate(messages) if isinstance(m, HumanMessage)]
            HISTORY[session] = messages[starts[-FOLLOW_UP_TURNS]:] if len(starts) > FOLLOW_UP_TURNS else messages
        else:
            HISTORY.pop(session, None)  # one-off question: keep nothing

    ai = [m for m in new if isinstance(m, AIMessage)]
    tokens_in = sum((m.usage_metadata or {}).get("input_tokens", 0) for m in ai)
    tokens_out = sum((m.usage_metadata or {}).get("output_tokens", 0) for m in ai)
    tool_calls = [tc["name"] for m in ai for tc in m.tool_calls]
    for name in tool_calls:
        TOOL_CALLS.labels(tool=name).inc()
    MODEL_CALLS.inc(len(ai))
    # One log line per question (Lab 5). The question and the answer are NOT logged.
    log_event("request", model=req.model or os.environ.get("LLM_MODEL", "small"), status="ok",
              duration_ms=round((time.time() - started) * 1000), tokens_in=tokens_in, tokens_out=tokens_out,
              model_calls=len(ai), tool_calls=len(tool_calls))
    # Lab 8: answer quality for the SLO. Did AskDocs answer, or say the docs do not have the answer?
    if not req.session_id:
        ANSWERS.labels(quality="no_answer" if says_no_answer(messages[-1].content) else "answered").inc()
    # Lab 7: score the answer with a simple automatic eval, and send the score to Langfuse with the trace ID.
    score = cites_doc(messages[-1].content, list(DOCS))
    if score is not None:
        langfuse_api.send_score(trace_id, "cites_doc", score)
    return {
        "answer": messages[-1].content,
        "user": req.user,
        "model_calls": len(ai),
        "tool_calls": tool_calls,
        "tokens_in": tokens_in,
        "tokens_out": tokens_out,
        "seconds": round(time.time() - started, 2),
    }
