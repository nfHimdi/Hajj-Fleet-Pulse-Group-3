BEGIN;

SET LOCAL TIME ZONE 'UTC';

LOCK TABLE
    silver.position,
    mob.bus_run,
    ref_norm.bus_plan
IN SHARE MODE;


-- 01. Controlled speed and distance test

DO $$
DECLARE
    t0 timestamptz :=
        '2026-01-01 00:00:00+00';

    seq1 tgeompoint;
    seq2 tgeompoint;
    test_traj tgeompoint;

    actual_distance double precision;
    actual_duration numeric;
    actual_speed double precision;

BEGIN

    seq1 := tgeompointSeq(
        ARRAY[
            tgeompoint(
                ST_SetSRID(
                    ST_MakePoint(500000, 2400000), 32637
                ), t0
            ),
            tgeompoint(
                ST_SetSRID(
                    ST_MakePoint(500100, 2400000), 32637
                ), t0 + INTERVAL '10 seconds'
            )
        ],
        'Linear', TRUE, TRUE
    );

    seq2 := tgeompointSeq(
        ARRAY[
            tgeompoint(
                ST_SetSRID(
                    ST_MakePoint(501000, 2400000), 32637
                ), t0 + INTERVAL '100 seconds'
            ),
            tgeompoint(
                ST_SetSRID(
                    ST_MakePoint(501100, 2400000), 32637
                ), t0 + INTERVAL '120 seconds'
            )
        ],
        'Linear', TRUE, TRUE
    );

    test_traj := tgeompointSeqSet(
        ARRAY[seq1, seq2]
    );

    actual_distance := length(test_traj);

    actual_duration := EXTRACT(
        EPOCH FROM duration(test_traj, FALSE)
    );

    actual_speed := twAvg(speed(test_traj)) * 3.6;

    IF actual_distance IS NULL
       OR ABS(actual_distance - 200) > 0.001
    THEN
        RAISE EXCEPTION 'Controlled distance test failed';
    END IF;

    IF actual_duration IS DISTINCT FROM 30::numeric
    THEN
        RAISE EXCEPTION 'Controlled duration test failed';
    END IF;

    IF actual_speed IS NULL
       OR ABS(actual_speed - 24) > 0.001
    THEN
        RAISE EXCEPTION 'Controlled speed test failed';
    END IF;

    RAISE NOTICE 'Controlled Distance: % m - PASSED',
        actual_distance;

    RAISE NOTICE 'Controlled Duration: % s - PASSED',
        actual_duration;

    RAISE NOTICE 'Controlled Average Speed: % km/h - PASSED',
        actual_speed;

    RAISE NOTICE 'Gap Exclusion Test: PASSED';

END $$;


-- 02. Bus speed and distance view

CREATE VIEW mob.bus_speed AS

WITH measured AS (
    SELECT
        r.b_id,
        r.run_no,
        r.run_window_start,

        bp.plan_id,

        r.point_count,
        r.segment_count,

        r.first_ts,
        r.last_ts,

        length(r.traj) AS distance_m,

        EXTRACT(
            EPOCH FROM duration(r.traj, FALSE)
        ) AS observed_seconds,

        EXTRACT(
            EPOCH FROM r.last_ts-r.first_ts
        ) AS elapsed_seconds,

        r.traj

    FROM mob.bus_run r

    LEFT JOIN ref_norm.bus_plan bp
        ON bp.b_id = r.b_id
)

SELECT
    b_id,
    run_no,
    run_window_start,
    plan_id,

    point_count,
    segment_count,

    first_ts,
    last_ts,

    distance_m,

    distance_m / 1000.0 AS distance_km,

    observed_seconds,
    elapsed_seconds,

    elapsed_seconds - observed_seconds
        AS excluded_gap_seconds,

    CASE
        WHEN observed_seconds > 0
        THEN twAvg(speed(traj)) * 3.6
        ELSE NULL
    END AS avg_kmh,

    CASE
        WHEN observed_seconds > 0
        THEN 'MEASURABLE'
        ELSE 'INSUFFICIENT_DURATION'
    END AS speed_status

FROM measured;


-- 03. Materialize results for validation

CREATE TEMP TABLE speed_validation
ON COMMIT DROP AS

SELECT *
FROM mob.bus_speed;


-- 04. Independent calculation using GPS points

