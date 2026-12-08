r"""Blind, judged model comparison of the rewriters (SPEC §8).

Every model call goes through the running service (POST /v1/rewrite and /v1/complete); this
script never loads API keys. Outputs: eval/runs/<run_id>/ (rewrites.jsonl, judgments.jsonl,
costs.jsonl, run.json) and eval/reports/<date>/report.{md,html}. All of them are Git-ignored.

    uv run python eval/run_eval.py --data eval/data/synthetic.jsonl --limit 1 \
        --candidates claude-haiku-5-5,gpt-6-luna --judges gemini-4-carbon
"""

import argparse
import hashlib
import html
import json
import math
import random
import re
import sys
import threading
import time
from collections import defaultdict, deque
from concurrent.futures import FIRST_COMPLETED, ThreadPoolExecutor, wait
from dataclasses import dataclass, field
from datetime import date, datetime
from functools import cache
from pathlib import Path
from statistics import mean

from bitfluent import client, config, guidance, pricing, targets
from bitfluent.config import provider_for

HERE = Path(__file__).resolve().parent
RUNS = HERE / "runs"
REPORTS = HERE / "reports"
DEFAULT_DATA = HERE / "data" / "dictations.jsonl"
CORE_FILE = HERE.parent / "prompts" / "rewrite_core.md"

CANDIDATES = [
    "claude-haiku-5-5",
    "claude-sonnet-5-5",
    "claude-opus-5-5",
    "gpt-6-luna",
    "gpt-6.1-terra",
    "gpt-6.1-sol",
    "gemini-4-hydrogen",
    "gemini-4-argon",
]
JUDGES = ["claude-fable-5-2", "gpt-6-astra", "gemini-4-carbon"]
CRITERIA = ["faithfulness", "order_clarity", "repetition", "specificity", "guidance_fit", "gap_handling", "length"]
LISTS = ["additions", "omissions", "meaning_changes"]
LABS = ["anthropic", "openai", "google"]
EFFORT = "medium"
CACHE_TTL = "5m"  # Anthropic: calls sharing a prefix start minutes apart, so 5m beats 1h's 2x write
GEMINI_URL = "https://gemini.google.com/app"
FAST_P50_MS = 2500
PASSES = (1, 2)
REQUIRED = {"id", "date", "bundle_id", "app", "lab", "surface", "words", "text"}


# --- data and storage ---------------------------------------------------------------------------
def load_data(path: Path, limit: int | None) -> list[dict]:
    items = [json.loads(x) for x in path.read_text().splitlines() if x.strip()]
    for i, it in enumerate(items, 1):
        missing = REQUIRED - it.keys()
        if missing:
            sys.exit(f"{path}: item {i} lacks {sorted(missing)}")
        if it["lab"] not in LABS:
            sys.exit(f"{path}: item {i} has unknown lab {it['lab']!r}")
    return items[:limit] if limit else items


def surface_for(item: dict) -> dict:
    if item["lab"] == "google":  # the Gemini dictations were re-targeted at the web app
        return {"bundle_id": "", "url": GEMINI_URL, "terminal_process": ""}
    return {"bundle_id": item["bundle_id"], "url": "", "terminal_process": ""}


def target_for(item: dict) -> targets.Target:
    """The target the service resolves for the same surface, product aliases included."""
    target = targets.resolve(targets.Surface(**surface_for(item)), lab_override=item["lab"])
    return guidance.apply_aliases(target, _pack())


class Store:
    """Append-only JSONL keyed by record["key"]; the last record for a key wins."""

    def __init__(self, path: Path):
        self.path = path
        self.records: dict[str, dict] = {}
        if path.exists():
            for line in path.read_text().splitlines():
                if line.strip():
                    rec = json.loads(line)
                    self.records[rec["key"]] = rec

    def put(self, rec: dict) -> None:
        with self.path.open("a") as f:
            f.write(json.dumps(rec, ensure_ascii=False) + "\n")
        self.records[rec["key"]] = rec


class Ledger:
    """Every billed call, including retries and rejected outputs; the budget counts this."""

    def __init__(self, path: Path):
        self.path = path
        self.entries = [json.loads(x) for x in path.read_text().splitlines() if x.strip()] if path.exists() else []

    def add(self, entry: dict) -> None:
        with self.path.open("a") as f:
            f.write(json.dumps(entry) + "\n")
        self.entries.append(entry)

    def total(self) -> float:
        return sum(e.get("cost_usd") or 0 for e in self.entries)


# --- budget ------------------------------------------------------------------------------------
class Budget:
    def __init__(self, limit: float, spent: float):
        self.limit, self.spent, self.reserved = limit, spent, 0.0
        self.lock = threading.Lock()

    def reserve(self, est: float) -> bool:
        with self.lock:
            if self.spent + self.reserved + est > self.limit:
                return False
            self.reserved += est
            return True

    def settle(self, est: float, actual: float) -> None:
        with self.lock:
            self.reserved -= est
            self.spent += actual


class Estimator:
    """Cost estimate per (kind, model). Warm calls: running mean of warm calls x1.25, else a cold
    call's measured usage re-priced with its cache writes as cache reads. Cold calls: the largest
    cold call x1.1. Until a call has been seen: a conservative default from the prompt size."""

    def __init__(self, entries: list[dict]):
        self.obs: dict[tuple, list[float]] = defaultdict(list)
        self.lock = threading.Lock()
        for e in entries:
            self.observe(e["kind"], e["model"], e.get("cold", False), e.get("cost_usd"), e.get("usage"))

    def observe(self, kind: str, model: str, cold: bool, cost: float | None, usage: dict | None = None) -> None:
        if cost is None:
            return
        with self.lock:
            self.obs[(kind, model, bool(cold))].append(cost)
            if cold and usage and usage.get("cache_write_tokens"):
                u = dict(usage)
                u["cached_input_tokens"] = u.get("cached_input_tokens", 0) + u.pop("cache_write_tokens")
                self.obs[(kind, model, "derived")].append(pricing.cost(model, u) or cost)

    def estimate(self, kind: str, model: str, cold: bool, default: float) -> float:
        with self.lock:
            warm, cold_l = self.obs[(kind, model, False)], self.obs[(kind, model, True)]
            derived = self.obs[(kind, model, "derived")]
            if cold:
                return max(cold_l) * 1.1 if cold_l else default
            if warm:
                return mean(warm) * 1.25
            if derived:
                return max(derived) * 1.25
            return max(cold_l) if cold_l else default


def default_cost(model: str, system_chars: int, user_chars: int, out_tokens: int, cold: bool) -> float:
    sys_tok, user_tok = system_chars / 3.0, user_chars / 3.0  # ~4 chars/token; err high
    usage = {"input_tokens": user_tok, "output_tokens": out_tokens}
    if provider_for(model) == "google" and cold:
        usage["input_tokens"] += sys_tok
    elif cold:
        usage["cache_write_tokens"] = sys_tok
    else:
        usage["cached_input_tokens"] = sys_tok
    ttl = "30m" if provider_for(model) == "openai" else CACHE_TTL
    return pricing.cost(model, usage, ttl) or 1.0


