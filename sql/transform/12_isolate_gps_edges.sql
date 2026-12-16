BEGIN;

SET LOCAL TIME ZONE 'UTC';

LOCK TABLE raw.position, silver.position,
    dq.rejected_position IN SHARE MODE;

-- 01. Calculate GPS edges

CREATE VIEW silver.position_edge AS

WITH neighbors AS (
    SELECT
        s.*,

        LAG(position_id) OVER w AS prev_position_id,
        LAG(geom) OVER w AS prev_geom,
        LAG(sim_ts) OVER w AS prev_ts

    FROM silver.position s

    WINDOW w AS (
        PARTITION BY
            run_no, run_window_start, b_id
        ORDER BY sim_ts, position_id
    )
),

measurements AS (
    SELECT *,

        EXTRACT(EPOCH FROM sim_ts-prev_ts)
            AS delta_seconds,

        ST_DistanceSphere(prev_geom, geom)
            AS distance_m

    FROM neighbors
),

speeds AS (
    SELECT *,

        distance_m
        / NULLIF(delta_seconds, 0)
        * 3.6 AS calculated_kmh

    FROM measurements
)

SELECT *,

    CASE
        WHEN prev_position_id IS NULL
            THEN 'START'

        WHEN delta_seconds IS NULL
          OR delta_seconds <= 0
          OR calculated_kmh IS NULL
          OR calculated_kmh < 0
          OR calculated_kmh >= 'Infinity'::float8
            THEN 'INVALID_EDGE'

        WHEN calculated_kmh > 120
            THEN 'HIGH_SPEED'

        ELSE 'OK'

    END AS edge_status

FROM speeds;


-- 02. Split trajectories at suspicious edges

CREATE VIEW silver.gps_segment_point AS

SELECT *,

    SUM(
        CASE WHEN edge_status <> 'OK'
             THEN 1 ELSE 0 END
    ) OVER (
        PARTITION BY
            run_no, run_window_start, b_id
        ORDER BY sim_ts, position_id
        ROWS UNBOUNDED PRECEDING
    ) AS gps_segment_no

FROM silver.position_edge;


-- 03. Independently verify edges within segments

CREATE TEMP TABLE segment_validation
ON COMMIT DROP AS

WITH neighbors AS (
    SELECT
        position_id,
        run_no,
        run_window_start,
        b_id,
        gps_segment_no,
        sim_ts,
        geom,

        LAG(geom) OVER w AS prev_geom,
        LAG(sim_ts) OVER w AS prev_ts

    FROM silver.gps_segment_point

    WINDOW w AS (
        PARTITION BY
            run_no,
            run_window_start,
            b_id,
            gps_segment_no

        ORDER BY sim_ts, position_id
    )
)

SELECT *,

    ST_DistanceSphere(prev_geom, geom)
    / NULLIF(
        EXTRACT(EPOCH FROM sim_ts-prev_ts), 0
    ) * 3.6 AS internal_kmh

FROM neighbors;


-- 04. Verify point preservation and edge isolation

DO $$
BEGIN

    IF (
        SELECT COUNT(*)
        FROM segment_validation
    ) <> (
        SELECT COUNT(*)
        FROM silver.position
    ) THEN
        RAISE EXCEPTION 'Segment point count mismatch';
    END IF;

    IF EXISTS (
        SELECT position_id
        FROM segment_validation
        GROUP BY position_id
        HAVING COUNT(*) > 1
    ) THEN
        RAISE EXCEPTION 'Duplicate segment point';
    END IF;

    IF EXISTS (
        SELECT 1
        FROM segment_validation
        WHERE prev_ts IS NOT NULL
          AND (
              sim_ts <= prev_ts
              OR internal_kmh IS NULL
              OR internal_kmh > 120
              OR internal_kmh < 0
          )
    ) THEN
        RAISE EXCEPTION 'Invalid edge inside GPS segment';
    END IF;

    IF (
        SELECT COUNT(*) FROM raw.position
    ) <> (
        SELECT COUNT(*) FROM silver.position
    ) + (
        SELECT COUNT(DISTINCT position_id)
        FROM dq.rejected_position
    ) THEN
        RAISE EXCEPTION 'Record reconciliation failed';
    END IF;

    IF EXISTS (
        SELECT 1
        FROM silver.position s
        JOIN dq.rejected_position r
          ON r.position_id = s.position_id
    ) THEN
        RAISE EXCEPTION 'Accepted/rejected overlap';
    END IF;

    RAISE NOTICE 'Segment Point Preservation: PASSED';
    RAISE NOTICE 'Unique Segment Points: PASSED';
    RAISE NOTICE 'Internal Edge Validation: PASSED';
    RAISE NOTICE 'Record Reconciliation: PASSED';
    RAISE NOTICE 'Exclusive Classification: PASSED';

END $$;


-- 05. Edge classification summary

SELECT
    edge_status,
    COUNT(*) AS records
FROM silver.position_edge
GROUP BY edge_status
ORDER BY edge_status;


-- 06. Segment summary

WITH segments AS (
    SELECT
        run_no,
        run_window_start,
        b_id,
        gps_segment_no,

        COUNT(*) AS points

    FROM segment_validation

    GROUP BY
        run_no,
        run_window_start,
        b_id,
        gps_segment_no
)

SELECT
    COUNT(*) AS total_gps_segments,

    COUNT(*) FILTER (
        WHERE points = 1
    ) AS singleton_segments,

    COUNT(*) FILTER (
        WHERE points >= 2
    ) AS multi_point_segments,

    SUM(points) AS total_segment_points

FROM segments;


-- 07. Verify speed inside isolated segments

SELECT
    COUNT(internal_kmh) AS usable_internal_edges,

    COUNT(*) FILTER (
        WHERE internal_kmh > 120
    ) AS invalid_internal_edges,

    ROUND(MAX(internal_kmh)::numeric, 2)
        AS maximum_internal_kmh

FROM segment_validation;


-- 08. Final record reconciliation

SELECT
    (SELECT COUNT(*) FROM raw.position)
        AS raw_records,

    (SELECT COUNT(*) FROM silver.position)
        AS silver_records,

    (SELECT COUNT(DISTINCT position_id)
     FROM dq.rejected_position)
        AS rejected_records,

    (SELECT COUNT(*)
     FROM silver.position_edge
     WHERE edge_status = 'HIGH_SPEED')
        AS isolated_high_speed_edges,

    (SELECT COUNT(*)
     FROM segment_validation)
        AS segment_points;

COMMIT;
