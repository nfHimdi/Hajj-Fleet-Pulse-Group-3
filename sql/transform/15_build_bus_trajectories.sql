BEGIN;

SET LOCAL TIME ZONE 'UTC';

LOCK TABLE silver.position, ref_norm.bus
IN SHARE MODE;

CREATE SCHEMA IF NOT EXISTS mob;


-- 01. Create the MobilityDB trajectory table

CREATE TABLE mob.bus_run (
    b_id BIGINT NOT NULL
        REFERENCES ref_norm.bus(bus_id),

    run_no INTEGER NOT NULL,

    run_window_start BIGINT NOT NULL,

    traj tgeompoint NOT NULL,

    point_count BIGINT NOT NULL
        CHECK (point_count > 0),

    segment_count INTEGER NOT NULL
        CHECK (segment_count > 0),

    first_ts TIMESTAMPTZ NOT NULL,

    last_ts TIMESTAMPTZ NOT NULL,

    PRIMARY KEY (
        run_no, run_window_start, b_id
    ),

    CHECK (first_ts <= last_ts),

    CHECK (segment_count <= point_count)
);


-- 02. Transform GPS points into UTM 37N

CREATE TEMP TABLE projected_points
ON COMMIT DROP AS

SELECT
    position_id,
    b_id,
    run_no,
    run_window_start,
    trajectory_segment_no,
    segment_reason,
    prev_ts,
    sim_ts,

    ST_Transform(geom, 32637) AS geom_utm

FROM silver.trajectory_segment_point;


-- 03. Build one sequence per segment

CREATE TEMP TABLE bus_sequences
ON COMMIT DROP AS

SELECT
    b_id,
    run_no,
    run_window_start,
    trajectory_segment_no,

    COUNT(*) AS point_count,

    MIN(sim_ts) AS first_ts,

    MAX(sim_ts) AS last_ts,

    tgeompointSeq(
        ARRAY_AGG(
            tgeompoint(geom_utm, sim_ts)
            ORDER BY sim_ts, position_id
        ),
        'Linear',
        TRUE,
        TRUE
    ) AS seq

FROM projected_points

GROUP BY
    b_id,
    run_no,
    run_window_start,
    trajectory_segment_no;


-- 04. Combine sequences into one trajectory
-- per bus and run window

INSERT INTO mob.bus_run (
    b_id,
    run_no,
    run_window_start,
    traj,
    point_count,
    segment_count,
    first_ts,
    last_ts
)

SELECT
    b_id,
    run_no,
    run_window_start,

    tgeompointSeqSet(
        ARRAY_AGG(
            seq ORDER BY trajectory_segment_no
        )
    ) AS traj,

    SUM(point_count)::bigint,

    COUNT(*)::integer,

    MIN(first_ts),

    MAX(last_ts)

FROM bus_sequences

GROUP BY
    b_id,
    run_no,
    run_window_start;


-- 05. Create the required GiST index

CREATE INDEX idx_bus_run_traj_gist
ON mob.bus_run
USING GIST (traj);

ANALYZE mob.bus_run;


-- 06. Validate all original GPS observations

CREATE TEMP TABLE point_validation
ON COMMIT DROP AS

SELECT
    p.position_id,
    p.geom_utm AS expected_geom,

    valueAtTimestamp(
        r.traj, p.sim_ts
    ) AS reconstructed_geom

FROM projected_points p

LEFT JOIN mob.bus_run r

  ON r.b_id = p.b_id

 AND r.run_no = p.run_no

 AND r.run_window_start = p.run_window_start;


-- 07. Verify that isolated gaps remain undefined

CREATE TEMP TABLE gap_validation
ON COMMIT DROP AS

SELECT
    p.position_id,
    p.segment_reason,

    valueAtTimestamp(
        r.traj,
        p.prev_ts
        + (p.sim_ts - p.prev_ts) / 2
    ) AS midpoint_value

FROM projected_points p

JOIN mob.bus_run r

  ON r.b_id = p.b_id

 AND r.run_no = p.run_no

 AND r.run_window_start = p.run_window_start

WHERE p.segment_reason IN (
    'HIGH_SPEED',
    'LONG_GAP',
    'INVALID_EDGE'
)

AND p.prev_ts IS NOT NULL;


-- 08. Validate the complete trajectory layer

