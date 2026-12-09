"""AskDocs agent: a small LangGraph graph with one model node and one tool node."""
import json
import os
import time

from langchain_core.messages import SystemMessage, convert_to_openai_messages
from langchain_openai import ChatOpenAI
from langgraph.graph import END, START, MessagesState, StateGraph
from langgraph.prebuilt import ToolNode, tools_condition
from opentelemetry.semconv._incubating.attributes import gen_ai_attributes as gen_ai
from opentelemetry.semconv.attributes import error_attributes, server_attributes
from opentelemetry.trace import SpanKind, Status, StatusCode

from . import langfuse_api
from .logs import log_event
from .tools import TOOLS
from .tracing import tracer

SYSTEM_PROMPT = (
    "You are AskDocs, the help assistant for Nimbus Cloud. "
    "Always use the search_docs tool before you answer. "
    "Answer in 3 sentences or fewer, using only facts from the docs. "
    "If the docs do not have the answer, say so."
)


def app_key() -> str:
    """AskDocs' own gateway key (Lab 9): the key "app-askdocs" from the Secret gateway-keys, mounted as a file.
    Before Lab 9 there is no such file, so AskDocs uses LLM_API_KEY (the master key)."""
    try:
        with open("/etc/gateway-keys/askdocs") as f:
            return f.read().strip()
    except OSError:
        return os.environ.get("LLM_API_KEY", "sk-lab-master-key")


def _llm(user: str, model: str | None = None, api_key: str | None = None) -> ChatOpenAI:
    # Every call goes through the LiteLLM gateway. The `user` field lets the gateway
    # count tokens per user (used from Section 9). `model` is a model name on the gateway.
    # `api_key` (Lab 9): the caller's own gateway key, if it sent one. Else AskDocs' own key.
    return ChatOpenAI(
        base_url=os.environ.get("LLM_BASE_URL", "http://localhost:4000"),
        api_key=api_key or app_key(),
        model=model or os.environ.get("LLM_MODEL", "small"),
        temperature=0,
        # At most 512 output tokens per call (answers are 3 sentences, about 100 tokens). A cap also helps the gateway
        # budgets of Lab 9: before each call the gateway sets aside the most the call can cost. Without a cap it
        # assumes 16,384 output tokens, and a small budget refuses every call.
        max_tokens=512,
        timeout=120,
        model_kwargs={"user": user},
    ).bind_tools(TOOLS)


def _text(messages) -> str:
    """Messages as JSON text, the way Langfuse shows them (Lab 7)."""
    return json.dumps(convert_to_openai_messages(messages), ensure_ascii=False)


def build_graph(user: str, model: str | None = None, prompt: dict | None = None, api_key: str | None = None):
    llm = _llm(user, model, api_key)
    model_name = model or os.environ.get("LLM_MODEL", "small")
    # The system prompt: a version from Langfuse prompt management (Lab 7), or the built-in one.
    system_prompt = prompt["prompt"] if prompt else SYSTEM_PROMPT

    def call_model(state: MessagesState):
        # One span per model call (Lab 6), named and labelled with the OpenTelemetry GenAI conventions:
        # span name "chat <model>", attributes gen_ai.*. Never the prompt or the answer.
        with tracer.start_as_current_span(f"chat {model_name}", kind=SpanKind.CLIENT) as span:
            span.set_attribute(gen_ai.GEN_AI_OPERATION_NAME, "chat")
            span.set_attribute(gen_ai.GEN_AI_PROVIDER_NAME, "openai")  # the gateway speaks the OpenAI API
            span.set_attribute(gen_ai.GEN_AI_REQUEST_MODEL, model_name)
            span.set_attribute(gen_ai.GEN_AI_REQUEST_TEMPERATURE, 0.0)
            span.set_attribute(server_attributes.SERVER_ADDRESS, "litellm")
            span.set_attribute(server_attributes.SERVER_PORT, 4000)
            messages = [SystemMessage(system_prompt), *state["messages"]]
            if prompt:  # Lab 7: link this model call to its prompt version in Langfuse
                span.set_attribute("langfuse.observation.prompt.name", prompt["name"])
                span.set_attribute("langfuse.observation.prompt.version", prompt["version"])
            if langfuse_api.enabled():  # Lab 7: the full prompt, for Langfuse only (the Collector removes it for Tempo)
                span.set_attribute("langfuse.observation.input", _text(messages))
            # One log line per model call (Lab 5): model, tokens and time. Never the prompt or the answer.
            started = time.time()
            try:
                reply = llm.invoke(messages)
            except Exception as e:
                span.set_attribute(error_attributes.ERROR_TYPE, type(e).__name__)
                span.set_status(Status(StatusCode.ERROR, type(e).__name__))
                log_event("model_call", model=model_name, status="error",
                          duration_ms=round((time.time() - started) * 1000), error=type(e).__name__)
                raise
            usage = reply.usage_metadata or {}
            meta = reply.response_metadata or {}
            span.set_attribute(gen_ai.GEN_AI_RESPONSE_MODEL, meta.get("model_name", ""))
            span.set_attribute(gen_ai.GEN_AI_RESPONSE_ID, meta.get("id", ""))  # the id from the gateway, e.g. chatcmpl-...
            span.set_attribute(gen_ai.GEN_AI_RESPONSE_FINISH_REASONS, [meta.get("finish_reason", "")])
            if langfuse_api.enabled():  # Lab 7: the answer or the tool request, for Langfuse only
                span.set_attribute("langfuse.observation.output", _text(reply))
            # Lab 6, task 1: the token counts, as reported by the gateway.
            span.set_attribute(gen_ai.GEN_AI_USAGE_INPUT_TOKENS, usage.get("input_tokens", 0))
            span.set_attribute(gen_ai.GEN_AI_USAGE_OUTPUT_TOKENS, usage.get("output_tokens", 0))
            log_event("model_call", model=model_name, status="ok",
                      duration_ms=round((time.time() - started) * 1000),
                      tokens_in=usage.get("input_tokens", 0), tokens_out=usage.get("output_tokens", 0),
                      tool_calls=len(reply.tool_calls))
            return {"messages": [reply]}

    tool_node = ToolNode(TOOLS)

    def call_tools(state: MessagesState):
        return tool_node.invoke(state)

    def step(name: str, fn):
        # One span per graph step (Lab 6), so the trace shows the agent loop: model, tools, model...
        def run(state: MessagesState):
            with tracer.start_as_current_span(f"step {name}") as span:
                span.set_attribute("langgraph.node", name)
                result = fn(state)
                if name == "tools" and langfuse_api.enabled():
                    # Lab 7: what the model asked the tools, and what they returned, for Langfuse only.
                    span.set_attribute("langfuse.observation.input", json.dumps(state["messages"][-1].tool_calls))
                    span.set_attribute("langfuse.observation.output", _text(result["messages"]))
                return result
        return run

    g = StateGraph(MessagesState)
    g.add_node("model", step("model", call_model))
    g.add_node("tools", step("tools", call_tools))
    g.add_edge(START, "model")
    g.add_conditional_edges("model", tools_condition)  # tool call -> "tools", else -> END
    g.add_edge("tools", "model")
    return g.compile()
