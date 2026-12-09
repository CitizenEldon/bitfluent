# Model comparison (SPEC §8)

`run_eval.py` rewrites each dictation with every candidate rewriter, has three judges score the rewrites blind and writes a report. Each judge scores each dictation's rewrites twice, in two passes; each pass shows the rewrites in its own seeded order. Every model call goes through the running engine service (rewrites through `/v1/rewrite`, judgments through `/v1/complete`), so the script never loads API keys itself.

    uv run python eval/run_eval.py --data eval/data/synthetic.jsonl --limit 1 --candidates claude-haiku-5-5,gpt-6-luna   # smoke test
    uv run python eval/run_eval.py                                  # all of eval/data/dictations.jsonl, all 8 candidates, 3 judges
    uv run python eval/run_eval.py --phase report --run-id <id>     # rebuild the report only

Options: `--phase rewrite|judge|report|all`, `--limit N` (the first N dictations), `--candidates a,b`, `--judges a,b`, `--run-id` (default `<today's date>-<data file name without extension>`; rerun with the same id to resume, and pass it explicitly on a later day), `--budget` USD for the whole run, counting the costs recorded by earlier invocations with the same run id (default 20), `--concurrency N` (default 4), `--retry-errors` (redo failed rewrites; without it a rerun keeps them, while failed judgments are always redone), `--yes` (skip the confirmation before sending data).

Outputs (Git-ignored; they hold private text):
- `eval/runs/<run_id>/rewrites.jsonl` and `judgments.jsonl`: rewrites keyed by dictation × candidate, judgments by dictation × judge × pass; a rerun skips keys that already have a successful result.
- `eval/runs/<run_id>/costs.jsonl`: every billed call, retries included. `run.json`: the run's settings.
- `eval/reports/<date>/report.md` and `report.html` (self-contained), where `<date>` is the day the report is written; a later report on the same day replaces it.

**Budget guard:** before each call the script estimates its cost from the same model's earlier calls of the same kind (rewrite or judgment) in the run, or, before there are any, from a conservative default based on the prompt size. If the amount spent, plus the estimates for calls in flight, plus this estimate would exceed `--budget` (rewrite and judgment calls both count), the script starts no more calls and writes a report from the results it has. It prints the running total after every call.

**Caching:** for each pair of model and target lab (the lab of the model the dictation is addressed to), the pair's other calls wait until its first call has written the guidance prefix to the provider's cache. At most `--concurrency` calls run at once. For Anthropic calls the script asks the service for the 5-minute cache TTL (the per-request `cache_ttl`). Gemini's implicit cache did not hit in testing, so when you choose `--budget`, expect each Gemini call to cost as much as an uncached call.
