"""The rewrite engine: one per service process. Holds warm clients and assembled guidance."""

import logging
import re
import threading
import time
import uuid
from dataclasses import replace
from datetime import UTC, datetime
from pathlib import Path
from typing import Any

from . import config as config_mod
from . import guidance, guides, history, keys, pricing, prompt, registry
from .backends.anthropic_backend import AnthropicBackend
from .backends.base import Backend, BackendError, Completion
from .backends.custom_backend import CustomBackend
from .backends.gemini_backend import GeminiBackend
from .backends.openai_backend import OpenAIBackend
from .targets import PLACES, Catalogue, Surface, Target, catalogue, lab_of, resolve

log = logging.getLogger(__name__)


def _make_backend(provider: str, key: str, cfg: dict) -> Backend:
    if provider == "anthropic":
        return AnthropicBackend(key, cache_ttl=cfg.get("anthropic", {}).get("cache_ttl", "1h"))
    if provider == "openai":
        return OpenAIBackend(key)
    if provider == "google":
        return GeminiBackend(key)
    if provider == "custom":
        return CustomBackend(key, (cfg.get("custom_provider") or {}).get("base_url", ""))
    raise ValueError(provider)


def error_kind(exc: Exception) -> str:
    """A short kind the app can word: no_key, bad_key, rate_limit, timeout, connection, refused, rejected, other."""
    msg = str(exc)
    if "no API key loaded" in msg:
        return "no_key"
    if re.search(
        r"\b(401|403)\b|API key not valid|invalid.{0,20}api.?key|Incorrect API key|PERMISSION_DENIED|UNAUTHENTICATED",
        msg,
        re.IGNORECASE,
    ):
        return "bad_key"
    if re.search(r"\b429\b|rate.?limit|RESOURCE_EXHAUSTED|quota|402|credit", msg, re.IGNORECASE):
        return "rate_limit"
    if re.search(r"timed? ?out|timeout", msg, re.IGNORECASE):
        return "timeout"
    if "connection error" in msg.lower():
        return "connection"
    if "declined" in msg or "refusal" in msg:
        return "refused"
    if isinstance(exc, prompt.RewriteRejected):
        return "rejected"
    return "other"


