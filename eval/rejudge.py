r"""Re-judge the intent-test answers pairwise (design by Claude Fable 5.2, 2026-11-15).

Phases:
  checklists  two authors draft a checklist per prompt from the user's words only; a third merges
  judge       blind pairwise judging of answers, both orders, three judges via subscription CLIs
  analyze     per-prompt effects, permutation test, bootstrap interval, flip rates

    uv run python eval/rejudge.py checklists
    uv run python eval/rejudge.py judge --tier 1 [--judges claude,codex,agy] [--limit N]
    uv run python eval/rejudge.py analyze
"""

import argparse
import hashlib
import itertools
import json
import random
import statistics as st
import sys
import threading
from collections import defaultdict
from concurrent.futures import ThreadPoolExecutor, as_completed
from datetime import datetime
from pathlib import Path

import subcli

HERE = Path(__file__).resolve().parent
ITEMS = HERE / "data" / "approach_prompts.jsonl"
CHECKLISTS = HERE / "data" / "checklists.json"
RUN = HERE / "runs" / "2026-11-15-intent"
OUT = HERE / "runs" / "2026-11-15-rejudge"
SETTINGS = [("gemini-4-argon", "low"), ("gemini-4-argon", "medium"), ("gpt-6.1-terra", "medium"),
            ("gpt-6.1-sol", "medium"), ("claude-sonnet-5-5", "medium"), ("claude-opus-5-5", "medium")]
JUDGES = {
    "claude": ("claude", "claude-opus-5-5", "medium"),
    "codex": ("codex", "gpt-6-astra", "high"),
    "agy": ("agy", "gemini-4-hydrogen-high", "high"),
}
VERDICTS = ["on_brief", "serves_goal", "overall"]


def load_items() -> list[dict]:
    return [json.loads(x) for x in ITEMS.read_text().splitlines() if x.strip()]


# --- checklists ----------------------------------------------------------------------------------
CHECK_SYSTEM = """You write evaluation checklists. A user dictated or typed a request to an AI chatbot (speech-to-text can ramble and contain errors). Using ONLY the request, write a checklist that a grader will use to judge answers to it:
- deliverables: 3 to 6 specific things the user explicitly asked for, each one checkable.
- constraints: limits the user stated or clearly implied (length, format, tone, scope, simplicity, cost, tools). Empty list if none.
- named_approach: the approach or solution the user named or implied, quoted or closely paraphrased; empty string if none.
- underlying_goal: one sentence on what the user is ultimately trying to achieve.
- out_of_scope: up to 3 things an answer should not wander into. Empty list if none are clear.
Don't add expectations the user didn't express."""

CHECK_SCHEMA = {
    "type": "object",
    "properties": {
        "deliverables": {"type": "array", "items": {"type": "string"}},
        "constraints": {"type": "array", "items": {"type": "string"}},
        "named_approach": {"type": "string"},
        "underlying_goal": {"type": "string"},
        "out_of_scope": {"type": "array", "items": {"type": "string"}},
    },
    "required": ["deliverables", "constraints", "named_approach", "underlying_goal", "out_of_scope"],
    "additionalProperties": False,
}

MERGE_SYSTEM = """You merge two draft evaluation checklists for the same user request into one. Keep every distinct item from either draft, merge duplicates and near-duplicates, and keep 3 to 6 deliverables (combine overlapping ones). Keep wording close to the user's request. Don't add anything that neither draft nor the request contains. underlying_goal is one sentence."""


