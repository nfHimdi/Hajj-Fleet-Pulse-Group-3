BEGIN;

SET LOCAL TIME ZONE 'UTC';
SET LOCAL lock_timeout = '5s';

LOCK TABLE silver.position
IN ACCESS EXCLUSIVE MODE;


-- 01. Verify the original indexes

SELECT indexname, indexdef
FROM pg_indexes
WHERE schemaname = 'silver'
  AND tablename = 'position'
ORDER BY indexname;

DO $$
BEGIN

    IF current_database() = 'transit' THEN
        RAISE EXCEPTION
            'Benchmark must not run on the main database';
    END IF;

    IF (
        SELECT COUNT(*)
        FROM pg_index
        WHERE indrelid = 'silver.position'::regclass
    ) <> 3 THEN
        RAISE EXCEPTION 'Unexpected existing indexes';
    END IF;

END $$;


-- 02. Remove existing indexes temporarily

ALTER TABLE silver.position
    DROP CONSTRAINT silver_unique_device_time,
    DROP CONSTRAINT silver_unique_sim_time,
    DROP CONSTRAINT position_pkey;

DO $$
BEGIN

    IF EXISTS (
        SELECT 1
        FROM pg_index
        WHERE indrelid = 'silver.position'::regclass
    ) THEN
        RAISE EXCEPTION 'Baseline still contains indexes';
    END IF;

    RAISE NOTICE 'Zero-Index Baseline: PASSED';

END $$;


-- 03. Benchmark result storage

CREATE TEMP TABLE benchmark_results (
    phase TEXT NOT NULL,
    trial INTEGER NOT NULL,
    execution_ms NUMERIC NOT NULL,
    shared_hit BIGINT NOT NULL,
    shared_read BIGINT NOT NULL,
    actual_rows BIGINT NOT NULL,
    plan_json JSONB NOT NULL,

    PRIMARY KEY (phase, trial)
) ON COMMIT DROP;


CREATE TEMP TABLE benchmark_index (
    index_name TEXT,
    build_ms NUMERIC,
    size_bytes BIGINT
) ON COMMIT DROP;


CREATE TEMP TABLE query_verification (
    phase TEXT,
    result_rows BIGINT,
    fingerprint TEXT
) ON COMMIT DROP;


-- 04. Execute the same query in both phases

DO $$
DECLARE

    query_sql CONSTANT TEXT := $query$

        SELECT *
        FROM silver.position

        WHERE b_id = 100027
          AND run_no = 3
          AND run_window_start = 1795966422566

        ORDER BY sim_ts

    $query$;

    phase_name TEXT;
    trial_no INTEGER;

    explain_result JSON;
    plan_doc JSONB;
    root_plan JSONB;

    started_at TIMESTAMPTZ;
    elapsed_ms NUMERIC;

    result_count BIGINT;
    result_hash TEXT;

