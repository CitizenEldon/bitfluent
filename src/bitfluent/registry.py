"""The public model list: model names, API ids, the short names apps show, and prices (SPEC §2, §5).

The engine downloads the list at most once a day, so a new model needs no app update. Without a
usable download it reads the copy the app was built with, and without that the tables in targets.py
and pricing.py are used alone.
"""

import json
import logging
import threading
import time
import urllib.request
from datetime import UTC, datetime
from pathlib import Path

from . import __version__, paths

log = logging.getLogger(__name__)
URL = "https://raw.githubusercontent.com/CitizenEldon/prompting-guides/model-list/models.json"
SAVED = paths.SUPPORT / "models-overview.json"  # Access.pickerWords in the app reads it too
SHIPPED = paths.DATA / "models-overview.json"  # downloaded by app/engine.sh
SCHEMA = 5
MAX_AGE_S = 24 * 3600
_cache: dict[Path, tuple[float, dict]] = {}


def _parse(text: str) -> dict:
    """The fields used here; raises when the file isn't a registry this version can read."""
    data = json.loads(text)
    if data["meta"]["schema_version"] != SCHEMA:
        raise ValueError(f"registry schema {data['meta']['schema_version']}, expected {SCHEMA}")
    models = [{k: m[k] for k in ("name", "api_id", "aliases", "status")} for m in data["models"]]
    if not models:
        raise ValueError("the registry lists no models")
    fields = ("model", "input", "cache_input", "output", "effective_from", "valid_through")
    # Standard rates for requests in the lowest input-token band.
    rates = [{k: p[k] for k in fields} for p in data["pricing"] if p["mode"] == "Standard" and not p["min_input"]]
    return {"models": models, "rates": rates}


def _load() -> dict:
    for path in (SAVED, SHIPPED):
        try:
            mtime = path.stat().st_mtime
            if _cache.get(path, (None,))[0] != mtime:
                _cache[path] = (mtime, _parse(path.read_text()))
            return _cache[path][1]
        except FileNotFoundError:
            continue
        except (OSError, ValueError, KeyError, TypeError) as exc:
            log.warning("ignoring %s: %s", path, exc)
    return {"models": [], "rates": []}


def models() -> list[dict]:
    """Each model's name, api_id, aliases and status (current or retired)."""
    return _load()["models"]


def names() -> dict[str, str]:
    """Display name for each API id and alias."""
    return {key: m["name"] for m in models() for key in (m["api_id"], *m["aliases"])}


def price(model_id: str) -> tuple[float, float, float] | None:
    """Today's (input, cached input, output) in USD per 1M tokens, or None when the registry has none."""
    name, today = names().get(model_id), datetime.now(UTC).date().isoformat()
    for r in _load()["rates"]:
        if (
            r["model"] == name
            and (r["effective_from"] or "") <= today <= (r["valid_through"] or "9999")
            and r["input"] is not None
            and r["output"] is not None
        ):
            return r["input"], r["input"] if r["cache_input"] is None else r["cache_input"], r["output"]
    return None


def refresh() -> None:
    """Download the registry; on any failure the last good copy stays."""
    try:
        request = urllib.request.Request(URL, headers={"User-Agent": f"Bitfluent/{__version__}"})
        with urllib.request.urlopen(request, timeout=15) as resp:
            text = resp.read().decode()
        found = _parse(text)
        partial = SAVED.with_suffix(".partial")
        partial.write_text(text)
        partial.replace(SAVED)
        log.info("model registry: %d models", len(found["models"]))
    except Exception as exc:  # noqa: BLE001 - offline, or the site is down or changed
        log.warning("model registry unavailable: %s", exc)


def keep_current() -> None:
    """Download now if the saved copy is a day old, then look again every hour."""

    def loop():
        while True:
            if not SAVED.exists() or time.time() - SAVED.stat().st_mtime > MAX_AGE_S:
                refresh()
            time.sleep(3600)

    threading.Thread(target=loop, daemon=True).start()
