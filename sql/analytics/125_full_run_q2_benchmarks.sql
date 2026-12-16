BEGIN;

SET LOCAL jit = off;
SET LOCAL statement_timeout = 0;

LOCK TABLE silver.position IN ACCESS EXCLUSIVE MODE;

DO $$
BEGIN
    IF current_database() <> 'transit_local_full' THEN
        RAISE EXCEPTION 'Wrong database';
    END IF;

    IF (SELECT COUNT(*) FROM silver.position) <> 149167 THEN
        RAISE EXCEPTION 'Unexpected source records';
    END IF;
END $$;

SELECT indexname, indexdef
FROM pg_indexes
WHERE schemaname = 'silver'
  AND tablename = 'position';

ALTER TABLE silver.position
    DROP CONSTRAINT position_pkey,
    DROP CONSTRAINT silver_unique_device_time,
    DROP CONSTRAINT silver_unique_sim_time;

DO $$
BEGIN
    IF EXISTS (
        SELECT 1 FROM pg_indexes
        WHERE schemaname = 'silver'
          AND tablename = 'position'
    ) THEN
        RAISE EXCEPTION 'Zero-index baseline failed';
    END IF;

    RAISE NOTICE 'Zero-Index Baseline: PASSED';
END $$;

CREATE TEMP TABLE benchmark_results (
    query_name text,
    phase text,
    trial integer,
    execution_ms numeric,
    shared_hit bigint,
    shared_read bigint,
    result_rows bigint,
    execution_plan text
);

CREATE TEMP TABLE benchmark_indexes (
    query_name text,
    index_name text,
    build_ms numeric,
    size_bytes bigint
);

DO $$
DECLARE
    target_bus record;
    target_gate record;
    spec record;
    phase_name text;
    trial_no integer;
    plan_json jsonb;
    plan_text text;
    started timestamptz;
    baseline_count bigint;
    baseline_hash text;
    result_count bigint;
    result_hash text;
