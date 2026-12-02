"""The two tools the AskDocs agent can call."""
import re
from pathlib import Path

from langchain_core.tools import tool

DOCS_DIR = Path(__file__).resolve().parent.parent / "docs"
DOCS = {p.stem: p.read_text() for p in sorted(DOCS_DIR.glob("*.md"))}


def _words(text: str) -> set[str]:
    return set(re.findall(r"[a-z0-9]+", text.lower()))


@tool
def search_docs(query: str) -> str:
    """Search the Nimbus Cloud help docs. Returns the names of the best matching docs with a short preview."""
    q = _words(query)
    scored = sorted(DOCS.items(), key=lambda kv: len(q & _words(kv[1])), reverse=True)
    hits = [(name, text) for name, text in scored[:2] if q & _words(text)]
    if not hits:
        return "No matching docs. Available docs: " + ", ".join(DOCS)
    return "\n\n".join(f"[{name}]\n{text[:300]}" for name, text in hits)


@tool
def get_doc(name: str) -> str:
    """Return the full text of one help doc by name, for example 'billing' or 'regions'."""
    doc = DOCS.get(name.strip().lower().removesuffix(".md"))
    if doc is None:
        return f"No doc named '{name}'. Available docs: " + ", ".join(DOCS)
    return doc


TOOLS = [search_docs, get_doc]
