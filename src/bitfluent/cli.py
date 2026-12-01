"""Command line: `bitfluent serve | rewrite | status | history | refresh | install-agent | uninstall-agent`."""

import argparse
import json
import os
import subprocess
import sys
from pathlib import Path

from . import client, paths

LABEL = "local.bitfluent.service"
PLIST = Path.home() / "Library" / "LaunchAgents" / f"{LABEL}.plist"


def _print(obj) -> None:
    print(json.dumps(obj, indent=2, ensure_ascii=False))


def cmd_serve(args) -> None:
    from .service import serve

    serve(app=args.app)


def cmd_rewrite(args) -> None:
    text = sys.stdin.read() if args.file in (None, "-") else Path(args.file).read_text()
    context = Path(args.context_file).read_text() if args.context_file else ""
    lab, label = args.lab, args.model_label
    if args.target:  # shorthand "lab" or "lab:picker label", e.g. "anthropic:Sonnet 5.5"
        lab, _, label2 = args.target.partition(":")
        label = label2 or label
    body = {
        "text": text,
        "lab": lab or "",
        "model_label": label or "",
        "context": context,
        "surface": {"bundle_id": args.bundle_id or "", "url": args.url or "", "terminal_process": args.terminal or ""},
        "log_history": not args.no_history,
    }
    if args.rewriter:
        body["rewriter"] = {"model": args.rewriter, "effort": args.effort}
    try:
        res = client.call("POST", "/v1/rewrite", body, timeout=180)
    except client.ServiceUnavailable as exc:
        sys.exit(f"bitfluent: {exc}")
    if args.json:
        _print(res)
    elif res.get("ok"):
        print(res["rewrite"])
        t, r = res["target"], res["rewriter"]
        print(f"\n[{t['model']} in {t['surface']} | {r.get('served_by', r['model'])} {r['effort']} | "
              f"{res['latency_ms']} ms | ${res.get('cost_usd')}]", file=sys.stderr)
    else:
        sys.exit(f"bitfluent: {res.get('error')}")


def cmd_status(_args) -> None:
    try:
        _print(client.call("GET", "/v1/health", timeout=5))
    except client.ServiceUnavailable as exc:
        sys.exit(f"bitfluent: {exc}")


def cmd_history(args) -> None:
    from .engine import Engine

    _print(Engine.last(args.n))


def cmd_refresh(_args) -> None:
    """Guidance pages are downloaded by the separate prompting-guides tool; run it, then reload."""
    tool = Path.home() / "Developer" / "prompting-guides" / ".venv" / "bin" / "prompting-guides"
    if tool.exists():
        subprocess.run([str(tool), "fetch"], check=False)
    else:
        print("prompting-guides isn't installed; the rewriter uses whatever pack is already there")
    try:  # let a running service pick up the new pages
        client.call("POST", "/v1/reload", {}, timeout=5)
    except client.ServiceUnavailable:
        pass


def cmd_install_agent(_args) -> None:
    program = paths.REPO / ".venv" / "bin" / "bitfluent"
    if not program.exists():
        sys.exit(f"missing {program}; run `uv sync` first")
    paths.ensure_dirs()
    template = (paths.REPO / "launchd" / "bitfluent.plist.template").read_text()
    plist = template.format(label=LABEL, program=program, repo=paths.REPO, logs=paths.LOGS)
    PLIST.parent.mkdir(parents=True, exist_ok=True)
    domain = f"gui/{os.getuid()}"
    subprocess.run(["launchctl", "bootout", f"{domain}/{LABEL}"], capture_output=True)
    PLIST.write_text(plist)
    subprocess.run(["launchctl", "bootstrap", domain, str(PLIST)], check=True)
    print(f"installed and started {LABEL} ({PLIST})")


def cmd_uninstall_agent(_args) -> None:
    subprocess.run(["launchctl", "bootout", f"gui/{os.getuid()}/{LABEL}"], capture_output=True)
    PLIST.unlink(missing_ok=True)
    print(f"removed {LABEL}")


def cmd_restart(_args) -> None:
    subprocess.run(["launchctl", "kickstart", "-k", f"gui/{os.getuid()}/{LABEL}"], check=True)
    print(f"restarted {LABEL}")


def main() -> None:
    p = argparse.ArgumentParser(prog="bitfluent")
    sub = p.add_subparsers(dest="cmd", required=True)
    s = sub.add_parser("serve", help="run the background service (the LaunchAgent runs this)")
    s.add_argument("--app", action="store_true", help="run as the Mac app's engine (SPEC §10)")
    s.set_defaults(fn=cmd_serve)

    r = sub.add_parser("rewrite", help="rewrite a draft from stdin or a file through the service")
    r.add_argument("file", nargs="?", help="draft file (default: stdin)")
    r.add_argument("--target", help='"anthropic", "openai", "google", "other", optionally ":<picker label>"')
    r.add_argument("--lab")
    r.add_argument("--model-label", help='picker label, e.g. "Sonnet 5.5" or "GPT-6.1 Terra"')
    r.add_argument("--bundle-id")
    r.add_argument("--url")
    r.add_argument("--terminal", help="agent CLI process name, e.g. claude or codex")
    r.add_argument("--context-file")
    r.add_argument("--rewriter", help="override the rewriter model, e.g. claude-haiku-5-5")
    r.add_argument("--effort", default="medium")
    r.add_argument("--json", action="store_true")
    r.add_argument("--no-history", action="store_true")
    r.set_defaults(fn=cmd_rewrite)

    sub.add_parser("status", help="service health").set_defaults(fn=cmd_status)
    h = sub.add_parser("history", help="last rewrites (local history)")
    h.add_argument("-n", type=int, default=1)
    h.set_defaults(fn=cmd_history)
    sub.add_parser("refresh", help="run prompting-guides fetch, then reload the service").set_defaults(fn=cmd_refresh)
    sub.add_parser("install-agent", help="install and start the LaunchAgent").set_defaults(fn=cmd_install_agent)
    sub.add_parser("uninstall-agent").set_defaults(fn=cmd_uninstall_agent)
    sub.add_parser("restart", help="restart the LaunchAgent").set_defaults(fn=cmd_restart)

    args = p.parse_args()
    args.fn(args)
