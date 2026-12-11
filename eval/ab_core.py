r"""Before/after check of a rewrite-core change: each draft rewritten with two cores by each rewriter.

Calls the running service (POST /v1/rewrite with core_template, history off). Writes a Markdown
report to eval/runs/ab-<time>.md (Git-ignored; it holds the drafts).

    uv run python eval/ab_core.py --data eval/data/ab_cases.jsonl \
        --old-ref origin/main --candidates gemini-4-hydrogen:low,claude-sonnet-5-5:medium

Each line of --data: {"id", "text", "lab"} and optionally "bundle_id", "app_mode", "url", "note".
"""

import argparse
import json
import subprocess
from concurrent.futures import ThreadPoolExecutor
from datetime import datetime
from pathlib import Path

from bitfluent import client

HERE = Path(__file__).resolve().parent
CORE = "prompts/rewrite_core.md"


def rewrite(item: dict, model: str, effort: str, core: str) -> dict:
    body = {
        "text": item["text"],
        "lab": item["lab"],
        "surface": {k: item.get(k, "") for k in ("bundle_id", "app_mode", "url", "terminal_process")},
        "rewriter": {"model": model, "effort": effort},
        "core_template": core,
        "log_history": False,
    }
    return client.call("POST", "/v1/rewrite", body, timeout=400)


def main() -> None:
    ap = argparse.ArgumentParser()
    ap.add_argument("--data", required=True, type=Path)
    ap.add_argument("--old-ref", default="origin/main", help="Git ref of the 'before' core")
    ap.add_argument("--candidates", default="gemini-4-hydrogen:low")
    ap.add_argument("--repeats", type=int, default=1)
    args = ap.parse_args()

    repo = HERE.parent
    old = subprocess.run(
        ["git", "show", f"{args.old_ref}:{CORE}"], cwd=repo, check=True, capture_output=True, text=True
    ).stdout
    new = (repo / CORE).read_text()
    items = [json.loads(x) for x in args.data.read_text().splitlines() if x.strip()]
    cands = [c.split(":") if ":" in c else (c, "medium") for c in args.candidates.split(",")]

    jobs = [
        (it, m, e, label, core, r)
        for it in items
        for m, e in cands
        for r in range(args.repeats)
        for label, core in (("before", old), ("after", new))
    ]
    with ThreadPoolExecutor(4) as pool:
        results = list(pool.map(lambda j: rewrite(j[0], j[1], j[2], j[4]), jobs))

    cost = sum(r.get("cost_usd") or 0 for r in results)
    lines = [f"# Rewrite core: {args.old_ref} vs working tree", "", f"{len(jobs)} rewrites, ${cost:.3f}", ""]
    by = {(j[0]["id"], j[1], j[3], j[5]): r for j, r in zip(jobs, results)}
    for it in items:
        lines += [f"## {it['id']}", ""] + ([f"_{it['note']}_", ""] if it.get("note") else [])
        lines += ["**Draft**", "", "> " + it["text"].replace("\n", "\n> "), ""]
        for m, e in cands:
            for rep in range(args.repeats):
                for label in ("before", "after"):
                    r = by[(it["id"], m, label, rep)]
                    out = r.get("rewrite") if r.get("ok") else f"ERROR: {r.get('error')}"
                    tag = f"{m} ({e}){f' #{rep + 1}' if args.repeats > 1 else ''}, {label}"
                    lines += [f"**{tag}** · {r.get('latency_ms')} ms", "", "```text", out or "", "```", ""]
    path = HERE / "runs" / f"ab-{datetime.now().astimezone():%Y%m%d-%H%M%S}.md"
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text("\n".join(lines))
    print(path, f"${cost:.3f}")


if __name__ == "__main__":
    main()
