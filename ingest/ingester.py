"""Hajj Fleet Pulse | Group 3 | CEN2901 - Data Engineering.
Receive GPS positions into PostgreSQL raw tables (Milestone 1).
Version 4: explicit run assignment clock; apply the V4 04_run_identity.sql first.
Default dt follows ASSIGNMENT.md section 3.3. Use --run-clock st for
local simulator origin verification when device clocks are skewed.
Use a separate database for each simulator source (local vs shared).
"""
from __future__ import annotations

import argparse
import bisect
from contextlib import ExitStack
import json
import logging
import math
import os
from pathlib import Path
import signal
import time
from datetime import datetime, timezone

import psycopg
from psycopg.types.json import Jsonb
import requests
from websockets.exceptions import WebSocketException
from websockets.sync.client import connect

ROOT = Path(__file__).resolve().parent.parent
LOG = logging.getLogger("group3.ingest")
STOP = False

COPY_SQL = """
COPY raw.position (b_id, st, dt, lt, ln, sp, ang, run_no, run_window_start, payload, run_assignment_clock)
FROM STDIN
"""
STATUS_SQL = """
INSERT INTO raw.sim_status
(run_no, window_start, window_end, speed_factor, active_buses,
 run_buses, reports_sent, running, finished, payload)
VALUES (%s,%s,%s,%s,%s,%s,%s,%s,%s,%s)
"""
AUDIT_SQL = """
INSERT INTO raw.load_audit (rows_inserted, first_st, last_st)
VALUES (%s,%s,%s)
"""


def stop_handler(signum, frame):
    global STOP
    STOP = True


def safe_int(value, bits=64):
    """Keep integer fields if representable; original value stays in payload."""
    if type(value) is int and -(2 ** (bits - 1)) <= value < 2 ** (bits - 1):
        return value
    return None


def safe_float(value, real=False):
    if type(value) not in (int, float):
        return None
    try:
        number = float(value)
    except (OverflowError, ValueError):
        return None
    if not math.isfinite(number) or (real and abs(number) > 3.402823466e38):
        return None
    return number


def run_for(timestamp, history):
    """Return (run_no, window_start) for the latest known start <= timestamp."""
    if timestamp is None:
        return None, None
    starts = sorted(history)
    index = bisect.bisect_right(starts, timestamp) - 1
    if index < 0:
        return None, None
    start = starts[index]
    return history[start], start


def position_row(record, history, run_clock="dt"):
    data = record if isinstance(record, dict) else {}
    st = safe_int(data.get("st"))
    dt = safe_int(data.get("dt"))
    if run_clock not in ("dt", "st"):
        raise ValueError("Invalid assignment clock")
    run, start = run_for(dt if run_clock == "dt" else st, history)
    return (
        safe_int(data.get("bId")), st, dt,
        safe_float(data.get("lt")), safe_float(data.get("ln")),
        safe_float(data.get("sp"), real=True), safe_int(data.get("ang"), 16),
        run, start, Jsonb(record), run_clock,
    )


def poll_status(db, session, url, headers, history):
    response = session.get(url, headers=headers, timeout=5)
    response.raise_for_status()
    status = response.json()
    run = safe_int(status.get("runs"), 32)
    start = safe_int(status.get("windowStart"))
    factor = safe_float(status.get("speedFactor"))
    valid = (run is not None and run > 0 and start is not None and start > 0
             and factor is not None and factor > 0)
    changed = valid and history.get(start) != run
    corrected = 0
    # Persist status and reconcile already committed rows atomically. A new run
    # can start between polls, so rows in that interval may have provisional IDs.
    # Restrict correction to this window's interval under the assignment rule.
    with db.transaction():
        db.execute(STATUS_SQL, (
            run, start, safe_int(status.get("windowEnd")), factor,
            safe_int(status.get("activeBuses"), 32),
            safe_int(status.get("runBuses"), 32),
            safe_int(status.get("reportsSent")), status.get("running"),
            status.get("finished"), Jsonb(status),
        ))
        if changed:
            later = [x for x in history if x > start]
            upper = min(later) if later else None
            # Reconcile only V4-tagged rows, using each row's chosen clock.
            # Legacy rows (NULL policy), including audited repairs, stay intact.
            for clock in ("dt", "st"):
                query = f"""
                    UPDATE raw.position
                    SET run_no = %s, run_window_start = %s
                    WHERE run_assignment_clock = %s
                      AND {clock} >= %s
                      AND (run_no IS DISTINCT FROM %s
                           OR run_window_start IS DISTINCT FROM %s)
                """
                params = (run, start, clock, start, run, start)
                if upper is not None:
                    query += f" AND {clock} < %s"
                    params += (upper,)
                corrected += db.execute(query, params).rowcount
    if valid:
        history[start] = run
    if changed:
        LOG.info("RUN WINDOW run=%s start=%s reconciled_rows=%s",
                 run, start, corrected)
    LOG.info("STATUS run=%s active=%s running=%s finished=%s", run,
             status.get("activeBuses"), status.get("running"), status.get("finished"))
    return status


