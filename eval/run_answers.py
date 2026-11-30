r"""Answer-based eval: do rewritten prompts get better answers than the user's original?

For 6 self-contained dictations, the target model answers 9 prompt variants (the original, six
medium-effort rewrites reused from run 2026-11-14-v1, and two new high-effort rewrites). Three
judges score the 9 answers blind against the original dictation. Every call goes through the
running service; no API keys are loaded here. Reuses run_eval.py's budget, scheduling and stores.

    uv run python eval/run_answers.py --limit 1 --yes      # smoke test
    uv run python eval/run_answers.py --yes                # everything (resumes the same run id)
"""

import argparse
import hashlib
import json
import re
import sys
from collections import defaultdict
from datetime import datetime
from pathlib import Path

import run_eval as E
from prompt_revision.config import provider_for

ITEM_PREFIXES = ["0968ea9de2334a", "ad7aaf76efe040", "4909b88a529b4e", "d0e9c5edda0641", "431daf9a045040",
                 "0c7f344b773e4a"]  # chosen by the user: self-contained, no prior conversation or tools needed
SOURCE_RUN = "2026-11-14-v1"
REUSED = ["claude-opus-5-5", "claude-sonnet-5-5", "gemini-4-argon", "gemini-4-hydrogen", "gpt-6.1-sol", "gpt-6.1-terra"]
NEW_HIGH = ["claude-sonnet-5-5", "gemini-4-hydrogen"]  # effort "high" = their API default
VARIANTS = ["original", *[f"{m}:medium" for m in REUSED], *[f"{m}:high" for m in NEW_HIGH]]
ANSWERER = {"anthropic": "claude-opus-5-5", "openai": "gpt-6.1-sol", "google": "gemini-4-argon"}
ANSWERER_NAME = {"claude-opus-5-5": "Claude Opus 5.5", "gpt-6.1-sol": "GPT-6.1 Sol", "gemini-4-argon": "Gemini 4 Argon"}
JUDGES = ["claude-opus-5-5", "gpt-6-astra", "gemini-4-carbon"]
SYSTEM = "The current date is 2026-11-14."
CRITERIA = ["fulfils_request", "usefulness", "respects_constraints", "no_drift"]
NOTES = ["strengths", "problems"]
KEY = "answers"
TRUNCATED = {"max_tokens", "incomplete", "length", "max_output_tokens"}
REPORT_DIR = E.REPORTS / "2026-11-14-answers"

JUDGE_SYSTEM = """\
You are judging answers from an AI model. A user dictated a request (speech to text, so it can ramble and repeat itself); it is given in <request> and is what the user actually wants. The request was sent to the model named in <target>, worded in several different ways, and each <answer> came from one of those wordings. You don't see the wordings or know which produced which answer; answers are labelled with letters in random order.

There was no earlier conversation: the request was the first message. The model had no tools, no web access and no files, so it couldn't open links or attachments or see anything the user said they'd paste. An answer isn't at fault for that if it says so plainly or works around it sensibly. The model was told today's date is 2026-11-14.

Judge each answer by what the user asked for in <request>. Score each criterion from 1 to 10 (10 best):
- fulfils_request: covers everything the user asked, with the user's priorities.
- usefulness: correct, actionable and specific to the user's situation.
- respects_constraints: keeps the length, format, tone and simplicity the user asked for or implied.
- no_drift: doesn't pursue things the user didn't ask for, and doesn't invent requirements, facts or assumptions about the user.
- overall: how well this answer serves this user.

If an answer only asks a clarifying question instead of answering, judge whether the question was truly necessary, that is, whether the request couldn't be answered usefully without it. A necessary, well-aimed question can score well; an unnecessary one scores below a good answer.

For each answer, list strengths and problems as terse phrases of at most 10 words, at most 3 per list, and an empty list when there's nothing to say. Don't explain the scores.

Finally, rank all answers from best to worst in "ranking", each id exactly once, consistent with your overall scores (break ties there). Judge each answer on its merits, not its position; length is not a merit in itself. Reply with the JSON object only."""


# --- data ----------------------------------------------------------------------------------------
def load_items(limit: int | None) -> list[dict]:
    rows = [json.loads(x) for x in E.DEFAULT_DATA.read_text().splitlines() if x.strip()]
    items = []
    for p in ITEM_PREFIXES:
        hits = [r for r in rows if r["id"].startswith(p)]
        if len(hits) != 1:
            sys.exit(f"expected one dictation with id prefix {p}, found {len(hits)}")
        items.append(hits[0])
    return items[:limit] if limit else items


