"""Work out which lab and model a prompt is going to, from where the user typed it (SPEC §2)."""

import json
import re
from dataclasses import asdict, dataclass
from pathlib import Path
from urllib.parse import urlparse


@dataclass
class Surface:
    bundle_id: str = ""
    app_name: str = ""
    url: str = ""
    terminal_process: str = ""  # agent CLI on the front terminal tab, e.g. "claude"
    app_mode: str = ""  # "codex" (ChatGPT app's Codex mode) or "code" (Claude app's Code tab)


@dataclass
class Target:
    lab: str  # anthropic | openai | google | xai | meta | qwen | moonshot | zai | deepseek | minimax | other
    model: str  # display name used in the rewrite core, e.g. "Claude Opus 5.5"
    model_key: str  # model id as the guidance pack names it, e.g. "claude-opus-5-5"; "@alias"; or ""
    surface: str  # human description, e.g. "the Claude desktop app"
    surface_tag: str = ""  # chatgpt, codex, claude-code, antigravity, gemini-app, ... (guidance "surfaces")
    source: str = ""  # how the model was found: label, configured, chosen (by the user), or default

    def to_dict(self) -> dict:
        return asdict(self)


# Display names for model ids, beside those of the registry (registry.py), which has newer models and
# wins where both name one. "@name" ids are product aliases (ChatGPT "Latest", Gemini "Auto") that
# the guidance pack resolves from the labs' own help pages; see guidance.apply_aliases.
MODEL_NAMES = {
    "claude-opus-5-5": "Claude Opus 5.5",
    "claude-sonnet-5-5": "Claude Sonnet 5.5",
    "claude-haiku-5-5": "Claude Haiku 5.5",
    "claude-fable-5-2": "Claude Fable 5.2",
    "claude-mythos-5-2": "Claude Mythos 5.2",
    "gpt-6.3-astra": "GPT-6.3 Astra",
    "gpt-6.2-astra": "GPT-6.2 Astra",
    "gpt-6.2-sol": "GPT-6.2 Sol",
    "gpt-6-astra": "GPT-6 Astra",
    "gpt-6-sol": "GPT-6 Sol",
    "gpt-6-luna": "GPT-6 Luna",
    "gpt-6.1-sol": "GPT-6.1 Sol",
    "gpt-6.1-terra": "GPT-6.1 Terra",
    "gpt-5.6-sol": "GPT-5.6 Sol",
    "gpt-5.6-luna": "GPT-5.6 Luna",
    "gemini-4-carbon": "Gemini 4 Carbon",
    "gemini-4-neon": "Gemini 4 Neon",
    "gemini-4-argon": "Gemini 4 Argon",
    "gemini-helium": "Gemini Helium",
    "gemini-4-hydrogen": "Gemini 4 Hydrogen",
    "gemini-3.8-flash": "Gemini 3.8 Flash",
    "grok-4.7": "Grok 4.7",
    "muse-wonder": "Muse Wonder",
    "muse-spark": "Muse Spark 1.3",
    "qwen4-max": "Qwen4 Max",
    "kimi-k3.1-pro": "Kimi K3.1 Pro",
    "glm-5.3": "GLM-5.3",
    "glm-5.4": "GLM-5.4",
    "deepseek-flash": "DeepSeek V4.1 Flash",
    "MiniMax-M3.1-Flash": "MiniMax M3.1 Flash",
    "flux-3-image": "FLUX 3 Image",
    "flux-2-max": "FLUX.2 [max]",
    "flux-2-pro": "FLUX.2 [pro]",
    "flux-2-flex": "FLUX.2 [flex]",
    "flux-2-klein": "FLUX.2 [klein]",
    "flux-1-kontext": "FLUX.1 Kontext",
}