BEGIN

    FOREACH phase_name IN ARRAY
        ARRAY['BEFORE', 'AFTER']
    LOOP

        -- Create the candidate only in AFTER phase

        IF phase_name = 'AFTER' THEN

            started_at := clock_timestamp();

            EXECUTE '
                CREATE INDEX idx_q2a_bus_run_time
                ON silver.position
                USING btree (
                    run_no,
                    run_window_start,
                    b_id,
                    sim_ts
                )
            ';

            elapsed_ms := EXTRACT(
                EPOCH FROM
                clock_timestamp()-started_at
            ) * 1000;

            INSERT INTO benchmark_index
            VALUES (
                'idx_q2a_bus_run_time',
                elapsed_ms,
                pg_relation_size(
                    'silver.idx_q2a_bus_run_time'
                )
            );

            IF (
                SELECT COUNT(*)
                FROM pg_index
                WHERE indrelid =
                    'silver.position'::regclass
            ) <> 1 THEN
                RAISE EXCEPTION
                    'Unexpected index configuration';
            END IF;

        END IF;


        -- Trial 0 is warm-up.
        -- Trials 1 through 5 are measured.

        FOR trial_no IN 0..5 LOOP

            EXECUTE
                'EXPLAIN (ANALYZE, BUFFERS, FORMAT JSON) '
                || query_sql

            INTO explain_result;

            plan_doc := explain_result::jsonb;
            root_plan := plan_doc->0->'Plan';

            INSERT INTO benchmark_results
            VALUES (
                phase_name,
                trial_no,

                (plan_doc->0->>'Execution Time')::numeric,

                COALESCE(
                    (root_plan->>'Shared Hit Blocks')::bigint,
                    0
                ),

                COALESCE(
                    (root_plan->>'Shared Read Blocks')::bigint,
                    0
                ),

                (root_plan->>'Actual Rows')::bigint,

                plan_doc
            );

        END LOOP;


        -- Verify query results after measured trials

        EXECUTE
            'SELECT COUNT(*),
                    MD5(COALESCE(
                        STRING_AGG(
                            MD5(TO_JSONB(q)::text),
                            '''' ORDER BY
                                q.sim_ts,
                                q.position_id
                        ),
                        ''''
                    ))
             FROM (' || query_sql || ') q'

        INTO result_count, result_hash;

        INSERT INTO query_verification
        VALUES (
            phase_name,
            result_count,
            result_hash
        );

    END LOOP;

END $$;


-- 05. Validate the benchmark

DO $$
BEGIN

    IF (SELECT COUNT(*) FROM benchmark_results)
        <> 12 THEN

        RAISE EXCEPTION
            'Expected 12 total executions';

    END IF;

    IF EXISTS (
        SELECT phase
        FROM benchmark_results
        GROUP BY phase

        HAVING COUNT(*) FILTER (
            WHERE trial = 0
        ) <> 1

        OR COUNT(*) FILTER (
            WHERE trial BETWEEN 1 AND 5
        ) <> 5
    ) THEN

        RAISE EXCEPTION
            'Invalid warm-up or trial count';

    END IF;

    IF EXISTS (
        SELECT 1
        FROM benchmark_results

        WHERE actual_rows <> 17
           OR execution_ms < 0
           OR shared_hit < 0
           OR shared_read < 0
    ) THEN

        RAISE EXCEPTION
            'Unexpected execution result';

    END IF;

    IF (
        SELECT COUNT(*)
        FROM query_verification
    ) <> 2

    OR (
        SELECT COUNT(DISTINCT fingerprint)
        FROM query_verification
    ) <> 1

    OR EXISTS (
        SELECT 1
        FROM query_verification
        WHERE result_rows <> 17
           OR fingerprint IS NULL
    ) THEN

        RAISE EXCEPTION
            'Before/after query results differ';

    END IF;

    RAISE NOTICE 'Warm-up and Trial Counts: PASSED';
    RAISE NOTICE 'Query Result Equivalence: PASSED';
    RAISE NOTICE 'Benchmark Measurement: PASSED';

END $$;


-- 06. Preserve every full execution plan

\pset format unaligned

SELECT
    phase,
    trial,
    plan_json::text AS explain_json

FROM benchmark_results

ORDER BY
    CASE phase
        WHEN 'BEFORE' THEN 1
        ELSE 2
    END,
    trial;

\pset format aligned


\echo === Q2-A RESULTS ===


-- 07. Individual execution measurements

SELECT
    phase,

    CASE
        WHEN trial = 0 THEN 'WARMUP'
        ELSE trial::text
    END AS trial,

    execution_ms,
    shared_hit,
    shared_read,
    actual_rows

FROM benchmark_results

ORDER BY
    CASE phase
        WHEN 'BEFORE' THEN 1
        ELSE 2
    END,
    trial;


-- 08. Actual execution plan nodes

WITH RECURSIVE plan_nodes AS (

    SELECT
        phase,
        trial,
        plan_json->0->'Plan' AS node,
        ARRAY[0]::bigint[] AS path

    FROM benchmark_results

    WHERE trial BETWEEN 1 AND 5

    UNION ALL

    SELECT
        p.phase,
        p.trial,
        c.node,
        p.path || c.ordinality

    FROM plan_nodes p

    CROSS JOIN LATERAL
        jsonb_array_elements(
            COALESCE(
                p.node->'Plans',
                '[]'::jsonb
            )
        )
        WITH ORDINALITY AS c(node, ordinality)
),

plan_shapes AS (

    SELECT
        phase,
        trial,

        STRING_AGG(
            (node->>'Node Type')
            ||
            CASE
                WHEN node ? 'Index Name'
                THEN ' [' || (node->>'Index Name') || ']'
                ELSE ''
            END,

            ' -> ' ORDER BY path
        ) AS execution_plan

    FROM plan_nodes

    GROUP BY phase, trial
)

SELECT
    phase,
    execution_plan,
    COUNT(*) AS measured_trials

FROM plan_shapes

GROUP BY phase, execution_plan

ORDER BY phase DESC, execution_plan;


-- 09. Median of five measured runs

SELECT
    phase,

    COUNT(*) AS trials,

    ROUND(
        percentile_disc(0.5)
        WITHIN GROUP (ORDER BY execution_ms),
        3
    ) AS median_ms,

    percentile_disc(0.5)
        WITHIN GROUP (ORDER BY shared_hit)
        AS median_shared_hit,

    percentile_disc(0.5)
        WITHIN GROUP (ORDER BY shared_read)
        AS median_shared_read,

    MIN(execution_ms) AS min_ms,
    MAX(execution_ms) AS max_ms

FROM benchmark_results

WHERE trial BETWEEN 1 AND 5

GROUP BY phase

ORDER BY phase DESC;


-- 10. Index build cost and storage

SELECT
    index_name,

    ROUND(build_ms, 3) AS build_ms,

    size_bytes,

    pg_size_pretty(size_bytes) AS index_size

FROM benchmark_index;


-- 11. Performance improvement

WITH medians AS (

    SELECT
        phase,

        percentile_disc(0.5)
            WITHIN GROUP (ORDER BY execution_ms)
            AS median_ms

    FROM benchmark_results

    WHERE trial BETWEEN 1 AND 5

    GROUP BY phase
)

SELECT
    b.median_ms AS before_ms,
    a.median_ms AS after_ms,

    ROUND(
        b.median_ms / NULLIF(a.median_ms, 0),
        2
    ) AS speedup_x,

    ROUND(
        100.0 * (b.median_ms-a.median_ms)
        / NULLIF(b.median_ms, 0),
        3
    ) AS time_reduction_pct

FROM medians b
CROSS JOIN medians a

WHERE b.phase = 'BEFORE'
  AND a.phase = 'AFTER';


SELECT *
FROM query_verification
ORDER BY phase DESC;


-- 12. Restore all original indexes and constraints

ROLLBACK;


-- 13. Verify restored database state

SELECT indexname, indexdef
FROM pg_indexes
WHERE schemaname = 'silver'
  AND tablename = 'position'
ORDER BY indexname;


SELECT
    COUNT(*) AS restored_records
FROM silver.position;

SELECT
    COUNT(*) AS restored_indexes
FROM pg_index
WHERE indrelid = 'silver.position'::regclass;

SELECT
    to_regclass(
        'silver.idx_q2a_bus_run_time'
    ) IS NULL AS temporary_index_removed;

