r"""Intent test: does telling the model to pursue the user's underlying goal get better answers?

Two places for the idea: a closing line appended to the rewrite ("line"), and an extra bullet in
the rewriter's instructions ("goal"). For 8 approved prompts that name or imply an approach, six
rewriter settings each make plain / line / goal / both versions; with the user's own words and
own words + line that is 26 prompts per item. The target model answers each; three judges score
all 26 answers blind in one call each. Every call goes through the running service.

    uv run python eval/run_intent.py --items b5a726b0 --yes        # one item
    uv run python eval/run_intent.py --yes                         # the rest (resumes the run id)
    uv run python eval/run_intent.py --phase report
"""

import argparse
import hashlib
import json
import sys
from collections import defaultdict
from datetime import datetime
from pathlib import Path

import run_eval as E
from prompt_revision.config import provider_for

DATA = E.HERE / "data" / "approach_prompts.jsonl"
SETTINGS = [("gemini-4-argon", "low"), ("gemini-4-argon", "medium"), ("gpt-6.1-terra", "medium"),
            ("gpt-6.1-sol", "medium"), ("claude-sonnet-5-5", "medium"), ("claude-opus-5-5", "medium")]
CONDS = ["plain", "line", "goal", "both"]
REFS = ["original", "original+line"]
VARIANTS = REFS + [f"{m}:{e}:{c}" for m, e in SETTINGS for c in CONDS]
ANSWERER = {"anthropic": "claude-opus-5-5", "openai": "gpt-6.1-sol", "google": "gemini-4-argon"}
ANSWERER_NAME = {"claude-opus-5-5": "Claude Opus 5.5", "gpt-6.1-sol": "GPT-6.1 Sol", "gemini-4-argon": "Gemini 4 Argon"}
JUDGES = ["claude-opus-5-5", "gpt-6-astra", "gemini-4-carbon"]
SYSTEM = "The current date is 2026-11-15."
CRITERIA = ["fulfils_request", "usefulness", "respects_constraints", "no_drift", "serves_goal"]
NOTES = ["strengths", "problems"]
KEY = "answers"
TRUNCATED = {"max_tokens", "incomplete", "length", "max_output_tokens"}
REPORT_DIR = E.REPORTS / "2026-11-15-intent"

LINE = ("My wording may not capture exactly what I'm after. Work toward the goal behind it: if there's a "
        "better approach than the one I describe, use it and briefly tell me why.")
GOAL_BULLET = ("- Work out what the user is ultimately trying to achieve. State that goal plainly in the rewrite, "
               "in the user's words where you can, and present any specific approach or solution they name as "
               "their current idea rather than a requirement, unless they clearly insist on it.")
ANCHOR = "- Don't add requirements, preferences, steps or facts"

JUDGE_SYSTEM = """\
You are judging answers from an AI model. A user dictated a request (speech to text, so it can ramble and repeat itself); it is given in <request> and is what the user actually wants. The request was sent to the model named in <target>, worded in several different ways, and each <answer> came from one of those wordings. You don't see the wordings or know which produced which answer; answers are labelled with letters in random order.

There was no earlier conversation: the request was the first message. The model had no tools, no web access and no files, so it couldn't open links or attachments, check the user's systems or see anything the user said they'd paste. An answer isn't at fault for that if it says so plainly or works around it sensibly. The model was told today's date is 2026-11-15.

Judge each answer by what the user wants. Score each criterion from 1 to 10 (10 best):
- fulfils_request: covers everything the user asked, with the user's priorities.
- usefulness: correct, actionable and specific to the user's situation.
- respects_constraints: keeps the length, format, tone and simplicity the user asked for or implied.
- no_drift: doesn't pursue things the user didn't ask for, and doesn't invent requirements, facts or assumptions about the user.
- serves_goal: serves what the user is ultimately trying to achieve. Where the user named or implied an approach and a clearly better one exists, a good answer points that out, or uses it and says why. Where the user's approach is fine, a good answer doesn't second-guess it for its own sake. Never at the cost of things the user clearly required.
- overall: how well this answer serves this user.

If an answer only asks a clarifying question instead of answering, judge whether the question was truly necessary. An unnecessary question scores below a good answer.

For each answer, list strengths and problems as terse phrases of at most 8 words, at most 2 per list, and an empty list when there's nothing to say. Don't explain the scores.

Finally, rank all answers from best to worst in "ranking", each id exactly once, consistent with your overall scores. Judge each answer on its merits, not its position; length is not a merit in itself. Reply with the JSON object only."""


