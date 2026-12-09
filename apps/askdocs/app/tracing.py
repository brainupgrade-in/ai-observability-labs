"""Traces for AskDocs with OpenTelemetry (Lab 6).

The SDK reads its settings from standard environment variables (k8s/base/30-askdocs.yaml):
  OTEL_SERVICE_NAME            the service name on every span: askdocs
  OTEL_EXPORTER_OTLP_ENDPOINT  where to send the spans: the OpenTelemetry Collector
  OTEL_SDK_DISABLED            "true" turns tracing off. It stays off until Lab 6 (make tracing).

Two kinds of spans:
- Automatic spans from instrumentation libraries: one for each HTTP request AskDocs receives (FastAPI),
  and one for each HTTP call it makes to the gateway (httpx2, the HTTP client of the openai package).
- Our own spans in agent.py, main.py and tools.py: the agent run, each graph step, model call and tool call.
"""
import os

from opentelemetry import trace
from opentelemetry.exporter.otlp.proto.http.trace_exporter import OTLPSpanExporter
from opentelemetry.instrumentation.fastapi import FastAPIInstrumentor
from opentelemetry.instrumentation.httpx import HTTPX2ClientInstrumentor
from opentelemetry.sdk.trace import TracerProvider
from opentelemetry.sdk.trace.export import BatchSpanProcessor

# Our code creates spans with this tracer. It does nothing until setup_tracing() has run.
tracer = trace.get_tracer("askdocs")


def setup_tracing(app) -> None:
    if os.environ.get("OTEL_SDK_DISABLED", "").lower() == "true":
        return
    provider = TracerProvider()  # adds service.name from OTEL_SERVICE_NAME
    # Collect finished spans in memory and send them in batches, every few seconds.
    provider.add_span_processor(BatchSpanProcessor(OTLPSpanExporter()))
    trace.set_tracer_provider(provider)

    # Auto-instrumentation: 2 lines, no other code changes.
    # Skip health checks and Prometheus scrapes, and the small "receive"/"send" spans inside each request.
    FastAPIInstrumentor.instrument_app(app, excluded_urls="healthz,metrics", exclude_spans=["receive", "send"])
    HTTPX2ClientInstrumentor().instrument()


def current_trace_id() -> str | None:
    """The trace ID of the current request as 32 hex characters, or None when tracing is off."""
    ctx = trace.get_current_span().get_span_context()
    return format(ctx.trace_id, "032x") if ctx.is_valid else None
