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


def load_base() -> dict[str, Any]:
    return tomllib.loads(paths.CONFIG.read_text())


def load() -> dict[str, Any]:
    cfg = load_base()
    if paths.USER_CONFIG.exists():
        cfg = _merge(cfg, tomllib.loads(paths.USER_CONFIG.read_text()))
    return cfg


def provider_for(model: str, cfg: dict | None = None) -> str:
    custom = (cfg or {}).get("custom_provider") or {}
    if custom.get("model") == model:
        return "custom"
    if model.startswith("claude-"):
        return "anthropic"
    if model.startswith("gpt-") or model.startswith("o"):
        return "openai"
    if model.startswith("gemini-"):
        return "google"
    raise ValueError(f"unknown model family: {model}")


def _toml_value(v: Any) -> str:
    if isinstance(v, bool):
        return "true" if v else "false"
    if isinstance(v, (int, float)):
        return repr(v)
    if isinstance(v, str):
        return '"' + v.replace("\\", "\\\\").replace('"', '\\"').replace("\n", "\\n") + '"'
    if isinstance(v, list):
        return "[" + ", ".join(_toml_value(x) for x in v) + "]"
    raise TypeError(f"can't write {type(v).__name__} to TOML")


def _toml(table: dict, prefix: str = "") -> str:
    plain = [f"{k} = {_toml_value(v)}" for k, v in table.items() if not isinstance(v, dict)]
    out = ([f"[{prefix}]"] if prefix and plain else []) + plain
    for k, v in table.items():
        if isinstance(v, dict):
            sub = _toml(v, f"{prefix}.{k}" if prefix else k)
            if sub:
                out += ["", sub] if out else [sub]
    return "\n".join(out)


def save_user(changes: dict) -> None:
    """Merge changes into the user's config.toml (the app's Settings write here). A None value deletes."""
    current = tomllib.loads(paths.USER_CONFIG.read_text()) if paths.USER_CONFIG.exists() else {}

    def apply(base: dict, upd: dict) -> dict:
        for k, v in upd.items():
            if v is None:
                base.pop(k, None)
            elif isinstance(v, dict):
                base[k] = apply(dict(base.get(k) or {}), v)
            else:
                base[k] = v
        return base

    merged = apply(current, changes)
    paths.ensure_dirs()
    paths.USER_CONFIG.write_text("# Written by Bitfluent's Settings; same layout as config.toml.\n" + _toml(merged) + "\n")
    paths.USER_CONFIG.chmod(0o600)
