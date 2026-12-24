"""Background HTTP service on 127.0.0.1 with a bearer token (SPEC §1)."""

import hmac
import json
import logging
import os
import secrets
import sys
import threading
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from logging.handlers import RotatingFileHandler
from urllib.parse import parse_qs, urlparse

from . import __version__, config, guides, history, paths, pricing, providers, registry
from .backends.base import BackendError
from .engine import Engine
from .targets import Surface

log = logging.getLogger("bitfluent")
MAX_BODY = 2_000_000


def _surface(body: dict) -> Surface:
    s = body.get("surface") or {}
    return Surface(**{k: str(s.get(k) or "") for k in Surface.__dataclass_fields__})


def _cache_ttl(body: dict) -> str:
    """The optional Anthropic cache TTL override the eval harness sends."""
    ttl = body.get("cache_ttl") or ""
    if ttl not in ("", "5m", "1h"):
        raise ValueError("cache_ttl must be 5m or 1h")
    return ttl


def ensure_token() -> str:
    paths.ensure_dirs()
    if not paths.TOKEN.exists():
        paths.TOKEN.write_text(secrets.token_urlsafe(32))
    paths.TOKEN.chmod(0o600)
    return paths.TOKEN.read_text().strip()


def setup_logging() -> None:
    paths.ensure_dirs()
    handler = RotatingFileHandler(paths.LOGS / "service.log", maxBytes=2_000_000, backupCount=3)
    handler.setFormatter(logging.Formatter("%(asctime)s %(levelname)s %(name)s: %(message)s"))
    root = logging.getLogger()
    root.setLevel(logging.INFO)
    root.addHandler(handler)
    for noisy in ("httpx", "httpx2", "httpcore", "anthropic", "openai", "google_genai"):
        logging.getLogger(noisy).setLevel(logging.WARNING)


class Server(ThreadingHTTPServer):
    daemon_threads = True
    request_queue_size = 64  # the default of 5 resets bursts of parallel eval calls


