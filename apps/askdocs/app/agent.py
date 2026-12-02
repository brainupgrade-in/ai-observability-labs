"""AskDocs agent: a small LangGraph graph with one model node and one tool node."""
import os

from langchain_core.messages import SystemMessage
from langchain_openai import ChatOpenAI
from langgraph.graph import END, START, MessagesState, StateGraph
from langgraph.prebuilt import ToolNode, tools_condition

from .tools import TOOLS

SYSTEM_PROMPT = (
    "You are AskDocs, the help assistant for Nimbus Cloud. "
    "Always use the search_docs tool before you answer. "
    "Answer in 3 sentences or fewer, using only facts from the docs. "
    "If the docs do not have the answer, say so."
)


def _llm(user: str) -> ChatOpenAI:
    # Every call goes through the LiteLLM gateway. The `user` field lets the gateway
    # count tokens per user (used from Section 9).
    return ChatOpenAI(
        base_url=os.environ.get("LLM_BASE_URL", "http://localhost:4000"),
        api_key=os.environ.get("LLM_API_KEY", "sk-lab-master-key"),
        model=os.environ.get("LLM_MODEL", "small"),
        temperature=0,
        timeout=120,
        model_kwargs={"user": user},
    ).bind_tools(TOOLS)


def build_graph(user: str):
    llm = _llm(user)

    def call_model(state: MessagesState):
        return {"messages": [llm.invoke([SystemMessage(SYSTEM_PROMPT), *state["messages"]])]}

    g = StateGraph(MessagesState)
    g.add_node("model", call_model)
    g.add_node("tools", ToolNode(TOOLS))
    g.add_edge(START, "model")
    g.add_conditional_edges("model", tools_condition)  # tool call -> "tools", else -> END
    g.add_edge("tools", "model")
    return g.compile()