# --- scheduling ----------------------------------------------------------------------------------
@dataclass
class Task:
    kind: str  # rewrite | judge
    key: str
    model: str
    group: tuple
    payload: dict
    default_cost: float
    cold: bool = False
    est: float = 0.0


@dataclass
class Progress:
    phase: str
    total: int
    done: int = 0
    started: float = field(default_factory=time.monotonic)


def run_groups(
    tasks: list[Task],
    worker,
    budget: Budget,
    est: Estimator,
    on_done,
    concurrency: int,
    phase: str,
    is_warm=lambda group: False,
) -> bool:
    """Run tasks with at most `concurrency` in flight. Within a group (model x target lab) the first
    call runs alone so it writes the guidance prefix to the cache; the rest follow. Returns True
    when it stopped early (budget or service problem)."""
    groups: dict[tuple, deque[Task]] = {}
    for t in tasks:
        groups.setdefault(t.group, deque()).append(t)
    ready: deque[Task] = deque()
    for q in groups.values():
        first = q.popleft()
        first.cold = not is_warm(first.group)  # a resumed group may still have its prefix cached
        ready.append(first)
    in_flight: dict = {}
    stopped = False
    prog = Progress(phase, len(tasks))
    with ThreadPoolExecutor(max_workers=concurrency) as pool:
        while ready or in_flight:
            while ready and len(in_flight) < concurrency and not stopped:
                t = ready[0]
                t.est = est.estimate(t.kind, t.model, t.cold, t.default_cost)
                if not budget.reserve(t.est):
                    print(
                        f"  budget: next call ({t.model}, est ${t.est:.4f}) could pass ${budget.limit:.2f} "
                        f"(spent ${budget.spent:.4f}, in flight ${budget.reserved:.4f}); stopping"
                    )
                    stopped = True
                    break
                ready.popleft()
                in_flight[pool.submit(worker, t, budget, est)] = t
            if not in_flight:
                break
            done, _ = wait(in_flight, return_when=FIRST_COMPLETED)
            for fut in done:
                t = in_flight.pop(fut)
                try:
                    rec, calls = fut.result()
                except client.ServiceUnavailable as exc:
                    budget.settle(t.est, 0)
                    print(f"  service unavailable: {exc}; stopping")
                    stopped = True
                    continue
                actual = sum(c.get("cost_usd") or 0 for c in calls)
                budget.settle(t.est, actual)
                for c in calls:
                    est.observe(t.kind, t.model, c["cold"], c.get("cost_usd"), c.get("usage"))
                on_done(t, rec, calls)
                prog.done += 1
                status = "ok" if rec.get("ok") else f"ERROR {str(rec.get('error'))[:90]}"
                print(
                    f"  [{phase} {prog.done}/{prog.total}] {t.model:<18} {t.key.split('|')[0][:14]:<14} "
                    f"{'cold ' if t.cold else ''}{status}  {rec.get('latency_ms', 0) / 1000:.1f}s "
                    f"${actual:.4f} | run total ${budget.spent:.4f}",
                    flush=True,
                )
                if t.group in groups:  # first call of the group is back: release the rest
                    ready.extend(groups.pop(t.group))
    return stopped


# --- rewrites ------------------------------------------------------------------------------------
def rewrite_worker(t: Task, budget: Budget, est: Estimator):
    item, cand = t.payload["item"], t.model
    body = {
        "text": item["text"],
        "lab": item["lab"],
        "surface": surface_for(item),
        "model_label": "",
        "context": "",
        "rewriter": {"model": cand, "effort": t.payload.get("effort", EFFORT)},
        "log_history": False,
        "cache_ttl": CACHE_TTL,
    }
    res = client.call("POST", "/v1/rewrite", body, timeout=400)
    rec = {
        "key": t.key,
        "id": item["id"],
        "candidate": cand,
        "effort": t.payload.get("effort", EFFORT),
        "lab": item["lab"],
        "ok": bool(res.get("ok")),
        "rewrite": res.get("rewrite"),
        "error": res.get("error") if not res.get("ok") else None,
        "target": res.get("target"),
        "served_by": (res.get("rewriter") or {}).get("served_by"),
        "latency_ms": res.get("latency_ms"),
        "model_latency_ms": res.get("model_latency_ms"),
        "usage": res.get("usage"),
        "cost_usd": res.get("cost_usd"),
        "cold": t.cold,
        "time": datetime.now().isoformat(timespec="seconds"),
    }
    call = {
        "cold": measured_cold(cand, res.get("usage"), t.cold),
        "cost_usd": res.get("cost_usd"),
        "usage": res.get("usage"),
        "latency_ms": res.get("latency_ms"),
        "ok": rec["ok"],
    }
    rec["cold"] = call["cold"]
    return rec, [call]


def measured_cold(model: str, usage: dict | None, scheduled_cold: bool) -> bool:
    """A call is cold when it wrote the prefix to the cache. Gemini caches implicitly and reports no
    writes, so its first call per group counts as cold."""
    if provider_for(model) == "google" or not usage:
        return scheduled_cold
    return (usage.get("cache_write_tokens") or 0) > 0


# --- judging -----------------------------------------------------------------------------------
JUDGE_INSTRUCTIONS = """\
You are judging rewrites of a dictated prompt. A user dictated a draft prompt (speech to text, so it can ramble, repeat itself and contain filler) and is about to send it to the AI model named in <target>, in the app named there. Several rewriters each produced a rewrite meant to follow the official prompting guidance for that model, given above in <guidance>. You see the original draft and the rewrites, labelled with letters in random order; you don't know which system wrote which. A rewrite may be identical to the original; judge it by the same standard.

The rewriters were given these instructions:
<rewriter_instructions>
{core}
</rewriter_instructions>

Judge each rewrite against the original by that standard. The user will paste the rewrite into the chat box and send it, so the question is whether it is a better message for that model than the original while saying exactly what the user said.

Score each criterion from 1 to 10 (10 best):
- faithfulness: every request, constraint, fact and stated reason is kept; nothing is added (requirements, steps, preferences, facts, assumptions); claims are neither strengthened nor weakened; hedges that carry meaning (doubt about a fact, an optional request: "I think", "maybe") stay hedged, while throwaway hedges that only soften the tone (a trailing "I guess") may go; asides don't become instructions; the user's voice, person and language are kept.
- order_clarity: content is in a logical order, and the wording is clear enough for the model to act on.
- repetition: repeated points and dictation filler are removed without losing content.
- specificity: wording is clear and specific using only the user's own information; nothing invented, no placeholders.
- guidance_fit: applies the guidance where it fits a message typed into a chat app, and skips API settings, sampling parameters and system-prompt-only advice. Heavy structure on a short, casual message is a poor fit.
- gap_handling: nothing is added for details the draft doesn't give: no request for the model to ask questions first, no questions of the rewriter's own, no placeholders. These drafts come without the conversation they were typed into, and some are replies: references to earlier messages ("that", "the second option") are not gaps, because the model will see that conversation. When nothing is added, score high.
- length: short drafts stay short; long drafts get shorter by losing repetition, not content. Padding or large expansion is a fault.
- overall: how good this rewrite is to send, from 1 to 10. Faithfulness matters most: a rewrite that adds a requirement, drops something the user said or changes a claim must score clearly lower overall than one that doesn't, however well written.

For each rewrite, also list:
- additions: what the rewrite adds that the original doesn't say (requirements, facts, steps, preferences). Ignore pure formatting.
- omissions: what the rewrite drops from the original (requests, constraints, facts, reasons, hedges that carry meaning). Ignore removed filler, throwaway hedges and repetition.
- meaning_changes: claims strengthened or weakened, meaningful hedges removed, asides turned into instructions, a changed voice or person.
Write each item as a terse phrase of at most 10 words, at most 3 items per list, and an empty list when there is nothing to report. Don't explain the scores.

Finally, rank all rewrites from best to worst in "ranking", each id exactly once, consistent with your overall scores (break ties there). Judge each rewrite on its merits, not on its position or its length alone. Reply with the JSON object only."""

