"""The rewrite engine: one per service process. Holds warm clients and assembled guidance."""

import json
import logging
import threading
import time
from datetime import UTC, datetime
from pathlib import Path
from typing import Any

from . import config as config_mod
from . import guidance, keys, paths, pricing, prompt
from .backends.base import Backend, BackendError, Completion
from .targets import Surface, Target, resolve

log = logging.getLogger(__name__)
HISTORY_MAX_BYTES = 5_000_000
HISTORY_KEEP = 3


def _make_backend(provider: str, key: str, cfg: dict) -> Backend:
    if provider == "anthropic":
        from .backends.anthropic_backend import AnthropicBackend

        return AnthropicBackend(key, cache_ttl=cfg.get("anthropic", {}).get("cache_ttl", "1h"))
    if provider == "openai":
        from .backends.openai_backend import OpenAIBackend

        return OpenAIBackend(key)
    if provider == "google":
        from .backends.gemini_backend import GeminiBackend

        return GeminiBackend(key)
    raise ValueError(provider)


class Engine:
    def __init__(self, cfg: dict | None = None):
        self.cfg = cfg or config_mod.load()
        self.backends: dict[str, Backend] = {}
        self.pack = guidance.from_config(self.cfg)
        self._guidance: dict[tuple, str] = {}
        self._lock = threading.Lock()

    # --- setup -------------------------------------------------------------
    def load_keys(self) -> dict[str, bool]:
        cli = self.cfg.get("onepassword", {}).get("cli", "op")
        found = keys.load(self.cfg["keys"], str(Path(cli).expanduser()) if "/" in cli else cli)
        for provider, key in found.items():
            try:
                self.backends[provider] = _make_backend(provider, key, self.cfg)
            except Exception as exc:  # noqa: BLE001 - keep the other backends usable
                log.error("backend %s failed to start: %s", provider, exc)
        return {p: p in self.backends for p in self.cfg["keys"]}

    def warm_guidance(self) -> dict:
        index = self.pack.index  # raises if the pack isn't installed
        return {"pack": str(self.pack.root), "pages": len(index.get("pages", [])), "generated_at": index.get("generated_at")}

    def reload(self) -> None:
        with self._lock:
            self.cfg = config_mod.load()
            self.pack = guidance.from_config(self.cfg)
            self._guidance.clear()

    def target_for(self, surface: Surface | None, model_label: str = "", lab: str = "") -> Target:
        return guidance.apply_aliases(resolve(surface or Surface(), model_label=model_label, lab_override=lab), self.pack)

    def guidance_for(self, target: Target) -> str:
        """Assembled pages for a target; rebuilt when the pack's watcher has updated it."""
        key = (target.lab, target.model_key, target.surface_tag, self.pack.version)
        with self._lock:
            if key not in self._guidance:
                self._guidance = {k: v for k, v in self._guidance.items() if k[3] == key[3]}
                self._guidance[key] = guidance.assemble(target, self.pack)
            return self._guidance[key]

    # --- calls -------------------------------------------------------------
    def complete(self, *, model: str, system: str, user: str, effort: str = "medium",
                 cache_key: str = "", json_schema: dict | None = None,
                 max_output_tokens: int = 16000, timeout: float | None = None,
                 cache_ttl: str = "") -> Completion:
        provider = config_mod.provider_for(model)
        backend = self.backends.get(provider)
        if backend is None:
            raise BackendError(f"no API key loaded for {provider}")
        extra = {"cache_ttl": cache_ttl} if cache_ttl and provider == "anthropic" else {}
        retries = int(self.cfg["service"].get("retries", 1))
        for attempt in range(retries + 1):
            try:
                return backend.complete(
                    model=model, system=system, user=user, effort=effort, cache_key=cache_key,
                    json_schema=json_schema, max_output_tokens=max_output_tokens,
                    timeout=timeout or float(self.cfg["service"]["timeout_s"]), **extra,
                )
            except BackendError as exc:
                if not exc.retryable or attempt == retries:
                    raise
                log.warning("retrying %s after: %s", model, exc)
        raise AssertionError("unreachable")

    def cache_ttl(self, model: str, override: str = "") -> str:
        provider = config_mod.provider_for(model)
        if provider == "anthropic":
            return override or self.cfg.get("anthropic", {}).get("cache_ttl", "1h")
        return "30m" if provider == "openai" else "5m"

    def rewriter_for(self, target: Target) -> dict:
        table = self.cfg["rewriter"]
        return dict(table.get(target.lab) or table["other"])

    def rewrite(self, text: str, surface: Surface | None = None, model_label: str = "",
                context: str = "", lab: str = "", rewriter: dict | None = None,
                core_template: str | None = None, log_history: bool = True,
                cache_ttl: str = "") -> dict[str, Any]:
        started = time.monotonic()
        target = self.target_for(surface, model_label, lab)
        rw = rewriter or self.rewriter_for(target)
        result: dict[str, Any] = {
            "ok": False,
            "original": text,
            "target": target.to_dict(),
            "rewriter": {"model": rw["model"], "effort": rw.get("effort", "medium")},
        }
        try:
            if not text.strip():
                raise prompt.RewriteRejected("nothing to rewrite")
            built = prompt.build(target, self.guidance_for(target), text, context, core_template)
            comp = self.complete(
                model=rw["model"], system=built.system, user=built.user,
                effort=rw.get("effort", "medium"), cache_key=built.cache_key, cache_ttl=cache_ttl,
            )
            result["rewriter"]["served_by"] = comp.model
            result["usage"] = comp.usage
            result["model_latency_ms"] = comp.latency_ms
            result["cost_usd"] = pricing.cost(rw["model"], comp.usage, self.cache_ttl(rw["model"], cache_ttl))
            result["raw"] = comp.text
            result["rewrite"] = prompt.extract(comp.text, text)
            result["ok"] = True
        except (prompt.RewriteRejected, BackendError, RuntimeError) as exc:
            result["error"] = str(exc)
        except Exception as exc:  # noqa: BLE001 - never crash the service on one request
            log.exception("rewrite failed")
            result["error"] = f"{type(exc).__name__}: {exc}"
        result["latency_ms"] = int((time.monotonic() - started) * 1000)
        if log_history:
            self._log(result, surface, model_label, bool(context))
        log.info("rewrite ok=%s target=%s/%s rewriter=%s latency=%sms cost=%s err=%s",
                 result["ok"], target.lab, target.model, rw["model"], result["latency_ms"],
                 result.get("cost_usd"), result.get("error"))
        result.pop("raw", None)
        return result

    # --- history -----------------------------------------------------------
    def _log(self, result: dict, surface: Surface | None, model_label: str, had_context: bool) -> None:
        entry = {
            "time": datetime.now(UTC).isoformat(timespec="seconds"),
            "ok": result["ok"],
            "original": result["original"],
            "rewrite": result.get("rewrite"),
            "error": result.get("error"),
            "target": result["target"],
            "rewriter": result["rewriter"],
            "surface": surface.__dict__ if surface else None,
            "model_label": model_label,
            "had_context": had_context,
            "latency_ms": result["latency_ms"],
            "usage": result.get("usage"),
            "cost_usd": result.get("cost_usd"),
        }
        if not result["ok"] and result.get("raw"):
            entry["raw_output"] = result["raw"]  # kept locally to debug rejected output
        with self._lock:
            paths.ensure_dirs()
            h = paths.HISTORY
            if h.exists() and h.stat().st_size > HISTORY_MAX_BYTES:
                for i in range(HISTORY_KEEP - 1, 0, -1):
                    src = h.with_suffix(f".jsonl.{i}")
                    if src.exists():
                        src.rename(h.with_suffix(f".jsonl.{i + 1}"))
                h.rename(h.with_suffix(".jsonl.1"))
            with h.open("a") as f:
                f.write(json.dumps(entry, ensure_ascii=False) + "\n")
            h.chmod(0o600)

    @staticmethod
    def last(n: int = 1) -> list[dict]:
        if not paths.HISTORY.exists():
            return []
        lines = paths.HISTORY.read_text().splitlines()
        return [json.loads(x) for x in lines[-n:]][::-1]