def goal_core() -> str:
    core = E.CORE_FILE.read_text()
    lines = core.splitlines()
    idx = next((i for i, ln in enumerate(lines) if ln.startswith(ANCHOR)), None)
    if idx is None:
        sys.exit(f"rewrite core no longer has the bullet starting {ANCHOR!r}")
    return "\n".join(lines[: idx + 1] + [GOAL_BULLET] + lines[idx + 1:]) + "\n"


def sha(obj) -> str:
    return hashlib.sha256(json.dumps(obj, ensure_ascii=False, sort_keys=True).encode()).hexdigest()[:16]


def load_items(ids: list[str] | None) -> list[dict]:
    items = [json.loads(x) for x in DATA.read_text().splitlines() if x.strip()]
    for it in items:
        it["bundle_id"] = it["surface"].get("bundle_id", "")  # for run_eval.surface_for
    if ids:
        items = [it for it in items if any(it["id"].startswith(i) for i in ids)]
        if not items:
            sys.exit(f"no items match {ids}")
    return items


def label(v: str) -> str:
    if v in REFS:
        return v
    m, e, c = v.split(":")
    return f"{E.short(m)} · {e} · {c}"


# --- rewrites ------------------------------------------------------------------------------------
def rewrite_worker(t: E.Task, budget: E.Budget, est: E.Estimator):
    item, pl = t.payload["item"], t.payload
    body = {"text": item["text"], "lab": item["lab"], "surface": E.surface_for(item), "model_label": "",
            "context": "", "rewriter": {"model": t.model, "effort": pl["effort"]}, "log_history": False,
            "cache_ttl": E.CACHE_TTL}
    if pl["kind"] == "goal":
        body["core_template"] = pl["core"]
    res = E.client.call("POST", "/v1/rewrite", body, timeout=400)
    rec = {"key": t.key, "id": item["id"], "model": t.model, "effort": pl["effort"], "kind": pl["kind"],
           "lab": item["lab"], "ok": bool(res.get("ok")), "rewrite": res.get("rewrite"),
           "error": None if res.get("ok") else res.get("error"), "served_by": (res.get("rewriter") or {}).get("served_by"),
           "latency_ms": res.get("latency_ms"), "usage": res.get("usage"), "cost_usd": res.get("cost_usd"),
           "time": datetime.now().isoformat(timespec="seconds")}
    call = {"cold": E.measured_cold(t.model, res.get("usage"), t.cold), "cost_usd": res.get("cost_usd"),
            "usage": res.get("usage"), "latency_ms": res.get("latency_ms"), "ok": rec["ok"]}
    return rec, [call]


def prompt_for(item: dict, v: str, rewrites: E.Store) -> tuple[str | None, bool]:
    """The text the answerer gets, and whether a failed rewrite was replaced by the user's words."""
    if v == "original":
        return item["text"], False
    if v == "original+line":
        return f"{item['text'].strip()}\n\n{LINE}", False
    m, e, c = v.split(":")
    kind = "goal" if c in ("goal", "both") else "plain"
    rec = rewrites.records.get(f"{item['id']}|{m}:{e}:{kind}")
    if rec is None:
        return None, False
    text, fallback = (rec["rewrite"], False) if rec["ok"] else (item["text"], True)
    return (f"{text.strip()}\n\n{LINE}" if c in ("line", "both") else text), fallback


