#!/usr/bin/env python3
"""Read-only operator inspection of bounded root-private Temporal failure receipts."""

from __future__ import annotations

import argparse
import json
import os
import sqlite3
import stat
import sys
from contextlib import closing
from datetime import UTC, datetime
from pathlib import Path
from typing import Any

LEDGER = Path("/srv/katcha/operations/ledger.sqlite3")


def summarize(rows: list[sqlite3.Row], *, include_private_ids: bool) -> list[dict[str, Any]]:
    records: list[dict[str, Any]] = []
    for row in rows:
        item: dict[str, Any] = {
            "evidence_id": row["fingerprint"][:16],
            "workflow_type": row["workflow_type"],
            "cause_code": row["cause_code"],
            "first_seen_at": datetime.fromtimestamp(row["first_seen"], UTC).isoformat(),
            "last_seen_at": datetime.fromtimestamp(row["last_seen"], UTC).isoformat(),
        }
        if include_private_ids:
            item["workflow_id"] = row["workflow_id"]
            item["run_id"] = row["run_id"]
        records.append(item)
    return records


def open_ledger() -> sqlite3.Connection:
    if os.geteuid() != 0:
        raise PermissionError("Run on the production host as root; evidence is private.")
    if LEDGER.is_symlink() or not LEDGER.is_file():
        raise FileNotFoundError("The root-private operations ledger is unavailable.")
    metadata = LEDGER.stat()
    if metadata.st_uid != 0 or stat.S_IMODE(metadata.st_mode) & 0o077:
        raise PermissionError("The operations ledger has unsafe ownership or permissions.")
    db = sqlite3.connect(f"file:{LEDGER}?mode=ro", uri=True, timeout=5)
    db.row_factory = sqlite3.Row
    return db


def read_receipts(
    db: sqlite3.Connection, limit: int, *, observed_at: float | None = None
) -> list[sqlite3.Row]:
    query = (
        "SELECT fingerprint, workflow_id, run_id, workflow_type, cause_code, "
        "first_seen, last_seen FROM temporal_execution_evidence "
    )
    order = "ORDER BY last_seen DESC, fingerprint LIMIT ?"
    if observed_at is None:
        return db.execute(query + order, (limit,)).fetchall()
    return db.execute(
        query + "WHERE first_seen <= ? AND last_seen >= ? " + order,
        (observed_at, observed_at, limit),
    ).fetchall()


def inspect(limit: int, *, include_private_ids: bool) -> list[dict[str, Any]]:
    with closing(open_ledger()) as db:
        rows = read_receipts(db, limit)
    return summarize(rows, include_private_ids=include_private_ids)


def inspect_event(
    db: sqlite3.Connection, event_id: int, limit: int, *, include_private_ids: bool
) -> dict[str, Any]:
    event = db.execute(
        "SELECT events.incident, events.at, incidents.key FROM events "
        "JOIN incidents ON incidents.id = events.incident WHERE events.id = ?",
        (event_id,),
    ).fetchone()
    if event is None:
        return {"status": "EVENT_NOT_FOUND", "event_id": event_id}
    if event["key"] != "temporal":
        return {"status": "NOT_A_TEMPORAL_EVENT", "event_id": event_id}

    result = {
        "event_id": event_id,
        "incident_id": event["incident"],
        "event_at": datetime.fromtimestamp(event["at"], UTC).isoformat(),
    }
    if not db.execute(
        "SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = 'temporal_execution_evidence'"
    ).fetchone():
        return {"status": "RECEIPT_TABLE_UNAVAILABLE", **result}

    rows = read_receipts(db, limit + 1, observed_at=event["at"])
    return {
        "status": "CANDIDATES_FOUND" if rows else "NO_RETAINED_CANDIDATES",
        **result,
        "match_basis": "observation_range_overlap",
        "truncated": len(rows) > limit,
        "records": summarize(rows[:limit], include_private_ids=include_private_ids),
    }


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--limit", type=int, default=20)
    event_input = parser.add_mutually_exclusive_group()
    event_input.add_argument("--event-id", type=int, help="Look up a numbered Telegram event.")
    event_input.add_argument(
        "--stdin-event", action="store_true", help="Read one event ID from a restricted SSH client."
    )
    parser.add_argument(
        "--private-ids", action="store_true",
        help="Explicitly display raw workflow/run IDs. Never paste this output into public issues.",
    )
    args = parser.parse_args()
    if args.stdin_event:
        if args.private_ids or args.limit != 20:
            parser.error("--stdin-event uses the fixed sanitized output and receipt limit")
        line = sys.stdin.readline(21)
        value = line.removesuffix("\n")
        if not line.endswith("\n") or not value.isascii() or not value.isdecimal():
            parser.error("Expected a positive event ID followed by a newline")
        args.event_id = int(value)
    if not 1 <= args.limit <= 100:
        parser.error("--limit must be between 1 and 100")
    if args.event_id is not None and not 1 <= args.event_id <= 2**63 - 1:
        parser.error("--event-id must be a positive SQLite event ID")
    try:
        if args.event_id is None:
            records = inspect(args.limit, include_private_ids=args.private_ids)
            result = {"status": "OK", "count": len(records), "records": records}
        else:
            with closing(open_ledger()) as db:
                result = inspect_event(
                    db, args.event_id, args.limit, include_private_ids=args.private_ids
                )
    except (OSError, sqlite3.Error) as exc:
        # Avoid printing paths and database text on unexpected failures.
        print(json.dumps({"status": "UNAVAILABLE", "error_type": type(exc).__name__}))
        return 2
    print(json.dumps(result, indent=2))
    return 0 if result["status"] in {"OK", "CANDIDATES_FOUND"} else 2


if __name__ == "__main__":
    raise SystemExit(main())
