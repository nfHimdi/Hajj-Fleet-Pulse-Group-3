import sys
from pathlib import Path
from unittest.mock import Mock

import psycopg
from psycopg.types.json import Jsonb

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from ingest import ingester as m

DSN = "postgresql://student:student@localhost:5432/transit_test_141"
BASE = "postgresql://student:student@localhost:5432/transit_local_full"

passed = 0

def check(name, condition):
    global passed
    if not condition:
        raise AssertionError(name)
    passed += 1
    print(f"[PASS] {name}", flush=True)

def baseline():
    with psycopg.connect(BASE, autocommit=True) as db:
        with db.transaction():
            db.execute("SET TRANSACTION READ ONLY")
            return db.execute("""
                SELECT
                    (SELECT COUNT(*) FROM raw.position),
                    (SELECT COUNT(*) FROM silver.position),
                    (SELECT COUNT(DISTINCT position_id)
                     FROM dq.rejected_position),
                    (SELECT COUNT(*) FROM mob.bus_run)
            """).fetchone()

before = baseline()
history = {}
session = Mock()

def poll(db, run, start, factor=10):
    session.get.return_value.json.return_value = {
        "runs": run,
        "windowStart": start,
        "windowEnd": start + 100000,
        "speedFactor": factor,
        "running": True,
        "finished": False
    }
    m.poll_status(db, session, "synthetic://status", {}, history)

def record(bus, st, dt):
    return {
        "bId": bus,
        "st": st,
        "dt": dt,
        "lt": 21.4,
        "ln": 39.8,
        "sp": 15,
        "ang": 90
    }

def assignments(db, mode):
    return db.execute("""
        SELECT b_id, run_no, run_window_start
        FROM raw.position
        WHERE run_assignment_clock = %s
        ORDER BY b_id
    """, (mode,)).fetchall()

with psycopg.connect(DSN, autocommit=True) as db:

    name = db.execute(
        "SELECT current_database()"
    ).fetchone()[0]

    counts = db.execute("""
        SELECT
            (SELECT COUNT(*) FROM raw.position),
            (SELECT COUNT(*) FROM raw.sim_status),
            (SELECT COUNT(*) FROM raw.load_audit)
    """).fetchone()

    check("T01 - Isolated empty database",
          name == "transit_test_141" and counts == (0, 0, 0))

    poll(db, 5, 100000)
    poll(db, 6, 300000)

    check("T02 - Run history persisted",
          history == {100000: 5, 300000: 6}
          and db.execute(
              "SELECT COUNT(*) FROM raw.run_window"
          ).fetchone()[0] == 2)

    dt_records = [
        record(101, 240500, 150000),
        record(102, 240500, 240000),
        record(103, 200500, 200000),
        record(104, 100500, 99999),
        record(105, 240500, None),
        record(106, 320500, 320000)
    ]

    st_records = [
        record(201, 240500, 150000),
        record(202, 170500, 260000)
    ]

    check("T03 - Initial device-time assignment",
          m.flush(db, dt_records.copy(), history, "dt") == 6
          and assignments(db, "dt") == [
              (101, 5, 100000),
              (102, 5, 100000),
              (103, 5, 100000),
              (104, None, None),
              (105, None, None),
              (106, 6, 300000)
          ])

    check("T04 - Initial server-time assignment",
          m.flush(db, st_records.copy(), history, "st") == 2
          and assignments(db, "st") == [
              (201, 5, 100000),
              (202, 5, 100000)
          ])

    db.execute("""
        INSERT INTO raw.position
            (b_id, st, dt, run_no, run_window_start, payload)
        VALUES (999, 240500, 240000, 5, 100000, %s)
    """, (Jsonb({"test": "legacy"}),))

    poll(db, 6, 200000)

    check("T05 - Late run discovery and reconciliation",
          history == {100000: 5, 200000: 6, 300000: 6}
          and assignments(db, "dt") == [
              (101, 5, 100000),
              (102, 6, 200000),
              (103, 6, 200000),
              (104, None, None),
              (105, None, None),
              (106, 6, 300000)
          ]
          and assignments(db, "st") == [
              (201, 6, 200000),
              (202, 5, 100000)
          ])

    legacy = db.execute("""
        SELECT run_no, run_window_start, run_assignment_clock
        FROM raw.position
        WHERE b_id = 999
    """).fetchone()

    check("T06 - Legacy record preserved",
          legacy == (5, 100000, None))

    mismatches = db.execute("""
        SELECT COUNT(*)
        FROM raw.position_run_candidates
        WHERE
          (run_assignment_clock = 'dt' AND
            (run_no IS DISTINCT FROM dt_run_no OR
             run_window_start IS DISTINCT FROM dt_window_start))
          OR
          (run_assignment_clock = 'st' AND
            (run_no IS DISTINCT FROM st_run_no OR
             run_window_start IS DISTINCT FROM st_window_start))
    """).fetchone()[0]

    check("T07 - Python and SQL assignments agree",
          mismatches == 0)

    actual_payloads = db.execute("""
        SELECT b_id, payload
        FROM raw.position
        WHERE run_assignment_clock IS NOT NULL
        ORDER BY b_id
    """).fetchall()

    expected_payloads = [
        (r["bId"], r) for r in dt_records + st_records
    ]

    check("T08 - Original JSON payload preserved",
          actual_payloads == expected_payloads)

    audit = db.execute("""
        SELECT COUNT(*), SUM(rows_inserted)
        FROM raw.load_audit
    """).fetchone()

    check("T09 - COPY and audit reconciliation",
          audit == (2, 8)
          and db.execute(
              "SELECT COUNT(*) FROM raw.position"
          ).fetchone()[0] == 9)

after = baseline()

check("T10 - Original database counts preserved",
      before == after == (153783, 149167, 4616, 2039))

print()
print(f"TESTS PASSED: {passed}/10")
print("Original database:", after)
print("STEP 141.3-C.2: PASSED")
