BEGIN TRANSACTION READ ONLY;

DO $$
BEGIN
    IF current_database() <> 'transit_test_141' THEN
        RAISE EXCEPTION 'Wrong database';
    END IF;

    -- T01: Record classification
    IF (SELECT COUNT(*) FROM raw.position) <> 9
       OR (SELECT COUNT(*) FROM silver.position) <> 3
       OR (SELECT COUNT(DISTINCT position_id)
           FROM dq.rejected_position) <> 6
       OR (SELECT COUNT(*) FROM dq.rejected_position) <> 11 THEN
        RAISE EXCEPTION 'Classification mismatch';
    END IF;

    RAISE NOTICE 'T01 - Record classification: PASS';

    -- T02: Exact accepted records and simulated times
    IF EXISTS (
        WITH expected(b_id, sim_ms) AS (
            VALUES
                (102::bigint, 600000::numeric),
                (103::bigint, 200000::numeric),
                (106::bigint, 500000::numeric)
        ),
        actual AS (
            SELECT b_id,
                   ROUND(EXTRACT(EPOCH FROM sim_ts) * 1000)
                       AS sim_ms
            FROM silver.position
        )
        SELECT 1
        FROM expected e
        FULL JOIN actual a USING (b_id, sim_ms)
        WHERE e.b_id IS NULL OR a.b_id IS NULL
    ) THEN
        RAISE EXCEPTION 'Expected simulated times mismatch';
    END IF;

    RAISE NOTICE 'T02 - Expected simulated times: PASS';

    -- T03: Instructor formula
    IF EXISTS (
        SELECT 1
        FROM silver.position
        WHERE ABS(
            EXTRACT(EPOCH FROM sim_ts) * 1000 -
            (run_window_start::numeric +
            (dt::numeric - run_window_start) *
            speed_factor::numeric)
        ) > 0.001
    ) THEN
        RAISE EXCEPTION 'Formula mismatch';
    END IF;

    RAISE NOTICE 'T03 - Simulated time formula: PASS';

    -- T04: Exact rejection reasons
    IF EXISTS (
        WITH expected(b_id, reason) AS (
            VALUES
                (101::bigint, 'LATE_ARRIVAL'),
                (104, 'INVALID_RUN_METADATA'),
                (104, 'INVALID_SIMULATED_TIME'),
                (105, 'INVALID_RUN_METADATA'),
                (105, 'INVALID_SIMULATED_TIME'),
                (105, 'MISSING_FIELDS'),
                (201, 'DEVICE_TIME_BEFORE_RUN'),
                (201, 'INVALID_SIMULATED_TIME'),
                (201, 'LATE_ARRIVAL'),
                (202, 'FUTURE_DEVICE_TIME'),
                (999, 'MISSING_FIELDS')
        ),
        actual AS (
            SELECT p.b_id, r.reason
            FROM dq.rejected_position r
            JOIN raw.position p USING (position_id)
        )
        SELECT 1
        FROM expected e
        FULL JOIN actual a USING (b_id, reason)
        WHERE e.b_id IS NULL OR a.b_id IS NULL
    ) THEN
        RAISE EXCEPTION 'Rejection reasons mismatch';
    END IF;

    RAISE NOTICE 'T04 - Exact rejection reasons: PASS';

    -- T05: Exclusive and complete classification
    IF EXISTS (
        SELECT 1
        FROM raw.position p
        WHERE
            (EXISTS (
                SELECT 1 FROM silver.position s
                WHERE s.position_id = p.position_id
            ))
            =
            (EXISTS (
                SELECT 1 FROM dq.rejected_position r
                WHERE r.position_id = p.position_id
            ))
    ) THEN
        RAISE EXCEPTION 'Classification overlap or missing record';
    END IF;

    RAISE NOTICE 'T05 - Exclusive classification: PASS';

END $$;

SELECT b_id, run_no, run_window_start, dt, speed_factor,
       ROUND(EXTRACT(EPOCH FROM sim_ts) * 1000) AS sim_ms
FROM silver.position
ORDER BY b_id;

SELECT 'TESTS PASSED: 5/5' AS result;

ROLLBACK;