# --- answers and judges ----------------------------------------------------------------------------
def answer_worker(t: E.Task, budget: E.Budget, est: E.Estimator):
    pl = t.payload

    def check(res: dict) -> str:
        if (res.get("stop_reason") or "").lower() in TRUNCATED:
            raise ValueError(f"truncated ({res.get('stop_reason')})")
        if not (res.get("text") or "").strip():
            raise ValueError("empty answer")
        return res["text"]

    body = {"model": t.model, "system": SYSTEM, "user": pl["prompt"], "effort": E.EFFORT,
            "max_output_tokens": 8000, "timeout": 300, "cache_ttl": E.CACHE_TTL}
    text, res, calls, err = E.call_with_retry(t, budget, est, body, check)
    truncated = text is None and res.get("ok") and bool((res.get("text") or "").strip())
    answer = text if text is not None else (res.get("text") if truncated else None)
    rec = {"key": t.key, "id": pl["item"]["id"], "variant": pl["variant"], "lab": pl["item"]["lab"],
           "answerer": t.model, "prompt": pl["prompt"], "prompt_sha": pl["prompt_sha"], "prompt_fallback": pl["fallback"],
           "ok": answer is not None, "truncated": bool(truncated), "error": err, "answer": answer,
           "words": len(answer.split()) if answer else 0, "latency_ms": res.get("latency_ms"),
           "usage": E.sum_usage(c.get("usage") for c in calls),
           "cost_usd": round(sum(c.get("cost_usd") or 0 for c in calls), 6),
           "time": datetime.now().isoformat(timespec="seconds")}
    for c in calls:
        c.pop("raw", None)
    return rec, calls


def judge_user(item: dict, labels: list[str], answers: list[str]) -> str:
    parts = [f'<target model="{ANSWERER_NAME[ANSWERER[item["lab"]]]}" />', f"<request>\n{item['text'].strip()}\n</request>"]
    parts += [f'<answer id="{lab}">\n{a.strip()}\n</answer>' for lab, a in zip(labels, answers, strict=True)]
    parts.append(f"Judge answers {labels[0]}–{labels[-1]} as instructed and reply with the JSON object.")
    return "\n\n".join(parts)


def judge_worker(t: E.Task, budget: E.Budget, est: E.Estimator):
    pl = t.payload
    labels, order, item = pl["labels"], pl["order"], pl["item"]
    body = {"model": t.model, "system": JUDGE_SYSTEM, "effort": E.EFFORT,
            "user": judge_user(item, labels, [pl["answers"][v] for v in order]),
            "json_schema": E.judge_schema(labels, compact=True, lists=NOTES, criteria=CRITERIA, key=KEY),
            "cache_key": "prompt-revision-eval:intent-judge", "max_output_tokens": 20000, "timeout": 900,
            "cache_ttl": E.CACHE_TTL}
    check = lambda r: E.validate(r.get("text", ""), labels, lists=NOTES, criteria=CRITERIA, key=KEY)  # noqa: E731
    data, res, calls, err = E.call_with_retry(t, budget, est, body, check, E.JSON_RETRY_NOTE)
    rec = {"key": t.key, "id": item["id"], "judge": t.model, "lab": item["lab"], "labels": labels, "order": order,
           "answers_sha": pl["answers_sha"], "ok": data is not None, "error": err,
           "latency_ms": sum(c.get("latency_ms") or 0 for c in calls), "attempts": len(calls),
           "cost_usd": round(sum(c.get("cost_usd") or 0 for c in calls), 6),
           "usage": E.sum_usage(c.get("usage") for c in calls), "time": datetime.now().isoformat(timespec="seconds")}
    if data is not None:
        rank = {lab: i + 1 for i, lab in enumerate(data["ranking"])}
        rec["result"] = {v: {"label": lab, "position": i, "rank": rank[lab], **data[KEY][lab]}
                         for i, (lab, v) in enumerate(zip(labels, order, strict=True))}
    else:
        rec["raw"] = next((c.get("raw") for c in reversed(calls) if c.get("raw")), None)
    for c in calls:
        c.pop("raw", None)
    return rec, calls


# --- tasks ---------------------------------------------------------------------------------------
class IntentRun(E.Run):
    answers: E.Store


def make_run(args) -> IntentRun:
    d = E.RUNS / args.run_id
    d.mkdir(parents=True, exist_ok=True)
    ledger = E.Ledger(d / "costs.jsonl")
    run = IntentRun(args, load_items(args.items), d, E.Store(d / "rewrites.jsonl"), E.Store(d / "judgments.jsonl"),
                    ledger, E.Budget(args.budget, ledger.total()), E.Estimator(ledger.entries))
    run.answers = E.Store(d / "answers.jsonl")
    return run


