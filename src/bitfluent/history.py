"""Reading the local history of rewrites for the app: entries, totals and clearing (SPEC §10)."""

import hashlib
import json
import statistics
from collections import defaultdict
from datetime import UTC, datetime, timedelta

from . import paths


def words(text: str | None) -> int:
    return len((text or "").split())


def entry_id(raw: dict) -> str:
    return raw.get("id") or hashlib.sha1(f"{raw.get('time')}|{raw.get('original', '')[:200]}".encode()).hexdigest()[:12]


def _files():
    h = paths.HISTORY
    rotated = sorted(h.parent.glob(h.name + ".*"), key=lambda p: int(p.suffix[1:]) if p.suffix[1:].isdigit() else 0,
                     reverse=True)
    return [*rotated, h]


def load_all() -> list[dict]:
    """Every entry, oldest first, in the shape the app shows."""
    out = []
    for f in _files():
        if not f.exists():
            continue
        for line in f.read_text().splitlines():
            try:
                raw = json.loads(line)
            except json.JSONDecodeError:
                continue
            if raw.get("cancelled"):
                continue  # stopped by the user: kept in the file, left out of History and Stats
            surface = raw.get("surface") or {}
            out.append({
                "id": entry_id(raw), "time": raw.get("time"), "ok": raw.get("ok", False),
                "app": surface.get("app_name") or surface.get("bundle_id") or surface.get("terminal_process") or "",
                "target": raw.get("target") or {}, "rewriter": raw.get("rewriter") or {},
                "original": raw.get("original", ""), "rewrite": raw.get("rewrite"), "error": raw.get("error"),
                "latency_ms": raw.get("latency_ms"), "cost_usd": raw.get("cost_usd"),
                "words": {"original": words(raw.get("original")), "rewrite": words(raw.get("rewrite"))},
            })
    return out


def page(limit: int = 50, before: str = "") -> list[dict]:
    entries = load_all()[::-1]
    if before:
        ids = [e["id"] for e in entries]
        entries = entries[ids.index(before) + 1:] if before in ids else []
    return entries[:limit]


_cancelled: set[str] = set()


def cancel(request_id: str) -> None:
    """The app stopped this rewrite. Its row is kept (the call was paid for) but flagged, and History
    and Stats leave it out. A row written later, when the provider answers, is flagged as it's written."""
    if not request_id:
        return
    _cancelled.add(request_id)
    h = paths.HISTORY
    if not h.exists():
        return
    lines = h.read_text().splitlines()
    changed = False
    for n, line in enumerate(lines):
        if request_id in line:
            try:
                raw = json.loads(line)
            except json.JSONDecodeError:
                continue
            if raw.get("request_id") == request_id and not raw.get("cancelled"):
                raw["cancelled"] = True
                lines[n] = json.dumps(raw, ensure_ascii=False)
                changed = True
    if changed:
        h.write_text("\n".join(lines) + "\n")


def is_cancelled(request_id: str) -> bool:
    return bool(request_id) and request_id in _cancelled


def prune(keep_days: int) -> None:
    """Drop entries older than keep_days (0 keeps everything). Rewrites the files only when needed."""
    if keep_days <= 0:
        return
    cutoff = datetime.now(UTC) - timedelta(days=keep_days)
    for f in _files():
        if not f.exists():
            continue
        lines = f.read_text().splitlines()
        kept = []
        for line in lines:
            try:
                if datetime.fromisoformat(json.loads(line)["time"]) < cutoff:
                    continue
            except (json.JSONDecodeError, KeyError, TypeError, ValueError):
                pass
            kept.append(line)
        if len(kept) != len(lines):
            if kept:
                f.write_text("\n".join(kept) + "\n")
            else:
                f.unlink()


def clear() -> None:
    for f in _files():
        f.unlink(missing_ok=True)


def _summary(rows: list[dict]) -> dict:
    ok = [r for r in rows if r["ok"]]
    lat = [r["latency_ms"] for r in ok if r.get("latency_ms")]
    return {
        "count": len(ok), "failed": len(rows) - len(ok),
        "cost_usd": round(sum(r["cost_usd"] or 0 for r in rows), 4),
        "avg_cost_usd": round(sum(r["cost_usd"] or 0 for r in ok) / len(ok), 4) if ok else None,
        "avg_latency_ms": int(statistics.fmean(lat)) if lat else None,
        "typical_latency_ms": int(statistics.median(lat)) if lat else None,
        "words_in": sum(r["words"]["original"] for r in ok), "words_out": sum(r["words"]["rewrite"] for r in ok),
    }


def stats(now: datetime | None = None) -> dict:
    now = now or datetime.now(UTC)
    rows = load_all()

    def when(r):
        try:
            return datetime.fromisoformat(r["time"])
        except (TypeError, ValueError):
            return datetime.min.replace(tzinfo=UTC)

    local_today = now.astimezone().date()
    today = [r for r in rows if when(r).astimezone().date() == local_today]
    month = [r for r in rows if when(r) >= now - timedelta(days=30)]

    def grouped(key):
        groups = defaultdict(list)
        for r in month:
            groups[key(r)].append(r)
        return sorted(({"name": k, **_summary(v)} for k, v in groups.items()), key=lambda g: -g["count"])

    daily = defaultdict(list)
    for r in month:
        daily[when(r).astimezone().date().isoformat()].append(r)
    return {
        "today": _summary(today), "last_30_days": _summary(month), "all_time": _summary(rows),
        "by_target": grouped(lambda r: r["target"].get("model") or "Unknown"),
        "by_rewriter": grouped(lambda r: r["rewriter"].get("model") or "Unknown"),
        "daily": [{"date": d, **_summary(v)} for d, v in sorted(daily.items())],
    }


def typical_latency_ms(rewriter_model: str, n: int = 20) -> int | None:
    """Median time of the last n successful rewrites with this rewriter (the capsule's "usually")."""
    lat = [r["latency_ms"] for r in load_all() if r["ok"] and r["rewriter"].get("model") == rewriter_model
           and r.get("latency_ms")][-n:]
    return int(statistics.median(lat)) if lat else None
