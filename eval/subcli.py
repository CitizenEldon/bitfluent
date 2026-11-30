"""Run a prompt through a subscription CLI (Claude Code, Codex, Antigravity) with a JSON schema.

Calls the real binaries (not the ~/Developer/.ai wrappers, which switch to a scratch workspace)
from an empty working directory, so no project instructions leak into the call. No API keys are
involved: each CLI uses its own subscription login.
"""

import json
import os
import subprocess
import tempfile
import time
from pathlib import Path

CLAUDE = "/opt/homebrew/bin/claude"
CODEX = "/opt/homebrew/bin/codex"
AGY = "/opt/homebrew/bin/agy"
EMPTY = Path(tempfile.gettempdir()) / "prompt-revision-judging-empty"


class CLIError(Exception):
    pass


def _env() -> dict:
    env = dict(os.environ)
    for k in ("ANTHROPIC_API_KEY", "OPENAI_API_KEY", "GEMINI_API_KEY", "GOOGLE_API_KEY"):
        env.pop(k, None)  # never let a key switch a CLI from subscription to API billing
    return env


def run(cli: str, model: str, effort: str, system: str, prompt: str, schema: dict, timeout: int = 900) -> dict:
    """Return {"data": parsed JSON, "seconds": float, "usage": dict}. Raises CLIError."""
    EMPTY.mkdir(exist_ok=True)
    start = time.monotonic()
    with tempfile.TemporaryDirectory() as td:
        schema_path = Path(td) / "schema.json"
        schema_path.write_text(json.dumps(schema))
        if cli == "claude":
            cmd = [CLAUDE, "-p", "--model", model, "--effort", effort, "--system-prompt", system, "--tools", "",
                   "--setting-sources", "", "--strict-mcp-config", "--no-session-persistence",
                   "--output-format", "json", "--json-schema", json.dumps(schema)]
            out = subprocess.run(cmd, input=prompt, capture_output=True, text=True, timeout=timeout,
                                 cwd=EMPTY, env=_env())
            text = out.stdout[out.stdout.find("{"):] if "{" in out.stdout else ""
            try:
                d = json.loads(text)
            except json.JSONDecodeError as exc:
                raise CLIError(f"claude: unparsable output (exit {out.returncode}): {out.stdout[-300:]} {out.stderr[-300:]}") from exc
            if d.get("is_error") or d.get("structured_output") is None:
                raise CLIError(f"claude: {str(d.get('result') or d)[:300]}")
            return {"data": d["structured_output"], "seconds": time.monotonic() - start, "usage": d.get("usage") or {}}
        if cli == "codex":
            out_path = Path(td) / "out.json"
            cmd = [CODEX, "exec", "--skip-git-repo-check", "--ephemeral", "-s", "read-only", "-m", model,
                   "-c", f"model_reasoning_effort={effort}", "--output-schema", str(schema_path), "-o", str(out_path), "-"]
            out = subprocess.run(cmd, input=f"{system}\n\n{prompt}", capture_output=True, text=True,
                                 timeout=timeout, cwd=EMPTY, env=_env())
            if not out_path.exists() or not out_path.read_text().strip():
                raise CLIError(f"codex: no output (exit {out.returncode}): {out.stdout[-300:]} {out.stderr[-300:]}")
            try:
                return {"data": json.loads(out_path.read_text()), "seconds": time.monotonic() - start, "usage": {}}
            except json.JSONDecodeError as exc:
                raise CLIError(f"codex: unparsable output: {out_path.read_text()[:300]}") from exc
        if cli == "agy":
            prompt_path = Path(td) / "prompt.txt"
            prompt_path.write_text(f"{system}\n\n{prompt}")
            cmd = [AGY, "--model", model, "--output-format", "json", "--json-schema", str(schema_path),
                   f"--print=Read the instructions below and reply with the JSON object only.\n\n{system}\n\n{prompt}"]
            out = subprocess.run(cmd, capture_output=True, text=True, timeout=timeout, cwd=EMPTY, env=_env())
            text = out.stdout[out.stdout.find("{"):] if "{" in out.stdout else ""
            try:
                d = json.loads(text)
            except json.JSONDecodeError as exc:
                raise CLIError(f"agy: unparsable output (exit {out.returncode}): {out.stdout[-300:]} {out.stderr[-300:]}") from exc
            if d.get("status") != "SUCCESS" or not isinstance(d.get("structured_output"), dict):
                raise CLIError(f"agy: {str(d)[:300]}")
            return {"data": d["structured_output"], "seconds": time.monotonic() - start, "usage": d.get("usage") or {}}
    raise CLIError(f"unknown cli {cli}")