class Handler(BaseHTTPRequestHandler):
    engine: Engine
    token: str
    guides: guides.Guides
    server_version = f"bitfluent/{__version__}"

    def log_message(self, fmt, *args):  # route http.server's access log to our logger
        log.debug("%s %s", self.address_string(), fmt % args)

    def _send(self, status: int, body: dict) -> None:
        data = json.dumps(body, ensure_ascii=False).encode()
        self.send_response(status)
        self.send_header("Content-Type", "application/json; charset=utf-8")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def _authorized(self) -> bool:
        # Browsers always send Origin on cross-site requests; our clients never do.
        if self.headers.get("Origin"):
            return False
        auth = self.headers.get("Authorization", "")
        return auth.startswith("Bearer ") and hmac.compare_digest(auth[7:].strip(), self.token)

    def _body(self) -> dict:
        length = int(self.headers.get("Content-Length") or 0)
        if length > MAX_BODY:
            raise ValueError("request too large")
        return json.loads(self.rfile.read(length) or b"{}")

    def do_GET(self):
        if not self._authorized():
            return self._send(401, {"ok": False, "error": "unauthorized"})
        url = urlparse(self.path)
        q = {k: v[0] for k, v in parse_qs(url.query).items()}
        if url.path == "/v1/health":
            return self._send(
                200,
                {
                    "ok": True,
                    "version": __version__,
                    "providers": sorted(self.engine.backends),
                    "rewriter": self.engine.cfg["rewriter"],
                    "rules": self.engine.cfg.get("rules") or [],
                    "pack": self.engine.pack_info(),
                },
            )
        if url.path == "/v1/history":
            limit = max(1, min(int(q.get("limit", 50)), 500))
            return self._send(200, {"ok": True, "entries": history.page(limit, q.get("before", ""))})
        if url.path == "/v1/stats":
            return self._send(200, {"ok": True, **history.stats()})
        if url.path == "/v1/settings":
            return self._send(200, self._settings())
        if url.path == "/v1/models":
            return self._send(200, self._models(q.get("provider", "")))
        if url.path == "/v1/guides/status":
            info = self.engine.pack_info()
            totals = {"pages": info["pages"], "generated_at": info["generated_at"]} if info else {}
            return self._send(
                200, {"ok": True, **self.guides.status(self.engine.pack.index if info else None), **totals}
            )
        return self._send(404, {"ok": False, "error": "not found"})

    def _settings(self) -> dict:
        cfg = self.engine.cfg
        return {
            "ok": True,
            "rewriter": cfg["rewriter"],
            "rules": cfg.get("rules") or [],
            **self.engine.rule_choices(),
            "custom_provider": cfg.get("custom_provider") or None,
            "providers": sorted(self.engine.backends),
            "history_keep_days": int(cfg.get("history", {}).get("keep_days", 0)),
            "guides_auto_update": bool(cfg.get("guidance", {}).get("auto_update", True)),
        }

    def _model_info(self, model_id: str) -> dict:
        pack = self.engine.pack
        return providers.model_info(pack.model(model_id), model_id, pack.efforts(model_id))

    def _models(self, provider: str) -> dict:
        if provider not in providers.PROVIDERS:
            return {"ok": False, "error": f"unknown provider {provider!r}"}
        cfg = self.engine.cfg
        custom = cfg.get("custom_provider") or {}
        starred = (
            [custom["model"]]
            if provider == "custom" and custom.get("model")
            else cfg.get("suggested", {}).get(provider, [])
        )
        out = {
            "ok": True,
            "suggested": [self._model_info(m) for m in starred],
            "all": [],
        }
        key = self.engine.keys.get(provider)
        if key:
            try:
                named = dict(providers.list_named(provider, key, custom.get("base_url", "")))
                groups = providers.split_current(provider, sorted(named))
                for field, ids in zip(("all", "older", "dated"), groups, strict=True):
                    out[field] = [{**self._model_info(i), "name": named[i]} for i in ids]
            except Exception as exc:  # noqa: BLE001
                out["error"] = (getattr(exc, "message", None) or str(exc))[:300]
        return out

    def do_POST(self):
        if not self._authorized():
            return self._send(401, {"ok": False, "error": "unauthorized"})
        try:
            body = self._body()
        except (ValueError, json.JSONDecodeError) as exc:
            return self._send(400, {"ok": False, "error": str(exc)})
        path = urlparse(self.path).path
        try:
            ttl = _cache_ttl(body) if path in ("/v1/rewrite", "/v1/complete") else ""
        except ValueError as exc:
            return self._send(400, {"ok": False, "error": str(exc)})
        if path == "/v1/rewrite":
            result = self.engine.rewrite(
                body.get("text", ""),
                surface=_surface(body),
                model_label=body.get("model_label", ""),
                context=body.get("context", ""),
                lab=body.get("lab", ""),
                rewriter=body.get("rewriter"),
                core_template=body.get("core_template"),
                log_history=body.get("log_history", True),
                cache_ttl=ttl,
                model_key=body.get("model_key", ""),
                request_id=str(body.get("request_id") or ""),
            )
            return self._send(200, result)
        if path == "/v1/target":
            # Fast: which target and rewriter a /v1/rewrite with the same body would use.
            target = self.engine.target_for(_surface(body), body.get("model_label", ""), body.get("lab", ""))
            if body.get("model_key"):
                target = self.engine.chosen_target(target, body["model_key"])
            rw = self.engine.rewriter_for(target)
            return self._send(
                200,
                {
                    "ok": True,
                    "target": target.to_dict(),
                    "rewriter": rw,
                    "known": target.source in ("label", "configured", "chosen"),
                    "candidates": self.engine.candidates(target),
                    "typical_latency_ms": history.typical_latency_ms(rw["model"]),
                },
            )
        if path == "/v1/history/cancel":
            history.cancel(str(body.get("request_id") or ""))
            return self._send(200, {"ok": True})
        if path == "/v1/history/clear":
            history.clear()
            return self._send(200, {"ok": True})
        if path == "/v1/settings":
            try:
                config.save_user(self._setting_changes(body))
            except (TypeError, ValueError) as exc:
                return self._send(400, {"ok": False, "error": str(exc)})
            self.engine.reload()
            return self._send(200, self._settings())
        if path == "/v1/keys":
            return self._send(200, {"ok": True, "providers": self.engine.set_keys(body)})
        if path == "/v1/keys/check":
            return self._send(
                200, providers.check_key(body.get("provider", ""), body.get("key", ""), body.get("base_url", ""))
            )
        if path == "/v1/models/check":
            # Does this model take the exact request a rewrite makes? One tiny call says for sure.
            model, effort = body.get("model", ""), body.get("effort") or "low"
            try:
                self.engine.complete(
                    model=model,
                    system="Reply with the word OK.",
                    user="OK",
                    effort=effort,
                    max_output_tokens=2048,
                    timeout=30,
                )
            except (BackendError, ValueError) as exc:
                return self._send(200, {"ok": False, "error": str(exc)[:300]})
            return self._send(200, {"ok": True})
        if path == "/v1/guides/install":
            started = self.guides.start(full=True)
            return self._send(200, {"ok": True, "started": started})
        if path == "/v1/complete":
            # Generic model call for the eval harness (judges, candidate rewriters).
            try:
                comp = self.engine.complete(
                    model=body["model"],
                    system=body.get("system", ""),
                    user=body["user"],
                    effort=body.get("effort", "medium"),
                    cache_key=body.get("cache_key", ""),
                    json_schema=body.get("json_schema"),
                    max_output_tokens=int(body.get("max_output_tokens", 16000)),
                    timeout=body.get("timeout"),
                    cache_ttl=ttl,
                )
            except (BackendError, KeyError, ValueError) as exc:
                return self._send(200, {"ok": False, "error": str(exc)})
            except Exception as exc:
                log.exception("complete failed")
                return self._send(200, {"ok": False, "error": f"{type(exc).__name__}: {exc}"})
            return self._send(
                200,
                {
                    "ok": True,
                    "text": comp.text,
                    "model": comp.model,
                    "usage": comp.usage,
                    "latency_ms": comp.latency_ms,
                    "stop_reason": comp.stop_reason,
                    "cost_usd": pricing.cost(body["model"], comp.usage, self.engine.cache_ttl(body["model"], ttl)),
                },
            )
        if path == "/v1/reload":
            self.engine.reload()
            return self._send(200, {"ok": True})
        return self._send(404, {"ok": False, "error": "not found"})

    def _setting_changes(self, body: dict) -> dict:
        """What a settings request changes in the user's config file."""

        def choice(rw: dict) -> dict:  # written whole, so a model without levels has no effort
            return {"model": str(rw.get("model") or ""), "effort": str(rw.get("effort") or "")}

        cfg, changes = self.engine.cfg, {}
        if body.get("rewriter"):
            changes["rewriter"] = choice(body["rewriter"])
        if "rules" in body:  # the whole list
            changes["rules"] = [
                {"target": str(r.get("target") or ""), "app": str(r.get("app") or "")} | choice(r)
                for r in body["rules"] or []
                if r.get("target") and r.get("model")
            ]
        if "history_keep_days" in body:
            changes["history"] = {"keep_days": int(body["history_keep_days"] or 0)}
        if "guides_auto_update" in body:
            changes["guidance"] = {"auto_update": bool(body["guides_auto_update"])}
        if "custom_provider" in body:
            changes["custom_provider"] = body["custom_provider"]
            if body["custom_provider"] is None:  # a removed provider leaves no rewriter pointing at it
                old = (cfg.get("custom_provider") or {}).get("model")
                if cfg["rewriter"].get("model") == old:
                    changes["rewriter"] = config.load_base()["rewriter"]
                rules = changes.get("rules", cfg.get("rules") or [])
                changes["rules"] = [r for r in rules if r.get("model") != old]
        return changes