CREATE TEMP TABLE independent_metrics
ON COMMIT DROP AS

WITH projected AS (
    SELECT
        b_id,
        run_no,
        run_window_start,
        trajectory_segment_no,

        position_id,
        sim_ts,

        ST_Transform(geom, 32637) AS geom_utm

    FROM silver.trajectory_segment_point
),

ordered AS (
    SELECT
        *,

        LAG(geom_utm) OVER w
            AS previous_geom,

        LAG(sim_ts) OVER w
            AS previous_ts

    FROM projected

    WINDOW w AS (
        PARTITION BY
            b_id,
            run_no,
            run_window_start,
            trajectory_segment_no

        ORDER BY sim_ts, position_id
    )
),

totals AS (
    SELECT
        b_id,
        run_no,
        run_window_start,

        COUNT(*) AS source_points,

        COALESCE(
            SUM(
                ST_Distance(previous_geom, geom_utm)
            ), 0
        ) AS distance_m,

        COALESCE(
            SUM(
                EXTRACT(
                    EPOCH FROM sim_ts-previous_ts
                )
            ), 0
        ) AS observed_seconds

    FROM ordered

    GROUP BY 1, 2, 3
)

SELECT
    *,

    distance_m
        / NULLIF(observed_seconds, 0)
        * 3.6 AS independent_kmh

FROM totals;


-- 05. Compare both calculation methods

CREATE TEMP TABLE metric_comparison
ON COMMIT DROP AS

SELECT
    s.b_id,
    s.run_no,
    s.run_window_start,

    s.distance_m,
    s.observed_seconds,
    s.avg_kmh,
    s.speed_status,

    i.source_points,
    i.distance_m AS independent_distance_m,
    i.observed_seconds AS independent_seconds,
    i.independent_kmh,

    ABS(s.distance_m - i.distance_m)
        AS distance_error_m,

    ABS(s.observed_seconds - i.observed_seconds)
        AS duration_error_sec,

    ABS(s.avg_kmh - i.independent_kmh)
        AS speed_error_kmh

FROM speed_validation s

LEFT JOIN independent_metrics i USING (
    b_id, run_no, run_window_start
);


-- 06. Validate all analytics

DO $$
BEGIN

    IF (
        SELECT COUNT(*) FROM speed_validation
    ) <> (
        SELECT COUNT(*) FROM mob.bus_run
    ) THEN
        RAISE EXCEPTION 'Analytics row count mismatch';
    END IF;

    IF (
        SELECT COUNT(*) FROM independent_metrics
    ) <> (
        SELECT COUNT(*) FROM speed_validation
    ) THEN
        RAISE EXCEPTION 'Independent metric count mismatch';
    END IF;

    IF EXISTS (
        SELECT 1
        FROM speed_validation
        WHERE plan_id IS NULL
    ) THEN
        RAISE EXCEPTION 'Missing plan assignment';
    END IF;

    IF EXISTS (
        SELECT 1
        FROM speed_validation
        WHERE distance_m IS NULL
           OR distance_m < 0
           OR distance_m >= 'Infinity'::float8
           OR observed_seconds IS NULL
           OR observed_seconds < 0
           OR observed_seconds > elapsed_seconds
           OR excluded_gap_seconds < 0
    ) THEN
        RAISE EXCEPTION 'Invalid distance or duration';
    END IF;

    IF EXISTS (
        SELECT 1
        FROM speed_validation
        WHERE observed_seconds = 0
          AND (
              avg_kmh IS NOT NULL
              OR distance_m <> 0
          )
    ) THEN
        RAISE EXCEPTION 'Insufficient-duration handling failed';
    END IF;

    IF EXISTS (
        SELECT 1
        FROM speed_validation
        WHERE observed_seconds > 0
          AND (
              avg_kmh IS NULL
              OR avg_kmh < 0
              OR avg_kmh >= 'Infinity'::float8
          )
    ) THEN
        RAISE EXCEPTION 'Invalid measurable speed';
    END IF;

    IF EXISTS (
        SELECT 1
        FROM metric_comparison
        WHERE source_points IS NULL
           OR distance_error_m IS NULL
           OR distance_error_m > 0.01
           OR duration_error_sec IS NULL
           OR duration_error_sec > 0.000001
           OR (
               observed_seconds > 0
               AND (
                   speed_error_kmh IS NULL
                   OR speed_error_kmh > 0.001
               )
           )
    ) THEN
        RAISE EXCEPTION 'Independent metric validation failed';
    END IF;

    IF (
        SELECT SUM(point_count)
        FROM speed_validation
    ) IS DISTINCT FROM (
        SELECT COUNT(*)::numeric
        FROM silver.position
    ) THEN
        RAISE EXCEPTION 'Point reconciliation failed';
    END IF;

    RAISE NOTICE 'Bus Run Coverage: PASSED';
    RAISE NOTICE 'Plan Assignment Coverage: PASSED';
    RAISE NOTICE 'Distance and Duration Validation: PASSED';
    RAISE NOTICE 'Insufficient Duration Handling: PASSED';
    RAISE NOTICE 'Independent Distance Validation: PASSED';
    RAISE NOTICE 'Independent Duration Validation: PASSED';
    RAISE NOTICE 'Independent Speed Validation: PASSED';
    RAISE NOTICE 'Point Reconciliation: PASSED';