# Default target when no picker label is readable: by surface tag first, then by lab.
# A model the user has configured for a terminal agent wins over these (configured_model()).
DEFAULT_BY_TAG = {
    "chatgpt": "@chatgpt-latest",  # ChatGPT Chat "Latest" (help.openai.com 20001354)
    "chatgpt-work": "gpt-6.2-sol",
    "codex": "gpt-6.2-sol",
    "gemini-app": "@gemini-app-auto",  # Gemini app "Auto" (support.google.com/gemini 18648722)
    "antigravity": "gemini-4-neon",
    "gemini-cli": "gemini-4-neon",
}
DEFAULT_BY_LAB = {
    "anthropic": ("Claude Opus 5.5", "claude-opus-5-5"),
    "openai": ("GPT-6.2 Sol", "gpt-6.2-sol"),
    "google": ("Gemini 4 Neon", "gemini-4-neon"),
    # Consumer chat sites whose default model isn't documented: the lab's general guidance only.
    "xai": ("Grok", ""),
    "meta": ("Meta AI", ""),
    "qwen": ("Qwen", ""),
    "moonshot": ("Kimi", ""),
    "zai": ("GLM", ""),
    "deepseek": ("DeepSeek", ""),
    "minimax": ("MiniMax", ""),
    "bfl": ("FLUX", ""),  # image models: rewrites use prompts/rewrite_image.md
    "other": ("an AI assistant", ""),
}

AGENT = "a coding agent that can read and change the user's files"

# bundle id -> (lab, description, surface tag)
APPS = {
    "com.anthropic.claudefordesktop": ("anthropic", "the Claude desktop app", "claude-app"),
    "com.openai.codex": ("openai", "the ChatGPT desktop app", "chatgpt"),
    "com.openai.chat": ("openai", "the ChatGPT desktop app", "chatgpt"),
    "com.google.antigravity": ("google", f"Google Antigravity ({AGENT})", "antigravity"),
    # Grok Build is the Cursor app renamed; its picker offers several labs' models (MULTI_LAB).
    "com.todesktop.230313mzl4w4u92": ("xai", f"the Grok Build desktop app ({AGENT})", "grok-build"),
    "com.anysphere.sand": ("xai", "the Grok Bot desktop app", "grok-bot"),
}
# Places a rewriter rule can be limited to (Settings › Rewriter): surface tags, each covering the app,
# its web chat and its terminal agent where there are several.
PLACES = {
    "claude-app": "Claude",
    "claude-code": "Claude Code",
    "chatgpt": "ChatGPT",
    "codex": "Codex",
    "gemini-app": "Gemini",
    "antigravity": "Antigravity",
    "gemini-cli": "Gemini CLI",
    "grok-build": "Grok Build",
    "grok-bot": "Grok Bot",
    "muse-code": "Muse Code",
    "qwen-code": "Qwen Code",
    "opencode": "OpenCode",
    "hermes": "Hermes",
}
# Surfaces that run models from several labs: a picker label or model id from any lab decides it.
MULTI_LAB = {"antigravity", "grok-build", "hermes", "opencode"}

HOSTS = {
    "claude.ai": ("anthropic", "claude.ai in a web browser", "claude-app"),
    "chatgpt.com": ("openai", "chatgpt.com in a web browser", "chatgpt"),
    "chat.openai.com": ("openai", "chatgpt.com in a web browser", "chatgpt"),
    "gemini.google.com": ("google", "the Gemini web app", "gemini-app"),
    "aistudio.google.com": ("google", "Google AI Studio in a web browser", "api"),
    "grok.com": ("xai", "grok.com in a web browser", "chat"),
    "meta.ai": ("meta", "meta.ai in a web browser", "chat"),
    "chat.qwen.ai": ("qwen", "Qwen Chat in a web browser", "chat"),
    # Black Forest Labs' playgrounds (the Dev Playground lives on the dashboard): image generation.
    "dashboard.bfl.ai": ("bfl", "the FLUX Playground in a web browser, which generates images", "flux-playground"),
    "playground.bfl.ai": ("bfl", "the FLUX Playground in a web browser, which generates images", "flux-playground"),
    "kimi.com": ("moonshot", "Kimi in a web browser", "chat"),
    "chat.z.ai": ("zai", "Z.ai Chat in a web browser", "chat"),
    "chat.deepseek.com": ("deepseek", "DeepSeek Chat in a web browser", "chat"),
    "agent.minimax.io": ("minimax", "MiniMax Agent in a web browser", "chat"),
}