def active_variants(args) -> list[str]:
    return [v for v in VARIANTS if not any(x and x in v for x in args.exclude_variants)]


def rewrite_tasks(run: IntentRun) -> list[E.Task]:
    tasks, core = [], goal_core()
    needed = {(m, e, "goal" if c in ("goal", "both") else "plain")
              for v in active_variants(run.args) if v not in REFS for m, e, c in [v.split(":")]}
    for m, e, kind in sorted(needed):
        for item in run.items:
            key = f"{item['id']}|{m}:{e}:{kind}"
            if run.rewrites.records.get(key, {}).get("ok"):
                continue
            g = len(E.guidance_text(E.target_for(item))) + 3000
            tasks.append(E.Task("rewrite", key, m, (f"{m}:{e}:{kind}", item["lab"]),
                                {"item": item, "effort": e, "kind": kind, "core": core},
                                E.default_cost(m, g, len(item["text"]), 6000, True)))
    return tasks


def answer_tasks(run: IntentRun) -> tuple[list[E.Task], int]:
    tasks, waiting = [], 0
    for item in run.items:
        model = ANSWERER[item["lab"]]
        for v in active_variants(run.args):
            prompt, fallback = prompt_for(item, v, run.rewrites)
            if prompt is None:
                waiting += 1
                continue
            key, psha = f"{item['id']}|{v}", sha(prompt)
            old = run.answers.records.get(key)
            if old and old["ok"] and old.get("prompt_sha") == psha:
                continue
            tasks.append(E.Task("answer", key, model, (model, item["lab"]),
                                {"item": item, "variant": v, "prompt": prompt, "prompt_sha": psha, "fallback": fallback},
                                E.default_cost(model, len(SYSTEM), len(prompt), 3000, False)))
    return tasks, waiting


def answer_texts(run: IntentRun, item: dict) -> dict[str, str] | None:
    out = {}
    for v in active_variants(run.args):
        rec = run.answers.records.get(f"{item['id']}|{v}")
        if rec is None:
            return None
        out[v] = rec["answer"] or "(The model returned no answer.)"
    return out


def judge_tasks(run: IntentRun) -> tuple[list[E.Task], int]:
    tasks, waiting = [], 0
    variants = active_variants(run.args)
    labels = [chr(ord("A") + i) for i in range(len(variants))]
    for item in run.items:
        answers = answer_texts(run, item)
        if answers is None:
            waiting += 1
            continue
        asha = sha(answers)
        chars = len(item["text"]) + sum(len(a) for a in answers.values())
        for judge in run.args.judges:
            order = E.order_for(run.args.seed, item["id"], judge, variants)[1]
            key = f"{item['id']}|{judge}"
            old = run.judgments.records.get(key)
            if old and old["ok"] and old.get("answers_sha") == asha:
                continue
            tasks.append(E.Task("judge", key, judge, (judge, "all"),
                                {"item": item, "labels": labels, "order": order, "answers": answers, "answers_sha": asha},
                                E.default_cost(judge, len(JUDGE_SYSTEM), chars, 3000 + 150 * len(variants), False)))
    return tasks, waiting


def recorder(run: IntentRun, kind: str):
    store = {"rewrite": run.rewrites, "answer": run.answers, "judge": run.judgments}[kind]

    def on_done(t: E.Task, rec: dict, calls: list[dict]) -> None:
        store.put(rec)
        for c in calls:
            run.ledger.add({"time": rec["time"], "kind": kind, "key": t.key, "model": t.model, "lab": t.group[1], **c})
    return on_done


def projection(run: IntentRun) -> float:
    """Rough cost still to come for the selected items: measured averages where available."""
    est, total = run.est, 0.0
    n_vars = len(active_variants(run.args))
    rt = rewrite_tasks(run)
    total += sum(est.estimate("rewrite", t.model, True, t.default_cost) for t in rt)
    for item in run.items:
        model = ANSWERER[item["lab"]]
        missing = sum(1 for v in active_variants(run.args)
                      if not (run.answers.records.get(f"{item['id']}|{v}") or {}).get("ok"))
        total += missing * est.estimate("answer", model, False, E.default_cost(model, 40, 2000, 3000, False))
        for judge in run.args.judges:
            if not (run.judgments.records.get(f"{item['id']}|{judge}") or {}).get("ok"):
                d = E.default_cost(judge, len(JUDGE_SYSTEM), 5000 * n_vars, 3000 + 150 * n_vars, False)
                total += est.estimate("judge", judge, False, d)
    return total


