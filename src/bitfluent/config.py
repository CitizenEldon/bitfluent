"""Settings: config.toml in the repo, merged with optional user overrides."""

import logging
import os
import re
import tomllib
from typing import Any

from . import paths

log = logging.getLogger(__name__)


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
    migrate_user(cfg["rewriter"])
    if paths.USER_CONFIG.exists():
        cfg = _merge(cfg, tomllib.loads(paths.USER_CONFIG.read_text()))
    return cfg


def provider_for(model: str, cfg: dict | None = None) -> str:
    custom = (cfg or {}).get("custom_provider") or {}
    if custom.get("model") == model:
        return "custom"
    if model.startswith("claude-"):
        return "anthropic"
    if re.match(r"gpt-|o\d", model):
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


def _tables(v: Any) -> bool:
    return isinstance(v, list) and bool(v) and all(isinstance(x, dict) for x in v)


def _toml(table: dict, prefix: str = "") -> str:
    plain = [f"{k} = {_toml_value(v)}" for k, v in table.items() if not isinstance(v, dict) and not _tables(v)]
    out = ([f"[{prefix}]"] if prefix and plain else []) + plain
    for k, v in table.items():
        name = f"{prefix}.{k}" if prefix else k
        if isinstance(v, dict):
            sub = _toml(v, name)
            if sub:
                out += ["", sub] if out else [sub]
        elif _tables(v):  # [[name]] array of tables, flat values only
            for item in v:
                out += (
                    ([""] if out else []) + [f"[[{name}]]"] + [f"{ik} = {_toml_value(iv)}" for ik, iv in item.items()]
                )
    return "\n".join(out)


def migrate_user(default: dict) -> list[dict]:
    """Up to 0.1.6 the user's file held a rewriter per target lab ([rewriter.anthropic], ...), with
    [rewriter.other] as the default. Rewrite it as one default [rewriter] plus a rule for each lab whose
    rewriter differed from that default ("any Anthropic model"), so every rewrite keeps its rewriter."""
    if not paths.USER_CONFIG.exists():
        return []
    user = tomllib.loads(paths.USER_CONFIG.read_text())
    old = user.get("rewriter")
    if not isinstance(old, dict) or not any(isinstance(v, dict) for v in old.values()):
        return []
    fallback = old.get("other") or default

    def same(a: dict, b: dict) -> bool:
        return a.get("model") == b.get("model") and (a.get("effort") or "") == (b.get("effort") or "")

    rules = [
        {"target": f"lab:{lab}", "app": "", "model": rw.get("model", ""), "effort": rw.get("effort") or ""}
        for lab, rw in old.items()
        if lab != "other" and isinstance(rw, dict) and not same(rw, fallback)
    ]
    user["rewriter"] = {"model": fallback.get("model", ""), "effort": fallback.get("effort") or ""}
    user["rules"] = list(user.get("rules") or []) + rules
    if not user["rules"]:
        user.pop("rules")
    _write_user(user)
    log.info("converted per-lab rewriters %s to default %s and rules %s", old, user["rewriter"], rules)
    return rules


def _write_user(table: dict) -> None:
    paths.ensure_dirs()
    tmp = paths.USER_CONFIG.with_name(f".{paths.USER_CONFIG.name}.tmp")
    tmp.write_text("# Written by Bitfluent's Settings; same layout as config.toml.\n" + _toml(table) + "\n")
    tmp.chmod(0o600)
    os.replace(tmp, paths.USER_CONFIG)  # replaced whole: a crash can't leave half a file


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

    _write_user(apply(current, changes))
