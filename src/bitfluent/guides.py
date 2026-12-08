"""The prompting-guides pack for the app: where it lives, installing it with progress, keeping it current.

A pack at ~/.agents/skills/prompting-guides (the prompting-guides tool's own install, with its own
watcher) is used as is. Otherwise the engine keeps its own copy in Application Support, installed on
request and updated while the engine runs: signals hourly, everything daily (SPEC §10).
"""

import logging
import threading
import time
import tomllib
import urllib.request
from pathlib import Path

from . import paths
from .guidance import DEFAULT_PACK as SHARED_PACK

log = logging.getLogger(__name__)
APP_PACK = paths.SUPPORT / "prompting-guides"
MANIFEST_URL = "https://raw.githubusercontent.com/CitizenEldon/prompting-guides/main/manifest.toml"
LATEST_MANIFEST = paths.SUPPORT / "prompting-guides-manifest.toml"
CHECK_EVERY_S = 3600


def pack_path() -> Path:
    return SHARED_PACK if (SHARED_PACK / "index.json").exists() else APP_PACK


def app_owned() -> bool:
    return pack_path() == APP_PACK


def outdated() -> bool:
    """The app's own pack was written before packs had reading files for the rewriter."""
    return app_owned() and (APP_PACK / "index.json").exists() and not (APP_PACK / "views" / "rewrite").is_dir()


class Guides:
    """Install and update state for the app-owned pack; one per engine."""

    def __init__(self, on_change=None):
        self.on_change = on_change or (lambda: None)
        self._lock = threading.Lock()
        self.state, self.error, self.labs = "idle", "", {}
        self._thread: threading.Thread | None = None

    def status(self, index: dict | None = None) -> dict:
        with self._lock:  # progress while a run is going; otherwise what the pack holds
            labs = [dict(v) for v in self.labs.values()] if self.state == "running" else []
        if not labs and index:  # per lab, with its pages and its newest change
            names = {lab["id"]: lab["name"] for lab in index.get("labs", []) if isinstance(lab, dict)}
            per: dict[str, dict] = {}
            for page in index.get("pages", []):
                row = per.setdefault(
                    page["lab"],
                    {
                        "lab": page["lab"],
                        "name": names.get(page["lab"], page["lab"]),
                        "done": 0,
                        "total": 0,
                        "failed": 0,
                        "last_changed": "",
                    },
                )
                row["done"] += 1
                row["total"] += 1
                row["failed"] += 1 if page.get("stale") else 0
                row["last_changed"] = max(row["last_changed"], page.get("fetched_at", ""))
                row.setdefault("pages", []).append({"title": page.get("title") or page["slug"], "url": page["url"]})
            labs = list(per.values())
        with self._lock:
            return {
                "state": self.state,
                "error": self.error,
                "labs": labs,
                "path": str(pack_path()),
                "managed_by": "app" if app_owned() else "prompting-guides",
            }

    def start(self, full: bool = True) -> bool:
        """Install or update in the background; False if a run is already going."""
        with self._lock:
            if self._thread and self._thread.is_alive():
                return False
            self.state, self.error, self.labs = "running", "", {}
            self._thread = threading.Thread(target=self._run, args=(full,), daemon=True)
            self._thread.start()
            return True

    def _manifest(self):
        from prompting_guides import core, net

        try:  # the newest model and page list, so new models arrive without an app update
            request = urllib.request.Request(MANIFEST_URL, headers={"User-Agent": net.USER_AGENT})
            with urllib.request.urlopen(request, timeout=15) as resp:
                text = resp.read().decode()
            tomllib.loads(text)
            core.write_if_changed(LATEST_MANIFEST, text)
        except Exception as exc:  # noqa: BLE001 - fall back to the last copy or the one shipped
            log.warning("latest manifest unavailable: %s", exc)
        return core.load_manifest(LATEST_MANIFEST if LATEST_MANIFEST.exists() else core.MANIFEST)

    def _run(self, full: bool) -> None:
        try:
            from prompting_guides import core, watcher

            core.STATE = paths.SUPPORT / "prompting-guides-state.json"
            manifest = self._manifest()
            names = {lab.id: lab.name for lab in manifest.labs}

            def progress(lab, done, total, failed):
                with self._lock:
                    self.labs[lab] = {
                        "lab": lab,
                        "name": names.get(lab, lab),
                        "done": done,
                        "total": total,
                        "failed": failed,
                    }

            APP_PACK.mkdir(parents=True, exist_ok=True)
            result = watcher.watch(
                APP_PACK, force_full=full, manifest=manifest, use_git=False, notify_changes=False, progress=progress
            )
            log.info("guides %s: %s", "installed" if full else "checked", result.get("summary") or "no changes")
            with self._lock:
                self.state = "done"
            self.on_change()
        except Exception as exc:
            log.exception("guides update failed")
            with self._lock:
                self.state, self.error = "failed", str(exc)[:300]

    def keep_current(self, enabled=lambda: True) -> None:
        """Hourly pass for the app-owned pack (`watcher.watch` decides between signals and a full refresh)."""

        def loop():
            while True:
                time.sleep(CHECK_EVERY_S)
                if enabled() and app_owned() and (APP_PACK / "index.json").exists():
                    self.start(full=False)

        threading.Thread(target=loop, daemon=True).start()
