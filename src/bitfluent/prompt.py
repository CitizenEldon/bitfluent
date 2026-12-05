"""Build the rewriter prompt (SPEC §3–4) and check its output."""

import hashlib
import re
from dataclasses import dataclass

from . import paths
from .targets import Target

CORE_FILE = paths.PROMPTS / "rewrite_core.md"
IMAGE_CORE_FILE = paths.PROMPTS / "rewrite_image.md"  # image models (FLUX)
NO_GUIDANCE = "The lab publishes no prompting guidance for this target. Follow only the instructions below."
_REWRITE = re.compile(r"<rewrite>(.*?)</rewrite>", re.S)
_ANSWER_OPENERS = re.compile(
    r"^(sure|certainly|of course|absolutely|great question|here'?s|here is|i'?d be happy|i can help)\b",
    re.I,
)


class RewriteRejected(Exception):
    """The model's output can't be pasted; the user's text stays unchanged."""


@dataclass
class Prompt:
    system: str  # stable prefix: guidance + rewrite core (cached)
    user: str  # volatile: context + draft
    cache_key: str


def core_text(target: Target, template: str | None = None) -> str:
    from .guidance import IMAGE_LABS

    core = IMAGE_CORE_FILE if target.lab in IMAGE_LABS else CORE_FILE
    text = template if template is not None else core.read_text()
    return text.replace("{target_model}", target.model).replace("{surface}", target.surface).strip()


def build(target: Target, guidance: str, draft: str, context: str = "", template: str | None = None) -> Prompt:
    # Long reference documents first, instructions after them (Anthropic long-context advice);
    # the whole system text is identical for every rewrite to the same target, so it caches.
    # Without official guidance for the target, the rewrite instructions stand alone: the block
    # they refer to says so, so they never point at something that isn't there.
    guidance = guidance.strip() or NO_GUIDANCE
    system = f"<guidance>\n{guidance}\n</guidance>\n\n{core_text(target, template)}"
    parts = []
    if context.strip():
        parts.append(f"<context>\n{context.strip()}\n</context>")
    parts.append(f"<draft>\n{draft.strip()}\n</draft>")
    # One cache key per target and surface; OpenAI limits prompt_cache_key to 64 characters.
    raw = f"{target.lab}:{target.model_key or target.model}:{target.surface}"
    key = f"bitfluent-{hashlib.sha256(raw.encode()).hexdigest()[:24]}"
    return Prompt(system=system, user="\n\n".join(parts), cache_key=key)


def extract(output: str, draft: str) -> str:
    """Return the rewrite, or raise RewriteRejected if it isn't safe to paste."""
    matches = _REWRITE.findall(output or "")
    if not matches:
        raise RewriteRejected("the model didn't return a rewrite")
    text = matches[-1].strip()
    if not text:
        raise RewriteRejected("the rewrite was empty")
    if _ANSWER_OPENERS.match(text) and not _ANSWER_OPENERS.match(draft.strip()):
        raise RewriteRejected("the model answered the draft instead of rewriting it")
    # A rewrite much longer than a short draft is almost always an answer, not an edit.
    if len(text) > 3 * len(draft) + 600:
        raise RewriteRejected("the output is far longer than the draft; it looks like an answer")
    return text
