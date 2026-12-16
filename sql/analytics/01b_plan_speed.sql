BEGIN;

SET LOCAL TIME ZONE 'UTC';
SET LOCAL client_encoding = 'UTF8';

LOCK TABLE
    mob.bus_run,
    mob.zone_event,
    ref_norm.bus_plan,
    ref.plans
IN SHARE MODE;


-- 01. Plan-level speed and distance analytics

CREATE VIEW mob.plan_speed AS

WITH grouped AS (
    SELECT
        plan_id,

        COUNT(*) AS bus_runs,

        COUNT(DISTINCT b_id) AS unique_buses,

        COUNT(avg_kmh) AS measurable_bus_runs,

        COUNT(*) FILTER (
            WHERE avg_kmh IS NULL
        ) AS insufficient_duration,

        SUM(distance_m) AS distance_m,

        SUM(observed_seconds) AS observed_seconds,

        SUM(excluded_gap_seconds)
            AS excluded_gap_seconds,

        AVG(avg_kmh) AS mean_bus_run_kmh,

        SUM(distance_m)
            / NULLIF(SUM(observed_seconds), 0)
            * 3.6 AS weighted_kmh

    FROM mob.bus_speed

    GROUP BY plan_id
)

SELECT
    p.plan_id,

    COALESCE(g.bus_runs, 0) AS bus_runs,

    COALESCE(g.unique_buses, 0) AS unique_buses,

    COALESCE(g.measurable_bus_runs, 0)
        AS measurable_bus_runs,

    COALESCE(g.insufficient_duration, 0)
        AS insufficient_duration,

    COALESCE(g.distance_m, 0) AS distance_m,

    COALESCE(g.distance_m, 0) / 1000.0
        AS distance_km,

    COALESCE(g.observed_seconds, 0)
        AS observed_seconds,

    COALESCE(g.excluded_gap_seconds, 0)
        AS excluded_gap_seconds,

    g.mean_bus_run_kmh,

    g.weighted_kmh

FROM ref.plans p

LEFT JOIN grouped g
    ON g.plan_id = p.plan_id;


-- 02. Materialize plan analytics for validation

CREATE TEMP TABLE plan_metrics
ON COMMIT DROP AS

SELECT *
FROM mob.plan_speed;


-- 03. Validate plan-level calculations

DO $$
BEGIN

    IF (
        SELECT COUNT(*) FROM plan_metrics
    ) <> (
        SELECT COUNT(*) FROM ref.plans
    ) THEN
        RAISE EXCEPTION 'Plan coverage mismatch';
    END IF;

    IF (
        SELECT SUM(bus_runs) FROM plan_metrics
    ) IS DISTINCT FROM (
        SELECT COUNT(*)::numeric
        FROM mob.bus_run
    ) THEN
        RAISE EXCEPTION 'Bus run reconciliation failed';
    END IF;

    IF (
        SELECT SUM(measurable_bus_runs)
        FROM plan_metrics
    ) IS DISTINCT FROM (
        SELECT COUNT(avg_kmh)::numeric
        FROM mob.bus_speed
    ) THEN
        RAISE EXCEPTION 'Measurable run mismatch';
    END IF;

    IF EXISTS (
        SELECT 1
        FROM plan_metrics
        WHERE bus_runs <>
            measurable_bus_runs + insufficient_duration

           OR (
               measurable_bus_runs = 0
               AND mean_bus_run_kmh IS NOT NULL
           )

           OR (
               measurable_bus_runs > 0
               AND (
                   mean_bus_run_kmh IS NULL
                   OR mean_bus_run_kmh < 0
                   OR mean_bus_run_kmh >= 'Infinity'::float8
               )
           )
    ) THEN
        RAISE EXCEPTION 'Invalid plan speed metrics';
    END IF;

    IF ABS(
        (SELECT SUM(distance_m) FROM plan_metrics)
        -
        (SELECT SUM(distance_m) FROM mob.bus_speed)
    ) > 0.01 THEN
        RAISE EXCEPTION 'Fleet distance mismatch';
    END IF;

    IF (
        SELECT SUM(observed_seconds)
        FROM plan_metrics
    ) IS DISTINCT FROM (
        SELECT SUM(observed_seconds)
        FROM mob.bus_speed
    ) THEN
        RAISE EXCEPTION 'Fleet duration mismatch';
    END IF;

    RAISE NOTICE 'Plan Coverage: PASSED';
    RAISE NOTICE 'Bus Run Reconciliation: PASSED';
    RAISE NOTICE 'Measurable Run Reconciliation: PASSED';
    RAISE NOTICE 'Plan Speed Validation: PASSED';
    RAISE NOTICE 'Fleet Distance Reconciliation: PASSED';
    RAISE NOTICE 'Fleet Duration Reconciliation: PASSED';