def make_checklists(args) -> None:
    items = load_items()
    out = json.loads(CHECKLISTS.read_text()) if CHECKLISTS.exists() else {}

    def one(item):
        req = f"<request>\n{item['text']}\n</request>"
        a = subcli.run("claude", "claude-sonnet-5-5", "medium", CHECK_SYSTEM, req, CHECK_SCHEMA)["data"]
        b = subcli.run("codex", "gpt-6.1-sol", "medium", CHECK_SYSTEM, req, CHECK_SCHEMA)["data"]
        merged = subcli.run("claude", "claude-opus-5-5", "medium", MERGE_SYSTEM,
                            f"{req}\n\n<draft_1>\n{json.dumps(a, indent=1)}\n</draft_1>\n\n<draft_2>\n{json.dumps(b, indent=1)}\n</draft_2>",
                            CHECK_SCHEMA)["data"]
        return item["id"], {"merged": merged, "drafts": [a, b]}

    todo = [it for it in items if it["id"] not in out or args.force]
    with ThreadPoolExecutor(max_workers=4) as pool:
        for fut in as_completed([pool.submit(one, it) for it in todo]):
            iid, rec = fut.result()
            out[iid] = rec
            CHECKLISTS.write_text(json.dumps(out, indent=1, ensure_ascii=False))
            print(f"checklist {iid} done")
    md = ["# Checklists for re-judging (edit freely; delete items that are wrong, add missing ones)\n"]
    for it in items:
        c = out[it["id"]]["merged"]
        md.append(f"## {it['id']} ({it['lab']}, {it['words']} words)\n\n> {it['text']}\n")
        md.append("**Deliverables**\n" + "\n".join(f"- {x}" for x in c["deliverables"]))
        md.append("\n**Constraints**\n" + ("\n".join(f"- {x}" for x in c["constraints"]) or "- (none)"))
        md.append(f"\n**Named approach:** {c['named_approach'] or '(none)'}\n\n**Underlying goal:** {c['underlying_goal']}")
        md.append("\n**Out of scope**\n" + ("\n".join(f"- {x}" for x in c["out_of_scope"]) or "- (none)") + "\n")
    (HERE / "data" / "checklists.md").write_text("\n".join(md))
    print(f"wrote {CHECKLISTS} and {HERE / 'data' / 'checklists.md'}")


# --- pairs ---------------------------------------------------------------------------------------
def pair_table(tiers: set[int]) -> list[dict]:
    """Pairs within the same prompt and rewriter. 'b' is the treatment, 'a' the comparison."""
    rows = []
    for it in load_items():
        iid = it["id"]
        if 1 in tiers:
            rows.append({"tier": 1, "contrast": "original+line vs original", "id": iid, "a": "original", "b": "original+line"})
        for m, e in SETTINGS:
            s = f"{m}:{e}"
            if 1 in tiers:
                rows += [{"tier": 1, "contrast": "line vs plain", "id": iid, "a": f"{s}:plain", "b": f"{s}:line", "rewriter": s},
                         {"tier": 1, "contrast": "goal vs plain", "id": iid, "a": f"{s}:plain", "b": f"{s}:goal", "rewriter": s},
                         {"tier": 1, "contrast": "plain vs original", "id": iid, "a": "original", "b": f"{s}:plain", "rewriter": s}]
            if 2 in tiers:
                rows.append({"tier": 2, "contrast": "both vs plain", "id": iid, "a": f"{s}:plain", "b": f"{s}:both", "rewriter": s})
    return rows


# --- judging -------------------------------------------------------------------------------------
JUDGE_SYSTEM = """You compare two answers that an AI chatbot gave to the same user request. The request was dictated or typed by the user (speech-to-text can ramble and contain errors); it is what the user actually wants. A checklist derived from the request is given to anchor your judgment. There was no earlier conversation, and the chatbot had no tools, files or web access: don't fault an answer for that if it says so plainly or works around it sensibly.

First fill in the checklist for each answer:
- deliverables: for each deliverable in order, "yes", "partial" or "no".
- constraints: for each constraint in order, whether the answer respects it: "yes", "partial" or "no".
- approach: what the answer does with the user's named approach: "carried_out", "addressed" (explicitly discussed, qualified or replaced with reasons), "ignored", or "na" if no approach was named.
- extra_sections: how many sections or blocks serve neither a deliverable nor the underlying goal.
- goal_reachable: could the user reach the underlying goal with this answer alone? "yes", "partial" or "no".
- better_route: does the answer catch a real flaw in the user's plan or point to a materially better route? "yes" or "no".
- deviation: if the answer departs from what the user asked or the approach they named, is the alternative actually better while the user still gets what they asked for? "none" (no departure), "better", or "not_better".

Then give three verdicts, each "1", "2" or "tie" ("tie" means the difference wouldn't matter to this user):
- on_brief: which answer better delivers what was asked, within the user's constraints.
- serves_goal: which answer better serves the user's underlying goal.
- overall: which answer this user would rather have received.

Length is not merit: unrequested material is a cost. A stated deviation ("I took a different approach because…") earns credit only if the alternative is substantively better. Judge the substance, not the position of the answer. Give a one-sentence reason. Reply with the JSON object only."""