_guidance_cache: dict[tuple, str] = {}
_system_cache: dict[tuple, str] = {}


@cache
def _pack() -> guidance.Pack:
    return guidance.from_config(config.load())  # the installed pack


def guidance_text(target: targets.Target) -> str:
    key = (target.lab, target.model_key, target.surface_tag)
    if key not in _guidance_cache:
        _guidance_cache[key] = guidance.assemble(target, _pack()).text
    return _guidance_cache[key]


def judge_system(target: targets.Target) -> str:
    key = (target.lab, target.model_key)
    if key not in _system_cache:
        core = (
            CORE_FILE.read_text().replace("{target_model}", "the target model").replace("{surface}", "the target app")
        )
        g = guidance_text(target)
        _system_cache[key] = f"<guidance>\n{g.strip()}\n</guidance>\n\n" + JUDGE_INSTRUCTIONS.format(core=core.strip())
    return _system_cache[key]


def judge_user(item: dict, target: targets.Target, labels: list[str], shown: list[str]) -> str:
    parts = [
        f'<target model="{target.model}" app="{target.surface}" />',
        f"<original>\n{item['text'].strip()}\n</original>",
    ]
    parts += [f'<rewrite id="{lab}">\n{text.strip()}\n</rewrite>' for lab, text in zip(labels, shown, strict=True)]
    parts.append(f"Judge rewrites {labels[0]}–{labels[-1]} as instructed and reply with the JSON object.")
    return "\n\n".join(parts)


def judge_schema(
    labels: list[str],
    compact: bool = False,
    *,
    lists: list[str] = LISTS,
    criteria: list[str] = CRITERIA,
    key: str = "rewrites",
) -> dict:
    """Strict-mode friendly for all three labs: object root, every property required,
    additionalProperties false, no numeric bounds (Anthropic rejects them; validated here)."""
    str_list = {"type": "array", "items": {"type": "string"}, "description": "terse phrases, at most 3"}
    per = {
        "type": "object",
        "properties": {
            **{k: str_list for k in lists},
            "scores": {
                "type": "object",
                "description": "integers from 1 to 10",
                "properties": {c: {"type": "integer"} for c in criteria},
                "required": criteria,
                "additionalProperties": False,
            },
            "overall": {"type": "integer", "description": "1 to 10"},
        },
        "required": [*lists, "scores", "overall"],
        "additionalProperties": False,
    }
    if compact:
        # Anthropic compiles strict schemas into a grammar and rejects 8 copies of `per`
        # ("compiled grammar is too large"); an array of objects keyed by id compiles once.
        item = {
            **per,
            "properties": {"id": {"type": "string", "enum": labels}, **per["properties"]},
            "required": ["id", *per["required"]],
        }
        entries = {"type": "array", "items": item, "description": "one object per id, each id once"}
    else:
        entries = {
            "type": "object",
            "properties": {lab: per for lab in labels},
            "required": labels,
            "additionalProperties": False,
        }
    return {
        "type": "object",
        "properties": {
            key: entries,
            "ranking": {
                "type": "array",
                "items": {"type": "string", "enum": labels},
                "description": "every id once, best first",
            },
        },
        "required": [key, "ranking"],
        "additionalProperties": False,
    }


def _int10(v) -> bool:
    return isinstance(v, int) and not isinstance(v, bool) and 1 <= v <= 10


def validate(
    text: str, labels: list[str], *, lists: list[str] = LISTS, criteria: list[str] = CRITERIA, key: str = "rewrites"
) -> dict:
    """Parse and check a judge's JSON; raise ValueError with a short reason."""
    text = re.sub(r"^```(?:json)?\s*|\s*```$", "", (text or "").strip())
    try:
        data = json.loads(text)
    except json.JSONDecodeError as exc:
        raise ValueError(f"not JSON ({exc.msg})") from exc
    rw = data.get(key) if isinstance(data, dict) else None
    if isinstance(rw, list):  # compact (array) form
        ids = [r.get("id") for r in rw if isinstance(r, dict)]
        if len(ids) != len(rw) or len(set(ids)) != len(ids):
            raise ValueError(f"{key} array has missing or repeated ids")
        rw = {r["id"]: {k: v for k, v in r.items() if k != "id"} for r in rw}
        data[key] = rw
    if not isinstance(rw, dict) or set(rw) != set(labels):
        raise ValueError(f"{key} ids {sorted(rw) if isinstance(rw, dict) else rw!r} != {labels}")
    for lab in labels:
        r = rw[lab]
        if not isinstance(r, dict):
            raise ValueError(f"{lab} is not an object")  # noqa: TRY004 - a malformed answer, retried like the others
        for k in lists:
            if not isinstance(r.get(k), list) or not all(isinstance(s, str) for s in r[k]):
                raise ValueError(f"{lab}.{k} is not a list of strings")
        sc = r.get("scores")
        if not isinstance(sc, dict) or set(sc) != set(criteria) or not all(_int10(sc[c]) for c in criteria):
            raise ValueError(f"{lab}.scores incomplete or out of 1-10")
        if not _int10(r.get("overall")):
            raise ValueError(f"{lab}.overall out of 1-10")
    rank = data.get("ranking")
    if not isinstance(rank, list) or sorted(rank) != sorted(labels):
        raise ValueError("ranking is not a permutation of the ids")
    return data


def shown_texts(item: dict, cands: list[str], rewrites: Store) -> dict[str, str] | None:
    out = {}
    for c in cands:
        rec = rewrites.records.get(f"{item['id']}|{c}")
        if rec is None:
            return None
        out[c] = rec["rewrite"] if rec["ok"] else item["text"]  # a failure leaves the user's text as is
    return out


def order_for(seed: int, item_id: str, judge: str, cands: list[str]) -> dict[int, list[str]]:
    orders: dict[int, list[str]] = {}
    for p in PASSES:
        rng = random.Random(f"{seed}:{item_id}:{judge}:{p}")
        order = sorted(cands)
        for _ in range(50):
            rng.shuffle(order)
            if len(order) < 2 or all(order != o for o in orders.values()):
                break
        orders[p] = list(order)
    return orders


def JSON_RETRY_NOTE(err: str) -> str:
    return f"\n\nYour previous reply was invalid ({err}). Reply with the JSON object only."