END $$;


-- 04. Rank plans using unrounded average speed

CREATE TEMP TABLE ranked_plans
ON COMMIT DROP AS

SELECT
    ROW_NUMBER() OVER (
        ORDER BY mean_bus_run_kmh, plan_id
    ) AS speed_rank,

    *

FROM plan_metrics

WHERE mean_bus_run_kmh IS NOT NULL;


CREATE TEMP TABLE slowest_plans
ON COMMIT DROP AS

SELECT *
FROM ranked_plans

WHERE speed_rank <= 5;


-- 05. Summary of all plans

SELECT
    COUNT(*) AS total_plans,

    COUNT(mean_bus_run_kmh) AS measurable_plans,

    SUM(bus_runs) AS bus_runs,

    SUM(measurable_bus_runs)
        AS measurable_bus_runs,

    SUM(insufficient_duration)
        AS insufficient_duration,

    ROUND(SUM(distance_km)::numeric, 3)
        AS fleet_distance_km,

    ROUND(MIN(mean_bus_run_kmh)::numeric, 3)
        AS slowest_plan_kmh,

    ROUND(MAX(mean_bus_run_kmh)::numeric, 3)
        AS fastest_plan_kmh

FROM plan_metrics;


-- 06. Five slowest plans

SELECT
    speed_rank,

    plan_id,

    unique_buses,

    bus_runs,

    measurable_bus_runs,

    ROUND(distance_km::numeric, 2)
        AS observed_km,

    ROUND(mean_bus_run_kmh::numeric, 3)
        AS mean_kmh,

    ROUND(weighted_kmh::numeric, 3)
        AS weighted_kmh,

    ROUND(observed_seconds/3600, 2)
        AS observed_hours

FROM slowest_plans

ORDER BY speed_rank;


-- 07. Identify the five plans by reference labels

SELECT
    r.speed_rank,
    p.plan_id,

    p.owner_company_name AS company,

    p.owner_office_number AS office,

    p.plan_type_name AS plan_type,

    p.start_point_name AS pickup,

    p.end_point_name AS dropoff

FROM slowest_plans r

JOIN ref.plans p
    ON p.plan_id = r.plan_id

ORDER BY r.speed_rank;


-- 08. Use the same measurable cohort for zone analysis

CREATE TEMP TABLE slow_bus_runs
ON COMMIT DROP AS

SELECT
    s.speed_rank,

    b.b_id,
    b.run_no,
    b.run_window_start,
    b.plan_id,

    b.observed_seconds

FROM mob.bus_speed b

JOIN slowest_plans s
    ON s.plan_id = b.plan_id

WHERE b.avg_kmh IS NOT NULL;


-- 09. Merge parking roles and overlapping intervals

CREATE TEMP TABLE zone_periods
ON COMMIT DROP AS

WITH events AS (
    SELECT
        s.speed_rank,

        e.b_id,
        e.run_no,
        e.run_window_start,

        CASE
            WHEN e.role IN (
                'get_parking', 'set_parking'
            )
            THEN 'parking'
            ELSE e.role
        END AS zone_role,

        tstzrange(
            e.enter_ts,
            e.exit_ts,
            '[)'
        ) AS visit_range

    FROM mob.zone_event e

    JOIN slow_bus_runs s
        ON s.b_id = e.b_id
       AND s.run_no = e.run_no
       AND s.run_window_start = e.run_window_start
       AND s.plan_id = e.plan_id
),

expanded AS (
    SELECT * FROM events

    UNION ALL

    SELECT
        speed_rank,
        b_id,
        run_no,
        run_window_start,
        'all_zones',
        visit_range

    FROM events
),

