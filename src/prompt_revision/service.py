"""Background HTTP service on 127.0.0.1 with a bearer token (SPEC §1)."""

import hmac
import json
import logging
import secrets
import threading
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from logging.handlers import RotatingFileHandler
from urllib.parse import parse_qs, urlparse

from . import __version__, guidance, paths, pricing
from .backends.base import BackendError
from .engine import Engine
from .targets import Surface

log = logging.getLogger("prompt_revision")
MAX_BODY = 2_000_000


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


class Handler(BaseHTTPRequestHandler):
    engine: Engine
    token: str
    server_version = f"prompt-revision/{__version__}"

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

    def do_GET(self):  # noqa: N802
        if not self._authorized():
            return self._send(401, {"ok": False, "error": "unauthorized"})
        url = urlparse(self.path)
        if url.path == "/v1/health":
            return self._send(200, {
                "ok": True,
                "version": __version__,
                "backends": sorted(self.engine.backends),
                "rewriters": self.engine.cfg["rewriter"],
            })
        if url.path == "/v1/history":
            n = int(parse_qs(url.query).get("n", ["1"])[0])
            return self._send(200, {"ok": True, "entries": self.engine.last(max(1, min(n, 50)))})
        return self._send(404, {"ok": False, "error": "not found"})

    def do_POST(self):  # noqa: N802
        if not self._authorized():
            return self._send(401, {"ok": False, "error": "unauthorized"})
        try:
            body = self._body()
        except (ValueError, json.JSONDecodeError) as exc:
            return self._send(400, {"ok": False, "error": str(exc)})
        path = urlparse(self.path).path
        ttl = body.get("cache_ttl") or ""  # optional Anthropic cache TTL override (eval harness)
        if ttl not in ("", "5m", "1h"):
            return self._send(400, {"ok": False, "error": "cache_ttl must be 5m or 1h"})
        if path == "/v1/rewrite":
            s = body.get("surface") or {}
            surface = Surface(**{k: str(s.get(k) or "") for k in Surface.__dataclass_fields__})
            result = self.engine.rewrite(
                body.get("text", ""), surface=surface, model_label=body.get("model_label", ""),
                context=body.get("context", ""), lab=body.get("lab", ""),
                rewriter=body.get("rewriter"), core_template=body.get("core_template"),
                log_history=body.get("log_history", True), cache_ttl=ttl,
            )
            return self._send(200, result)
        if path == "/v1/target":
            # Fast: which target and rewriter a /v1/rewrite with the same body would use.
            s = body.get("surface") or {}
            surface = Surface(**{k: str(s.get(k) or "") for k in Surface.__dataclass_fields__})
            target = self.engine.target_for(surface, body.get("model_label", ""), body.get("lab", ""))
            return self._send(200, {"ok": True, "target": target.to_dict(), "rewriter": self.engine.rewriter_for(target)})
        if path == "/v1/complete":
            # Generic model call for the eval harness (judges, candidate rewriters).
            try:
                comp = self.engine.complete(
                    model=body["model"], system=body.get("system", ""), user=body["user"],
                    effort=body.get("effort", "medium"), cache_key=body.get("cache_key", ""),
                    json_schema=body.get("json_schema"),
                    max_output_tokens=int(body.get("max_output_tokens", 16000)),
                    timeout=body.get("timeout"), cache_ttl=ttl,
                )
            except (BackendError, KeyError, ValueError) as exc:
                return self._send(200, {"ok": False, "error": str(exc)})
            except Exception as exc:  # noqa: BLE001
                log.exception("complete failed")
                return self._send(200, {"ok": False, "error": f"{type(exc).__name__}: {exc}"})
            return self._send(200, {
                "ok": True, "text": comp.text, "model": comp.model, "usage": comp.usage,
                "latency_ms": comp.latency_ms, "stop_reason": comp.stop_reason,
                "cost_usd": pricing.cost(body["model"], comp.usage, self.engine.cache_ttl(body["model"], ttl)),
            })
        if path == "/v1/reload":
            self.engine.reload()
            return self._send(200, {"ok": True})
        if path == "/v1/refresh":  # pages are maintained by prompting-guides; just re-read the pack
            self.engine.reload()
            return self._send(200, {"ok": True, "pack": self.engine.warm_guidance()})
        return self._send(404, {"ok": False, "error": "not found"})


def serve() -> None:
    setup_logging()
    token = ensure_token()
    engine = Engine()
    status = engine.load_keys()
    log.info("service starting, version %s, keys: %s", __version__, status)

    def warm():
        try:
            log.info("guidance pack: %s", engine.warm_guidance())
        except RuntimeError as exc:
            log.error("%s", exc)
            return
        for lab in ("anthropic", "openai", "google", "other"):
            try:
                engine.guidance_for(engine.target_for(Surface(), lab=lab))
            except Exception as exc:  # noqa: BLE001
                log.error("guidance for %s unavailable: %s", lab, exc)

    threading.Thread(target=warm, daemon=True).start()
    Handler.engine = engine
    Handler.token = token
    host, port = engine.cfg["service"]["host"], int(engine.cfg["service"]["port"])
    if host not in ("127.0.0.1", "localhost", "::1"):
        raise SystemExit("refusing to listen on a non-loopback address")
    ThreadingHTTPServer.request_queue_size = 64  # default 5 resets bursts of parallel eval calls
    httpd = ThreadingHTTPServer((host, port), Handler)
    httpd.daemon_threads = True
    log.info("listening on http://%s:%s", host, port)
    httpd.serve_forever()
