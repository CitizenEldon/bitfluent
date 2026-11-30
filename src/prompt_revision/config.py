"""Settings: config.toml in the repo, merged with optional user overrides."""

import tomllib
from typing import Any

from . import paths


def _merge(base: dict, over: dict) -> dict:
    out = dict(base)
    for key, value in over.items():
        if isinstance(value, dict) and isinstance(out.get(key), dict):
            out[key] = _merge(out[key], value)
        else:
            out[key] = value
    return out


def load() -> dict[str, Any]:
    cfg = tomllib.loads(paths.CONFIG.read_text())
    if paths.USER_CONFIG.exists():
        cfg = _merge(cfg, tomllib.loads(paths.USER_CONFIG.read_text()))
    return cfg


def provider_for(model: str) -> str:
    if model.startswith("claude-"):
        return "anthropic"
    if model.startswith("gpt-") or model.startswith("o"):
        return "openai"
    if model.startswith("gemini-"):
        return "google"
    raise ValueError(f"unknown model family: {model}")
