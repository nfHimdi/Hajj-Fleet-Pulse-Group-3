# Hajj Fleet Pulse — Group 3 | Ingester V4 candidate

## Assignment rule and local simulator diagnostic

- `--run-clock dt` (default): latest known windowStart <= dt, as specified in ASSIGNMENT.md section 3.3. It deliberately does not silently alter the required rule for skewed device clocks.
- `--run-clock st`: local simulator diagnostic/origin assignment using server send time. The supplied simulator clears queued delayed records on new run start and modifies dt for clock skew, not st. Late and out-of-order records update st at release. This local rule is not an assertion that all real systems or future feed versions behave the same way.
- Both candidates are exposed in `raw.position_run_candidates`. Disagreement is an indicator for DQ review, not proof of clock skew by itself. Neither clock is rewritten. Missing selected timestamp remains unassigned.
- `raw.position.run_assignment_clock` stores the selected policy for new rows. NULL denotes legacy rows (V3 or earlier); their assignments, including the 44 audited repairs, are not recomputed by the migration or V4 polling.
- The revised 04 migration is schema-only and repeatable on the existing project DB. It does not backfill pre-V3 databases; such databases need a separately validated migration.
- A run must be observed via status to be assigned correctly. Runs that start and finish between polls cannot be recovered from the feed alone. Keep official and local databases separate. Use the mandated dt rule for official capture unless the instructor approves a different policy.

## Files

- ingest/ingester.py — candidate V4
- sql/ddl/04_run_identity.sql — replacement, NOT the old historical backfill
- tools/test_ingester_v4.py — 12 unit tests, no live DB or simulator

## Validation status

Python syntax and 12 unit tests passed in preparation (psycopg import/Jsonb stub, mocked database; requests and websockets imported). PostgreSQL migration execution, real COPY, WebSocket integration and repeatable clock-skew/live-transition regression tests remain to be run on the project environment. Do not label this a final validated release yet.
