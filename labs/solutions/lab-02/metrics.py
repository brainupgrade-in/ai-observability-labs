"""Prometheus metrics for AskDocs.

Labels: keep them few and fixed. Never use the question, the answer or a user ID as a label.
Each new label value creates a new time series in Prometheus (Lecture 2.5).
"""
from prometheus_client import Counter, Histogram

REQUESTS = Counter(
    "askdocs_requests",  # exported as askdocs_requests_total
    "Questions answered by AskDocs.",
    ["status"],  # ok | error
)

LATENCY = Histogram(
    "askdocs_request_duration_seconds",
    "Time to answer one question, from request to response.",
    buckets=[1, 2, 5, 10, 15, 20, 30, 45, 60, 90, 120],
)

TOOL_CALLS = Counter(
    "askdocs_tool_calls",
    "Tool calls made by the agent.",
    ["tool"],  # only 2 possible values, so this label is safe
)

MODEL_CALLS = Counter(
    "askdocs_model_calls",
    "Calls from the agent to the model, through the gateway.",
)