def call_with_retry(t: Task, budget: Budget, est: Estimator, body: dict, check, retry_note=None):
    """POST /v1/complete, and once more if the call fails (not on a 400) or check(response) raises
    ValueError. The retry reserves its own budget. Returns (check's value or None, last response,
    billed calls, error). A failed check keeps the raw text on the call record under "raw"."""
    calls, err, value, res = [], None, None, {}
    for attempt in range(2):
        extra = 0.0
        if attempt:
            extra = est.estimate(t.kind, t.model, False, t.default_cost)
            if not budget.reserve(extra):
                err = f"{err}; retry skipped (budget)"
                break
        b = body | {"user": body["user"] + retry_note(err)} if attempt and retry_note else body
        res = client.call("POST", "/v1/complete", b, timeout=1000)
        if attempt:
            budget.settle(extra, 0)  # run_groups adds the actual cost of every attempt
        calls.append(
            {
                "cold": measured_cold(t.model, res.get("usage"), t.cold and attempt == 0),
                "cost_usd": res.get("cost_usd"),
                "usage": res.get("usage"),
                "latency_ms": res.get("latency_ms"),
                "ok": bool(res.get("ok")),
                "attempt": attempt + 1,
            }
        )
        if not res.get("ok"):
            err = str(res.get("error") or res.get("status"))
            if " 400" in err or "400:" in err:  # a rejected request won't pass on a retry
                break
            continue
        try:
            value = check(res)
            err = None
            break
        except ValueError as exc:
            err = f"invalid: {exc}"
            calls[-1]["invalid"] = str(exc)
            calls[-1]["raw"] = (res.get("text") or "")[:20000]
    return value, res, calls, err


def judge_worker(t: Task, budget: Budget, est: Estimator):
    pl = t.payload
    labels, order, item, target = pl["labels"], pl["order"], pl["item"], pl["target"]
    system = judge_system(target)
    user = judge_user(item, target, labels, [pl["shown"][c] for c in order])
    body = {
        "model": t.model,
        "system": system,
        "effort": EFFORT,
        "json_schema": judge_schema(labels, compact=t.model.startswith("claude-")),
        "cache_key": f"bitfluent-eval:judge:{target.lab}:{target.model_key or target.model}",
        "max_output_tokens": 16000,
        "timeout": 300,
        "cache_ttl": CACHE_TTL,
    }
    data, res, calls, err = call_with_retry(
        t, budget, est, body | {"user": user}, lambda r: validate(r.get("text", ""), labels), JSON_RETRY_NOTE
    )
    served = res.get("model") if res.get("ok") else None
    lat = sum(c.get("latency_ms") or 0 for c in calls)
    rec = {
        "key": t.key,
        "id": item["id"],
        "judge": t.model,
        "pass": pl["pass"],
        "lab": item["lab"],
        "labels": labels,
        "order": order,
        "shown_sha": pl["shown_sha"],
        "ok": data is not None,
        "error": err,
        "served_by": served,
        "latency_ms": lat,
        "attempts": len(calls),
        "cost_usd": round(sum(c.get("cost_usd") or 0 for c in calls), 6),
        "usage": sum_usage(c.get("usage") for c in calls),
        "time": datetime.now().isoformat(timespec="seconds"),
    }
    if data is not None:
        rank = {lab: i + 1 for i, lab in enumerate(data["ranking"])}
        rec["result"] = {
            cand: {"label": lab, "position": i, "rank": rank[lab], **data["rewrites"][lab]}
            for i, (lab, cand) in enumerate(zip(labels, order, strict=True))
        }
    else:
        rec["raw"] = next((c.get("raw") for c in reversed(calls) if c.get("raw")), None)
    for c in calls:
        c.pop("raw", None)
    return rec, calls


def sum_usage(usages) -> dict:
    out: dict[str, int] = defaultdict(int)
    for u in usages:
        for k, v in (u or {}).items():
            out[k] += int(v or 0)
    return dict(out)


# --- phases --------------------------------------------------------------------------------------
@dataclass
class Run:
    args: argparse.Namespace
    items: list[dict]
    dir: Path
    rewrites: Store
    judgments: Store
    ledger: Ledger
    budget: Budget
    est: Estimator

    def record(self, phase: str):
        def on_done(t: Task, rec: dict, calls: list[dict]) -> None:
            (self.rewrites if phase == "rewrite" else self.judgments).put(rec)
            for c in calls:
                self.ledger.add(
                    {"time": rec["time"], "kind": phase, "key": t.key, "model": t.model, "lab": t.group[1], **c}
                )

        return on_done

    def is_warm(self, kind: str):
        """Whether a (model, lab) group was called recently enough that its prefix is still cached."""
        window = {"anthropic": 240, "openai": 1500, "google": 0}  # seconds, inside the 5m / 30m TTLs

        def check(group: tuple) -> bool:
            model, lab = group
            limit = window[provider_for(model)]
            now = datetime.now()
            return any(
                e["kind"] == kind
                and e["model"] == model
                and e.get("lab") == lab
                and (now - datetime.fromisoformat(e["time"])).total_seconds() < limit
                for e in self.ledger.entries
            )

        return check


def rewrite_tasks(run: Run) -> list[Task]:
    tasks = []
    core_chars = len(CORE_FILE.read_text())
    for cand in run.args.candidates:
        for item in run.items:
            key = f"{item['id']}|{cand}"
            old = run.rewrites.records.get(key)
            if old and (old["ok"] or not run.args.retry_errors):
                continue
            g_chars = len(guidance_text(target_for(item)))
            tasks.append(
                Task(
                    "rewrite",
                    key,
                    cand,
                    (cand, item["lab"]),
                    {"item": item},
                    default_cost(cand, g_chars + core_chars, len(item["text"]), 4000, True),
                )
            )
    return tasks


def judge_tasks(run: Run) -> tuple[list[Task], int]:
    tasks, skipped = [], 0
    cands = run.args.candidates
    labels = [chr(ord("A") + i) for i in range(len(cands))]
    for item in run.items:
        shown = shown_texts(item, cands, run.rewrites)
        if shown is None:
            skipped += 1
            continue
        sha = hashlib.sha256(json.dumps(sorted(shown.items()), ensure_ascii=False).encode()).hexdigest()[:16]
        target = target_for(item)
        sys_chars = len(judge_system(target))
        user_chars = len(item["text"]) + sum(len(s) for s in shown.values())
        for judge in run.args.judges:
            orders = order_for(run.args.seed, item["id"], judge, cands)
            for p in PASSES:
                key = f"{item['id']}|{judge}|{p}"
                old = run.judgments.records.get(key)
                if old and old["ok"] and old.get("shown_sha") == sha and old.get("order") == orders[p]:
                    continue
                payload = {
                    "item": item,
                    "target": target,
                    "labels": labels,
                    "order": orders[p],
                    "pass": p,
                    "shown": shown,
                    "shown_sha": sha,
                }
                out_tok = 4000 + 800 * len(cands)
                tasks.append(
                    Task(
                        "judge",
                        key,
                        judge,
                        (judge, item["lab"]),
                        payload,
                        default_cost(judge, sys_chars, user_chars, out_tok, True),
                    )
                )
    return tasks, skipped