merged AS (
    SELECT
        speed_rank,
        b_id,
        run_no,
        run_window_start,
        zone_role,

        range_agg(visit_range) AS periods

    FROM expanded

    GROUP BY 1, 2, 3, 4, 5
)

SELECT
    m.speed_rank,

    m.b_id,
    m.run_no,
    m.run_window_start,
    m.zone_role,

    COALESCE(
        (
            SELECT SUM(
                EXTRACT(
                    EPOCH FROM
                    upper(p.period)-lower(p.period)
                )
            )

            FROM unnest(m.periods) AS p(period)
        ),
        0
    ) AS dwell_seconds

FROM merged m;


-- 10. Validate zone-duration integrity

DO $$
BEGIN

    IF (
        SELECT COUNT(*) FROM slowest_plans
    ) <> 5 THEN
        RAISE EXCEPTION 'Five slowest plans not available';
    END IF;

    IF EXISTS (
        SELECT 1
        FROM zone_periods z

        JOIN slow_bus_runs s USING (
            speed_rank,
            b_id,
            run_no,
            run_window_start
        )

        WHERE z.dwell_seconds < 0

           OR z.dwell_seconds >
               s.observed_seconds + 0.000001
    ) THEN
        RAISE EXCEPTION 'Invalid unique zone duration';
    END IF;

    IF (
        SELECT COUNT(*) FROM slow_bus_runs
    ) IS DISTINCT FROM (
        SELECT SUM(measurable_bus_runs)
        FROM slowest_plans
    ) THEN
        RAISE EXCEPTION 'Zone analysis cohort mismatch';
    END IF;

    RAISE NOTICE 'Five Slowest Plans: PASSED';
    RAISE NOTICE 'Zone Analysis Cohort: PASSED';
    RAISE NOTICE 'Unique Zone Duration: PASSED';
    RAISE NOTICE 'Overlapping Parking Intervals: MERGED';

END $$;


-- 11. Zone dwell analysis for the five slowest plans

WITH roles(zone_role) AS (
    VALUES
        ('parking'),
        ('pickup'),
        ('entrance'),
        ('dropoff'),
        ('all_zones')
),

cohort AS (
    SELECT
        speed_rank,

        COUNT(*) AS measurable_runs,

        SUM(observed_seconds)
            AS observed_seconds

    FROM slow_bus_runs

    GROUP BY speed_rank
),

zone_totals AS (
    SELECT
        speed_rank,
        zone_role,

        COUNT(*) AS observed_bus_runs,

        SUM(dwell_seconds) AS total_dwell_seconds

    FROM zone_periods

    GROUP BY 1, 2
)

SELECT
    c.speed_rank,

    r.zone_role,

    c.measurable_runs,

    COALESCE(z.observed_bus_runs, 0)
        AS observed_bus_runs,

    ROUND(
        COALESCE(z.total_dwell_seconds, 0)/3600,
        3
    ) AS dwell_hours,

    ROUND(
        COALESCE(z.total_dwell_seconds, 0)
        / NULLIF(c.measurable_runs, 0),
        2
    ) AS dwell_sec_per_bus_run,

    ROUND(
        100.0 *
        COALESCE(z.total_dwell_seconds, 0)
        / NULLIF(c.observed_seconds, 0),
        2
    ) AS observed_time_pct

FROM cohort c

CROSS JOIN roles r

LEFT JOIN zone_totals z
    ON z.speed_rank = c.speed_rank
   AND z.zone_role = r.zone_role

ORDER BY
    c.speed_rank,

    CASE r.zone_role
        WHEN 'parking' THEN 1
        WHEN 'pickup' THEN 2
        WHEN 'entrance' THEN 3
        WHEN 'dropoff' THEN 4
        ELSE 5
    END;


-- 12. Missing reference zones among the five plans

SELECT
    s.speed_rank,

    s.plan_id,

    pz.role AS missing_role

FROM slowest_plans s

JOIN ref_norm.plan_zone pz
    ON pz.plan_id = s.plan_id

WHERE pz.zone_id IS NULL

ORDER BY s.speed_rank, pz.role;


-- 13. Verify source counts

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

    (SELECT COUNT(*) FROM plan_metrics)
        AS analytics_plans,

    (SELECT COUNT(*) FROM slowest_plans)
        AS slowest_plans;

COMMIT;
