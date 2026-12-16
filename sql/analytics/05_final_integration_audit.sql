BEGIN ISOLATION LEVEL REPEATABLE READ, READ ONLY;

SET LOCAL TIME ZONE 'UTC';

WITH metrics AS (

    SELECT 'Raw GPS Records' AS metric,
           COUNT(*) AS actual, 365912::bigint AS expected
    FROM raw.position

    UNION ALL
    SELECT 'Status Records', COUNT(*), 55
    FROM raw.sim_status

    UNION ALL
    SELECT 'Micro-batches', COUNT(*), 1151
    FROM raw.load_audit

    UNION ALL
    SELECT 'Audited Records', SUM(rows_inserted), 365912
    FROM raw.load_audit

    UNION ALL
    SELECT 'Run Windows',
           COUNT(DISTINCT (run_no, run_window_start)), 11
    FROM raw.position

    UNION ALL
    SELECT 'Missing Run Identity', COUNT(*), 0
    FROM raw.position
    WHERE run_no IS NULL
       OR run_window_start IS NULL

    UNION ALL
    SELECT 'Reference Buses', COUNT(*), 2090
    FROM ref.buses

    UNION ALL
    SELECT 'Reference Plans', COUNT(*), 57
    FROM ref.plans

    UNION ALL
    SELECT 'Reference Assignments', COUNT(*), 2090
    FROM ref.bus_plan

    UNION ALL
    SELECT 'Normalized Tables', COUNT(*), 11
    FROM information_schema.tables
    WHERE table_schema = 'ref_norm'
      AND table_type = 'BASE TABLE'

    UNION ALL
    SELECT 'Companies', COUNT(*), 3
    FROM ref_norm.company

    UNION ALL
    SELECT 'Offices', COUNT(*), 22
    FROM ref_norm.office

    UNION ALL
    SELECT 'Carriers', COUNT(*), 15
    FROM ref_norm.carrier

    UNION ALL
    SELECT 'Normalized Buses', COUNT(*), 2090
    FROM ref_norm.bus

    UNION ALL
    SELECT 'Normalized Plans', COUNT(*), 57
    FROM ref_norm.plan

    UNION ALL
    SELECT 'Normalized Assignments', COUNT(*), 2090
    FROM ref_norm.bus_plan

    UNION ALL
    SELECT 'Operational Zones', COUNT(*), 36
    FROM ref_norm.zone

    UNION ALL
    SELECT 'Zone Geometries', COUNT(*), 65
    FROM ref_norm.zone_geometry

    UNION ALL
    SELECT 'Plan-Zone Links', COUNT(*), 285
    FROM ref_norm.plan_zone

    UNION ALL
    SELECT 'Missing Zone Links', COUNT(*), 1
    FROM ref_norm.plan_zone
    WHERE zone_id IS NULL

    UNION ALL
    SELECT 'Accepted Records', COUNT(*), 358710
    FROM silver.position

    UNION ALL
    SELECT 'Rejected Records',
           COUNT(DISTINCT position_id), 7202
    FROM dq.rejected_position

    UNION ALL
    SELECT 'Rejection Reasons', COUNT(*), 11305
    FROM dq.rejected_position

    UNION ALL
    SELECT 'GPS Jump Rejections', COUNT(*), 726
    FROM dq.rejected_position
    WHERE reason = 'GPS_JUMP'

    UNION ALL
    SELECT 'Record Reconciliation Difference',

        (SELECT COUNT(*) FROM raw.position)
        -
        (SELECT COUNT(*) FROM silver.position)
        -
        (SELECT COUNT(DISTINCT position_id)
         FROM dq.rejected_position),

        0

    UNION ALL
    SELECT 'Accepted-Rejected Overlap', COUNT(*), 0
    FROM silver.position s
    WHERE EXISTS (
        SELECT 1
        FROM dq.rejected_position r
        WHERE r.position_id = s.position_id
    )

    UNION ALL
    SELECT 'Unclassified Raw Records', COUNT(*), 0
    FROM raw.position p
    WHERE NOT EXISTS (
        SELECT 1
        FROM silver.position s
        WHERE s.position_id = p.position_id
    )
    AND NOT EXISTS (
        SELECT 1
        FROM dq.rejected_position r
        WHERE r.position_id = p.position_id
    )

    UNION ALL
    SELECT 'Unknown Silver Buses', COUNT(*), 0
    FROM silver.position s
    WHERE NOT EXISTS (
        SELECT 1
        FROM ref_norm.bus b
        WHERE b.bus_id = s.b_id
    )

    UNION ALL
    SELECT 'Invalid Silver Coordinates', COUNT(*), 0
    FROM silver.position
    WHERE ST_IsEmpty(geom)
       OR ST_X(geom) NOT BETWEEN -180 AND 180
       OR ST_Y(geom) NOT BETWEEN -90 AND 90
       OR (ST_X(geom) = 0 AND ST_Y(geom) = 0)

    UNION ALL
    SELECT 'Invalid Device Time', COUNT(*), 0
    FROM silver.position
    WHERE dt > st OR dt < run_window_start

    UNION ALL
    SELECT 'Missing Simulated Time', COUNT(*), 0
    FROM silver.position
    WHERE sim_ts IS NULL

    UNION ALL
    SELECT 'Duplicate Device Time Groups', COUNT(*), 0
    FROM (
        SELECT run_no, run_window_start, b_id, dt
        FROM silver.position
        GROUP BY run_no, run_window_start, b_id, dt
        HAVING COUNT(*) > 1
    ) q

    UNION ALL
    SELECT 'Duplicate Simulated Time Groups', COUNT(*), 0
    FROM (
        SELECT run_no, run_window_start, b_id, sim_ts
        FROM silver.position
        GROUP BY run_no, run_window_start, b_id, sim_ts
        HAVING COUNT(*) > 1
    ) q

    UNION ALL
    SELECT 'MobilityDB Trajectories', COUNT(*), 19325
    FROM mob.bus_run

    UNION ALL
    SELECT 'MobilityDB Sequences',
           SUM(numsequences(traj)), 23394
    FROM mob.bus_run

    UNION ALL
    SELECT 'Stored Temporal Instants',
           SUM(numinstants(traj)), 358509
    FROM mob.bus_run

    UNION ALL
    SELECT 'Zone Events', COUNT(*), 42329
    FROM mob.zone_event

    UNION ALL
    SELECT 'Invalid Zone Durations', COUNT(*), 0
    FROM mob.zone_event
    WHERE exit_ts < enter_ts
       OR dwell_seconds < 0

    UNION ALL
    SELECT 'Zero-Dwell Visits', COUNT(*), 638
    FROM mob.zone_event
    WHERE dwell_seconds = 0

    UNION ALL
    SELECT 'Bus Speed Rows', COUNT(*), 19325
    FROM mob.bus_speed

    UNION ALL
    SELECT 'Plan Speed Rows', COUNT(*), 57
    FROM mob.plan_speed

    UNION ALL
    SELECT 'Unvalidated Project Constraints', COUNT(*), 0
    FROM pg_constraint c
    JOIN pg_namespace n
        ON n.oid = c.connamespace
    WHERE n.nspname IN (
        'raw', 'ref', 'ref_norm',
        'silver', 'dq', 'mob'
    )
    AND NOT c.convalidated

    UNION ALL
    SELECT 'Valid Silver Indexes', COUNT(*),

        CASE
            WHEN current_database() = 'transit'
            THEN 4 ELSE 3
        END

    FROM pg_index
    WHERE indrelid = 'silver.position'::regclass
      AND indisvalid
      AND indisready

    UNION ALL
    SELECT 'Approved Spatial GiST Index', COUNT(*),

        CASE
            WHEN current_database() = 'transit'
            THEN 1 ELSE 0
        END

    FROM pg_index i
    JOIN pg_class c ON c.oid = i.indexrelid
    JOIN pg_am a ON a.oid = c.relam

    WHERE i.indrelid = 'silver.position'::regclass
      AND c.relname = 'idx_position_geom_utm_gist'
      AND a.amname = 'gist'
      AND i.indisvalid
      AND i.indisready

    UNION ALL
    SELECT 'Valid Trajectory GiST Index', COUNT(*), 1
    FROM pg_index i
    JOIN pg_class c ON c.oid = i.indexrelid
    JOIN pg_am a ON a.oid = c.relam

    WHERE i.indrelid = 'mob.bus_run'::regclass
      AND c.relname = 'idx_bus_run_traj_gist'
      AND a.amname = 'gist'
      AND i.indisvalid
      AND i.indisready
)

SELECT
    metric,
    actual,
    expected,

    CASE
        WHEN actual = expected THEN 'PASS'
        ELSE 'FAIL'
    END

FROM metrics;

COMMIT;