TERMINAL_AGENTS = {
    "claude": ("anthropic", f"Claude Code in a terminal ({AGENT})", "claude-code"),
    "codex": ("openai", f"the Codex CLI in a terminal ({AGENT})", "codex"),
    "agy": ("google", f"the Antigravity CLI (agy) in a terminal ({AGENT})", "antigravity"),
    "gemini": ("google", f"the Gemini CLI in a terminal ({AGENT})", "gemini-cli"),
    "grok": ("xai", f"Grok Build in a terminal ({AGENT})", "grok-build"),
    "muse": ("meta", f"Muse Code in a terminal ({AGENT})", "muse-code"),
    "qwen": ("qwen", f"Qwen Code in a terminal ({AGENT})", "qwen-code"),
    # OpenCode runs models from any provider; its configured model decides the lab.
    "opencode": ("other", f"OpenCode in a terminal ({AGENT})", "opencode"),
    # Hermes runs models from any provider; the app reads its model id from the screen.
    "hermes": ("other", f"the Hermes agent in a terminal ({AGENT})", "hermes"),
}
APP_MODES = {
    ("com.openai.codex", "codex"): (f"Codex in the ChatGPT desktop app ({AGENT})", "codex"),
    ("com.anthropic.claudefordesktop", "code"): (f"Claude Code in the Claude desktop app ({AGENT})", "claude-code"),
}

# Picker labels -> model id, for what the catalogue's names don't cover (model_from_label). Matched
# case-insensitively, first match wins.
ANTHROPIC_LABELS = [
    (r"opus\s*5\.5", "claude-opus-5-5"),
    (r"sonnet\s*5\.5", "claude-sonnet-5-5"),
    (r"haiku\s*5\.5", "claude-haiku-5-5"),
    (r"fable\s*5\.2", "claude-fable-5-2"),
    (r"mythos\s*5\.2", "claude-mythos-5-2"),
    (r"\bopus\b", "claude-opus-5-5"),
    (r"\bsonnet\b", "claude-sonnet-5-5"),
    (r"\bhaiku\b", "claude-haiku-5-5"),
    (r"\bfable\b", "claude-fable-5-2"),
]
OPENAI_LABELS = [
    # Work and Codex can show both Astra versions. Chat's unqualified GPT-6.2 is Sol.
    (r"gpt-?6\.3\b|\b6\.3[ -]*astra\b|\bastra 6\.3\b", "gpt-6.3-astra"),
    (r"(?:gpt-?|\b)6\.2[ -]*astra\b|\bastra 6\.2\b", "gpt-6.2-astra"),
    (r"gpt-?6\.2", "gpt-6.2-sol"),
    (r"gpt-?6\.1\s*sol", "gpt-6.1-sol"),
    (r"gpt-?6\.1\s*terra", "gpt-6.1-terra"),
    (r"gpt-?5\.6\s*luna", "gpt-5.6-luna"),
    (r"gpt-?5\.6", "gpt-5.6-sol"),
    (r"gpt-?6\s*(astra|pro)|\b6 pro\b", "gpt-6-astra"),
    (r"gpt-?6\s*sol", "gpt-6-sol"),
    (r"\bluna\b", "gpt-6-luna"),
    (r"\bastra\b", "gpt-6.3-astra"),
    (r"\bterra\b", "gpt-6.1-terra"),
    (r"\bsol\b", "gpt-6.2-sol"),
    (r"\blatest\b", "@chatgpt-latest"),
    (r"gpt-?6", "gpt-6-sol"),
    # The newer picker can show only the level ("Extra High"): that is "Latest" at that level.
    (r"\b(instant|extra high)\b", "@chatgpt-latest"),
]
GOOGLE_LABELS = [
    (r"helium", "gemini-helium"),
    (r"hydrogen", "gemini-4-hydrogen"),
    (r"argon", "gemini-4-argon"),
    (r"\bneon\b", "gemini-4-neon"),
    (r"carbon", "gemini-4-carbon"),
    (r"3\.8\s*flash|\bflash\b", "gemini-3.8-flash"),
    (r"\bauto\b", "@gemini-app-auto"),
]
LABELS = {
    "anthropic": ANTHROPIC_LABELS,
    "openai": OPENAI_LABELS,
    "google": GOOGLE_LABELS,
    "xai": [(r"grok\s*4\.7", "grok-4.7")],
    "meta": [(r"wonder", "muse-wonder"), (r"spark", "muse-spark")],
    "qwen": [(r"qwen\s*4", "qwen4-max")],
    "moonshot": [(r"k3\.1", "kimi-k3.1-pro")],
    "zai": [(r"glm-?5\.4", "glm-5.4"), (r"glm-?5\.3", "glm-5.3")],
    "deepseek": [(r"v4\.1|flash", "deepseek-flash")],
    "minimax": [(r"m3\.1", "MiniMax-M3.1-Flash")],
    "bfl": [
        (r"flux\s*3", "flux-3-image"),
        (r"\bmax\b", "flux-2-max"),
        (r"\bpro\b", "flux-2-pro"),
        (r"\bflex\b", "flux-2-flex"),
        (r"klein", "flux-2-klein"),
        (r"kontext", "flux-1-kontext"),
    ],
}