def serve(app: bool = False) -> None:
    """Run the HTTP service. With app=True (the Mac app's child process, SPEC §10): a free port printed
    as one JSON line, the token from BITFLUENT_TOKEN, keys as one JSON line on stdin, exit when stdin closes."""
    setup_logging()
    token = os.environ.get("BITFLUENT_TOKEN", "") if app else ensure_token()
    if app and len(token) < 16:
        raise SystemExit("BITFLUENT_TOKEN missing or too short")
    engine = Engine(app_mode=app)
    if not app:
        log.info("service starting, version %s, keys: %s", __version__, engine.load_keys())

    def warm():
        info = engine.pack_info()
        if not info:
            log.error("no guidance pack at %s", engine.pack.root)
            return
        log.info("guidance pack: %s", info)
        for lab in ("anthropic", "openai", "google", "other"):
            try:
                engine.guidance_for(engine.target_for(Surface(), lab=lab))
            except Exception as exc:  # noqa: BLE001
                log.error("guidance for %s unavailable: %s", lab, exc)

    Handler.engine = engine
    Handler.token = token
    Handler.guides = guides.Guides(on_change=lambda: (engine.reload(), warm()))
    host, port = engine.cfg["service"]["host"], 0 if app else int(engine.cfg["service"]["port"])
    if host not in ("127.0.0.1", "localhost", "::1"):
        raise SystemExit("refusing to listen on a non-loopback address")
    httpd = Server((host, port), Handler)
    log.info("listening on http://%s:%s", host, httpd.server_port)
    registry.keep_current()
    if not app:
        threading.Thread(target=warm, daemon=True).start()
        httpd.serve_forever()
        return

    # Keys first, then the port: when the app sees the port, the engine already has its keys.
    line = sys.stdin.readline()
    try:
        keys = json.loads(line) if line.strip() else {}
    except json.JSONDecodeError:
        keys = {}
    log.info("app engine starting, version %s, keys: %s", __version__, engine.set_keys(keys))
    threading.Thread(target=httpd.serve_forever, daemon=True).start()
    print(json.dumps({"port": httpd.server_port}), flush=True)
    threading.Thread(target=warm, daemon=True).start()
    if guides.outdated():  # the rewriter can't use it: bring it up to date now, not at the hourly pass
        Handler.guides.start(full=True)
    if guides.app_owned():
        Handler.guides.keep_current(lambda: bool(engine.cfg.get("guidance", {}).get("auto_update", True)))
    for _ in sys.stdin:  # the app may send nothing more; EOF means it quit
        pass
    log.info("app closed the engine's stdin; exiting")
    httpd.shutdown()
    os._exit(0)  # don't wait for a guides download in progress