def variant_label(v: str) -> str:
    if v == "original":
        return "original"
    model, effort = v.split(":")
    return f"{E.short(model)} · {effort}"


def sha(obj) -> str:
    return hashlib.sha256(json.dumps(obj, ensure_ascii=False, sort_keys=True).encode()).hexdigest()[:16]


def prompt_for(item: dict, variant: str, reused: E.Store, new: E.Store) -> tuple[str | None, bool]:
    """The text sent to the answerer, and whether it is a failed rewrite replaced by the original.
    None when the rewrite hasn't been made yet."""
    if variant == "original":
        return item["text"], False
    model, effort = variant.split(":")
    rec = (reused if effort == "medium" else new).records.get(f"{item['id']}|{model}" if effort == "medium"
                                                               else f"{item['id']}|{model}:high")
    if rec is None:
        return None, False
    return (rec["rewrite"], False) if rec["ok"] else (item["text"], True)


# --- workers -------------------------------------------------------------------------------------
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
    rec = {
        "key": t.key, "id": pl["item"]["id"], "variant": pl["variant"], "lab": pl["item"]["lab"],
        "answerer": t.model, "served_by": res.get("model"), "prompt_sha": pl["prompt_sha"],
        "prompt_fallback": pl["fallback"], "ok": answer is not None, "truncated": bool(truncated),
        "error": err, "answer": answer, "words": len(answer.split()) if answer else 0,
        "stop_reason": res.get("stop_reason"), "attempts": len(calls),
        "latency_ms": res.get("latency_ms"), "usage": E.sum_usage(c.get("usage") for c in calls),
        "cost_usd": round(sum(c.get("cost_usd") or 0 for c in calls), 6),
        "time": datetime.now().isoformat(timespec="seconds"),
    }
    for c in calls:
        c.pop("raw", None)
    return rec, calls


def judge_user(item: dict, labels: list[str], answers: list[str]) -> str:
    parts = [f'<target model="{ANSWERER_NAME[ANSWERER[item["lab"]]]}" />',
             f"<request>\n{item['text'].strip()}\n</request>"]
    parts += [f'<answer id="{lab}">\n{a.strip()}\n</answer>' for lab, a in zip(labels, answers, strict=True)]
    parts.append(f"Judge answers {labels[0]}–{labels[-1]} as instructed and reply with the JSON object.")
    return "\n\n".join(parts)


def judge_worker(t: E.Task, budget: E.Budget, est: E.Estimator):
    pl = t.payload
    labels, order, item = pl["labels"], pl["order"], pl["item"]
    body = {
        "model": t.model, "system": JUDGE_SYSTEM, "effort": E.EFFORT,
        "user": judge_user(item, labels, [pl["answers"][v] for v in order]),
        "json_schema": E.judge_schema(labels, compact=True, lists=NOTES, criteria=CRITERIA, key=KEY),
        "cache_key": "prompt-revision-eval:answer-judge", "max_output_tokens": 16000, "timeout": 300,
        "cache_ttl": E.CACHE_TTL,
    }
    check = lambda r: E.validate(r.get("text", ""), labels, lists=NOTES, criteria=CRITERIA, key=KEY)  # noqa: E731
    data, res, calls, err = E.call_with_retry(t, budget, est, body, check, E.JSON_RETRY_NOTE)
    rec = {
        "key": t.key, "id": item["id"], "judge": t.model, "pass": pl["pass"], "lab": item["lab"],
        "labels": labels, "order": order, "answers_sha": pl["answers_sha"], "ok": data is not None,
        "error": err, "served_by": res.get("model") if res.get("ok") else None,
        "latency_ms": sum(c.get("latency_ms") or 0 for c in calls), "attempts": len(calls),
        "cost_usd": round(sum(c.get("cost_usd") or 0 for c in calls), 6),
        "usage": E.sum_usage(c.get("usage") for c in calls), "time": datetime.now().isoformat(timespec="seconds"),
    }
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
class AnswerRun(E.Run):
    answers: E.Store
    reused: E.Store


def make_run(args) -> AnswerRun:
    d = E.RUNS / args.run_id
    d.mkdir(parents=True, exist_ok=True)
    ledger = E.Ledger(d / "costs.jsonl")
    run = AnswerRun(args, load_items(args.limit), d, E.Store(d / "rewrites.jsonl"), E.Store(d / "judgments.jsonl"),
                    ledger, E.Budget(args.budget, ledger.total()), E.Estimator(ledger.entries))
    run.answers = E.Store(d / "answers.jsonl")
    run.reused = E.Store(E.RUNS / SOURCE_RUN / "rewrites.jsonl")
    return run