def flush(db, batch, history, run_clock="dt"):
    if not batch:
        return 0
    rows = [position_row(record, history, run_clock) for record in batch]
    stamps = [row[1] for row in rows if row[1] is not None]
    # COPY and audit commit together; no early removal from memory.
    with db.transaction():
        with db.cursor() as cur:
            with cur.copy(COPY_SQL) as copy:
                for row in rows:
                    copy.write_row(row)
            cur.execute(AUDIT_SQL, (len(rows), stamps[0] if stamps else None,
                                    stamps[-1] if stamps else None))
    count = len(batch)
    batch.clear()
    return count


def save_pending(batch, run_clock="dt"):
    """Emergency recovery evidence, not automatic replay after uncertain commit."""
    if not batch:
        return
    folder = ROOT / "logs"
    folder.mkdir(exist_ok=True)
    stamp = datetime.now(timezone.utc).strftime("%Y%m%dT%H%M%S%fZ")
    path = folder / f"pending_{stamp}.jsonl"
    with path.open("x", encoding="utf-8") as f:
        for record in batch:
            f.write(json.dumps(record, ensure_ascii=False) + "\n")
    LOG.error("Saved %s pending records to %s; clock=%s; verify commit before replay", len(batch), path, run_clock)


def arguments():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--status-url", default="http://localhost:8080/status")
    parser.add_argument("--ws-url", default="ws://localhost:8080/ws/positions")
    parser.add_argument("--seconds", type=float, default=None,
                        help="Bounded local test; default keeps waiting until Ctrl+C")
    parser.add_argument("--batch-size", type=int, default=1000)
    parser.add_argument("--batch-seconds", type=float, default=1.0)
    parser.add_argument("--run-clock", choices=("dt", "st"), default="dt",
                        help="dt: assignment rule (default); st: local simulator origin check")
    args = parser.parse_args()
    if (args.seconds is not None and args.seconds <= 0) or args.batch_size <= 0 or args.batch_seconds <= 0:
        parser.error("Durations and batch size must be positive")
    return args