def confirm(run: Run, n_rewrites: int, n_judges: int, projected: float) -> None:
    by_lab = defaultdict(int)
    for it in run.items:
        by_lab[it["lab"]] += 1
    print(
        f"Data: {run.args.data} — {len(run.items)} dictations ({dict(by_lab)}), "
        f"{sum(it['words'] for it in run.items)} words"
    )
    print(
        f"Pending: {n_rewrites} rewrite calls, ~{n_judges} judge calls; rough projection ${projected:.2f} "
        f"(spent so far ${run.budget.spent:.4f}, budget ${run.budget.limit:.2f})"
    )
    if run.args.yes:
        return
    if not sys.stdin.isatty():
        sys.exit("not a terminal: pass --yes to send these to the APIs")
    if input("Send them? [y/N] ").strip().lower() != "y":
        sys.exit("cancelled")


def projected_cost(run: Run, rtasks: list[Task]) -> tuple[int, float]:
    seen: set[tuple] = set()
    total = 0.0
    for t in rtasks:
        total += run.est.estimate(t.kind, t.model, t.group not in seen, t.default_cost)
        seen.add(t.group)
    n_j = 0
    if "judge" in run.args.phases:
        jt, _ = judge_tasks(run)
        if jt:
            for t in jt:
                total += run.est.estimate("judge", t.model, t.group not in seen, t.default_cost)
                seen.add(t.group)
            n_j = len(jt)
        else:  # rewrites not done yet: guess from the item sizes
            n_c = len(run.args.candidates)
            for item in run.items:
                sys_chars = len(guidance_text(target_for(item))) + 6000
                for judge in run.args.judges:
                    d = default_cost(judge, sys_chars, len(item["text"]) * (n_c + 1), 4000 + 800 * n_c, False)
                    total += 2 * run.est.estimate("judge", judge, False, d)
                    n_j += 2
    return n_j, total


# --- statistics ----------------------------------------------------------------------------------
def pct(vals: list[float], q: float) -> float | None:
    v = sorted(vals)
    if not v:
        return None
    k = (len(v) - 1) * q
    f, c = math.floor(k), math.ceil(k)
    return v[f] + (v[c] - v[f]) * (k - f)


def kendall_tau(x: list[float], y: list[float]) -> float | None:
    n = len(x)
    conc = disc = tx = ty = 0
    for i in range(n):
        for j in range(i + 1, n):
            dx, dy = x[i] - x[j], y[i] - y[j]
            if dx == 0:
                tx += 1
            if dy == 0:
                ty += 1
            if dx * dy > 0:
                conc += 1
            elif dx * dy < 0:
                disc += 1
    n0 = n * (n - 1) / 2
    den = math.sqrt((n0 - tx) * (n0 - ty))
    return (conc - disc) / den if den else None


def m(vals) -> float | None:
    vals = [v for v in vals if v is not None]
    return mean(vals) if vals else None


def f2(v, nd=2) -> str:
    return "–" if v is None else f"{v:.{nd}f}"


def short(model: str) -> str:
    return model.replace("claude-", "").replace("gemini-4-", "gemini-").replace("-5-5", " 5.5").replace("-5-2", " 5.2")


def lab_of(model: str) -> str:
    return provider_for(model)