DO $$
BEGIN

    -- Source point coverage

    IF (
        SELECT COUNT(*)
        FROM projected_points
    ) <> (
        SELECT COUNT(*)
        FROM silver.position
    ) THEN
        RAISE EXCEPTION 'Projected point count mismatch';
    END IF;

    -- One trajectory per bus and run

    IF (
        SELECT COUNT(*)
        FROM mob.bus_run
    ) <> (
        SELECT COUNT(DISTINCT (
            b_id, run_no, run_window_start
        ))
        FROM projected_points
    ) THEN
        RAISE EXCEPTION 'Bus run count mismatch';
    END IF;

    -- Original GPS point accounting

    IF (
        SELECT SUM(point_count)
        FROM mob.bus_run
    ) IS DISTINCT FROM (
        SELECT COUNT(*)::numeric
        FROM silver.position
    ) THEN
        RAISE EXCEPTION 'Trajectory point count mismatch';
    END IF;

    -- Sequence accounting

    IF (
        SELECT SUM(segment_count)
        FROM mob.bus_run
    ) IS DISTINCT FROM (
        SELECT COUNT(*)
        FROM bus_sequences
    ) THEN
        RAISE EXCEPTION 'Segment count mismatch';
    END IF;

    IF EXISTS (
        SELECT 1
        FROM mob.bus_run
        WHERE numSequences(traj) <> segment_count
    ) THEN
        RAISE EXCEPTION 'MobilityDB sequence count mismatch';
    END IF;

    -- All original GPS timestamps must be defined

    IF EXISTS (
        SELECT 1
        FROM point_validation
        WHERE reconstructed_geom IS NULL
    ) THEN
        RAISE EXCEPTION 'Missing trajectory observation';
    END IF;

    -- Metric projection verification

    IF EXISTS (
        SELECT 1
        FROM point_validation
        WHERE ST_SRID(reconstructed_geom) <> 32637
    ) THEN
        RAISE EXCEPTION 'Incorrect trajectory SRID';
    END IF;

    -- Spatial reconstruction tolerance: 1 millimeter

    IF EXISTS (
        SELECT 1
        FROM point_validation
        WHERE NOT ST_DWithin(
            expected_geom,
            reconstructed_geom,
            0.001
        )
    ) THEN
        RAISE EXCEPTION 'Trajectory reconstruction mismatch';
    END IF;

    -- No interpolation across isolated gaps

    IF EXISTS (
        SELECT 1
        FROM gap_validation
        WHERE midpoint_value IS NOT NULL
    ) THEN
        RAISE EXCEPTION 'Unexpected interpolation across gap';
    END IF;

    -- Raw / Silver / Rejected reconciliation

    IF (
        SELECT COUNT(*) FROM raw.position
    ) <> (
        SELECT COUNT(*) FROM silver.position
    ) + (
        SELECT COUNT(DISTINCT position_id)
        FROM dq.rejected_position
    ) THEN
        RAISE EXCEPTION 'Source reconciliation failed';
    END IF;

    RAISE NOTICE 'Source Point Coverage: PASSED';
    RAISE NOTICE 'Bus Run Uniqueness: PASSED';
    RAISE NOTICE 'Point Count Accounting: PASSED';
    RAISE NOTICE 'Sequence Count Accounting: PASSED';
    RAISE NOTICE 'MobilityDB Sequence Validation: PASSED';
    RAISE NOTICE 'Timestamp Reconstruction: PASSED';
    RAISE NOTICE 'Metric Projection EPSG:32637: PASSED';
    RAISE NOTICE 'Spatial Reconstruction: PASSED';
    RAISE NOTICE 'Gap Interpolation Prevention: PASSED';
    RAISE NOTICE 'Source Reconciliation: PASSED';

END $$;


-- 09. Trajectory construction summary

SELECT
    COUNT(*) AS trajectories,

    SUM(point_count) AS source_points,

    SUM(segment_count) AS expected_sequences,

    SUM(numSequences(traj))
        AS mobilitydb_sequences,

    SUM(numInstants(traj))
        AS stored_instants,

    COUNT(*) FILTER (
        WHERE segment_count > 1
    ) AS multi_sequence_trajectories,

    COUNT(*) FILTER (
        WHERE point_count = 1
    ) AS singleton_trajectories

FROM mob.bus_run;


-- 10. Observation reconstruction results

SELECT
    COUNT(*) AS checked_points,

    COUNT(*) FILTER (
        WHERE reconstructed_geom IS NULL
    ) AS missing_points,

    COUNT(*) FILTER (
        WHERE NOT ST_DWithin(
            expected_geom,
            reconstructed_geom,
            0.001
        )
    ) AS spatial_mismatches,

    ROUND(
        MAX(
            ST_Distance(
                expected_geom,
                reconstructed_geom
            )
        )::numeric, 9
    ) AS max_error_m

FROM point_validation;


-- 11. Gap isolation results

SELECT
    segment_reason,

    COUNT(*) AS checked_gaps,

    COUNT(*) FILTER (
        WHERE midpoint_value IS NOT NULL
    ) AS interpolated_gaps

FROM gap_validation

GROUP BY segment_reason

ORDER BY segment_reason;


-- 12. Per-run trajectory summary

SELECT
    run_no,
    run_window_start,

    COUNT(*) AS trajectories,

    SUM(point_count) AS source_points,

    SUM(segment_count) AS sequences

FROM mob.bus_run

GROUP BY run_no, run_window_start

ORDER BY run_window_start;


-- 13. Verify the actual index

SELECT
    indexname,
    indexdef

FROM pg_indexes

WHERE schemaname = 'mob'
  AND tablename = 'bus_run'

ORDER BY indexname;


-- 14. Final source verification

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
        AS mobilitydb_trajectories;

COMMIT;