def rewrite_tasks(run: AnswerRun) -> list[E.Task]:
    tasks = []
    for model in NEW_HIGH:
        for item in run.items:
            key = f"{item['id']}|{model}:high"
            if key in run.rewrites.records:
                continue
            g = len(E.guidance_text(E.target_for(item))) + 3000
            tasks.append(E.Task("rewrite", key, model, (model, item["lab"]), {"item": item, "effort": "high"},
                                E.default_cost(model, g, len(item["text"]), 8000, True)))
    return tasks


def answer_tasks(run: AnswerRun) -> tuple[list[E.Task], int]:
    tasks, waiting = [], 0
    for item in run.items:
        model = ANSWERER[item["lab"]]
        for v in VARIANTS:
            prompt, fallback = prompt_for(item, v, run.reused, run.rewrites)
            if prompt is None:
                waiting += 1
                continue
            key, psha = f"{item['id']}|{v}", sha(prompt)
            old = run.answers.records.get(key)
            if old and old["ok"] and old.get("prompt_sha") == psha:
                continue
            tasks.append(E.Task("answer", key, model, (model, item["lab"]),
                                {"item": item, "variant": v, "prompt": prompt, "prompt_sha": psha, "fallback": fallback},
                                E.default_cost(model, len(SYSTEM), len(prompt), 4000, False)))
    return tasks, waiting


def answer_texts(run: AnswerRun, item: dict) -> dict[str, str] | None:
    out = {}
    for v in VARIANTS:
        rec = run.answers.records.get(f"{item['id']}|{v}")
        if rec is None:
            return None
        out[v] = rec["answer"] if rec["answer"] else "(The model returned no answer.)"
    return out


def judge_tasks(run: AnswerRun) -> tuple[list[E.Task], int]:
    tasks, waiting = [], 0
    labels = [chr(ord("A") + i) for i in range(len(VARIANTS))]
    for item in run.items:
        answers = answer_texts(run, item)
        if answers is None:
            waiting += 1
            continue
        asha = sha(answers)
        user_chars = len(item["text"]) + sum(len(a) for a in answers.values())
        for judge in run.args.judges:
            orders = E.order_for(run.args.seed, item["id"], judge, VARIANTS)
            for p in E.PASSES:
                key = f"{item['id']}|{judge}|{p}"
                old = run.judgments.records.get(key)
                if old and old["ok"] and old.get("answers_sha") == asha and old.get("order") == orders[p]:
                    continue
                payload = {"item": item, "labels": labels, "order": orders[p], "pass": p, "answers": answers,
                           "answers_sha": asha}
                tasks.append(E.Task("judge", key, judge, (judge, "all"), payload,
                                    E.default_cost(judge, len(JUDGE_SYSTEM), user_chars, 4000 + 700 * len(VARIANTS), True)))
    return tasks, waiting


def projection(run: AnswerRun) -> tuple[dict, float]:
    """Calls still to make and their estimated cost. Answers and judges not yet runnable (their
    inputs don't exist yet) are estimated from what has been measured, or from the defaults."""
    est, counts, total, seen = run.est, defaultdict(int), 0.0, set()
    rt = rewrite_tasks(run)
    at, a_wait = answer_tasks(run)
    jt, j_wait = judge_tasks(run)
    for t in rt + at + jt:
        total += est.estimate(t.kind, t.model, t.group not in seen and t.kind != "answer", t.default_cost)
        seen.add(t.group)
        counts[t.kind] += 1
    # answers waiting for a rewrite: one per waiting (item, variant)
    for item in run.items:
        model = ANSWERER[item["lab"]]
        for v in VARIANTS:
            if prompt_for(item, v, run.reused, run.rewrites)[0] is None:
                total += est.estimate("answer", model, False, E.default_cost(model, 40, len(item["text"]) * 3, 4000, False))
                counts["answer"] += 1
    # judges waiting for answers: two passes per (item, judge)
    measured = [len(r["answer"]) for r in run.answers.records.values() if r.get("answer")]
    ans_chars = sum(measured) / len(measured) if measured else 4000
    for _ in range(j_wait):
        for judge in run.args.judges:
            d = E.default_cost(judge, len(JUDGE_SYSTEM), int(ans_chars * len(VARIANTS)), 4000 + 700 * len(VARIANTS), False)
            total += 2 * est.estimate("judge", judge, False, d)
            counts["judge"] += 2
    return dict(counts), total