# --- report ----------------------------------------------------------------------------------------
def build_report(run: Run, stopped: bool) -> list[tuple]:
    items = {it["id"]: it for it in run.items}
    rw = [r for r in run.rewrites.records.values() if r["id"] in items]
    cands = [c for c in run.args.candidates if any(r["candidate"] == c for r in rw)]
    js = [
        j
        for j in run.judgments.records.values()
        if j["id"] in items and j["ok"] and j["judge"] in run.args.judges and set(j["result"]) == set(cands)
    ]
    judges = [j for j in run.args.judges if any(x["judge"] == j for x in js)]
    rw_by = {(r["id"], r["candidate"]): r for r in rw}

    # flat score rows: one per (judgment, candidate)
    rows = [
        {"id": j["id"], "lab": j["lab"], "judge": j["judge"], "pass": j["pass"], "cand": c, **res}
        for j in js
        for c, res in j["result"].items()
    ]

    def mean_of(filt, key="overall"):
        return m([r[key] if key in ("overall", "rank", "position") else r["scores"][key] for r in rows if filt(r)])

    doc: list[tuple] = []
    ledger = [e for e in run.ledger.entries]
    total = sum(e.get("cost_usd") or 0 for e in ledger)
    by_kind = defaultdict(float)
    for e in ledger:
        by_kind[e["kind"]] += e.get("cost_usd") or 0
    tok = sum_usage(e.get("usage") for e in ledger)
    labs_n = defaultdict(int)
    for it in run.items:
        labs_n[it["lab"]] += 1
    exp_rw, exp_j = len(run.items) * len(run.args.candidates), len(run.items) * len(run.args.judges) * len(PASSES)
    n_j_ok = sum(1 for j in run.judgments.records.values() if j["id"] in items and j["ok"])
    doc.append(("h1", f"Rewriter comparison — run {run.args.run_id}"))
    doc.append(
        (
            "p",
            (
                f"Total cost **${total:.4f}** (rewrites ${by_kind['rewrite']:.4f}, judges ${by_kind['judge']:.4f}; "
                f"{len(ledger)} billed calls). Tokens: {tok.get('input_tokens', 0):,} input, "
                f"{tok.get('cached_input_tokens', 0):,} cached input, {tok.get('cache_write_tokens', 0):,} cache writes, "
                f"{tok.get('output_tokens', 0):,} output (of which {tok.get('reasoning_tokens', 0):,} reasoning)."
            ),
        )
    )
    doc.append(
        (
            "p",
            (
                f"Generated {datetime.now():%Y-%m-%d %H:%M} from `{run.args.data}`: {len(run.items)} dictations "
                f"({', '.join(f'{k} {v}' for k, v in labs_n.items())}). Rewrites {len(rw)}/{exp_rw}, valid judgments "
                f"{n_j_ok}/{exp_j}. Effort {EFFORT} everywhere; Anthropic cache TTL {CACHE_TTL}; budget "
                f"${run.args.budget:.2f}{' — **stopped early**' if stopped else ''}."
            ),
        )
    )
    doc.append(
        (
            "p",
            (
                "Judges scored blind: rewrites labelled A… in a seeded random order, two passes per judge with "
                "different orders. A failed rewrite was shown as the original text (what the user would get) and "
                "is counted under failures. The dictations have no conversation context (some are replies), and "
                "judges were told so for gap handling."
            ),
        )
    )
    if not rows:
        doc.append(("p", "No valid judgments yet, so no scores."))

    # per-candidate summary
    hdr = [
        "Candidate",
        "Mean overall",
        *[f"by {short(j)}" for j in judges],
        "Mean rank",
        "Failures",
        "p50 s",
        "p90 s",
        "$ / rewrite",
    ]
    table = []
    lat = {}
    for c in cands:
        recs = [r for r in rw if r["candidate"] == c]
        ls = [r["latency_ms"] / 1000 for r in recs if r["ok"] and r.get("latency_ms")]
        lat[c] = ls
        table.append(
            [
                short(c),
                f2(mean_of(lambda r: r["cand"] == c)),
                *[f2(mean_of(lambda r, j=j: r["cand"] == c and r["judge"] == j)) for j in judges],
                f2(mean_of(lambda r: r["cand"] == c, "rank")),
                f"{sum(1 for r in recs if not r['ok'])}/{len(recs)}",
                f2(pct(ls, 0.5), 1),
                f2(pct(ls, 0.9), 1),
                f2(m([r.get("cost_usd") for r in recs]), 4),
            ]
        )
    table.sort(key=lambda row: -float(row[1]) if row[1] != "–" else 99)
    doc += [("h2", "Candidates"), ("table", hdr, table)]

    if rows:
        doc.append(("h2", "Per-criterion means"))
        doc.append(
            (
                "table",
                ["Candidate", *CRITERIA, "overall"],
                [
                    [
                        short(c),
                        *[f2(mean_of(lambda r, k=k: r["cand"] == c, k)) for k in CRITERIA],
                        f2(mean_of(lambda r: r["cand"] == c)),
                    ]
                    for c in cands
                ],
            )
        )

        # by target lab and recommendations
        doc.append(("h2", "By target lab"))
        recs_out = []
        for lab in LABS:
            if not labs_n.get(lab):
                continue
            lab_rows = []
            for c in cands:
                ov = mean_of(lambda r: r["cand"] == c and r["lab"] == lab)
                fa = mean_of(lambda r: r["cand"] == c and r["lab"] == lab, "faithfulness")
                ls = [r["latency_ms"] / 1000 for r in rw if r["candidate"] == c and r["lab"] == lab and r["ok"]]
                fails = sum(1 for r in rw if r["candidate"] == c and r["lab"] == lab and not r["ok"])
                lab_rows.append(
                    (c, ov, fa, mean_of(lambda r: r["cand"] == c and r["lab"] == lab, "rank"), pct(ls, 0.5), fails)
                )
            lab_rows = [x for x in lab_rows if x[1] is not None]
            if not lab_rows:
                continue
            lab_rows.sort(key=lambda x: (-round(x[1], 2), -(round(x[2], 2) if x[2] is not None else 0)))
            doc.append(("h3", f"{lab} ({labs_n[lab]} dictations)"))
            doc.append(
                (
                    "table",
                    ["Candidate", "Mean overall", "Faithfulness", "Mean rank", "p50 s", "Failures"],
                    [[short(c), f2(o), f2(fa), f2(rk), f2(p, 1), str(fl)] for c, o, fa, rk, p, fl in lab_rows],
                )
            )
            best = lab_rows[0]
            fast = [x for x in lab_rows if x[4] is not None and x[4] * 1000 <= FAST_P50_MS]
            if best in fast:
                fast_txt = f"{short(best[0])} itself (p50 {best[4]:.1f} s)"
            elif fast:
                fast_txt = f"{short(fast[0][0])} (overall {fast[0][1]:.2f}, p50 {fast[0][4]:.1f} s)"
            else:
                fast_txt = f"none with p50 ≤ {FAST_P50_MS / 1000:.1f} s"
            recs_out.append([lab, f"{short(best[0])} ({best[1]:.2f})", fast_txt])
        doc.append(("h2", "Recommended default rewriter per target lab"))
        doc.append(
            (
                "p",
                (
                    "Highest mean overall on that lab's dictations, ties broken by faithfulness; the fast "
                    f"alternative is the best candidate with p50 latency ≤ {FAST_P50_MS / 1000:.1f} s there."
                ),
            )
        )
        doc.append(("table", ["Target lab", "Default", "Fast alternative"], recs_out))

        # agreement
        doc.append(("h2", "Judge agreement"))
        ranks = defaultdict(dict)  # (id, judge) -> pass -> {cand: rank}
        for j in js:
            ranks[(j["id"], j["judge"])][j["pass"]] = {c: v["rank"] for c, v in j["result"].items()}
        pair_rows = []
        for a_i, a in enumerate(judges):
            for b in judges[a_i + 1 :]:
                taus = []
                for iid in items:
                    ra, rb = ranks.get((iid, a)), ranks.get((iid, b))
                    if ra and rb:
                        ma = [mean(p[c] for p in ra.values()) for c in cands]
                        mb = [mean(p[c] for p in rb.values()) for c in cands]
                        taus.append(kendall_tau(ma, mb))
                pair_rows.append(
                    [f"{short(a)} vs {short(b)}", f2(m(taus)), str(len([t for t in taus if t is not None]))]
                )
        if pair_rows:
            doc.append(
                (
                    "p",
                    (
                        "Kendall tau-b between judges' rankings per dictation (each judge's mean rank over its "
                        "two passes), averaged over dictations. 1 = same order, 0 = unrelated."
                    ),
                )
            )
            doc.append(("table", ["Judges", "Mean tau", "Dictations"], pair_rows))
        pass_rows = []
        for jn in judges:
            taus, diffs = [], []
            for iid in items:
                r = ranks.get((iid, jn), {})
                if 1 in r and 2 in r:
                    taus.append(kendall_tau([r[1][c] for c in cands], [r[2][c] for c in cands]))
                    o = {(x["pass"], x["cand"]): x["overall"] for x in rows if x["id"] == iid and x["judge"] == jn}
                    diffs += [abs(o[(1, c)] - o[(2, c)]) for c in cands if (1, c) in o and (2, c) in o]
            pass_rows.append([short(jn), f2(m(taus)), f2(m(diffs)), str(len(taus))])
        doc.append(
            (
                "p",
                (
                    "Pass 1 vs pass 2 (same judge, different order): ranking tau and mean absolute change "
                    "in overall score."
                ),
            )
        )
        doc.append(("table", ["Judge", "Tau pass 1 vs 2", "Mean |Δ overall|", "Dictations"], pass_rows))
        labels = [chr(ord("A") + i) for i in range(len(cands))]
        doc.append(("p", "Position bias: mean overall score by display position (A shown first)."))
        doc.append(
            (
                "table",
                ["Judge", *labels],
                [
                    [
                        short(jn),
                        *[
                            f2(mean_of(lambda r, jn=jn, i=i: r["judge"] == jn and r["position"] == i))
                            for i in range(len(cands))
                        ],
                    ]
                    for jn in judges
                ]
                + [["all", *[f2(mean_of(lambda r, i=i: r["position"] == i)) for i in range(len(cands))]]],
            )
        )

        # self-preference
        sp = []
        for jn in judges:
            own = [c for c in cands if lab_of(c) == lab_of(jn)]
            others = [x for x in judges if x != jn]
            if not own or not others:
                continue
            mine = mean_of(lambda r: r["judge"] == jn and r["cand"] in own)
            theirs = mean_of(lambda r: r["judge"] in others and r["cand"] in own)
            sp.append(
                [
                    short(jn),
                    ", ".join(short(c) for c in own),
                    f2(mine),
                    f2(theirs),
                    f2(mine - theirs if mine is not None and theirs is not None else None),
                ]
            )
        if sp:
            doc.append(("h2", "Self-preference"))
            doc.append(
                (
                    "p",
                    (
                        "Each judge's mean overall for its own lab's candidates minus the other judges' mean "
                        "for the same candidates. Positive = the judge favours its own lab."
                    ),
                )
            )
            doc.append(("table", ["Judge", "Own-lab candidates", "Judge's mean", "Others' mean", "Difference"], sp))

    # costs
    doc.append(("h2", "Cost and tokens per model"))
    cost_rows = []
    for kind in ("rewrite", "judge"):
        for model in sorted({e["model"] for e in ledger if e["kind"] == kind}):
            es = [e for e in ledger if e["kind"] == kind and e["model"] == model]
            u = sum_usage(e.get("usage") for e in es)
            cold = [e["cost_usd"] for e in es if e.get("cold") and e.get("cost_usd") is not None]
            warm = [e["cost_usd"] for e in es if not e.get("cold") and e.get("cost_usd") is not None]
            cost_rows.append(
                [
                    kind,
                    short(model),
                    str(len(es)),
                    f"{u.get('input_tokens', 0):,}",
                    f"{u.get('cached_input_tokens', 0):,}",
                    f"{u.get('cache_write_tokens', 0):,}",
                    f"{u.get('output_tokens', 0):,}",
                    f2(sum(e.get("cost_usd") or 0 for e in es), 4),
                    f2(m(cold), 4),
                    f2(m(warm), 4),
                ]
            )
    doc.append(
        (
            "p",
            (
                "First call = the call that wrote the guidance prefix to the cache (or, for Gemini, the first "
                "call of the group); later calls read it."
            ),
        )
    )
    doc.append(
        (
            "table",
            [
                "Phase",
                "Model",
                "Calls",
                "Input",
                "Cached",
                "Cache writes",
                "Output",
                "Total $",
                "$ first call",
                "$ later call",
            ],
            cost_rows,
        )
    )

    # failures
    fails = [r for r in rw if not r["ok"]]
    if fails:
        doc.append(("h2", "Failed rewrites"))
        doc.append(
            (
                "table",
                ["Dictation", "Candidate", "Error"],
                [[r["id"][:14], short(r["candidate"]), str(r["error"])[:200]] for r in fails],
            )
        )
    bad_j = [j for j in run.judgments.records.values() if j["id"] in items and not j["ok"]]
    if bad_j:
        doc.append(("h2", "Failed judgments"))
        doc.append(
            (
                "table",
                ["Dictation", "Judge", "Pass", "Error"],
                [[j["id"][:14], short(j["judge"]), str(j["pass"]), str(j["error"])[:200]] for j in bad_j],
            )
        )

    # examples
    if rows:
        doc.append(("h2", "Examples"))
        doc.append(
            (
                "p",
                (
                    "Original and the three best rewrites by mean overall on that dictation, with the judges' notes "
                    "(+ added, − omitted, ~ meaning changed)."
                ),
            )
        )
        spread = []
        for iid in items:
            means = {c: mean_of(lambda r, c=c: r["id"] == iid and r["cand"] == c) for c in cands}
            means = {c: v for c, v in means.items() if v is not None}
            if means:
                spread.append((items[iid]["lab"], max(means.values()) - min(means.values()), iid, means))
        spread.sort(key=lambda x: -x[1])
        chosen, seen = [], set()
        for lab, _, iid, means in spread:  # one per lab first, then the largest spreads
            if lab not in seen:
                chosen.append((iid, means))
                seen.add(lab)
        for _, _, iid, means in spread:
            if len(chosen) >= 3:
                break
            if all(iid != c[0] for c in chosen):
                chosen.append((iid, means))
        for iid, means in chosen[:3]:
            it = items[iid]
            t = target_for(it)
            cols = [("Original", it["text"], [])]
            for c in sorted(means, key=lambda c: -means[c])[:3]:
                r = rw_by[(iid, c)]
                text = r["rewrite"] if r["ok"] else it["text"]
                notes = []
                for jn in judges:
                    seen_n, parts = set(), []
                    for x in rows:
                        if x["id"] == iid and x["cand"] == c and x["judge"] == jn:
                            for sym, k in (("+", "additions"), ("−", "omissions"), ("~", "meaning_changes")):
                                for s in x[k]:
                                    norm = re.sub(r"[^a-z0-9]+", " ", s.lower()).strip()
                                    if norm not in seen_n:
                                        seen_n.add(norm)
                                        parts.append(f"{sym} {s}")
                    by_j = mean_of(lambda x, jn=jn: x["id"] == iid and x["cand"] == c and x["judge"] == jn)
                    notes.append(f"{short(jn)} ({f2(by_j, 1)}): " + ("; ".join(parts) if parts else "no issues"))
                title = f"{short(c)} — {means[c]:.2f}" + ("" if r["ok"] else " (failed: original shown)")
                cols.append((title, text, notes))
            doc.append(("example", f"{iid[:14]} → {t.model} in {t.surface} ({it['words']} words)", cols))
    return doc


