"""Official prompting guidance, read from the installed prompting-guides pack (SPEC §3).

The pack (default ~/.agents/skills/prompting-guides, maintained by the separate prompting-guides
tool) keeps, under views/rewrite/, the passages of the labs' pages that bear on wording a typed
request, in the lab's own words: a file per lab, per model and per environment. This module only
reads them. A target gets three files in a fixed order: its lab's general file, its model's file
and the file of the product it is typed into. When the pack holds no such passage for a target, the
rewrite instructions are used alone and the gap is recorded. A pack without views/rewrite/ is an
error: it was written by an older prompting-guides.
"""

import json
import re
from dataclasses import dataclass, field, replace
from pathlib import Path

from .targets import Catalogue, Target, catalogue

DEFAULT_PACK = Path.home() / ".agents" / "skills" / "prompting-guides"
IMAGE_LABS = {"bfl"}  # labs whose targets are image models: their image-prompt file is the general file
EFFORT_ORDER = ["none", "minimal", "low", "medium", "high", "xhigh", "max"]
VIEW = "rewrite"  # the pack's reading files for rewriting a typed request
_PASSAGE = re.compile(r"<passage ([^>]*)>\n.*?\n</passage>\n*", re.DOTALL)
_MODELS = re.compile(r'\bmodels="([^"]*)"')


class Pack:
    """The installed guidance pack. Re-reads its indexes when the watcher has updated them."""

    def __init__(self, root: Path | str | None = None):
        self.root = Path(root).expanduser() if root else DEFAULT_PACK
        self._mtime = 0.0
        self._index: dict = {}
        self._views_mtime = 0.0
        self._views: dict = {}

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
    def views(self) -> dict:
        """The pack's list of reading files; {} for a pack written before it had any."""
        path = self.root / "views" / "index.json"
        try:
            mtime = path.stat().st_mtime
        except FileNotFoundError:
            return {}
        if mtime != self._views_mtime:
            self._views, self._views_mtime = json.loads(path.read_text()), mtime
        return self._views

    @property
    def version(self) -> tuple[float, float]:
        _ = self.index, self.views
        return self._mtime, self._views_mtime

    def aliases(self) -> dict[str, dict]:
        """Product aliases ("chatgpt-latest") and the model each stands for; {} when no pack is installed."""
        try:
            return self.index.get("aliases", {})
        except RuntimeError:
            return {}

    def models(self) -> list[dict]:
        """The pack's model catalogue; [] when no pack is installed."""
        try:
            return self.index.get("models", [])
        except RuntimeError:
            return []

    def model(self, model_key: str) -> dict | None:
        """The catalogue entry for a model id or one of its aliases."""
        return next((m for m in self.models() if model_key == m["id"] or model_key in m.get("aliases", [])), None)

    def efforts(self, model_key: str) -> tuple[list[str], str]:
        """(levels, default) for a model called through its API, from the pack's effort table:
        a statement with no condition first, then one that names an API. ([], "") when the table
        has none (a level the model rejects would fail every rewrite)."""
        key = self.model_id(model_key)
        rows = [r for r in self.views.get("effort", []) if r.get("model") == key and not r.get("environment")]
        plain = [r for r in rows if not r.get("condition")]
        api = [r for r in rows if re.search(r"\b(api|responses)\b", r.get("condition", ""), re.IGNORECASE)]
        ranked = plain + api
        levels = next((r["levels"] for r in ranked if r.get("levels")), [])
        levels = sorted({v.lower().strip(" .`") for v in levels}, key=lambda v: (EFFORT_ORDER + [v]).index(v))
        default = next(
            (r.get("default") or r.get("recommended") for r in ranked if r.get("default") or r.get("recommended")), ""
        )
        default = default.lower().strip(" .`")
        if levels and default not in levels:
            default = "medium" if "medium" in levels else levels[0]
        return levels, default if levels else ""

    def model_id(self, model_key: str) -> str:
        """The pack's id for a model key ("claude-mythos-5-2" is filed under "claude-fable-5-2")."""
        return self.views.get("aliases", {}).get(re.sub(r"[^a-z0-9]", "", model_key.lower()), model_key)

    def files_for(self, target: Target) -> list[tuple[str, list[str]]]:
        """(reading file, its parts as pack paths) for a target, in reading order: the lab's
        general file (for an image lab, its image-prompt file), the model's file, and the file of
        the environment, which belongs to the lab that runs it whatever model is used there."""
        views = self.views
        wanted = [f"{target.lab}/media/image.md" if target.lab in IMAGE_LABS else f"{target.lab}/general.md"]
        if target.model_key:
            wanted.append(f"{target.lab}/models/{self.model_id(target.model_key)}.md")
        environment = views.get("environments", {}).get(target.surface_tag)
        if environment:
            wanted.append(f"{environment['lab']}/environments/{target.surface_tag}.md")
        found = []
        for rel in wanted:
            entry = views.get("files", {}).get(f"{VIEW}/{rel}")
            if entry:
                found.append((rel, [f"views/{VIEW}/{part}" for part in entry["parts"]]))
        return found


def apply_aliases(target: Target, pack: Pack, models: Catalogue | None = None) -> Target:
    """Resolve "@alias" model keys (ChatGPT "Latest", Gemini "Auto") to the model the pack names."""
    if not target.model_key.startswith("@"):
        return target
    entry = pack.aliases().get(target.model_key[1:], {})
    if entry.get("routed"):  # the product picks the model for each request: no model's file applies
        return replace(target, model_key="", model=entry.get("description") or target.model)
    model_id = entry.get("value", "")
    if not model_id:
        return replace(target, model_key="")
    return replace(target, model_key=model_id, model=(models or catalogue()).names.get(model_id, model_id))


@dataclass
class Guidance:
    text: str  # the reading files for the rewrite prompt; "" when there are none
    sources: list[str] = field(default_factory=list)  # the pack files used
    gap: str = ""  # why guidance is missing or incomplete; "" when it is complete


def for_model(text: str, model_id: str) -> str:
    """A reading file without the passages marked for other models."""

    def keep(match: re.Match) -> str:
        models = _MODELS.search(match.group(1))
        return match.group(0) if not models or model_id in models.group(1).split(",") else ""

    return _PASSAGE.sub(keep, text)


def assemble(target: Target, pack: Pack) -> Guidance:
    """Concatenate the target's reading files, unabridged, in their fixed order."""
    _ = pack.index  # raises when there is no pack at all
    if not any(name.startswith(f"{VIEW}/") for name in pack.views.get("files", {})):
        raise RuntimeError(
            f"the guidance pack at {pack.root} has no views/{VIEW} files yet: Bitfluent "
            "updates its own pack when it starts; a pack kept by prompting-guides needs that tool updated"
        )
    texts, sources, missing = [], [], []
    for rel, parts in pack.files_for(target):
        for part in parts:
            path = pack.root / part
            if not path.exists():
                missing.append(part)
                continue
            text = path.read_text().strip()
            if target.model_key:  # with no known model, every passage stays, marked as the lab marked it
                text = for_model(text, pack.model_id(target.model_key)).strip()
            if "<passage " not in text:
                continue  # every passage in this part is for another model
            sources.append(part)
            texts.append(text)
    if missing:
        raise RuntimeError(f"guidance pack incomplete: {', '.join(missing)} not installed")
    gap = "" if texts else f"the guidance pack holds no rewrite guidance for {target.lab or 'this app'}"
    return Guidance("\n\n".join(texts), sources, gap)


def from_config(cfg: dict) -> Pack:
    return Pack(cfg.get("guidance", {}).get("pack"))