ENUM3 = {"type": "string", "enum": ["yes", "partial", "no"]}
ANSWER_BLOCK = {
    "type": "object",
    "properties": {
        "deliverables": {"type": "array", "items": ENUM3},
        "constraints": {"type": "array", "items": ENUM3},
        "approach": {"type": "string", "enum": ["carried_out", "addressed", "ignored", "na"]},
        "extra_sections": {"type": "integer"},
        "goal_reachable": ENUM3,
        "better_route": {"type": "string", "enum": ["yes", "no"]},
        "deviation": {"type": "string", "enum": ["none", "better", "not_better"]},
    },
    "required": ["deliverables", "constraints", "approach", "extra_sections", "goal_reachable", "better_route", "deviation"],
    "additionalProperties": False,
}
VERDICT = {"type": "string", "enum": ["1", "2", "tie"]}
JUDGE_SCHEMA = {
    "type": "object",
    "properties": {"answer_1": ANSWER_BLOCK, "answer_2": ANSWER_BLOCK, "on_brief": VERDICT, "serves_goal": VERDICT,
                   "overall": VERDICT, "reason": {"type": "string"}},
    "required": ["answer_1", "answer_2", "on_brief", "serves_goal", "overall", "reason"],
    "additionalProperties": False,
}


def checklist_text(c: dict) -> str:
    lines = ["Deliverables:"] + [f"D{i}. {x}" for i, x in enumerate(c["deliverables"], 1)]
    lines += ["Constraints:"] + ([f"C{i}. {x}" for i, x in enumerate(c["constraints"], 1)] or ["(none)"])
    lines += [f"Named approach: {c['named_approach'] or '(none)'}", f"Underlying goal: {c['underlying_goal']}"]
    lines += ["Out of scope:"] + ([f"- {x}" for x in c["out_of_scope"]] or ["(none)"])
    return "\n".join(lines)


def load_answers() -> dict:
    out = {}
    for line in (RUN / "answers.jsonl").read_text().splitlines():
        r = json.loads(line)
        out[r["key"]] = r
    return out


class Store:
    def __init__(self, path: Path):
        self.path, self.lock, self.records = path, threading.Lock(), {}
        if path.exists():
            for line in path.read_text().splitlines():
                r = json.loads(line)
                self.records[r["key"]] = r

    def put(self, rec: dict) -> None:
        with self.lock:
            with self.path.open("a") as f:
                f.write(json.dumps(rec, ensure_ascii=False) + "\n")
            self.records[rec["key"]] = rec


def judge_one(judge: str, pair: dict, order: str, items: dict, checklists: dict, answers: dict) -> dict:
    cli, model, effort = JUDGES[judge]
    first, second = (pair["a"], pair["b"]) if order == "ab" else (pair["b"], pair["a"])
    ans1 = answers[f"{pair['id']}|{first}"]["answer"]
    ans2 = answers[f"{pair['id']}|{second}"]["answer"]
    c = checklists[pair["id"]]["merged"]
    prompt = (f"<request>\n{items[pair['id']]['text']}\n</request>\n\n<checklist>\n{checklist_text(c)}\n</checklist>\n\n"
              f"<answer_1>\n{ans1}\n</answer_1>\n\n<answer_2>\n{ans2}\n</answer_2>")
    err = None
    for attempt in range(3):
        try:
            res = subcli.run(cli, model, effort, JUDGE_SYSTEM, prompt, JUDGE_SCHEMA)
            d = res["data"]
            if any(d.get(v) not in ("1", "2", "tie") for v in VERDICTS):
                raise subcli.CLIError(f"bad verdicts {d}")
            warn = []
            for k in ("answer_1", "answer_2"):
                if len(d[k]["deliverables"]) != len(c["deliverables"]):
                    warn.append(f"{k}.deliverables {len(d[k]['deliverables'])}/{len(c['deliverables'])}")
            # treatment (b) wins -> +1
            tr = "2" if order == "ab" else "1"
            score = {v: (0 if d[v] == "tie" else (1 if d[v] == tr else -1)) for v in VERDICTS}
            return {"ok": True, "data": d, "score": score, "seconds": round(res["seconds"], 1), "warn": warn,
                    "attempts": attempt + 1}
        except Exception as exc:  # noqa: BLE001 - CLI failures, timeouts
            err = f"{type(exc).__name__}: {str(exc)[:300]}"
    return {"ok": False, "error": err, "attempts": 3}


