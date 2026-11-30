"""Filesystem locations used by the service, CLI and front end."""

from pathlib import Path

REPO = Path(__file__).resolve().parents[2]
PROMPTS = REPO / "prompts"
GUIDANCE = REPO / "guidance"
CONFIG = REPO / "config.toml"

SUPPORT = Path.home() / "Library" / "Application Support" / "prompt-revision"
TOKEN = SUPPORT / "token"
HISTORY = SUPPORT / "history.jsonl"
USER_CONFIG = SUPPORT / "config.toml"  # optional overrides of config.toml
LOGS = Path.home() / "Library" / "Logs" / "prompt-revision"


def ensure_dirs() -> None:
    SUPPORT.mkdir(parents=True, exist_ok=True)
    SUPPORT.chmod(0o700)
    LOGS.mkdir(parents=True, exist_ok=True)
