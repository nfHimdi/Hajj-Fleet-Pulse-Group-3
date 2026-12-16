BEGIN;

SET LOCAL TIME ZONE 'UTC';

LOCK TABLE raw.position IN SHARE MODE;

LOCK TABLE silver.position, dq.rejected_position
IN SHARE ROW EXCLUSIVE MODE;

-- 01. Prevent accidental repeated execution

DO $$
BEGIN
    IF NOT EXISTS (
        SELECT 1 FROM silver.position
    ) THEN
        RAISE EXCEPTION 'Stage 1 must be completed first';
    END IF;

    IF EXISTS (
        SELECT 1
        FROM dq.rejected_position
        WHERE reason = 'GPS_JUMP'
    ) THEN
        RAISE EXCEPTION 'GPS jump cleaning already applied';
    END IF;
END $$;


-- 02. Store baseline counts

CREATE TEMP TABLE gps_baseline
ON COMMIT DROP AS

SELECT
    (SELECT COUNT(*) FROM raw.position)
        AS raw_records,

    (SELECT COUNT(*) FROM silver.position)
        AS accepted_records,

    (SELECT COUNT(DISTINCT position_id)
     FROM dq.rejected_position)
        AS rejected_records;


-- 03. Independently detect GPS jump candidates

CREATE TEMP TABLE gps_jump_candidates
ON COMMIT DROP AS

WITH neighbors AS (
    SELECT
        position_id,
        b_id,
        run_no,
        run_window_start,
        sim_ts,
        geom,

        LAG(geom) OVER w AS prev_geom,
        LEAD(geom) OVER w AS next_geom,
        LAG(sim_ts) OVER w AS prev_ts,
        LEAD(sim_ts) OVER w AS next_ts

    FROM silver.position

    WINDOW w AS (
        PARTITION BY
            run_no, run_window_start, b_id
        ORDER BY sim_ts, position_id
    )
),

speeds AS (
    SELECT *,

        ST_DistanceSphere(prev_geom, geom)
        / NULLIF(
            EXTRACT(EPOCH FROM sim_ts-prev_ts), 0
        ) * 3.6 AS incoming_kmh,

        ST_DistanceSphere(geom, next_geom)
        / NULLIF(
            EXTRACT(EPOCH FROM next_ts-sim_ts), 0
        ) * 3.6 AS outgoing_kmh,

        ST_DistanceSphere(prev_geom, next_geom)
        / NULLIF(
            EXTRACT(EPOCH FROM next_ts-prev_ts), 0
        ) * 3.6 AS bridge_kmh

    FROM neighbors
)

SELECT
    position_id,
    b_id,
    run_no,
    run_window_start,
    incoming_kmh,
    outgoing_kmh,
    bridge_kmh
FROM speeds

WHERE incoming_kmh > 120
  AND outgoing_kmh > 120
  AND bridge_kmh <= 120;


-- 04. Report detected candidates by run

SELECT
    run_no,
    run_window_start,
    COUNT(*) AS gps_jump_candidates
FROM gps_jump_candidates
GROUP BY run_no, run_window_start
ORDER BY run_window_start;


-- 05. Register rejection reasons

INSERT INTO dq.rejected_position (
    position_id,
    reason
)
SELECT
    position_id,
    'GPS_JUMP'
FROM gps_jump_candidates;


-- 06. Remove candidates from Silver only

DELETE FROM silver.position s
USING gps_jump_candidates g
WHERE s.position_id = g.position_id;


-- 07. Transaction safety validation

DO $$
DECLARE
    candidate_count BIGINT;
    raw_count BIGINT;
    silver_count BIGINT;
    rejected_count BIGINT;
    baseline RECORD;
BEGIN

    SELECT * INTO baseline FROM gps_baseline;

    SELECT COUNT(*) INTO candidate_count
    FROM gps_jump_candidates;

    SELECT COUNT(*) INTO raw_count
    FROM raw.position;

    SELECT COUNT(*) INTO silver_count
    FROM silver.position;

    SELECT COUNT(DISTINCT position_id)
    INTO rejected_count
    FROM dq.rejected_position;

    IF raw_count <> baseline.raw_records THEN
        RAISE EXCEPTION 'Raw record count changed';
    END IF;

    IF silver_count <>
       baseline.accepted_records - candidate_count THEN
        RAISE EXCEPTION 'Silver count mismatch';
    END IF;

    IF rejected_count <>
       baseline.rejected_records + candidate_count THEN
        RAISE EXCEPTION 'Rejected count mismatch';
    END IF;

    IF raw_count <> silver_count + rejected_count THEN
        RAISE EXCEPTION 'Reconciliation failed';
    END IF;

    IF EXISTS (
        SELECT 1
        FROM silver.position s
        JOIN dq.rejected_position r
          ON r.position_id = s.position_id
    ) THEN
        RAISE EXCEPTION 'Accepted/rejected overlap';
    END IF;

    IF EXISTS (
        SELECT 1
        FROM gps_jump_candidates g
        WHERE NOT EXISTS (
            SELECT 1
            FROM dq.rejected_position r
            WHERE r.position_id = g.position_id
              AND r.reason = 'GPS_JUMP'
        )
    ) THEN
        RAISE EXCEPTION 'Missing GPS rejection reason';
    END IF;

    RAISE NOTICE 'Raw Record Count Preservation: PASSED';
    RAISE NOTICE 'GPS Jump Rejection Consistency: PASSED';
    RAISE NOTICE 'Exclusive Classification: PASSED';
    RAISE NOTICE 'Record Reconciliation: PASSED';

END $$;


-- 08. Recompute remaining suspicious edges

WITH neighbors AS (
    SELECT
        run_no,
        run_window_start,
        geom,
        sim_ts,

        LAG(geom) OVER w AS prev_geom,
        LAG(sim_ts) OVER w AS prev_ts

    FROM silver.position

    WINDOW w AS (
        PARTITION BY
            run_no, run_window_start, b_id
        ORDER BY sim_ts, position_id
    )
),

speeds AS (
    SELECT *,
        ST_DistanceSphere(prev_geom, geom)
        / NULLIF(
            EXTRACT(EPOCH FROM sim_ts-prev_ts), 0
        ) * 3.6 AS speed_kmh
    FROM neighbors
)

SELECT
    run_no,
    run_window_start,

    COUNT(*) FILTER (
        WHERE speed_kmh > 120
    ) AS remaining_high_speed_edges,

    ROUND(MAX(speed_kmh)::numeric, 2)
        AS max_kmh

FROM speeds

GROUP BY run_no, run_window_start
ORDER BY run_window_start;


-- 09. Final Stage 2 summary

WITH totals AS (
    SELECT
        (SELECT COUNT(*) FROM raw.position)
            AS raw_records,

        (SELECT COUNT(*) FROM silver.position)
            AS accepted_records,

        (SELECT COUNT(DISTINCT position_id)
         FROM dq.rejected_position)
            AS rejected_records,

        (SELECT COUNT(*)
         FROM dq.rejected_position
         WHERE reason = 'GPS_JUMP')
            AS gps_jump_rejections,

        (SELECT COUNT(*)
         FROM dq.rejected_position)
            AS total_rejection_reasons
)

SELECT *,
    raw_records - accepted_records - rejected_records
        AS reconciliation_difference,

    ROUND(
        100.0 * accepted_records /
        NULLIF(raw_records, 0), 3
    ) AS acceptance_pct

FROM totals;

COMMIT;
