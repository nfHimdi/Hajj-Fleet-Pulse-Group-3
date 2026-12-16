BEGIN;

SET LOCAL TIME ZONE 'UTC';
SET LOCAL lock_timeout = '5s';

DO $$
BEGIN
    IF current_database()
        <> 'transit_3nf_test_20261210_235823'
    THEN
        RAISE EXCEPTION 'Incorrect test database';
    END IF;

    IF (
        SELECT COUNT(*)
        FROM pg_index
        WHERE indrelid = 'silver.position'::regclass
    ) <> 3 THEN
        RAISE EXCEPTION 'Unexpected original indexes';
    END IF;
END $$;

LOCK TABLE silver.position
IN ACCESS EXCLUSIVE MODE;


-- 01. Existing production-style indexes

\echo === ORIGINAL INDEXES ===

SELECT indexname, indexdef
FROM pg_indexes
WHERE schemaname = 'silver'
  AND tablename = 'position'
ORDER BY indexname;


-- 02. Verify existing B-tree coverage

\echo === Q2-A EXISTING BTREE PLAN ===

EXPLAIN (ANALYZE, BUFFERS)
SELECT *
FROM silver.position
WHERE b_id = 100027
  AND run_no = 3
  AND run_window_start = 1795966422566
ORDER BY sim_ts;


-- 03. Select the original benchmark entrance gate

WITH gate_candidates AS (
    SELECT
        entrance_point_geom AS gate_geom,
        COUNT(*) AS referencing_plans
    FROM ref.plans
    WHERE entrance_point_geom IS NOT NULL
      AND NOT ST_IsEmpty(entrance_point_geom)
    GROUP BY entrance_point_geom
)
SELECT
    encode(
        ST_AsEWKB(
            ST_Transform(gate_geom, 32637)
        ),
        'hex'
    ) AS gate_hex
FROM gate_candidates
ORDER BY
    referencing_plans DESC,
    ST_AsEWKB(gate_geom)
LIMIT 1
\gset


-- 04. Spatial query with original indexes

\echo === Q2-B BEFORE GIST ===

EXPLAIN (ANALYZE, BUFFERS)
SELECT DISTINCT b_id
FROM silver.position
WHERE ST_DWithin(
    ST_Transform(geom, 32637),
    ST_GeomFromEWKB(decode(:'gate_hex', 'hex')),
    200
)
ORDER BY b_id;


-- 05. Create the proposed spatial index

CREATE INDEX idx_position_geom_utm_gist
ON silver.position
USING gist (
    ST_Transform(geom, 32637)
);

ANALYZE silver.position;


-- 06. Spatial query with all four indexes

\echo === Q2-B AFTER GIST ===

EXPLAIN (ANALYZE, BUFFERS)
SELECT DISTINCT b_id
FROM silver.position
WHERE ST_DWithin(
    ST_Transform(geom, 32637),
    ST_GeomFromEWKB(decode(:'gate_hex', 'hex')),
    200
)
ORDER BY b_id;


-- 07. Verify the spatial query results

CREATE TEMP TABLE spatial_verification
ON COMMIT DROP AS

SELECT
    COUNT(*) AS matching_reports,
    COUNT(DISTINCT b_id) AS matching_buses

FROM silver.position

WHERE ST_DWithin(
    ST_Transform(geom, 32637),
    ST_GeomFromEWKB(decode(:'gate_hex', 'hex')),
    200
);

SELECT * FROM spatial_verification;

DO $$
BEGIN
    IF EXISTS (
        SELECT 1
        FROM spatial_verification
        WHERE matching_reports <> 17384
           OR matching_buses <> 1299
    ) THEN
        RAISE EXCEPTION 'Spatial result mismatch';
    END IF;

    IF (
        SELECT COUNT(*)
        FROM pg_index
        WHERE indrelid = 'silver.position'::regclass
          AND indisvalid
    ) <> 4 THEN
        RAISE EXCEPTION 'Index configuration mismatch';
    END IF;

    RAISE NOTICE 'Spatial Result Validation: PASSED';
    RAISE NOTICE 'Four Valid Indexes: PASSED';
END $$;


-- 08. Final candidate index information

SELECT
    indexname,
    indexdef,
    pg_size_pretty(
        pg_relation_size(
            format('%I.%I', schemaname, indexname)::regclass
        )
    ) AS index_size
FROM pg_indexes
WHERE schemaname = 'silver'
  AND tablename = 'position'
ORDER BY indexname;


-- 09. Restore the original test database state

ROLLBACK;

DO $$
BEGIN
    IF (
        SELECT COUNT(*)
        FROM pg_index
        WHERE indrelid = 'silver.position'::regclass
    ) <> 3
    OR to_regclass(
        'silver.idx_position_geom_utm_gist'
    ) IS NOT NULL
    OR (
        SELECT COUNT(*) FROM silver.position
    ) <> 358710
    THEN
        RAISE EXCEPTION 'Database restoration failed';
    END IF;

    RAISE NOTICE 'Test Database Restoration: PASSED';
END $$;

SELECT
    current_database() AS database_name,

    (SELECT COUNT(*) FROM raw.position)
        AS raw_records,

    (SELECT COUNT(*) FROM silver.position)
        AS clean_records,

    (SELECT COUNT(DISTINCT position_id)
     FROM dq.rejected_position)
        AS rejected_records,

    (SELECT COUNT(*) FROM mob.bus_run)
        AS trajectories,

    (SELECT COUNT(*) FROM mob.zone_event)
        AS zone_events,

    (SELECT COUNT(*)
     FROM pg_index
     WHERE indrelid = 'silver.position'::regclass)
        AS restored_indexes;

