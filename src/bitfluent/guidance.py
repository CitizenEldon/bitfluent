"""Official prompting guidance, read from the installed prompting-guides pack (SPEC §3).

The pack (default ~/.agents/skills/prompting-guides, maintained by the separate prompting-guides
tool) holds the labs' pages verbatim plus index.json. This module only reads it: it picks the pages
for a target and wraps them, unabridged, for the rewrite prompt. A target whose lab publishes no
guidance gets none: the rewrite instructions are used alone and the gap is recorded.
"""

import json
import re
from dataclasses import dataclass, field, replace
from pathlib import Path

from .targets import MODEL_NAMES, Target

DEFAULT_PACK = Path.home() / ".agents" / "skills" / "prompting-guides"
# Kinds a rewrite of a typed prompt can use; effort, video and audio pages are left out, and image
# pages are used only for image models (FLUX).
REWRITE_KINDS = {"general", "model", "chat-app", "agent-env"}
IMAGE_LABS = {"bfl"}  # labs whose targets are image models: their image pages are the guidance


class Pack:
    """The installed guidance pack. Re-reads index.json when the watcher has updated it."""

    def __init__(self, root: Path | str | None = None, core: dict[str, list[str]] | None = None,
                 exclude: list[str] | None = None):
        self.root = Path(root).expanduser() if root else DEFAULT_PACK
        self.core = core or {}  # lab -> slugs always included for that lab
        self.exclude = [re.compile(rx) for rx in (exclude or [])]
        self._mtime = 0.0
        self._index: dict = {}

    @property
    def index(self) -> dict:
        path = self.root / "index.json"
        try:
            mtime = path.stat().st_mtime
        except FileNotFoundError:
            raise RuntimeError(f"no guidance pack at {self.root}; install prompting-guides") from None
        if mtime != self._mtime:
            self._index, self._mtime = json.loads(path.read_text()), mtime
        return self._index

    @property
    def version(self) -> float:
        _ = self.index
        return self._mtime

    def aliases(self) -> dict[str, str]:
        return {k: v["value"] for k, v in self.index.get("aliases", {}).items()}

    def pages_for(self, target: Target) -> list[dict]:
        core = set(self.core.get(target.lab, []))
        out = []
        for p in self.index.get("pages", []):
            kinds = REWRITE_KINDS | ({"image"} if target.lab in IMAGE_LABS else set())
            if p["lab"] != target.lab or any(rx.search(p["slug"]) for rx in self.exclude):
                continue
            if p["slug"] not in core and p["kind"] not in kinds:
                continue  # a page listed in `core` is used whatever its kind
            model_match = bool(target.model_key) and target.model_key in p["models"]
            surface_match = bool(target.surface_tag) and target.surface_tag in p["surfaces"]
            if p["slug"] in core:
                pass
            elif p["models"] and not model_match:
                continue
            elif p["surfaces"] and not surface_match:
                continue
            elif not p["models"] and not p["surfaces"]:
                continue  # other lab-wide pages are only used when listed in `core`
            out.append(p)
        return out


def apply_aliases(target: Target, pack: Pack) -> Target:
    """Resolve "@alias" model keys (ChatGPT "Latest", Gemini "Auto") to the model the pack names."""
    if not target.model_key.startswith("@"):
        return target
    model_id = pack.aliases().get(target.model_key[1:], "")
    if not model_id:
        return replace(target, model_key="")
    return replace(target, model_key=model_id, model=MODEL_NAMES.get(model_id, model_id))


@dataclass
class Guidance:
    text: str  # the pages for the rewrite prompt; "" when there are none
    sources: list[str] = field(default_factory=list)  # the pack files used
    gap: str = ""  # why guidance is missing or incomplete; "" when it is complete


def assemble(target: Target, pack: Pack) -> Guidance:
    """Concatenate the target's pages, unabridged, each in a <document> wrapper."""
    docs, sources, missing = [], [], []
    for page in pack.pages_for(target):
        path = pack.root / page["file"]
        if not path.exists():
            missing.append(page["file"])
            continue
        sources.append(page["file"])
        docs.append(f'<document title="{page["title"]}" source="{page["url"]}">\n{path.read_text().strip()}\n</document>')
    if missing:
        gap = f"guidance pack incomplete: {', '.join(missing)} not installed"
    elif not docs:
        gap = f"no official prompting guidance for {target.lab or 'this app'}"
    else:
        gap = ""
    return Guidance("\n\n".join(docs), sources, gap)


def from_config(cfg: dict) -> Pack:
    g = cfg.get("guidance", {})
    return Pack(g.get("pack"), g.get("core", {}), g.get("exclude", []))