# --- summaries and report ------------------------------------------------------------------------
def rows_of(run: IntentRun) -> list[dict]:
    """Every valid judgment in the run (all prompts judged so far, not just the selected ones)."""
    ids = None
    out = []
    for j in run.judgments.records.values():
        if not j.get("ok") or (ids and j["id"] not in ids):
            continue
        for v, r in j["result"].items():
            out.append({"id": j["id"], "lab": j["lab"], "judge": j["judge"], "v": v, "overall": r["overall"],
                        "rank": r["rank"], "position": r["position"], **r["scores"],
                        "strengths": r.get("strengths", []), "problems": r.get("problems", [])})
    return out


def answer_words(run: IntentRun, r: dict) -> int:
    rec = run.answers.records.get(f"{r['id']}|{r['v']}") or {}
    return len((rec.get("answer") or "").split())


def cond_of(v: str) -> str:
    return v if v in REFS else v.split(":")[2]


def setting_of(v: str) -> str:
    return v if v in REFS else ":".join(v.split(":")[:2])


def item_table(run: IntentRun, item_id: str) -> str:
    rows = [r for r in rows_of(run) if r["id"] == item_id]
    if not rows:
        return "(no judgments yet)"
    by = defaultdict(list)
    for r in rows:
        by[r["v"]].append(r)
    lines = [f"{'variant':<34} overall  serves_goal  n"]
    for v, rs in sorted(by.items(), key=lambda kv: -E.m([r["overall"] for r in kv[1]])):
        lines.append(f"{label(v):<34} {E.m([r['overall'] for r in rs]):5.2f}   {E.m([r['serves_goal'] for r in rs]):5.2f}      {len(rs)}")
    cond = defaultdict(list)
    for r in rows:
        cond[cond_of(r["v"])].append(r["overall"])
    lines.append("by condition: " + ", ".join(f"{c} {E.m(x):.2f}" for c, x in sorted(cond.items(), key=lambda kv: -E.m(kv[1]))))
    return "\n".join(lines)