class Engine:
    def __init__(self, cfg: dict | None = None, app_mode: bool = False):
        self.app_mode = app_mode  # run by the Mac app: keys come from it, the pack may be the app's own
        self.cfg = self._config(cfg)
        self.backends: dict[str, Backend] = {}
        self.keys: dict[str, str] = {}  # in memory only
        self.pack = guidance.from_config(self.cfg)
        self._guidance: dict[tuple, guidance.Guidance] = {}
        self._lock = threading.Lock()

    # --- setup -------------------------------------------------------------
    def load_keys(self) -> dict[str, bool]:
        cli = self.cfg.get("onepassword", {}).get("cli", "op")
        self.keys = keys.load(self.cfg["keys"], str(Path(cli).expanduser()) if "/" in cli else cli)
        self._build_backends()
        return {p: p in self.backends for p in self.cfg["keys"]}

    def pack_info(self) -> dict | None:
        """Where the guidance pack is and what it holds; None when none is installed."""
        try:
            index = self.pack.index
        except RuntimeError:
            return None
        return {
            "pack": str(self.pack.root),
            "pages": len(index.get("pages", [])),
            "labs": len(index.get("labs", [])),
            "generated_at": index.get("generated_at"),
        }

    def _config(self, cfg: dict | None = None) -> dict:
        cfg = cfg or config_mod.load()
        if self.app_mode:
            cfg.setdefault("guidance", {})["pack"] = str(guides.pack_path())
        return cfg

    def set_keys(self, new: dict[str, str | None]) -> list[str]:
        """App mode: keys handed over by the app (from the Keychain). None or "" removes a key."""
        with self._lock:
            for provider, key in new.items():
                if key:
                    self.keys[provider] = key
                else:
                    self.keys.pop(provider, None)
            self._build_backends()
            return sorted(self.backends)

    def _build_backends(self) -> None:
        built: dict[str, Backend] = {}
        for provider, key in self.keys.items():
            if provider == "custom" and not (self.cfg.get("custom_provider") or {}).get("base_url"):
                continue
            try:
                built[provider] = _make_backend(provider, key, self.cfg)
            except Exception as exc:  # noqa: BLE001 - keep the other backends usable
                log.error("backend %s failed to start: %s", provider, exc)
        self.backends = built  # replaced whole: a rewrite in progress never sees a half-built set

    def reload(self) -> None:
        with self._lock:
            self.cfg = self._config()
            self.pack = guidance.from_config(self.cfg)
            self._guidance.clear()
            self._build_backends()

    def target_for(self, surface: Surface | None, model_label: str = "", lab: str = "") -> Target:
        known = self.catalogue()
        return guidance.apply_aliases(
            resolve(surface or Surface(), model_label=model_label, lab_override=lab, models=known), self.pack, known
        )

    def catalogue(self) -> Catalogue:
        return catalogue(registry.models(), self.pack.models())

    def text_models(self) -> list[dict]:
        """Models to offer as a target, as {id, name, lab}: the pack's text models, then current ones
        that only the registry has."""
        known = self.catalogue()
        listed = [m for m in self.pack.models() if m.get("modality", "text") == "text"]
        current = [known.phrases[m["api_id"].lower()] for m in registry.models() if m["status"] == "current"]
        ids = [m["id"] for m in listed] + [i for i in current if not self.pack.model(i)]
        return [{"id": i, "name": known.names[i], "lab": lab_of(i)} for i in dict.fromkeys(ids)]

    def guidance_for(self, target: Target) -> guidance.Guidance:
        """Assembled pages for a target; rebuilt when the pack's watcher has updated it."""
        key = (target.lab, target.model_key, target.surface_tag, self.pack.version)
        with self._lock:
            if key not in self._guidance:
                self._guidance = {k: v for k, v in self._guidance.items() if k[3] == key[3]}
                self._guidance[key] = guidance.assemble(target, self.pack)
            return self._guidance[key]

    # --- calls -------------------------------------------------------------
    def complete(
        self,
        *,
        model: str,
        system: str,
        user: str,
        effort: str = "medium",
        cache_key: str = "",
        json_schema: dict | None = None,
        max_output_tokens: int = 16000,
        timeout: float | None = None,
        cache_ttl: str = "",
    ) -> Completion:
        provider = config_mod.provider_for(model, self.cfg)
        backend = self.backends.get(provider)
        if backend is None:
            raise BackendError(f"no API key loaded for {provider}")
        extra = {"cache_ttl": cache_ttl} if cache_ttl and provider == "anthropic" else {}
        retries = int(self.cfg["service"].get("retries", 1))
        limit = "timeout_s" if effort in ("none", "minimal", "low") else "timeout_thinking_s"
        for attempt in range(retries + 1):
            try:
                return backend.complete(
                    model=model,
                    system=system,
                    user=user,
                    effort=effort,
                    cache_key=cache_key,
                    json_schema=json_schema,
                    max_output_tokens=max_output_tokens,
                    timeout=timeout or float(self.cfg["service"][limit]),
                    **extra,
                )
            except BackendError as exc:
                if not exc.retryable or attempt == retries:
                    raise
                log.warning("retrying %s after: %s", model, exc)
        raise AssertionError("unreachable")

    def cache_ttl(self, model: str, override: str = "") -> str:
        provider = config_mod.provider_for(model, self.cfg)
        if provider == "anthropic":
            return override or self.cfg.get("anthropic", {}).get("cache_ttl", "1h")
        return "30m" if provider == "openai" else "5m"

    def canonical(self, model_key: str) -> str:
        """The pack's id for a model key, so an alias ("claude-mythos-5-2") matches a rule for its model."""
        entry = self.pack.model(model_key)
        return entry["id"] if entry else model_key

    def rewriter_for(self, target: Target) -> dict:
        """The most specific rule for the target wins: model in that app, model, lab in that app, lab.
        Without one, the default rewriter. The rule that applied is returned as `rule`."""
        model = self.canonical(target.model_key) if target.model_key else ""
        place = target.surface_tag if target.surface_tag in PLACES else ""
        rules = self.cfg.get("rules") or []
        for want, app in ((model, place), (model, ""), (f"lab:{target.lab}", place), (f"lab:{target.lab}", "")):
            if not want:
                continue
            for r in rules:
                if r.get("target") == want and (r.get("app") or "") == app and r.get("model"):
                    return {
                        "model": r["model"],
                        "effort": r.get("effort") or "",
                        "rule": want + (f" in {app}" if app else ""),
                    }
        default = self.cfg["rewriter"]
        return {"model": default["model"], "effort": default.get("effort") or ""}

    def rule_choices(self) -> dict:
        """What Settings offers for a rule: target models by lab, and places."""
        return {
            "targets": self.text_models(),
            "places": [{"id": k, "name": v} for k, v in PLACES.items()],
        }

    def candidates(self, target: Target) -> list[dict]:
        """Models to offer when the target isn't known: the lab's text models, the default first.
        For an app with no known lab, the three big labs' defaults."""
        models = self.text_models()
        if target.lab == "other":
            ids = [self.target_for(None, lab=lab).model_key for lab in ("anthropic", "openai", "google")]
        else:
            ids = [m["id"] for m in models if m["lab"] == target.lab]
        first = target.model_key if target.model_key in ids else ""
        ordered = ([first] if first else []) + [i for i in ids if i != first]
        names = {m["id"]: m["name"] for m in models}
        return [{"id": i, "name": names.get(i, i)} for i in ordered]

    def chosen_target(self, target: Target, model_key: str) -> Target:
        """The target after the user picked a model in the ask step."""
        name = self.catalogue().names.get(model_key)
        lab = lab_of(model_key) if name else target.lab
        return replace(target, lab=lab, model=name or model_key, model_key=model_key, source="chosen")

    def rewrite(
        self,
        text: str,
        surface: Surface | None = None,
        model_label: str = "",
        context: str = "",
        lab: str = "",
        rewriter: dict | None = None,
        core_template: str | None = None,
        log_history: bool = True,
        cache_ttl: str = "",
        model_key: str = "",
        request_id: str = "",
    ) -> dict[str, Any]:
        started = time.monotonic()
        target = self.target_for(surface, model_label, lab)
        if model_key:
            target = self.chosen_target(target, model_key)
        rw = dict(rewriter or self.rewriter_for(target))
        # No saved level: the model's default from the pack's effort table, as Settings shows it.
        rw["effort"] = rw.get("effort") or self.pack.efforts(rw["model"])[1] or "medium"
        result: dict[str, Any] = {
            "ok": False,
            "id": uuid.uuid4().hex[:12],
            "original": text,
            "target": target.to_dict(),
            "rewriter": {"model": rw["model"], "effort": rw["effort"]}
            | ({"rule": rw["rule"]} if rw.get("rule") else {}),
        }
        try:
            if not text.strip():
                raise prompt.RewriteRejected("nothing to rewrite")
            found = self.guidance_for(target)
            result["guidance"] = {"sources": found.sources} | ({"gap": found.gap} if found.gap else {})
            built = prompt.build(target, found.text, text, context, core_template)
            comp = self.complete(
                model=rw["model"],
                system=built.system,
                user=built.user,
                effort=rw["effort"],
                cache_key=built.cache_key,
                cache_ttl=cache_ttl,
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
            result["error_kind"] = error_kind(exc)
            try:
                result["provider"] = config_mod.provider_for(rw["model"], self.cfg)
            except ValueError:
                pass
        except Exception as exc:
            log.exception("rewrite failed")
            result["error"] = f"{type(exc).__name__}: {exc}"
        result["latency_ms"] = int((time.monotonic() - started) * 1000)
        if log_history:
            self._log(result, surface, model_label, bool(context), request_id)
        log.info(
            "rewrite ok=%s target=%s/%s rewriter=%s latency=%sms cost=%s err=%s gap=%s",
            result["ok"],
            target.lab,
            target.model,
            rw["model"],
            result["latency_ms"],
            result.get("cost_usd"),
            result.get("error"),
            result.get("guidance", {}).get("gap"),
        )
        result.pop("raw", None)
        result["words"] = {"original": history.words(text), "rewrite": history.words(result.get("rewrite"))}
        return result

    # --- history -----------------------------------------------------------
    def _log(
        self, result: dict, surface: Surface | None, model_label: str, had_context: bool, request_id: str = ""
    ) -> None:
        entry = {
            "id": result["id"],
            "request_id": request_id or None,
            "cancelled": history.is_cancelled(request_id) or None,
            "time": datetime.now(UTC).isoformat(timespec="seconds"),
            "ok": result["ok"],
            "original": result["original"],
            "rewrite": result.get("rewrite"),
            "error": result.get("error"),
            "target": result["target"],
            "rewriter": result["rewriter"],
            "guidance": result.get("guidance"),
            "surface": surface.__dict__ if surface else None,
            "model_label": model_label,
            "had_context": had_context,
            "latency_ms": result["latency_ms"],
            "usage": result.get("usage"),
            "cost_usd": result.get("cost_usd"),
        }
        if not result["ok"] and result.get("raw"):
            entry["raw_output"] = result["raw"]  # kept locally to debug rejected output
        history.append(entry, int(self.cfg.get("history", {}).get("keep_days", 0)))