BEGIN
    SELECT run_no, run_window_start, b_id
    INTO STRICT target_bus
    FROM silver.position
    GROUP BY run_no, run_window_start, b_id
    ORDER BY COUNT(*) DESC,
             run_no, run_window_start, b_id
    LIMIT 1;

    SELECT plan_id,
           ST_Transform(entrance_point_geom, 32637) AS geom
    INTO STRICT target_gate
    FROM ref.plans
    WHERE entrance_point_geom IS NOT NULL
      AND NOT ST_IsEmpty(entrance_point_geom)
    ORDER BY plan_id
    LIMIT 1;

    RAISE NOTICE 'Selected Bus: %', target_bus.b_id;
    RAISE NOTICE 'Selected Run: %', target_bus.run_no;
    RAISE NOTICE 'Selected Window: %', target_bus.run_window_start;
    RAISE NOTICE 'Selected Gate Plan: %', target_gate.plan_id;
    RAISE NOTICE 'Selected Gate: %', ST_AsEWKT(target_gate.geom);

    FOR spec IN
        SELECT * FROM (
            VALUES
            (
                'Q2-A',
                'idx_full_q2a',
                format(
                    'SELECT * FROM silver.position
                     WHERE run_no = %L
                       AND run_window_start = %L
                       AND b_id = %L
                     ORDER BY sim_ts',
                    target_bus.run_no,
                    target_bus.run_window_start,
                    target_bus.b_id
                ),
                'CREATE INDEX idx_full_q2a
                 ON silver.position
                 (run_no, run_window_start, b_id, sim_ts)'
            ),
            (
                'Q2-B',
                'idx_full_q2b',
                format(
                    'SELECT DISTINCT b_id
                     FROM silver.position
                     WHERE ST_DWithin(
                         ST_Transform(geom, 32637),
                         %L::geometry, 200
                     )',
                    ST_AsEWKT(target_gate.geom)
                ),
                'CREATE INDEX idx_full_q2b
                 ON silver.position USING gist
                 (ST_Transform(geom, 32637))'
            ),
            (
                'Q2-C',
                'idx_full_q2c',
                'SELECT b_id, COUNT(*) AS reports
                 FROM silver.position
                 WHERE sp > 5
                 GROUP BY b_id',
                'CREATE INDEX idx_full_q2c
                 ON silver.position (sp)'
            )
        ) AS q(name, idx, query_sql, index_sql)
    LOOP
        RAISE NOTICE 'Starting %', spec.name;

        FOREACH phase_name IN ARRAY ARRAY['BEFORE','AFTER']
        LOOP
            IF phase_name = 'AFTER' THEN
                started := clock_timestamp();

                EXECUTE spec.index_sql;

                INSERT INTO benchmark_indexes
                VALUES (
                    spec.name,
                    spec.idx,
                    EXTRACT(EPOCH FROM
                        clock_timestamp() - started) * 1000,
                    pg_relation_size(
                        format('silver.%I', spec.idx)::regclass
                    )
                );

                ANALYZE silver.position;
            END IF;

            FOR trial_no IN 0..5 LOOP

                EXECUTE
                    'EXPLAIN (ANALYZE, BUFFERS, FORMAT JSON) '
                    || spec.query_sql
                INTO plan_json;

                WITH RECURSIVE nodes AS (
                    SELECT plan_json->0->'Plan' AS node,
                           ARRAY[0] AS path
                    UNION ALL
                    SELECT x.value,
                           nodes.path || x.ordinality::integer
                    FROM nodes
                    CROSS JOIN LATERAL jsonb_array_elements(
                        COALESCE(nodes.node->'Plans', '[]'::jsonb)
                    ) WITH ORDINALITY AS x(value, ordinality)
                )
                SELECT string_agg(
                    (node->>'Node Type') ||
                    COALESCE(
                        ' [' || (node->>'Index Name') || ']',
                        ''
                    ),
                    ' -> ' ORDER BY path
                )
                INTO plan_text
                FROM nodes;

                INSERT INTO benchmark_results
                VALUES (
                    spec.name,
                    phase_name,
                    trial_no,
                    (plan_json->0->>'Execution Time')::numeric,
                    (plan_json->0->'Plan'->>'Shared Hit Blocks')::bigint,
                    (plan_json->0->'Plan'->>'Shared Read Blocks')::bigint,
                    (plan_json->0->'Plan'->>'Actual Rows')::bigint,
                    plan_text
                );
            END LOOP;

            EXECUTE format(
                'SELECT COUNT(*),
                        md5(COALESCE(string_agg(
                            to_jsonb(x)::text, chr(10)
                            ORDER BY to_jsonb(x)::text
                        ), ''''))
                 FROM (%s) x',
                spec.query_sql
            )
            INTO result_count, result_hash;

            IF phase_name = 'BEFORE' THEN
                baseline_count := result_count;
                baseline_hash := result_hash;
            ELSE
                IF result_count IS DISTINCT FROM baseline_count
                   OR result_hash IS DISTINCT FROM baseline_hash THEN
                    RAISE EXCEPTION
                        'Query result mismatch: %', spec.name;
                END IF;
            END IF;
        END LOOP;

        EXECUTE format('DROP INDEX silver.%I', spec.idx);

        RAISE NOTICE '% Result Equivalence: PASSED', spec.name;
    END LOOP;
END $$;

\echo === ALL BENCHMARK TRIALS ===

SELECT query_name, phase,
       CASE WHEN trial = 0 THEN 'WARMUP'
            ELSE trial::text END AS trial,
       execution_ms, shared_hit, shared_read, result_rows
FROM benchmark_results
ORDER BY query_name,
         CASE WHEN phase = 'BEFORE' THEN 0 ELSE 1 END,
         trial;

\echo === EXECUTION PLANS ===

SELECT query_name, phase, execution_plan,
       COUNT(*) AS measured_trials
FROM benchmark_results
WHERE trial > 0
GROUP BY query_name, phase, execution_plan
ORDER BY query_name, phase DESC;

\echo === MEDIAN PERFORMANCE ===

SELECT query_name, phase,
       COUNT(*) AS trials,
       ROUND(percentile_cont(0.5)
           WITHIN GROUP (ORDER BY execution_ms)::numeric, 3)
           AS median_ms,
       percentile_cont(0.5)
           WITHIN GROUP (ORDER BY shared_hit) AS median_hit,
       percentile_cont(0.5)
           WITHIN GROUP (ORDER BY shared_read) AS median_read
FROM benchmark_results
WHERE trial > 0
GROUP BY query_name, phase
ORDER BY query_name, phase DESC;

\echo === INDEX BUILD COST ===

SELECT query_name, index_name,
       ROUND(build_ms, 3) AS build_ms,
       size_bytes,
       pg_size_pretty(size_bytes) AS index_size
FROM benchmark_indexes
ORDER BY query_name;

\echo === FINAL PERFORMANCE COMPARISON ===

WITH medians AS (
    SELECT query_name, phase,
           percentile_cont(0.5)
               WITHIN GROUP (ORDER BY execution_ms)::numeric AS ms
    FROM benchmark_results
    WHERE trial > 0
    GROUP BY query_name, phase
)
SELECT b.query_name,
       ROUND(b.ms, 3) AS before_ms,
       ROUND(a.ms, 3) AS after_ms,
       ROUND(b.ms / NULLIF(a.ms, 0), 2) AS speedup_x,
       ROUND(
           100 * (b.ms - a.ms) / NULLIF(b.ms, 0), 3
       ) AS time_reduction_pct
FROM medians b
JOIN medians a USING (query_name)
WHERE b.phase = 'BEFORE'
  AND a.phase = 'AFTER'
ORDER BY b.query_name;

DO $$
BEGIN
    IF (SELECT COUNT(*) FROM benchmark_results) <> 36
       OR (SELECT COUNT(*) FROM benchmark_results
           WHERE trial > 0) <> 30
       OR (SELECT COUNT(*) FROM benchmark_indexes) <> 3
    THEN
        RAISE EXCEPTION 'Incomplete benchmark measurements';
    END IF;

    RAISE NOTICE 'Benchmark Trial Counts: PASSED';
END $$;

ROLLBACK;

\echo === RESTORED DATABASE STATE ===

SELECT indexname, indexdef
FROM pg_indexes
WHERE schemaname = 'silver'
  AND tablename = 'position';

SELECT COUNT(*) AS restored_records
FROM silver.position;