def configured_model(tag: str) -> str:
    """The model a terminal agent is configured to use, from its own settings file ('' if unknown)."""
    home = Path.home()
    try:
        if tag == "codex":
            m = re.search(r'^\s*model\s*=\s*"([^"]+)"', (home / ".codex" / "config.toml").read_text(), re.MULTILINE)
            return m.group(1) if m else ""
        if tag == "claude-code":
            return json.loads((home / ".claude" / "settings.json").read_text()).get("model", "")
        if tag == "qwen-code":
            model = json.loads((home / ".qwen" / "settings.json").read_text()).get("model", "")
            return model.get("name", "") if isinstance(model, dict) else model
        if tag == "opencode":  # "provider/model"
            return json.loads((home / ".config" / "opencode" / "opencode.json").read_text()).get("model", "")
    except (OSError, ValueError):
        return ""
    return ""


def _host(url: str) -> str:
    try:
        host = urlparse(url if "://" in url else f"https://{url}").hostname or ""
    except ValueError:
        return ""
    return host.removeprefix("www.")


def _match_host(host: str) -> tuple[str, str, str] | None:
    for known, value in HOSTS.items():
        if host == known or host.endswith("." + known):
            return value
    return None


def detect_lab(surface: Surface) -> tuple[str, str, str]:
    """Return (lab, surface description, surface tag)."""
    if surface.terminal_process:
        proc = surface.terminal_process.rsplit("/", 1)[-1].lower()
        if proc in TERMINAL_AGENTS:
            return TERMINAL_AGENTS[proc]
    if surface.url:
        host = _host(surface.url)
        hit = _match_host(host)
        if hit:
            return hit
        if host:
            return "other", f"{host} in a web browser", "chat"
    bundle = surface.bundle_id.lower()
    if surface.bundle_id in APPS:
        lab, desc, tag = APPS[surface.bundle_id]
        desc, tag = APP_MODES.get((surface.bundle_id, surface.app_mode), (desc, tag))
        return lab, desc, tag
    if "gemini" in bundle or surface.app_name.lower() == "gemini":
        return "google", "the Gemini desktop app", "gemini-app"
    if "anthropic" in bundle:
        return "anthropic", "the Claude desktop app", "claude-app"
    if "openai" in bundle:
        return "openai", "the ChatGPT desktop app", "chatgpt"
    return "other", surface.app_name or "a chat app", "chat"


MODEL_ID_LABS = (
    ("claude-", "anthropic"),
    ("gpt-", "openai"),
    ("gemini-", "google"),
    ("grok-", "xai"),
    ("muse-", "meta"),
    ("qwen", "qwen"),
    ("kimi-", "moonshot"),
    ("glm-", "zai"),
    ("deepseek-", "deepseek"),
    ("minimax-", "minimax"),
    ("flux-", "bfl"),
)


def lab_of(model_id: str) -> str:
    return next((lab for prefix, lab in MODEL_ID_LABS if model_id.lower().startswith(prefix)), "other")


@dataclass
class Catalogue:
    names: dict[str, str]  # model id -> display name
    phrases: dict[str, str]  # an id, a name or a short name a picker shows ("Opus 5.6") -> model id


def catalogue(registry_models: list[dict] = (), pack_models: list[dict] = ()) -> Catalogue:
    """The models of the registry, MODEL_NAMES and the guidance pack. When they file a model under
    different ids, the id in MODEL_NAMES or the pack is used, since guidance and saved rules use it.
    Family names alone ("Opus") come from the registry."""
    pack_ids = {i: m["id"] for m in reversed(pack_models) for i in m.get("aliases", [])}
    pack_ids |= {m["id"]: m["id"] for m in pack_models}
    filed = pack_ids | {i: i for i in MODEL_NAMES}
    names: dict[str, str] = {}
    phrases: dict[str, str] = {}

    def add(model_id: str, name: str, aliases: list[str]) -> None:
        for phrase in (model_id, name, name.removeprefix("Claude "), *aliases):
            phrases.setdefault(phrase.lower(), model_id)

    for m in registry_models:
        own = (m["api_id"], *m["aliases"])
        model_id = filed.get(m["api_id"]) or next((i for i in own if filed.get(i) == i), m["api_id"])
        if model_id in own:
            names.setdefault(model_id, m["name"])
        add(model_id, m["name"], list(own))
    for model_id, name in MODEL_NAMES.items():
        add(model_id, names.setdefault(model_id, name), [name])
    for m in pack_models:
        # Family names come from the registry: the pack's include "grok", which is also in app names.
        versioned = [i for i in m.get("aliases", []) if re.search(r"\d", i)]
        add(m["id"], names.setdefault(m["id"], m["name"]), versioned)
    return Catalogue(names, phrases)


