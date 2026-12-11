"""Rewriter providers for the app: model lists, key checks and suggested models (SPEC §10)."""

import re

import anthropic
import openai
from google import genai

from .targets import MODEL_NAMES

TEXT_OPENAI = re.compile(r"^(gpt-|o\d)")
DATED = re.compile(r"-\d{4}-\d{2}-\d{2}$|-\d{8}$|-preview")
VARIANT_OPENAI = re.compile(r"-(healthcare|chat-latest)$|^gpt-live|^chatgpt")
OPENAI_VERSION = re.compile(r"^gpt-(\d+(?:\.\d+)?)")
SKIP_OPENAI = re.compile(r"image|audio|realtime|tts|transcribe|embedding|moderation|search|dall-e|whisper")
SKIP_GOOGLE = re.compile(r"embedding|image|banana|tts|live|audio|veo|imagen|aqa|robotics|computer-use")
PROVIDERS = {"google": "Google", "openai": "OpenAI", "anthropic": "Anthropic", "custom": "Custom"}


def list_named(provider: str, key: str, base_url: str = "") -> list[tuple[str, str]]:
    """(id, display name) for each model the key can use, from the provider's own models list; raises
    on a bad key. Names are the provider's own where its list has them (Anthropic, Google); OpenAI's
    list has none, so they follow OpenAI's style."""
    if provider == "anthropic":
        models = anthropic.Anthropic(api_key=key, max_retries=0, timeout=15).models.list()
        return sorted((m.id, m.display_name or m.id) for m in models)
    if provider in ("openai", "custom"):
        client = openai.OpenAI(api_key=key or "none", base_url=base_url or None, max_retries=0, timeout=15)
        ids = [m.id for m in client.models.list()]
        if provider == "openai":  # text models only (no image, audio, embedding or moderation models)
            ids = [i for i in ids if TEXT_OPENAI.match(i) and not SKIP_OPENAI.search(i)]
            return sorted((i, openai_name(i)) for i in ids)
        return sorted((i, i) for i in ids)
    if provider == "google":
        client = genai.Client(api_key=key, http_options={"timeout": 15_000})
        out = []
        for m in client.models.list():
            mid = m.name.removeprefix("models/")
            if mid.startswith("gemini-") and not SKIP_GOOGLE.search(mid):
                out.append((mid, getattr(m, "display_name", None) or mid))
        return sorted(out)
    raise ValueError(f"unknown provider {provider}")


def openai_name(model_id: str) -> str:
    """ "GPT-6.2 Sol", "GPT-5.4 mini", "O3 Pro", with any date in brackets."""
    if model_id in MODEL_NAMES:
        return MODEL_NAMES[model_id]
    date = ""
    if m := re.search(r"-(\d{4}-\d{2}-\d{2})$", model_id):
        model_id, date = model_id[: m.start()], f" ({m.group(1)})"
    if re.match(r"o\d", model_id):  # the o-series: "O3", "O3 Pro"
        return " ".join(w.capitalize() for w in model_id.split("-")) + date
    if not model_id.startswith("gpt-"):
        return model_id + date
    head, *rest = model_id[4:].split("-")
    words = [w if w in ("mini", "nano", "pro") else w.capitalize() for w in rest]
    return " ".join([f"GPT-{head}", *words]) + date


def split_current(provider: str, ids: list[str]) -> tuple[list[str], list[str], list[str]]:
    """(current, older, dated). Only OpenAI's list is split: its dated snapshots go to their own
    group, specialised variants (healthcare, realtime, ChatGPT-only) are dropped, and models more
    than one generation behind the newest go to "older". Google's and Anthropic's lists hold only
    models they serve, each under one id, so they stay whole."""
    if provider != "openai":
        return ids, [], []
    dated = [i for i in ids if DATED.search(i)]
    ids = [i for i in ids if i not in dated]
    ids = [i for i in ids if not VARIANT_OPENAI.search(i)]
    versions = {i: float(m.group(1)) for i in ids if (m := OPENAI_VERSION.match(i))}
    newest = max(versions.values(), default=0)
    current = [i for i in ids if versions.get(i, -1) >= newest - 1]
    return current, [i for i in ids if i not in current], dated


def check_key(provider: str, key: str, base_url: str = "") -> dict:
    """A models-list call with the key. OpenAI restricted keys may lack model listing: that's valid."""
    try:
        list_named(provider, key, base_url)
    except openai.PermissionDeniedError:
        return {"ok": True, "note": "restricted key"}
    except Exception as exc:  # noqa: BLE001 - every provider raises its own error types
        msg = getattr(exc, "message", None) or str(exc)
        return {"ok": False, "error": msg[:300]}
    return {"ok": True}


def model_info(entry: dict | None, model_id: str, efforts: tuple[list[str], str] = ([], "")) -> dict:
    """A rewriter model for the app's menu: its name, and the effort levels the guidance pack's
    effort table gives for its API (or, from an older pack, its catalogue entry)."""
    levels, default = efforts
    if entry and not levels:
        levels, default = entry.get("efforts", []), entry.get("default_effort", "")
    name = entry["name"] if entry else MODEL_NAMES.get(model_id, model_id)
    return {"id": model_id, "name": name, "efforts": levels, "default_effort": default}
