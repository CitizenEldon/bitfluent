"""Read API keys once from 1Password, into this process's memory only.

Uses the 1Password CLI (`op`, or the path in config `[onepassword] cli`).

Keys are never written to disk, logged, or put into os.environ (an ANTHROPIC_API_KEY or
OPENAI_API_KEY in the environment would switch Claude Code and Codex to API billing).
"""

import logging
import shutil
import subprocess
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

log = logging.getLogger(__name__)


def _read(ref: str, cli: str) -> str:
    # The child gets a copy of our environment only; nothing is exported back.
    out = subprocess.run(
        [cli, "read", ref], capture_output=True, text=True, timeout=30, check=False
    )
    if out.returncode != 0:
        raise RuntimeError(f"1Password read failed for {ref!r}: {out.stderr.strip()[:200]}")
    return out.stdout.strip()


def load(refs: dict[str, str], cli: str = "op") -> dict[str, str]:
    """Return {provider: key} for every reference that could be read (in parallel)."""
    keys: dict[str, str] = {}
    with ThreadPoolExecutor(max_workers=len(refs) or 1) as pool:
        futures = {name: pool.submit(_read, ref, cli) for name, ref in refs.items()}
    for name, fut in futures.items():
        try:
            keys[name] = fut.result()
        except Exception as exc:  # noqa: BLE001 - one missing key shouldn't stop the others
            log.error("key %s unavailable: %s", name, exc)
    return keys
