"""Small HTTP client for the local service (used by the CLI and the eval harness)."""

import json
import urllib.error
import urllib.request

from . import config, paths


class ServiceUnavailable(Exception):
    pass


def call(method: str, path: str, body: dict | None = None, timeout: float = 120) -> dict:
    cfg = config.load()["service"]
    if not paths.TOKEN.exists():
        raise ServiceUnavailable("no token file; is the service installed and running?")
    token = paths.TOKEN.read_text().strip()
    data = json.dumps(body).encode() if body is not None else None
    req = urllib.request.Request(
        f"http://{cfg['host']}:{cfg['port']}{path}",
        data=data,
        method=method,
        headers={"Authorization": f"Bearer {token}", "Content-Type": "application/json"},
    )
    try:
        with urllib.request.urlopen(req, timeout=timeout) as resp:
            return json.loads(resp.read())
    except urllib.error.HTTPError as exc:
        return json.loads(exc.read() or b'{"ok": false}') | {"status": exc.code}
    except (urllib.error.URLError, ConnectionError) as exc:
        raise ServiceUnavailable(f"service not reachable: {exc}") from exc