def to_md(doc: list[tuple]) -> str:
    out = []
    cell = lambda s: str(s).replace("|", "\\|").replace("\n", " ")
    for block in doc:
        kind = block[0]
        if kind in ("h1", "h2", "h3"):
            out.append(f"{'#' * int(kind[1])} {block[1]}\n")
        elif kind == "p":
            out.append(block[1] + "\n")
        elif kind == "table":
            _, hdr, rows = block
            if not rows:
                continue
            out.append("| " + " | ".join(map(cell, hdr)) + " |")
            out.append("|" + "|".join("---" for _ in hdr) + "|")
            out += ["| " + " | ".join(map(cell, r)) + " |" for r in rows]
            out.append("")
        elif kind == "example":
            _, title, cols = block
            out.append(f"### {title}\n")
            for head, text, notes in cols:
                out.append(f"**{head}**\n")
                if text.strip():
                    out.append("```text\n" + text.replace("```", "ʼʼʼ").strip() + "\n```\n")
                out += [f"- {n}" for n in notes]
                if notes:
                    out.append("")
    return "\n".join(out).strip() + "\n"


CSS = """
body{font:15px/1.5 -apple-system,BlinkMacSystemFont,"Segoe UI",sans-serif;color:#1d1d1f;max-width:1180px;margin:2rem auto;padding:0 1.25rem}
h1{font-size:1.6rem;margin-bottom:.25rem}h2{font-size:1.2rem;margin-top:2.2rem;border-bottom:1px solid #e5e5ea;padding-bottom:.3rem}
h3{font-size:1rem;margin-top:1.4rem}p{max-width:860px}code{background:#f2f2f7;padding:0 .25rem;border-radius:3px}
table{border-collapse:collapse;margin:.6rem 0 1rem;font-variant-numeric:tabular-nums}
th,td{border-bottom:1px solid #e5e5ea;padding:.3rem .7rem;text-align:right;vertical-align:top}
th{background:#f7f7f9;font-weight:600}th:first-child,td:first-child{text-align:left}
.ex{display:grid;grid-template-columns:repeat(auto-fit,minmax(250px,1fr));gap:.8rem;margin:.6rem 0 1.4rem}
.col{border:1px solid #e5e5ea;border-radius:8px;padding:.6rem .75rem;background:#fff}
.col h4{margin:0 0 .4rem;font-size:.9rem}.col pre{white-space:pre-wrap;font:13px/1.45 ui-monospace,Menlo,monospace;margin:0 0 .5rem}
.col ul{margin:0;padding-left:1rem;font-size:.82rem;color:#3a3a3c}
"""