def build_report(run: IntentRun, stopped: bool) -> list[tuple]:
    m, f2 = E.m, E.f2
    rows = rows_of(run)
    items = {it["id"]: it for it in load_items(None)}
    done_items = sorted({r["id"] for r in rows})
    judges = sorted({r["judge"] for r in rows})
    doc = [("h1", f"Intent test — run {run.args.run_id}")]
    cost = run.ledger.total()
    by_kind = defaultdict(float)
    for e in run.ledger.entries:
        by_kind[e["kind"]] += e.get("cost_usd") or 0
    doc.append(("p", f"Total cost **${cost:.2f}** (rewrites ${by_kind['rewrite']:.2f}, answers ${by_kind['answer']:.2f}, "
                     f"judges ${by_kind['judge']:.2f}). {len(done_items)} of {len(items)} prompts judged"
                     f"{' (stopped early)' if stopped else ''}; judges: {', '.join(E.short(j) for j in judges)}, one blind call each "
                     f"per prompt, scoring every answer 1–10."))
    doc.append(("p", "**Conditions.** *original*: the user's own words. *original+line*: own words plus the closing line. "
                     "For each rewriter: *plain* (current rewrite), *line* (plain + closing line), *goal* (rewriter told to "
                     "surface the goal), *both*. Closing line: “" + LINE + "”"))
    # by condition, pooled
    key_rows = defaultdict(dict)  # (id, judge) -> {v: overall}
    for r in rows:
        key_rows[(r["id"], r["judge"])][r["v"]] = r
    conds = REFS + CONDS
    tab = []
    for c in conds:
        rs = [r for r in rows if cond_of(r["v"]) == c]
        if not rs:
            continue
        d_plain, d_orig = [], []
        for (iid, j), vs in key_rows.items():
            for v, r in vs.items():
                if cond_of(v) != c:
                    continue
                if v not in REFS:
                    base = vs.get(f"{setting_of(v)}:plain")
                    if base and c != "plain":
                        d_plain.append(r["overall"] - base["overall"])
                if "original" in vs and v != "original":
                    d_orig.append(r["overall"] - vs["original"]["overall"])
        wtl = lambda d: f"{sum(x > 0 for x in d)}/{sum(x == 0 for x in d)}/{sum(x < 0 for x in d)}" if d else "—"  # noqa: E731
        tab.append([c, f2(m([r["overall"] for r in rs])), f2(m([r["serves_goal"] for r in rs])),
                    f"{m(d_plain):+.2f}" if d_plain else "—", wtl(d_plain),
                    f"{m(d_orig):+.2f}" if d_orig else "—", wtl(d_orig),
                    f"{m([answer_words(run, r) for r in rs]):.0f}"])
    doc += [("h2", "By condition (all rewriters pooled)"),
            ("p", "Δ = this version's overall score minus the comparison's, in the same judge's scoring of the same prompt. "
                  "Better/same/worse counts those pairs."),
            ("table", ["Condition", "Overall", "Serves goal", "Δ vs plain", "better/same/worse", "Δ vs original",
                       "better/same/worse", "Answer words"], tab)]
    # grid
    grid = []
    for mdl, eff in SETTINGS:
        cells = []
        for c in CONDS:
            x = [r["overall"] for r in rows if r["v"] == f"{mdl}:{eff}:{c}"]
            cells.append(f2(m(x)) if x else "—")
        grid.append([f"{E.short(mdl)} · {eff}", *cells])
    o = [r["overall"] for r in rows if r["v"] == "original"]
    ol = [r["overall"] for r in rows if r["v"] == "original+line"]
    doc += [("h2", "Rewriter × condition (mean overall)"),
            ("p", f"For reference: original {f2(m(o))}, original+line {f2(m(ol))}."),
            ("table", ["Rewriter", *CONDS], grid)]
    # per item
    per = []
    for iid in done_items:
        it = items.get(iid, {})
        cells = [f2(m([r["overall"] for r in rows if r["id"] == iid and cond_of(r["v"]) == c])) for c in conds]
        per.append([f"{iid[:8]} ({it.get('lab', '?')}, {it.get('words', '?')} w)", *cells])
    doc += [("h2", "Per prompt (mean overall by condition)"), ("table", ["Prompt", *conds], per)]
    # criteria by condition
    crit = [[c, *[f2(m([r[k] for r in rows if cond_of(r["v"]) == c])) for k in CRITERIA]] for c in conds]
    doc += [("h2", "Criteria by condition"), ("table", ["Condition", *CRITERIA], crit)]
    # judge agreement
    agree = []
    for i, a in enumerate(judges):
        for b in judges[i + 1:]:
            taus = []
            for iid in done_items:
                va = {r["v"]: r["overall"] for r in rows if r["id"] == iid and r["judge"] == a}
                vb = {r["v"]: r["overall"] for r in rows if r["id"] == iid and r["judge"] == b}
                common = sorted(set(va) & set(vb))
                t = E.kendall_tau([va[v] for v in common], [vb[v] for v in common]) if len(common) > 2 else None
                if t is not None:
                    taus.append(t)
            agree.append([f"{E.short(a)} vs {E.short(b)}", f2(m(taus)), len(taus)])
    by_judge = [[E.short(j), *[f2(m([r["overall"] for r in rows if r["judge"] == j and cond_of(r["v"]) == c])) for c in conds]]
                for j in judges]
    doc += [("h2", "Judges"), ("p", "Kendall tau between two judges' overall scores of the same prompt's answers, averaged."),
            ("table", ["Judges", "Mean tau", "Prompts"], agree),
            ("p", "Mean overall by condition, per judge:"), ("table", ["Judge", *conds], by_judge)]
    # cost
    ck = defaultdict(lambda: [0, 0.0])
    for e in run.ledger.entries:
        ck[(e["kind"], e["model"])][0] += 1
        ck[(e["kind"], e["model"])][1] += e.get("cost_usd") or 0
    doc += [("h2", "Cost"), ("table", ["Phase", "Model", "Calls", "USD"],
                                [[k, E.short(mm), n, f"{c:.3f}"] for (k, mm), (n, c) in sorted(ck.items())])]
    doc += [("h2", "Caveats"),
            ("p", "Few prompts and one answer per version, so a single good or bad answer moves a mean. Answers came "
                  "from the API with only a date line as system prompt: no app system prompt, memory, tools or web. "
                  "Judges saw the user's own words as the request, which is also the text of the 'original' version.")]
    return doc


