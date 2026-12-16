-- HAJJ FLEET PULSE - GROUP 3
-- Final Demonstration Queries
-- Database: transit_local_full
-- Read-only queries

-- Q01: Project Overview
SELECT
    current_database() AS database_name,
    (SELECT COUNT(*) FROM raw.position) AS raw_records,
    (SELECT COUNT(*) FROM silver.position) AS clean_records,
    (SELECT COUNT(DISTINCT position_id)
     FROM dq.rejected_position) AS rejected_records,
    (SELECT COUNT(*) FROM ref_norm.bus) AS reference_buses,
    (SELECT COUNT(*) FROM ref_norm.plan) AS plans,
    (SELECT COUNT(*) FROM mob.bus_run) AS trajectories,
    (SELECT COUNT(*) FROM mob.zone_event) AS zone_events;

-- Q02: Raw GPS Reports
SELECT position_id, b_id, st, dt,
       lt, ln, sp, ang, run_no
FROM raw.position
ORDER BY position_id
LIMIT 20;

-- Q03: Data Quality Summary
SELECT *
FROM dq.summary;

-- Q04: MobilityDB Trajectories
SELECT b_id, run_no, point_count,
       segment_count,
       numInstants(traj) AS stored_instants,
       numSequences(traj) AS sequences
FROM mob.bus_run
ORDER BY point_count DESC
LIMIT 10;

-- Q05: Zone Events
SELECT b_id, role, visit_no,
       enter_ts, exit_ts,
       ROUND(dwell_seconds::numeric, 2) AS dwell_sec
FROM mob.zone_event
ORDER BY dwell_seconds DESC
LIMIT 20;

-- Q06: Bus Speed Analytics
SELECT *
FROM mob.bus_speed
ORDER BY b_id
LIMIT 20;

-- Q07: Five Slowest Plans
SELECT *
FROM mob.plan_speed
WHERE mean_bus_run_kmh IS NOT NULL
ORDER BY mean_bus_run_kmh
LIMIT 5;

-- Q08: Spatial Index Demonstration
EXPLAIN (ANALYZE, BUFFERS)
SELECT DISTINCT b_id
FROM silver.position
WHERE ST_DWithin(
    ST_Transform(geom, 32637),
    ST_SetSRID(
        ST_MakePoint(
            602747.299294014,
            2358941.820093016
        ), 32637
    ),
    200
);
