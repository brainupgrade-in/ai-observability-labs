"""Simple automatic evals for AskDocs answers (Lab 7).

An eval is a check that gives an answer a score. These are plain code checks: fast, free and the same
every time. main.py runs them after each answer and sends the result to Langfuse as a score.
says_no_answer() also feeds a Prometheus counter, for the answer quality SLO (Lab 8).
"""


def cites_doc(answer: str, doc_names: list[str]) -> int | None:
    """Does the answer name the doc it used, in square brackets, such as "[billing]"?
    Return 1 if it does, 0 if it does not. Return None to send no score."""
    # Lab 7, task 1: return 1 if the answer contains one of the doc names in square brackets,
    # for example "[billing]" or "[api-limits]". Otherwise return 0.
    # doc_names holds the names without brackets: ["api-limits", "billing", "regions", "support"].
    return None


# Phrases the model uses when it gives up: "I couldn't find the answer", "the docs do not specify"...
NO_ANSWER_PHRASES = (
    "not find", "couldn't find", "unable to find", "no matching docs", "do not have", "don't have",
    "does not have", "doesn't have", "does not specify", "doesn't specify", "did not provide", "no information",
)


def says_no_answer(answer: str) -> bool:
    """Does the answer say that the docs do not have the answer? (Lab 8)
    Every question the simulated users ask IS answered in the docs, so this counts as a bad answer."""
    text = answer.lower().replace("\u2019", "'")
    return any(phrase in text for phrase in NO_ANSWER_PHRASES)