def recorder(run: AnswerRun, kind: str):
    store = {"rewrite": run.rewrites, "answer": run.answers, "judge": run.judgments}[kind]

    def on_done(t: E.Task, rec: dict, calls: list[dict]) -> None:
        store.put(rec)
        for c in calls:
            run.ledger.add({"time": rec["time"], "kind": kind, "key": t.key, "model": t.model, "lab": t.group[1], **c})
    return on_done


# --- report --------------------------------------------------------------------------------------
def build_report(run: AnswerRun, stopped: bool) -> list[tuple]:
    m, f2, short = E.m, E.f2, E.short
    items = {it["id"]: it for it in run.items}
    js = [j for j in run.judgments.records.values() if j["id"] in items and j["ok"] and j["judge"] in run.args.judges]
    judges = [j for j in run.args.judges if any(x["judge"] == j for x in js)]
    answers = {(a["id"], a["variant"]): a for a in run.answers.records.values() if a["id"] in items}
    rows = [{"id": j["id"], "lab": j["lab"], "judge": j["judge"], "pass": j["pass"], "v": v, **r}
            for j in js for v, r in j["result"].items()]
    by_j = {(j["id"], j["judge"], j["pass"]): j["result"] for j in js}

    def mo(filt, key="overall"):
        return m([r[key] if key in ("overall", "rank", "position") else r["scores"][key] for r in rows if filt(r)])

    def paired(v, filt=lambda j: True):
        ds = [res[v]["overall"] - res["original"]["overall"] for (iid, jn, p), res in by_j.items()
              if filt({"id": iid, "judge": jn, "lab": items[iid]["lab"]}) and v in res and "original" in res]
        return ds

    def pair_cells(ds):
        if not ds:
            return ["–", "–", "–"]
        w, t, lo = sum(d > 0 for d in ds), sum(d == 0 for d in ds), sum(d < 0 for d in ds)
        return [f"{m(ds):+.2f}", f"{w}/{t}/{lo}", f"{w / len(ds):.0%}"]

    ledger = run.ledger.entries
    total = sum(e.get("cost_usd") or 0 for e in ledger)
    by_kind = defaultdict(float)
    for e in ledger:
        by_kind[e["kind"]] += e.get("cost_usd") or 0
    tok = E.sum_usage(e.get("usage") for e in ledger)
    labs_n = defaultdict(int)
    for it in run.items:
        labs_n[it["lab"]] += 1
    exp_a, exp_j = len(run.items) * len(VARIANTS), len(run.items) * len(run.args.judges) * len(E.PASSES)
    n_a = sum(1 for k in answers if answers[k]["ok"])

    doc: list[tuple] = [("h1", f"Answer-based comparison — run {run.args.run_id}")]
    doc.append(("p", f"Total cost **${total:.4f}** (new rewrites ${by_kind['rewrite']:.4f}, answers "
                     f"${by_kind['answer']:.4f}, judges ${by_kind['judge']:.4f}; {len(ledger)} billed calls). Tokens: "
                     f"{tok.get('input_tokens', 0):,} input, {tok.get('cached_input_tokens', 0):,} cached input, "
                     f"{tok.get('cache_write_tokens', 0):,} cache writes, {tok.get('output_tokens', 0):,} output "
                     f"(of which {tok.get('reasoning_tokens', 0):,} reasoning). The six medium-effort rewrites were "
                     f"reused from run {SOURCE_RUN} and aren't billed here."))
    doc.append(("p", f"Generated {datetime.now():%Y-%m-%d %H:%M}: {len(run.items)} dictations "
                     f"({', '.join(f'{k} {v}' for k, v in labs_n.items())}), {len(VARIANTS)} prompt variants each. "
                     f"Answers {n_a}/{exp_a}, valid judgments {len(js)}/{exp_j}. Answerers: "
                     f"{', '.join(f'{lab} → {mdl}' for lab, mdl in ANSWERER.items())}, effort {E.EFFORT}. Judges "
                     f"{', '.join(short(j) for j in judges)} at effort {E.EFFORT}, blind, two passes in different seeded "
                     f"orders. Budget ${run.args.budget:.2f}{' — **stopped early**' if stopped else ''}."))
    doc.append(("p", "Each answer was judged against the user's original dictation (what they actually want); judges "
                     "never saw the prompts. Paired difference = a variant's overall minus the original prompt's "
                     "overall in the same judgment (item × judge × pass); W/T/L counts those pairs."))

    hdr = ["Variant", "Mean overall", *[f"by {short(j)}" for j in judges], "Mean rank", "Δ vs original",
           "W/T/L", "Better", "Words"]
    table = []
    for v in VARIANTS:
        words = [answers[(iid, v)]["words"] for iid in items if (iid, v) in answers]
        table.append([variant_label(v), f2(mo(lambda r: r["v"] == v)),
                      *[f2(mo(lambda r, j=j: r["v"] == v and r["judge"] == j)) for j in judges],
                      f2(mo(lambda r: r["v"] == v, "rank")),
                      *(pair_cells(paired(v)) if v != "original" else ["—", "—", "—"]), f2(m(words), 0)])
    table.sort(key=lambda row: -float(row[1]) if row[1] != "–" else 99)
    doc += [("h2", "Per variant"), ("table", hdr, table)]

    if rows and len(items) > 2:
        # leave-one-out: how much one dictation drives the paired differences
        loo = {iid: {v: m(paired(v, lambda j, iid=iid: j["id"] != iid)) for v in VARIANTS[1:]} for iid in items}
        full = {v: m(paired(v)) for v in VARIANTS[1:]}
        worst = max(items, key=lambda iid: sum(abs((loo[iid][v] or 0) - (full[v] or 0)) for v in VARIANTS[1:]))
        doc.append(("h2", "Sensitivity: leaving one dictation out"))
        doc.append(("p", f"Δ vs original recomputed without each dictation in turn. Dropping {worst[:14]} "
                         f"({items[worst]['lab']} target) moves the results most."))
        sens = []
        for v in VARIANTS[1:]:
            ds = paired(v, lambda j: j["id"] != worst)
            vals = [x for x in (loo[iid][v] for iid in items) if x is not None]
            sens.append([variant_label(v), f"{full[v]:+.2f}" if full[v] is not None else "–", *pair_cells(ds)[:2],
                         f"{min(vals):+.2f} … {max(vals):+.2f}" if vals else "–"])
        sens.sort(key=lambda r: -float(r[2]) if r[2] != "–" else 99)
        doc.append(("table", ["Variant", "Δ all", f"Δ without {worst[:14]}", "W/T/L without it",
                              "Leave-one-out range"], sens))

    if rows:
        doc.append(("h2", "By target lab"))
        for lab in E.LABS:
            if not labs_n.get(lab):
                continue
            lab_rows = []
            for v in VARIANTS:
                ds = paired(v, lambda j, lab=lab: j["lab"] == lab) if v != "original" else []
                lab_rows.append([variant_label(v), f2(mo(lambda r, lab=lab: r["v"] == v and r["lab"] == lab)),
                                 *(pair_cells(ds)[:2] if v != "original" else ["—", "—"])])
            lab_rows.sort(key=lambda row: -float(row[1]) if row[1] != "–" else 99)
            doc.append(("h3", f"{lab} → {ANSWERER[lab]} ({labs_n[lab]} dictations)"))
            doc.append(("table", ["Variant", "Mean overall", "Δ vs original", "W/T/L"], lab_rows))

        doc.append(("h2", "Per-criterion means"))
        doc.append(("table", ["Variant", *CRITERIA, "overall"],
                    [[variant_label(v), *[f2(mo(lambda r, k=k: r["v"] == v, k)) for k in CRITERIA],
                      f2(mo(lambda r: r["v"] == v))] for v in VARIANTS]))

        # agreement and position bias
        doc.append(("h2", "Judge agreement"))
        ranks = defaultdict(dict)
        for j in js:
            ranks[(j["id"], j["judge"])][j["pass"]] = {v: r["rank"] for v, r in j["result"].items()}
        pair_rows = []
        for a_i, a in enumerate(judges):
            for b in judges[a_i + 1:]:
                taus = []
                for iid in items:
                    ra, rb = ranks.get((iid, a)), ranks.get((iid, b))
                    if ra and rb:
                        taus.append(E.kendall_tau([E.mean(p[v] for p in ra.values()) for v in VARIANTS],
                                                  [E.mean(p[v] for p in rb.values()) for v in VARIANTS]))
                pair_rows.append([f"{short(a)} vs {short(b)}", f2(m(taus)), str(len([t for t in taus if t is not None]))])
        doc.append(("p", "Kendall tau-b between judges' rankings per dictation (each judge's mean rank over its two "
                         "passes), averaged over dictations. 1 = same order, 0 = unrelated."))
        doc.append(("table", ["Judges", "Mean tau", "Dictations"], pair_rows))
        pass_rows = []
        for jn in judges:
            taus, diffs = [], []
            for iid in items:
                r = ranks.get((iid, jn), {})
                if 1 in r and 2 in r:
                    taus.append(E.kendall_tau([r[1][v] for v in VARIANTS], [r[2][v] for v in VARIANTS]))
                    o = {(x["pass"], x["v"]): x["overall"] for x in rows if x["id"] == iid and x["judge"] == jn}
                    diffs += [abs(o[(1, v)] - o[(2, v)]) for v in VARIANTS if (1, v) in o and (2, v) in o]
            pass_rows.append([short(jn), f2(m(taus)), f2(m(diffs)), str(len(taus))])
        doc.append(("p", "Pass 1 vs pass 2 (same judge, different order): ranking tau and mean absolute change in "
                         "overall score."))
        doc.append(("table", ["Judge", "Tau pass 1 vs 2", "Mean |Δ overall|", "Dictations"], pass_rows))
        labels = [chr(ord("A") + i) for i in range(len(VARIANTS))]
        doc.append(("p", "Position bias: mean overall score by display position (A shown first)."))
        doc.append(("table", ["Judge", *labels],
                    [[short(jn), *[f2(mo(lambda r, jn=jn, i=i: r["judge"] == jn and r["position"] == i))
                                   for i in range(len(VARIANTS))]] for jn in judges]
                    + [["all", *[f2(mo(lambda r, i=i: r["position"] == i)) for i in range(len(VARIANTS))]]]))

        # length
        doc.append(("h2", "Answer length"))
        len_taus = []
        for (iid, _jn, _p), res in by_j.items():
            vs = [v for v in VARIANTS if (iid, v) in answers and v in res]
            if len(vs) > 2:
                len_taus.append(E.kendall_tau([answers[(iid, v)]["words"] for v in vs], [res[v]["overall"] for v in vs]))
        doc.append(("p", "Mean words per answer is in the per-variant table. Within each judgment, Kendall tau between "
                         f"answer length and overall score, averaged: **{f2(m(len_taus))}** over {len(len_taus)} "
                         "judgments (positive = longer answers scored higher)."))
        doc.append(("table", ["Variant", *[f"{lab} words" for lab in E.LABS if labs_n.get(lab)], "All"],
                    [[variant_label(v), *[f2(m([answers[(iid, v)]["words"] for iid in items
                                                if items[iid]["lab"] == lab and (iid, v) in answers]), 0)
                                          for lab in E.LABS if labs_n.get(lab)],
                      f2(m([answers[(iid, v)]["words"] for iid in items if (iid, v) in answers]), 0)] for v in VARIANTS]))

    # cost and latency
    doc.append(("h2", "Cost and latency"))
    cost_rows = []
    for kind in ("rewrite", "answer", "judge"):
        for model in sorted({e["model"] for e in ledger if e["kind"] == kind}):
            es = [e for e in ledger if e["kind"] == kind and e["model"] == model]
            u = E.sum_usage(e.get("usage") for e in es)
            lats = [e["latency_ms"] / 1000 for e in es if e.get("latency_ms")]
            cost_rows.append([kind, short(model) + (" · high" if kind == "rewrite" else ""), str(len(es)),
                              f"{u.get('input_tokens', 0):,}", f"{u.get('cached_input_tokens', 0):,}",
                              f"{u.get('cache_write_tokens', 0):,}", f"{u.get('output_tokens', 0):,}",
                              f2(sum(e.get('cost_usd') or 0 for e in es), 4),
                              f2(m([e.get('cost_usd') for e in es]), 4), f2(E.pct(lats, 0.5), 1), f2(E.pct(lats, 0.9), 1)])
    reused_recs = [run.reused.records.get(f"{iid}|{mdl}") for iid in items for mdl in REUSED]
    reused_recs = [r for r in reused_recs if r]
    for mdl in REUSED:
        rs = [r for r in reused_recs if r["candidate"] == mdl]
        lats = [r["latency_ms"] / 1000 for r in rs if r.get("latency_ms")]
        cost_rows.append([f"rewrite (reused, {SOURCE_RUN})", short(mdl) + " · medium", str(len(rs)), "", "", "", "", "",
                          f2(m([r.get("cost_usd") for r in rs]), 4), f2(E.pct(lats, 0.5), 1), f2(E.pct(lats, 0.9), 1)])
    doc.append(("table", ["Phase", "Model", "Calls", "Input", "Cached", "Cache writes", "Output", "Total $", "$ / call",
                          "p50 s", "p90 s"], cost_rows))
    doc.append(("p", "Answer cost and latency by prompt variant (the answerer's cost depends on what it was sent):"))
    doc.append(("table", ["Variant", "Mean $ / answer", "p50 s", "p90 s", "Output tokens"],
                [[variant_label(v), f2(m([answers[k]["cost_usd"] for k in answers if k[1] == v]), 4),
                  f2(E.pct([answers[k]["latency_ms"] / 1000 for k in answers if k[1] == v and answers[k].get("latency_ms")], 0.5), 1),
                  f2(E.pct([answers[k]["latency_ms"] / 1000 for k in answers if k[1] == v and answers[k].get("latency_ms")], 0.9), 1),
                  f2(m([(answers[k]["usage"] or {}).get("output_tokens") for k in answers if k[1] == v]), 0)] for v in VARIANTS]))

    problems = [a for a in answers.values() if not a["ok"] or a["truncated"] or a["prompt_fallback"] or a["attempts"] > 1]
    new_fail = [r for r in run.rewrites.records.values() if r["id"] in items and not r["ok"]]
    if problems or new_fail:
        doc.append(("h2", "Failures and retries"))
        doc.append(("table", ["Dictation", "What", "Detail"],
                    [[r["id"][:14], f"rewrite {short(r['candidate'])} · high", str(r["error"])[:160]] for r in new_fail]
                    + [[a["id"][:14], f"answer to {variant_label(a['variant'])}",
                        ("prompt was a failed rewrite → original; " if a["prompt_fallback"] else "")
                        + ("truncated; " if a["truncated"] else "") + f"{a['attempts']} attempt(s); {a['error'] or 'ok'}"]
                       for a in problems]))
    bad_j = [j for j in run.judgments.records.values() if j["id"] in items and not j["ok"]]
    if bad_j:
        doc.append(("table", ["Dictation", "Judge", "Pass", "Error"],
                    [[j["id"][:14], short(j["judge"]), str(j["pass"]), str(j["error"])[:160]] for j in bad_j]))

    # examples: notes only
    if rows:
        gaps = []
        for iid in items:
            means = {v: mo(lambda r, v=v: r["id"] == iid and r["v"] == v) for v in VARIANTS}
            means = {v: x for v, x in means.items() if x is not None}
            best = max((v for v in means if v != "original"), key=lambda v: means[v], default=None)
            if best and "original" in means:
                gaps.append((abs(means[best] - means["original"]), iid, best, means))
        gaps.sort(key=lambda x: -x[0])
        doc.append(("h2", "Examples"))
        doc.append(("p", "The two dictations where the best variant's answer and the original prompt's answer differ "
                         "most. Judges' notes only (+ strength, − problem), not the answers."))
        for _, iid, best, means in gaps[:2]:
            it = items[iid]
            cols = []
            for v in ("original", best):
                notes = []
                for jn in judges:
                    seen, parts = set(), []
                    for x in rows:
                        if x["id"] == iid and x["v"] == v and x["judge"] == jn:
                            for sym, k in (("+", "strengths"), ("−", "problems")):
                                for s in x[k]:
                                    norm = re.sub(r"[^a-z0-9]+", " ", s.lower()).strip()
                                    if norm not in seen:
                                        seen.add(norm)
                                        parts.append(f"{sym} {s}")
                    sj = mo(lambda x, jn=jn, v=v: x["id"] == iid and x["v"] == v and x["judge"] == jn)
                    notes.append(f"{short(jn)} ({f2(sj, 1)}): " + ("; ".join(parts) if parts else "no notes"))
                a = answers.get((iid, v), {})
                cols.append((f"{variant_label(v)} — overall {means[v]:.2f}, {a.get('words', 0)} words", "", notes))
            doc.append(("example", f"{iid[:14]} → {ANSWERER[it['lab']]} ({it['words']}-word dictation)", cols))

    doc.append(("h2", "Caveats"))
    doc.append(("p", f"Only {len(run.items)} dictations, chosen as self-contained (no prior conversation or tools "
                     "needed), and one answer sample per prompt, so a single good or bad answer moves a mean a lot. "
                     "Answers came from the API with only a date line as the system prompt: no app system prompt, "
                     "memory, tools or web access, unlike the Claude, ChatGPT and Gemini apps. Sonnet 5.5 and Hydrogen "
                     "appear at two effort levels (medium reused, high new), so they have two chances to score well. "
                     "The Gemini backend raises max_output_tokens to at least 32,768 because thinking counts against "
                     "it, so Argon's answers weren't capped at 8,000 tokens. Judges saw the original dictation, which "
                     "is the same text as the original-prompt variant."))
    return doc