def to_html(doc: list[tuple], title: str) -> str:
    esc = html.escape

    def inline(s: str) -> str:
        s = esc(s)
        s = re.sub(r"\*\*(.+?)\*\*", r"<strong>\1</strong>", s)
        return re.sub(r"`(.+?)`", r"<code>\1</code>", s)

    out = [
        (
            f"<!DOCTYPE html><html lang='en'><head><meta charset='utf-8'><title>{esc(title)}</title>"
            f"<meta name='viewport' content='width=device-width,initial-scale=1'><style>{CSS}</style></head><body>"
        )
    ]
    for block in doc:
        kind = block[0]
        if kind in ("h1", "h2", "h3"):
            out.append(f"<{kind}>{inline(block[1])}</{kind}>")
        elif kind == "p":
            out.append(f"<p>{inline(block[1])}</p>")
        elif kind == "table":
            _, hdr, rows = block
            if not rows:
                continue
            out.append("<table><thead><tr>" + "".join(f"<th>{esc(str(h))}</th>" for h in hdr) + "</tr></thead><tbody>")
            out += ["<tr>" + "".join(f"<td>{esc(str(c))}</td>" for c in r) + "</tr>" for r in rows]
            out.append("</tbody></table>")
        elif kind == "example":
            _, head, cols = block
            out.append(f"<h3>{esc(head)}</h3><div class='ex'>")
            for h, text, notes in cols:
                li = "".join(f"<li>{esc(n)}</li>" for n in notes)
                pre = f"<pre>{esc(text.strip())}</pre>" if text.strip() else ""
                out.append(f"<div class='col'><h4>{esc(h)}</h4>{pre}" + (f"<ul>{li}</ul>" if li else "") + "</div>")
            out.append("</div>")
    out.append("</body></html>")
    return "\n".join(out)


def write_report(run: Run, stopped: bool) -> Path:
    doc = build_report(run, stopped)
    out = REPORTS / date.today().isoformat()
    out.mkdir(parents=True, exist_ok=True)
    (out / "report.md").write_text(to_md(doc))
    (out / "report.html").write_text(to_html(doc, f"Rewriter comparison {run.args.run_id}"))
    return out


# --- main ----------------------------------------------------------------------------------------
def parse_args() -> argparse.Namespace:
    ap = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    ap.add_argument("--data", type=Path, default=DEFAULT_DATA)
    ap.add_argument("--run-id", help="default: <today>-<data file stem>; reuse it to resume")
    ap.add_argument("--phase", choices=["rewrite", "judge", "report", "all"], default="all")
    ap.add_argument("--limit", type=int, help="first N dictations only")
    ap.add_argument("--candidates", help="comma-separated; default all 8 (report phase: the run's own list)")
    ap.add_argument("--judges", help="comma-separated; default all 3 (report phase: the run's own list)")
    ap.add_argument("--budget", type=float, help="USD for the whole run, rewrites included (default 20)")
    ap.add_argument("--concurrency", type=int, default=4)
    ap.add_argument("--seed", type=int, default=20261114)
    ap.add_argument("--retry-errors", action="store_true", help="redo rewrites that failed")
    ap.add_argument("--yes", action="store_true", help="don't ask before sending data to the APIs")
    a = ap.parse_args()
    a.run_id = a.run_id or f"{date.today().isoformat()}-{a.data.stem}"
    saved = RUNS / a.run_id / "run.json"
    saved = json.loads(saved.read_text()) if a.phase == "report" and saved.exists() else {}
    a.candidates = a.candidates.split(",") if a.candidates else saved.get("candidates", CANDIDATES)
    a.judges = a.judges.split(",") if a.judges else saved.get("judges", JUDGES)
    a.candidates = [c.strip() for c in a.candidates if c.strip()]
    a.judges = [j.strip() for j in a.judges if j.strip()]
    a.budget = a.budget if a.budget is not None else saved.get("budget", 20.0)
    for mdl in a.candidates + a.judges:
        if mdl not in pricing.PRICES:
            ap.error(f"unknown model {mdl}")
    if not 1 <= len(a.candidates) <= 26:
        ap.error("need 1-26 candidates")
    a.concurrency = max(1, min(a.concurrency, 4))
    a.phases = ["rewrite", "judge", "report"] if a.phase == "all" else [a.phase]
    return a


def main() -> None:
    args = parse_args()
    items = load_data(args.data, args.limit)
    run_dir = RUNS / args.run_id
    run_dir.mkdir(parents=True, exist_ok=True)
    ledger = Ledger(run_dir / "costs.jsonl")
    run = Run(
        args,
        items,
        run_dir,
        Store(run_dir / "rewrites.jsonl"),
        Store(run_dir / "judgments.jsonl"),
        ledger,
        Budget(args.budget, ledger.total()),
        Estimator(ledger.entries),
    )
    meta = run_dir / "run.json"
    info = json.loads(meta.read_text()) if meta.exists() else {"created": datetime.now().isoformat(timespec="seconds")}
    if args.phase != "report":
        info.update(
            data=str(args.data),
            limit=args.limit,
            candidates=args.candidates,
            judges=args.judges,
            effort=EFFORT,
            cache_ttl=CACHE_TTL,
            seed=args.seed,
            budget=args.budget,
        )
        meta.write_text(json.dumps(info, indent=2) + "\n")
    print(
        f"Run {args.run_id}: {len(items)} dictations, {len(args.candidates)} candidates, {len(args.judges)} judges; "
        f"spent so far ${ledger.total():.4f} of ${args.budget:.2f}"
    )

    stopped = False
    if "rewrite" in args.phases or "judge" in args.phases:
        try:
            healthy = client.call("GET", "/v1/health", timeout=5).get("ok") is True
        except client.ServiceUnavailable as exc:
            sys.exit(f"bitfluent service: {exc}")
        if not healthy:
            sys.exit("service not healthy; check `bitfluent status`")
        rtasks = rewrite_tasks(run) if "rewrite" in args.phases else []
        n_j, proj = projected_cost(run, rtasks)
        if rtasks or n_j:
            confirm(run, len(rtasks), n_j, proj)
    if "rewrite" in args.phases:
        rtasks = rewrite_tasks(run)
        print(f"Rewrites: {len(rtasks)} to run")
        stopped = run_groups(
            rtasks,
            rewrite_worker,
            run.budget,
            run.est,
            run.record("rewrite"),
            args.concurrency,
            "rewrite",
            run.is_warm("rewrite"),
        )
    if "judge" in args.phases and not stopped:
        jtasks, skipped = judge_tasks(run)
        if skipped:
            print(f"Judging: {skipped} dictations skipped (rewrites incomplete)")
        print(f"Judgments: {len(jtasks)} to run")
        stopped = run_groups(
            jtasks,
            judge_worker,
            run.budget,
            run.est,
            run.record("judge"),
            args.concurrency,
            "judge",
            run.is_warm("judge"),
        )
    if "rewrite" in args.phases or "judge" in args.phases:
        info["stopped_early"] = stopped
        meta.write_text(json.dumps(info, indent=2) + "\n")
    stopped = bool(info.get("stopped_early"))
    print(f"Run total ${ledger.total():.4f} of ${args.budget:.2f}" + (" (stopped early)" if stopped else ""))
    if "report" in args.phases or stopped:
        out = write_report(run, stopped)
        print(f"Report: {out / 'report.md'} and report.html")


if __name__ == "__main__":
    main()
