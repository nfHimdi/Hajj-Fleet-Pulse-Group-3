BEGIN;

SET LOCAL TIME ZONE 'UTC';

LOCK TABLE silver.position IN SHARE MODE;

-- 01. Create gap-aware trajectory segments

CREATE VIEW silver.trajectory_segment_point AS

WITH classified AS (
    SELECT
        e.*,

        CASE
            WHEN edge_status = 'START'
                THEN 'START'

            WHEN edge_status = 'HIGH_SPEED'
                THEN 'HIGH_SPEED'

            WHEN edge_status <> 'OK'
                THEN 'INVALID_EDGE'

            WHEN delta_seconds > 120
                THEN 'LONG_GAP'

            ELSE 'CONTINUE'

        END AS segment_reason

    FROM silver.position_edge e
)

SELECT
    *,

    SUM(
        CASE
            WHEN segment_reason <> 'CONTINUE'
                THEN 1
            ELSE 0
        END
    ) OVER (
        PARTITION BY
            run_no, run_window_start, b_id

        ORDER BY sim_ts, position_id

        ROWS UNBOUNDED PRECEDING

    ) AS trajectory_segment_no

FROM classified;


-- 02. Independently validate segment continuity

CREATE TEMP TABLE trajectory_validation
ON COMMIT DROP AS

WITH neighbors AS (
    SELECT
        position_id,
        run_no,
        run_window_start,
        b_id,
        trajectory_segment_no,
        segment_reason,
        sim_ts,
        geom,

        LAG(sim_ts) OVER w AS prev_ts,
        LAG(geom) OVER w AS prev_geom

    FROM silver.trajectory_segment_point

    WINDOW w AS (
        PARTITION BY
            run_no,
            run_window_start,
            b_id,
            trajectory_segment_no

        ORDER BY sim_ts, position_id
    )
)

SELECT
    *,

    EXTRACT(EPOCH FROM sim_ts-prev_ts)
        AS internal_gap_sec,

    ST_DistanceSphere(prev_geom, geom)
    / NULLIF(
        EXTRACT(EPOCH FROM sim_ts-prev_ts), 0
    ) * 3.6 AS internal_kmh

FROM neighbors;


-- 03. Validate point preservation and continuity

DO $$
BEGIN

    IF (
        SELECT COUNT(*)
        FROM trajectory_validation
    ) <> (
        SELECT COUNT(*)
        FROM silver.position
    ) THEN
        RAISE EXCEPTION 'Point count mismatch';
    END IF;

    IF EXISTS (
        SELECT position_id
        FROM trajectory_validation
        GROUP BY position_id
        HAVING COUNT(*) > 1
    ) THEN
        RAISE EXCEPTION 'Duplicate trajectory point';
    END IF;

    IF EXISTS (
        SELECT 1
        FROM trajectory_validation
        WHERE trajectory_segment_no IS NULL
           OR trajectory_segment_no < 1
    ) THEN
        RAISE EXCEPTION 'Invalid segment identifier';
    END IF;

    IF EXISTS (
        SELECT 1
        FROM trajectory_validation
        WHERE prev_ts IS NOT NULL
          AND (
              internal_gap_sec IS NULL
              OR internal_gap_sec <= 0
              OR internal_gap_sec > 120
              OR internal_kmh IS NULL
              OR internal_kmh < 0
              OR internal_kmh > 120
          )
    ) THEN
        RAISE EXCEPTION 'Invalid internal transition';
    END IF;

    IF EXISTS (
        SELECT 1
        FROM trajectory_validation
        WHERE
            (prev_ts IS NULL
             AND segment_reason = 'CONTINUE')
         OR (prev_ts IS NOT NULL
             AND segment_reason <> 'CONTINUE')
    ) THEN
        RAISE EXCEPTION 'Incorrect segment boundary';
    END IF;

    RAISE NOTICE 'Trajectory Point Preservation: PASSED';
    RAISE NOTICE 'Unique Trajectory Points: PASSED';
    RAISE NOTICE 'Segment Identifier Validation: PASSED';
    RAISE NOTICE 'Temporal and Spatial Continuity: PASSED';
    RAISE NOTICE 'Segment Boundary Validation: PASSED';

END $$;


-- 04. Segment classification

SELECT
    segment_reason,
    COUNT(*) AS records
FROM trajectory_validation
GROUP BY segment_reason
ORDER BY segment_reason;


-- 05. Trajectory segment statistics

WITH segments AS (
    SELECT
        run_no,
        run_window_start,
        b_id,
        trajectory_segment_no,

        COUNT(*) AS points,

        EXTRACT(
            EPOCH FROM MAX(sim_ts)-MIN(sim_ts)
        ) AS duration_sec

    FROM trajectory_validation

    GROUP BY 1, 2, 3, 4
)

SELECT
    COUNT(*) AS total_segments,

    COUNT(DISTINCT (
        run_no, run_window_start, b_id
    )) AS bus_runs,

    COUNT(*) FILTER (
        WHERE points = 1
    ) AS singleton_segments,

    COUNT(*) FILTER (
        WHERE points >= 2
    ) AS multi_point_segments,

    SUM(points) AS total_points,

    MAX(points) AS max_points_per_segment,

    ROUND(MAX(duration_sec)::numeric, 3)
        AS max_segment_duration_sec

FROM segments;


-- 06. Internal edge validation

SELECT
    COUNT(internal_kmh) AS retained_edges,

    COUNT(*) FILTER (
        WHERE internal_gap_sec > 120
    ) AS invalid_temporal_edges,

    COUNT(*) FILTER (
        WHERE internal_kmh > 120
    ) AS invalid_spatial_edges,

    ROUND(MAX(internal_gap_sec)::numeric, 3)
        AS maximum_gap_sec,

    ROUND(MAX(internal_kmh)::numeric, 3)
        AS maximum_speed_kmh

FROM trajectory_validation;


-- 07. Verify MobilityDB function signatures

SELECT
    p.proname AS function_name,

    pg_get_function_identity_arguments(p.oid)
        AS arguments,

    pg_get_function_result(p.oid)
        AS return_type

FROM pg_proc p

WHERE LOWER(p.proname) IN (
    'tgeompoint',
    'tgeompointseq',
    'tgeompointseqset',
    'tgeompointseqsetgaps',
    'numinstants',
    'numsequences'
)

AND (
    pg_get_function_result(p.oid)
        ILIKE '%tgeompoint%'

    OR pg_get_function_identity_arguments(p.oid)
        ILIKE '%tgeompoint%'
)

ORDER BY function_name, arguments;


-- 08. Verify raw and silver counts

SELECT
    current_database() AS database_name,

    (SELECT COUNT(*) FROM raw.position)
        AS raw_records,

    (SELECT COUNT(*) FROM silver.position)
        AS silver_records,

    (SELECT COUNT(DISTINCT position_id)
     FROM dq.rejected_position)
        AS rejected_records,

    (SELECT COUNT(*) FROM trajectory_validation)
        AS trajectory_points;

COMMIT;