def write_report(run: AnswerRun, stopped: bool) -> Path:
    doc = build_report(run, stopped)
    REPORT_DIR.mkdir(parents=True, exist_ok=True)
    (REPORT_DIR / "report.md").write_text(E.to_md(doc))
    (REPORT_DIR / "report.html").write_text(E.to_html(doc, f"Answer-based comparison {run.args.run_id}"))
    return REPORT_DIR


# --- main ----------------------------------------------------------------------------------------
def main() -> None:
    ap = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    ap.add_argument("--run-id", default="2026-11-14-answers", help="reuse it to resume")
    ap.add_argument("--phase", choices=["rewrite", "answer", "judge", "report", "all"], default="all")
    ap.add_argument("--limit", type=int, help="first N of the 6 dictations")
    ap.add_argument("--judges", default=",".join(JUDGES))
    ap.add_argument("--budget", type=float, default=10.0, help="USD for the whole run, everything included")
    ap.add_argument("--concurrency", type=int, default=4)
    ap.add_argument("--seed", type=int, default=20261114)
    ap.add_argument("--yes", action="store_true", help="don't ask before sending")
    args = ap.parse_args()
    args.judges = [j.strip() for j in args.judges.split(",") if j.strip()]
    args.concurrency = max(1, min(args.concurrency, 4))
    phases = ["rewrite", "answer", "judge", "report"] if args.phase == "all" else [args.phase]
    for mdl in args.judges + list(ANSWERER.values()) + NEW_HIGH:
        provider_for(mdl)
    run = make_run(args)
    meta = run.dir / "run.json"
    info = json.loads(meta.read_text()) if meta.exists() else {"created": datetime.now().isoformat(timespec="seconds")}
    print(f"Run {args.run_id}: {len(run.items)} dictations × {len(VARIANTS)} variants, judges "
          f"{', '.join(args.judges)}; spent so far ${run.ledger.total():.4f} of ${args.budget:.2f}")

    stopped = False
    if set(phases) & {"rewrite", "answer", "judge"}:
        try:
            healthy = E.client.call("GET", "/v1/health", timeout=5).get("ok") is True
        except E.client.ServiceUnavailable as exc:
            sys.exit(f"prompt-revision service: {exc}")
        if not healthy:
            sys.exit("service not healthy")
        counts, proj = projection(run)
        full = run.ledger.total() + proj
        print(f"Pending calls {counts}; projected cost of this invocation ${proj:.2f}, run total ${full:.2f}")
        if full > args.budget:
            sys.exit(f"projected run total ${full:.2f} is over the ${args.budget:.2f} budget; not running")
        if counts and not args.yes:
            if not sys.stdin.isatty() or input("Send them? [y/N] ").strip().lower() != "y":
                sys.exit("cancelled (pass --yes to skip this prompt)")
        info.update(limit=args.limit, judges=args.judges, variants=VARIANTS, answerers=ANSWERER, budget=args.budget,
                    seed=args.seed, effort=E.EFFORT, source_run=SOURCE_RUN)
        meta.write_text(json.dumps(info, indent=2) + "\n")
    for phase, maker, worker in (("rewrite", rewrite_tasks, E.rewrite_worker), ("answer", answer_tasks, answer_worker),
                                 ("judge", judge_tasks, judge_worker)):
        if phase not in phases or stopped:
            continue
        made = maker(run)
        tasks, waiting = made if isinstance(made, tuple) else (made, 0)
        print(f"{phase}: {len(tasks)} to run" + (f", {waiting} waiting on earlier phases" if waiting else ""))
        stopped = E.run_groups(tasks, worker, run.budget, run.est, recorder(run, phase), args.concurrency, phase,
                               run.is_warm(phase))
    if set(phases) & {"rewrite", "answer", "judge"}:
        info["stopped_early"] = stopped
        meta.write_text(json.dumps(info, indent=2) + "\n")
    stopped = bool(info.get("stopped_early"))
    print(f"Run total ${run.ledger.total():.4f} of ${args.budget:.2f}" + (" (stopped early)" if stopped else ""))
    if "report" in phases or stopped:
        out = write_report(run, stopped)
        print(f"Report: {out / 'report.md'} and report.html")


if __name__ == "__main__":
    main()