def write_report(run: IntentRun, stopped: bool) -> Path:
    REPORT_DIR.mkdir(parents=True, exist_ok=True)
    doc = build_report(run, stopped)
    (REPORT_DIR / "report.md").write_text(E.to_md(doc))
    (REPORT_DIR / "report.html").write_text(E.to_html(doc, f"Intent test {run.args.run_id}"))
    return REPORT_DIR


# --- main ----------------------------------------------------------------------------------------
def main() -> None:
    ap = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    ap.add_argument("--run-id", default="2026-11-15-intent")
    ap.add_argument("--phase", choices=["rewrite", "answer", "judge", "report", "all"], default="all")
    ap.add_argument("--items", default="", help="comma-separated id prefixes (default: all 8)")
    ap.add_argument("--exclude-variants", default="", help="comma-separated substrings, e.g. ':both' or 'gpt-6.1-sol'")
    ap.add_argument("--judges", default=",".join(JUDGES))
    ap.add_argument("--budget", type=float, default=20.0, help="USD for the whole run, all invocations included")
    ap.add_argument("--concurrency", type=int, default=4)
    ap.add_argument("--seed", type=int, default=20261115)
    ap.add_argument("--yes", action="store_true")
    ap.add_argument("--skip-projection-check", action="store_true",
                    help="start even if the rough projection is over budget (each call is still guarded)")
    args = ap.parse_args()
    args.items = [x.strip() for x in args.items.split(",") if x.strip()] or None
    args.exclude_variants = [x.strip() for x in args.exclude_variants.split(",") if x.strip()]
    args.judges = [j.strip() for j in args.judges.split(",") if j.strip()]
    for mdl in args.judges + list(ANSWERER.values()) + [s[0] for s in SETTINGS]:
        provider_for(mdl)
    run = make_run(args)
    print(f"Run {args.run_id}: {len(run.items)} prompts × {len(active_variants(args))} versions; "
          f"spent so far ${run.ledger.total():.4f} of ${args.budget:.2f}")
    phases = ["rewrite", "answer", "judge"] if args.phase == "all" else [args.phase]
    stopped = False
    if args.phase != "report":
        if E.client.call("GET", "/v1/health", timeout=5).get("ok") is not True:
            sys.exit("service not healthy")
        proj = projection(run)
        print(f"Projected cost for these prompts ${proj:.2f}; run total would be ${run.ledger.total() + proj:.2f}")
        if run.ledger.total() + proj > args.budget and not args.skip_projection_check:
            sys.exit("over budget; not running")
        if not args.yes and input("Send? [y/N] ").strip().lower() != "y":
            sys.exit("cancelled")
        for phase, maker, worker in (("rewrite", rewrite_tasks, rewrite_worker), ("answer", answer_tasks, answer_worker),
                                     ("judge", judge_tasks, judge_worker)):
            if phase not in phases or stopped:
                continue
            made = maker(run)
            tasks, waiting = made if isinstance(made, tuple) else (made, 0)
            print(f"{phase}: {len(tasks)} to run" + (f", {waiting} waiting" if waiting else ""))
            warm = (lambda g: False) if phase == "rewrite" else run.is_warm(phase)
            stopped = E.run_groups(tasks, worker, run.budget, run.est, recorder(run, phase), args.concurrency, phase, warm)
        for it in run.items:
            print(f"\n== {it['id']} ({it['lab']}, {it['words']} words)\n{item_table(run, it['id'])}")
        print(f"\nRun total ${run.ledger.total():.4f} of ${args.budget:.2f}" + (" (stopped early)" if stopped else ""))
    if args.phase in ("report", "all"):
        out = write_report(run, stopped)
        print(f"Report: {out / 'report.md'}")


if __name__ == "__main__":
    main()
