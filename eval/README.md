# Model comparison (SPEC §8)

`run_eval.py` rewrites each dictation with every candidate, has three judges score the rewrites blind (two passes, different seeded orders) and writes a report. It only calls the running service (`/v1/rewrite`, `/v1/complete`) and never loads API keys.

    uv run python eval/run_eval.py --data eval/data/synthetic.jsonl --limit 1 --candidates claude-haiku-5-5,gpt-6-luna   # smoke test
    uv run python eval/run_eval.py                                  # all of eval/data/dictations.jsonl, all 8 candidates, 3 judges
    uv run python eval/run_eval.py --phase report --run-id <id>     # rebuild the report only

Options: `--phase rewrite|judge|report|all`, `--limit N`, `--candidates a,b`, `--judges a,b`, `--run-id` (default `<date>-<data stem>`; rerun with the same id to resume), `--budget` USD, `--retry-errors`, `--yes` (skip the confirmation before sending data).

Outputs (Git-ignored; they hold private text):
- `eval/runs/<run_id>/rewrites.jsonl`, `judgments.jsonl`: results keyed by dictation × model (× pass); finished keys are skipped on rerun.
- `eval/runs/<run_id>/costs.jsonl`: every billed call, retries included. `run.json`: the run's settings.
- `eval/reports/<date>/report.md` and `report.html` (self-contained).

**Budget guard:** before each call the script estimates its cost (running average for that model, or a conservative default from the prompt size). If spent + in flight + that estimate would pass `--budget` (default $20 for the whole run, rewrites included), it stops cleanly and writes what report it can. Totals print after every call.

**Caching:** per (model, target lab) the first call runs alone to write the guidance prefix, then up to 4 run at once. Anthropic calls use the 5-minute TTL (the service's per-request `cache_ttl`). Gemini's implicit cache didn't hit in testing, so count Gemini calls as uncached.

**Answer-based eval:** `uv run python eval/run_answers.py [--limit 1] --yes` has each item's target model answer 9 prompt variants (the original, six rewrites reused from run `2026-11-14-v1`, two new high-effort rewrites) for 6 fixed self-contained items. Three judges score the answers blind against the original dictation. Run id `2026-11-14-answers` (rerun to resume); $10 budget; it refuses to start if the projected total exceeds the budget. Report: `eval/reports/2026-11-14-answers/`.