END $$;


-- 07. Fleet analytics summary

SELECT
    COUNT(*) AS bus_runs,

    COUNT(DISTINCT b_id) AS unique_buses,

    COUNT(DISTINCT plan_id) AS observed_plans,

    COUNT(*) FILTER (
        WHERE speed_status = 'MEASURABLE'
    ) AS measurable_bus_runs,

    COUNT(*) FILTER (
        WHERE speed_status = 'INSUFFICIENT_DURATION'
    ) AS insufficient_duration,

    COUNT(*) FILTER (
        WHERE avg_kmh = 0
    ) AS stationary_bus_runs,

    ROUND(SUM(distance_km)::numeric, 3)
        AS total_observed_km,

    ROUND(AVG(avg_kmh)::numeric, 3)
        AS mean_bus_run_kmh,

    ROUND(
        (
            SUM(distance_m)
            / NULLIF(SUM(observed_seconds), 0)
            * 3.6
        )::numeric, 3
    ) AS time_weighted_fleet_kmh,

    ROUND(MAX(avg_kmh)::numeric, 3)
        AS max_avg_kmh

FROM speed_validation;


-- 08. Independent calculation error

SELECT
    COUNT(*) AS checked_bus_runs,

    ROUND(MAX(distance_error_m)::numeric, 9)
        AS max_distance_error_m,

    ROUND(MAX(duration_error_sec), 9)
        AS max_duration_error_sec,

    ROUND(MAX(speed_error_kmh)::numeric, 9)
        AS max_speed_error_kmh

FROM metric_comparison;


-- 09. Per-run speed and distance

SELECT
    run_no,
    run_window_start,

    COUNT(*) AS bus_runs,

    COUNT(avg_kmh) AS measurable_bus_runs,

    ROUND(SUM(distance_km)::numeric, 2)
        AS total_km,

    ROUND(AVG(avg_kmh)::numeric, 2)
        AS avg_bus_run_kmh,

    ROUND(
        SUM(observed_seconds)/3600, 2
    ) AS observed_hours,

    ROUND(
        SUM(excluded_gap_seconds)/3600, 2
    ) AS excluded_gap_hours

FROM speed_validation

GROUP BY run_no, run_window_start

ORDER BY run_window_start;


-- 10. Example bus analytics

SELECT
    b_id,
    run_no,
    run_window_start,

    point_count,
    segment_count,

    ROUND(distance_km::numeric, 3) AS km,

    ROUND(avg_kmh::numeric, 3) AS avg_kmh,

    ROUND(observed_seconds, 2)
        AS observed_seconds

FROM speed_validation

WHERE avg_kmh IS NOT NULL

ORDER BY distance_km DESC,
    run_window_start, b_id

LIMIT 5;


-- 11. Source reconciliation

SELECT
    current_database() AS database_name,

    (SELECT COUNT(*) FROM raw.position)
        AS raw_records,

    (SELECT COUNT(*) FROM silver.position)
        AS silver_records,

    (SELECT COUNT(DISTINCT position_id)
     FROM dq.rejected_position)
        AS rejected_records,

    (SELECT COUNT(*) FROM mob.bus_run)
        AS trajectories,

    (SELECT COUNT(*) FROM mob.zone_event)
        AS zone_events,

    (SELECT COUNT(*) FROM speed_validation)
        AS analytics_rows;

COMMIT;