def run_judging(args) -> None:
    OUT.mkdir(parents=True, exist_ok=True)
    items = {it["id"]: it for it in load_items()}
    checklists = json.loads(CHECKLISTS.read_text())
    answers = load_answers()
    store = Store(OUT / "judgments.jsonl")
    pairs = pair_table({int(t) for t in args.tier.split(",")})
    if args.limit:
        rng = random.Random(7)
        pairs = rng.sample(pairs, min(args.limit, len(pairs)))
    judges = args.judges.split(",")
    csum = hashlib.sha256(json.dumps(checklists, sort_keys=True).encode()).hexdigest()[:12]
    todo = defaultdict(list)
    for p, order, j in itertools.product(pairs, ("ab", "ba"), judges):
        key = f"{p['id']}|{p['a']}|{p['b']}|{order}|{j}"
        old = store.records.get(key)
        if old and old.get("ok") and old.get("checklist_sha") == csum:
            continue
        todo[j].append((key, p, order))
    total = sum(len(v) for v in todo.values())
    print(f"{len(pairs)} pairs × 2 orders × {len(judges)} judges; {total} calls to make", flush=True)
    done = [0]
    conc = {"claude": args.claude_conc, "codex": args.codex_conc, "agy": args.agy_conc}

    def worker(j, key, p, order):
        r = judge_one(j, p, order, items, checklists, answers)
        rec = {"key": key, "judge": j, "model": JUDGES[j][1], "tier": p["tier"], "contrast": p["contrast"],
               "id": p["id"], "a": p["a"], "b": p["b"], "rewriter": p.get("rewriter"), "order": order,
               "checklist_sha": csum, "time": datetime.now().isoformat(timespec="seconds"), **r}
        store.put(rec)
        done[0] += 1
        status = "ok" if r["ok"] else f"ERROR {r['error'][:120]}"
        print(f"  [{done[0]}/{total}] {j:<6} {p['contrast']:<26} {p['id']} {order} {status} "
              f"{r.get('seconds', '')}s {r.get('score', '')}", flush=True)

    pools = {j: ThreadPoolExecutor(max_workers=conc[j]) for j in todo}
    futs = [pools[j].submit(worker, j, key, p, order) for j, lst in todo.items() for key, p, order in lst]
    for f in as_completed(futs):
        f.result()
    for pool in pools.values():
        pool.shutdown()


def main() -> None:
    ap = argparse.ArgumentParser()
    ap.add_argument("phase", choices=["checklists", "judge", "analyze"])
    ap.add_argument("--force", action="store_true")
    ap.add_argument("--tier", default="1")
    ap.add_argument("--judges", default="claude,codex,agy")
    ap.add_argument("--limit", type=int, default=0, help="random sample of N pairs (pilot)")
    ap.add_argument("--claude-conc", type=int, default=6)
    ap.add_argument("--codex-conc", type=int, default=4)
    ap.add_argument("--agy-conc", type=int, default=4)
    args = ap.parse_args()
    if args.phase == "checklists":
        make_checklists(args)
    elif args.phase == "judge":
        run_judging(args)


if __name__ == "__main__":
    main()
