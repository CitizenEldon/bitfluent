"""Rewriter providers for the app: model lists, key checks and suggested models (SPEC §10)."""

import re

import anthropic
import openai
from google import genai

TEXT_OPENAI = re.compile(r"^(gpt-|o\d)")
DATED = re.compile(r"-\d{4}-\d{2}-\d{2}$|-\d{8}$|-preview")
VARIANT_OPENAI = re.compile(r"-(pro|healthcare|codex|chat-latest)$|^gpt-live|^chatgpt")
OPENAI_VERSION = re.compile(r"^gpt-(\d+(?:\.\d+)?)")
SKIP_OPENAI = re.compile(r"image|audio|realtime|tts|transcribe|embedding|moderation|search|dall-e|whisper")
SKIP_GOOGLE = re.compile(r"embedding|image|banana|tts|live|audio|veo|imagen|aqa|robotics|computer-use")
PROVIDERS = {"google": "Google", "openai": "OpenAI", "anthropic": "Anthropic", "custom": "Custom"}


def list_models(provider: str, key: str, base_url: str = "") -> list[str]:
    """Model ids the key can use, from the provider's own models list. Raises on a bad key."""
    if provider == "anthropic":
        return sorted(m.id for m in anthropic.Anthropic(api_key=key, max_retries=0, timeout=15).models.list())
    if provider in ("openai", "custom"):
        client = openai.OpenAI(api_key=key or "none", base_url=base_url or None, max_retries=0, timeout=15)
        ids = [m.id for m in client.models.list()]
        if provider == "openai":  # text models only (no image, audio, embedding or moderation models)
            ids = [i for i in ids if TEXT_OPENAI.match(i) and not SKIP_OPENAI.search(i)]
        return sorted(ids)
    if provider == "google":
        client = genai.Client(api_key=key, http_options={"timeout": 15_000})
        names = [m.name.removeprefix("models/") for m in client.models.list()]
        return sorted(n for n in names if n.startswith("gemini-") and not SKIP_GOOGLE.search(n))
    raise ValueError(f"unknown provider {provider}")


def split_current(provider: str, ids: list[str]) -> tuple[list[str], list[str]]:
    """(current, older): dated snapshots and specialised variants are dropped; for OpenAI, models more
    than one generation behind the newest go to "older"."""
    ids = [i for i in ids if not DATED.search(i)]
    if provider != "openai":
        return ids, []
    ids = [i for i in ids if not VARIANT_OPENAI.search(i)]
    versions = {i: float(m.group(1)) for i in ids if (m := OPENAI_VERSION.match(i))}
    newest = max(versions.values(), default=0)
    current = [i for i in ids if versions.get(i, -1) >= newest - 1]
    return current, [i for i in ids if i not in current]


def check_key(provider: str, key: str, base_url: str = "") -> dict:
    """A models-list call with the key. OpenAI restricted keys may lack model listing: that's valid."""
    try:
        list_models(provider, key, base_url)
    except openai.PermissionDeniedError:
        return {"ok": True, "note": "restricted key"}
    except Exception as exc:  # noqa: BLE001 - every provider raises its own error types
        msg = getattr(exc, "message", None) or str(exc)
        return {"ok": False, "error": msg[:300]}
    return {"ok": True}


def model_info(pack_models: list[dict], model_id: str) -> dict:
    for m in pack_models:
        if m["id"] == model_id or model_id in m.get("aliases", []):
            return {"id": model_id, "name": m["name"], "efforts": m.get("efforts", []),
                    "default_effort": m.get("default_effort", "")}
    from .targets import MODEL_NAMES

    return {"id": model_id, "name": MODEL_NAMES.get(model_id, model_id), "efforts": [], "default_effort": ""}
