"""The two tools the AskDocs agent can call."""
import os
import random
import re
import time
from contextlib import contextmanager
from pathlib import Path

from langchain_core.tools import tool
from opentelemetry import trace
from opentelemetry.semconv._incubating.attributes import gen_ai_attributes as gen_ai
from opentelemetry.semconv.attributes import error_attributes

from .logs import log_event
from .tracing import tracer

DOCS_DIR = Path(__file__).resolve().parent.parent / "docs"
DOCS = {p.stem: p.read_text() for p in sorted(DOCS_DIR.glob("*.md"))}

# Lab 5: the docs index is "flaky". This share of search_docs calls waits 2 seconds and fails,
# like a search backend that times out. Set in k8s/base/30-askdocs.yaml; 0 turns it off.
TOOL_ERROR_RATE = float(os.environ.get("TOOL_ERROR_RATE", "0"))


def _words(text: str) -> set[str]:
    return set(re.findall(r"[a-z0-9]+", text.lower()))


@contextmanager
def _tool_span(tool_name: str):
    # One span per tool call (Lab 6), named with the OpenTelemetry GenAI conventions: "execute_tool <tool>".
    # No query text and no tool output on the span.
    with tracer.start_as_current_span(f"execute_tool {tool_name}") as span:
        span.set_attribute(gen_ai.GEN_AI_OPERATION_NAME, "execute_tool")
        span.set_attribute(gen_ai.GEN_AI_TOOL_NAME, tool_name)
        span.set_attribute(gen_ai.GEN_AI_TOOL_TYPE, "function")
        yield span


def _log_tool(tool_name: str, started: float, error: str | None) -> None:
    if error:  # mark the tool span as failed, with the reason code (Lab 6)
        span = trace.get_current_span()
        span.set_attribute(error_attributes.ERROR_TYPE, error)
        span.set_status(trace.Status(trace.StatusCode.ERROR, error))
    # One log line per tool call. No query text and no tool output: only facts we can count.
    log_event(
        "tool_call",
        tool=tool_name,
        status="error" if error else "ok",
        duration_ms=round((time.time() - started) * 1000),
        # Lab 5, task 1: add the field "error" here, set to the reason code (index_timeout or unknown_doc).
    )


@tool
def search_docs(query: str) -> str:
    """Search the Nimbus Cloud help docs. Returns the names of the best matching docs with a short preview."""
    with _tool_span("search_docs"):
        started = time.time()
        if random.random() < TOOL_ERROR_RATE:
            time.sleep(2)
            _log_tool("search_docs", started, "index_timeout")
            return "Error: the docs index did not answer in time. Try again."
        q = _words(query)
        scored = sorted(DOCS.items(), key=lambda kv: len(q & _words(kv[1])), reverse=True)
        hits = [(name, text) for name, text in scored[:2] if q & _words(text)]
        _log_tool("search_docs", started, None)
        if not hits:
            return "No matching docs. Available docs: " + ", ".join(DOCS)
        return "\n\n".join(f"[{name}]\n{text[:300]}" for name, text in hits)


@tool
def get_doc(name: str) -> str:
    """Return the full text of one help doc by name, for example 'billing' or 'regions'."""
    with _tool_span("get_doc"):
        started = time.time()
        doc = DOCS.get(name.strip().lower().removesuffix(".md"))
        if doc is None:
            _log_tool("get_doc", started, "unknown_doc")
            return f"No doc named '{name}'. Available docs: " + ", ".join(DOCS)
        _log_tool("get_doc", started, None)
        return doc


TOOLS = [search_docs, get_doc]
