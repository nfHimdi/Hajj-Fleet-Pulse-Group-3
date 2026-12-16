BEGIN ISOLATION LEVEL REPEATABLE READ;

SET LOCAL TIME ZONE 'UTC';
SET LOCAL lock_timeout = '5s';

LOCK TABLE silver.position
IN ACCESS EXCLUSIVE MODE;


-- Verify deployment target and original indexes

DO $$
BEGIN

    IF current_database() <> 'transit' THEN
        RAISE EXCEPTION 'Incorrect deployment database';
    END IF;

    IF (
        SELECT COUNT(*)
        FROM pg_index
        WHERE indrelid = 'silver.position'::regclass
    ) <> 3 THEN
        RAISE EXCEPTION 'Unexpected index configuration';
    END IF;

    IF (
        SELECT COUNT(*)
        FROM pg_indexes
        WHERE schemaname = 'silver'
          AND tablename = 'position'
          AND indexname IN (
              'position_pkey',
              'silver_unique_device_time',
              'silver_unique_sim_time'
          )
    ) <> 3 THEN
        RAISE EXCEPTION 'Original indexes missing';
    END IF;

END $$;

SELECT 'Main Database Index Preflight: PASSED'
    AS verification;


-- Preserve source and derived data fingerprints

CREATE TEMP VIEW deployment_state AS

SELECT

    (SELECT COUNT(*) FROM raw.position)
        AS raw_records,

    (SELECT COUNT(*) FROM silver.position)
        AS clean_records,

    (SELECT COUNT(DISTINCT position_id)
     FROM dq.rejected_position)
        AS rejected_records,

    (SELECT COUNT(*) FROM dq.rejected_position)
        AS rejection_reasons,

    (SELECT COUNT(*) FROM mob.bus_run)
        AS trajectories,

    (SELECT COUNT(*) FROM mob.zone_event)
        AS zone_events,

    (SELECT COUNT(*) FROM mob.bus_speed)
        AS bus_speed_rows,

    (SELECT COUNT(*) FROM mob.plan_speed)
        AS plan_speed_rows,

    (SELECT MD5(STRING_AGG(
        MD5(TO_JSONB(p)::text),
        '' ORDER BY p.position_id
    ))
    FROM silver.position p)
        AS silver_fingerprint,

    (SELECT MD5(STRING_AGG(
        indexname || ':' || indexdef,
        '|' ORDER BY indexname
    ))
    FROM pg_indexes
    WHERE schemaname = 'silver'
      AND tablename = 'position'
      AND indexname <> 'idx_position_geom_utm_gist')
        AS original_index_fingerprint,

    (SELECT MD5(STRING_AGG(
        conname || ':' || pg_get_constraintdef(oid),
        '|' ORDER BY conname
    ))
    FROM pg_constraint
    WHERE conrelid = 'silver.position'::regclass)
        AS constraint_fingerprint;


CREATE TEMP TABLE state_before
ON COMMIT DROP AS

SELECT *
FROM deployment_state;


DO $$
BEGIN

    IF NOT EXISTS (
        SELECT 1
        FROM state_before
        WHERE raw_records = 365912
          AND clean_records = 358710
          AND rejected_records = 7202
          AND rejection_reasons = 11305
          AND trajectories = 19325
          AND zone_events = 42329
          AND bus_speed_rows = 19325
          AND plan_speed_rows = 57
    ) THEN
        RAISE EXCEPTION 'Unexpected source data state';
    END IF;

END $$;


-- Create only the approved GiST index

CREATE INDEX idx_position_geom_utm_gist
ON silver.position
USING gist (
    ST_Transform(geom, 32637)
);

ANALYZE silver.position;


-- Freeze the same entrance gate used in Q2-B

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


-- Verify actual spatial results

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


-- Verify the actual execution plan

CREATE TEMP TABLE deployment_plan (
    plan_json JSONB
) ON COMMIT DROP;

CREATE TEMP TABLE deployment_gate
ON COMMIT DROP AS

SELECT :'gate_hex'::text AS gate_hex;


DO $$
DECLARE
    gate_value TEXT;
    explain_result JSON;
    plan_doc JSONB;
    gist_used BOOLEAN;
