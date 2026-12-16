-- V4 replacement for the old 04 migration. Safe to repeat on the current DB.
-- No historical UPDATE: V3/local repairs must not be silently overwritten.
BEGIN;
ALTER TABLE raw.position ADD COLUMN IF NOT EXISTS run_window_start BIGINT;
ALTER TABLE raw.position ADD COLUMN IF NOT EXISTS run_assignment_clock TEXT
    CHECK (run_assignment_clock IN ('dt', 'st'));

CREATE OR REPLACE VIEW raw.run_window AS
SELECT DISTINCT ON (window_start) window_start, run_no, speed_factor
FROM raw.sim_status
WHERE window_start > 0 AND run_no > 0 AND speed_factor > 0
ORDER BY window_start, status_id DESC;

-- Expose both candidates without changing the original data or run assignment.
-- NULL run_assignment_clock means legacy V3 or earlier (including local repairs).
CREATE OR REPLACE VIEW raw.position_run_candidates AS
SELECT p.position_id, p.b_id, p.st, p.dt, p.run_no, p.run_window_start,
       p.run_assignment_clock,
       d.run_no AS dt_run_no, d.window_start AS dt_window_start,
       s.run_no AS st_run_no, s.window_start AS st_window_start,
       d.window_start IS DISTINCT FROM s.window_start AS clock_disagreement
FROM raw.position p
LEFT JOIN LATERAL (
    SELECT run_no, window_start FROM raw.run_window
    WHERE window_start <= p.dt ORDER BY window_start DESC LIMIT 1
) d ON TRUE
LEFT JOIN LATERAL (
    SELECT run_no, window_start FROM raw.run_window
    WHERE window_start <= p.st ORDER BY window_start DESC LIMIT 1
) s ON TRUE;
COMMIT;
