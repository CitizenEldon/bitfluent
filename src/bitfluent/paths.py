"""Filesystem locations used by the service, CLI and front end."""

import os
from pathlib import Path

# DATA holds config.toml, prompts/ and guidance/: the repository, or a folder the Mac app ships.
REPO = Path(__file__).resolve().parents[2]
DATA = Path(os.environ.get("BITFLUENT_DATA", REPO))
PROMPTS = DATA / "prompts"
GUIDANCE = DATA / "guidance"
CONFIG = DATA / "config.toml"

SUPPORT = Path.home() / "Library" / "Application Support" / "Bitfluent"
TOKEN = SUPPORT / "token"
HISTORY = SUPPORT / "history.jsonl"
USER_CONFIG = SUPPORT / "config.toml"  # optional overrides of config.toml
LOGS = Path.home() / "Library" / "Logs" / "Bitfluent"


def ensure_dirs() -> None:
    SUPPORT.mkdir(parents=True, exist_ok=True)
    SUPPORT.chmod(0o700)
    LOGS.mkdir(parents=True, exist_ok=True)