BEGIN

    SELECT gate_hex
    INTO STRICT gate_value
    FROM deployment_gate;

    EXECUTE format(
        $query$

        EXPLAIN (ANALYZE, BUFFERS, FORMAT JSON)

        SELECT DISTINCT b_id

        FROM silver.position

        WHERE ST_DWithin(
            ST_Transform(geom, 32637),
            ST_GeomFromEWKB(decode(%L, 'hex')),
            200
        )

        ORDER BY b_id

        $query$,

        gate_value
    )
    INTO explain_result;

    plan_doc := explain_result::jsonb;

    INSERT INTO deployment_plan
    VALUES (plan_doc);

    WITH RECURSIVE nodes(node) AS (

        SELECT plan_doc->0->'Plan'

        UNION ALL

        SELECT child.node

        FROM nodes n

        CROSS JOIN LATERAL
            jsonb_array_elements(
                COALESCE(
                    n.node->'Plans',
                    '[]'::jsonb
                )
            ) AS child(node)
    )

    SELECT EXISTS (
        SELECT 1
        FROM nodes
        WHERE node->>'Index Name'
            = 'idx_position_geom_utm_gist'
    )
    INTO gist_used;

    IF NOT gist_used THEN
        RAISE EXCEPTION
            'Spatial query did not use the GiST index';
    END IF;

    IF (
        plan_doc->0->'Plan'->>'Actual Rows'
    )::bigint <> 1299 THEN
        RAISE EXCEPTION 'Unexpected query result';
    END IF;

    RAISE NOTICE 'GiST Execution Plan: PASSED';

END $$;


-- Validate original B-tree usage

EXPLAIN (ANALYZE, BUFFERS)

SELECT *
FROM silver.position

WHERE b_id = 100027
  AND run_no = 3
  AND run_window_start = 1795966422566

ORDER BY sim_ts;


-- Final verification before commit

DO $$
BEGIN

    IF NOT EXISTS (
        SELECT 1
        FROM spatial_verification
        WHERE matching_reports = 17384
          AND matching_buses = 1299
    ) THEN
        RAISE EXCEPTION 'Spatial result mismatch';
    END IF;

    IF (
        SELECT COUNT(*)
        FROM pg_index
        WHERE indrelid = 'silver.position'::regclass
          AND indisvalid
          AND indisready
    ) <> 4 THEN
        RAISE EXCEPTION 'Final index count mismatch';
    END IF;

    IF EXISTS (

        SELECT * FROM state_before

        EXCEPT

        SELECT * FROM deployment_state

    ) OR EXISTS (

        SELECT * FROM deployment_state

        EXCEPT

        SELECT * FROM state_before

    ) THEN

        RAISE EXCEPTION
            'Data, constraint or original index mismatch';

    END IF;

END $$;


SELECT
    'Spatial Result Validation: PASSED'
        AS verification

UNION ALL SELECT
    'Four Valid Indexes: PASSED'

UNION ALL SELECT
    'Silver Data Fingerprint: PASSED'

UNION ALL SELECT
    'Original Index Preservation: PASSED'

UNION ALL SELECT
    'Constraint Preservation: PASSED'

UNION ALL SELECT
    'Record Count Preservation: PASSED';


-- Final spatial query results

SELECT *
FROM spatial_verification;


-- Preserve the actual execution plan

SELECT jsonb_pretty(plan_json)
FROM deployment_plan;


-- Final data state

SELECT
    raw_records,
    clean_records,
    rejected_records,
    rejection_reasons,
    trajectories,
    zone_events,
    bus_speed_rows,
    plan_speed_rows

FROM deployment_state;


-- Final index inventory

SELECT
    indexname,
    indexdef,

    pg_size_pretty(
        pg_relation_size(
            format(
                '%I.%I',
                schemaname,
                indexname
            )::regclass
        )
    ) AS index_size

FROM pg_indexes

WHERE schemaname = 'silver'
  AND tablename = 'position'

ORDER BY indexname;


SELECT
    pg_size_pretty(
        pg_indexes_size('silver.position')
    ) AS total_index_size;


COMMIT;