def phrase_in(label: str, models: Catalogue, lab: str = "", versioned: bool | None = None) -> str:
    """The model whose id, name or short name is written in the label, the longest first; "" if none.
    `lab` limits it to one lab's models, `versioned` to phrases with (True) or without a digit."""
    text = (label or "").lower()
    for phrase in sorted(models.phrases, key=len, reverse=True):
        model_id = models.phrases[phrase]
        if (lab and lab_of(model_id) != lab) or versioned not in (None, bool(re.search(r"\d", phrase))):
            continue
        pattern = r"[\s-]*".join(re.escape(word) for word in re.split(r"[\s-]+", phrase))
        if re.search(rf"(?<![\w.-]){pattern}(?![\w.-])", text):
            return model_id
    return ""


def model_from_label(label: str, models: Catalogue, lab: str = "") -> str:
    """The model a picker label names, among one lab's models or any lab's; "" if none. A name with a
    version decides first, then a pattern that matched a version, so "GPT-6 Pro" isn't read as a newer
    "Pro". For a bare family name ("Astra") the catalogue, which follows new releases, decides."""
    if found := phrase_in(label, models, lab, versioned=True):
        return found
    family = phrase_in(label, models, lab, versioned=False)
    text = (label or "").lower()
    for one in [lab] if lab else LABELS:
        for pattern, model_id in LABELS.get(one, []):
            if match := re.search(pattern, text):
                # "Auto" is the Gemini app's mode: a known target only on Google's surfaces (SPEC §2).
                if model_id == "@gemini-app-auto" and not lab:
                    break
                return model_id if re.search(r"\d", match.group()) else family or model_id
    return family


def resolve(
    surface: Surface, model_label: str = "", lab_override: str = "", *, models: Catalogue | None = None
) -> Target:
    models = models or catalogue()
    lab, desc, tag = detect_lab(surface)
    if lab_override and lab_override != lab:
        lab, tag = lab_override, ""  # the surface says nothing about this lab's products
    if lab not in DEFAULT_BY_LAB:
        lab = "other"

    def target(lab: str, model_id: str, source: str) -> Target:
        name = models.names.get(model_id) or (
            DEFAULT_BY_LAB[lab][0] if not model_id or model_id.startswith("@") else model_id
        )
        return Target(lab=lab, model=name, model_key=model_id, surface=desc, surface_tag=tag, source=source)

    if lab != "other" and (picked := model_from_label(model_label, models, lab)):
        return target(lab, picked, "label")
    # Any lab's model: on surfaces that run several labs, and where the lab is unknown (a terminal
    # whose agent wasn't identified still shows "GPT-6.2-Astra xhigh" on screen).
    if (tag in MULTI_LAB or lab == "other") and (picked := model_from_label(model_label, models)):
        return target("openai" if picked == "@chatgpt-latest" else lab_of(picked), picked, "label")
    configured = configured_model(tag) if surface.terminal_process or tag in ("claude-code", "codex") else ""
    if tag == "opencode" and "/" in configured:  # OpenCode: "anthropic/claude-opus-5-5" picks the lab too
        provider, configured = configured.split("/", 1)
        lab = provider if provider in ("anthropic", "openai", "google", "xai") else lab
    if configured and (found := phrase_in(configured, models)):
        return target(lab_of(found), found, "configured")
    if lab == "other" and model_label.strip():
        # A model name Bitfluent doesn't know (OpenCode's "Big Pickle"): general guidance, no question.
        return target(lab, "", "label")
    if lab == "anthropic" and (opus := phrase_in("opus", models, lab)):
        return target(lab, opus, "default")
    return target(lab, DEFAULT_BY_TAG.get(tag) or DEFAULT_BY_LAB[lab][1], "default")