def consume(db, session, args, headers):
    # Fail before opening the feed if the required schema migration is absent.
    db.execute("SELECT run_window_start, run_assignment_clock FROM raw.position LIMIT 0")
    LOG.info("INGESTER V4 run_assignment_clock=%s", args.run_clock)
    history = dict(db.execute("""
        SELECT DISTINCT ON (window_start) window_start, run_no
        FROM raw.sim_status
        WHERE window_start > 0 AND run_no > 0 AND speed_factor > 0
        ORDER BY window_start, status_id DESC
    """).fetchall())
    batch = []
    ws = None
    ws_context = ExitStack()
    total = batches = 0
    backoff = 1.0
    next_connect = 0.0
    # Capture run metadata before connecting to the stream.
    poll_status(db, session, args.status_url, headers, history)
    started = time.monotonic()
    deadline = started + args.seconds if args.seconds is not None else math.inf
    next_status = started + 60
    next_flush = started + args.batch_seconds
    try:
        while not STOP and time.monotonic() < deadline:
            now = time.monotonic()
            if now >= next_status:
                try:
                    poll_status(db, session, args.status_url, headers, history)
                    next_status = time.monotonic() + 60
                except (requests.RequestException, ValueError) as exc:
                    LOG.warning("Status polling failed (%s); retry in 5 s", type(exc).__name__)
                    next_status = time.monotonic() + 5
            if batch and (len(batch) >= args.batch_size or now >= next_flush):
                count = flush(db, batch, history, args.run_clock)
                total += count
                batches += 1
                LOG.info("BATCH rows=%s total=%s", count, total)
                next_flush = time.monotonic() + args.batch_seconds
            if ws is None:
                if now < next_connect:
                    time.sleep(min(0.2, next_connect - now))
                    continue
                try:
                    ws = ws_context.enter_context(
                        connect(args.ws_url, additional_headers=headers,
                                open_timeout=5, close_timeout=2,
                                max_size=16 * 1024 * 1024)
                    )
                    LOG.info("WebSocket connected")
                    # A reconnect can coincide with a simulator restart.
                    next_status = 0.0
                except (OSError, TimeoutError, WebSocketException) as exc:
                    LOG.warning("WebSocket connect failed (%s); retry in %.0f s", type(exc).__name__, backoff)
                    next_connect = time.monotonic() + backoff
                    backoff = min(backoff * 2, 30.0)
                continue
            try:
                message = ws.recv(timeout=0.2)
            except TimeoutError:
                continue
            except (OSError, WebSocketException) as exc:
                LOG.warning("WebSocket disconnected (%s); retry in %.0f s", type(exc).__name__, backoff)
                ws_context.close()
                ws = None
                next_connect = time.monotonic() + backoff
                backoff = min(backoff * 2, 30.0)
                continue
            backoff = 1.0  # Reset only after receiving a frame successfully.
            try:
                frame = json.loads(message)
                positions = frame["positions"]
                if not isinstance(positions, dict):
                    raise ValueError("positions is not an object")
            except (ValueError, TypeError, KeyError):
                LOG.error("Malformed WebSocket frame; cannot flatten positions")
                continue
            # Preserve duplicates and missing fields for the SQL DQ milestone.
            for record in positions.values():
                batch.append(record)
                if len(batch) >= args.batch_size:
                    count = flush(db, batch, history, args.run_clock)
                    total += count
                    batches += 1
                    LOG.info("BATCH rows=%s total=%s", count, total)
                    next_flush = time.monotonic() + args.batch_seconds
        # A completed feed may still send late data. Default behavior is to wait.
        count = flush(db, batch, history, args.run_clock)
        if count:
            total += count
            batches += 1
            LOG.info("FINAL BATCH rows=%s total=%s", count, total)
        try:
            poll_status(db, session, args.status_url, headers, history)
        except (requests.RequestException, ValueError) as exc:
            LOG.warning("Final status unavailable (%s)", type(exc).__name__)
        LOG.info("DONE rows=%s batches=%s", total, batches)
    except BaseException:
        save_pending(batch, args.run_clock)
        raise
    finally:
        ws_context.close()


def main():
    args = arguments()
    (ROOT / "logs").mkdir(exist_ok=True)
    logging.basicConfig(level=logging.INFO,
                        format="%(asctime)s %(levelname)s %(message)s",
                        handlers=[logging.StreamHandler(), logging.FileHandler(
                            ROOT / "logs" / "ingester.log", encoding="utf-8")])
    signal.signal(signal.SIGINT, stop_handler)
    if hasattr(signal, "SIGTERM"):
        signal.signal(signal.SIGTERM, stop_handler)
    token = os.getenv("SIM_TOKEN")
    headers = {"Authorization": f"Bearer {token}"} if token else {}
    dsn = os.getenv("DATABASE_URL", "postgresql://student:student@localhost:5432/transit")
    with psycopg.connect(dsn, autocommit=True, connect_timeout=5) as db:
        with requests.Session() as session:
            consume(db, session, args, headers)


if __name__ == "__main__":
    main()
