BEGIN;

SET LOCAL TIME ZONE 'UTC';

LOCK TABLE raw.position, raw.sim_status, ref_norm.bus
IN SHARE MODE;

LOCK TABLE silver.position, dq.rejected_position
IN SHARE ROW EXCLUSIVE MODE;

DO $$
BEGIN
    IF EXISTS (SELECT 1 FROM silver.position)
       OR EXISTS (SELECT 1 FROM dq.rejected_position)
    THEN
        RAISE EXCEPTION 'Cleaning targets must be empty';
    END IF;
END $$;

-- 01. Validated simulator metadata

CREATE TEMP TABLE cleaning_stage
ON COMMIT DROP AS

WITH settings AS (
    SELECT
        500::numeric AS normal_delay,
        5500::numeric AS max_delay,
        10000::numeric AS min_skew,
        1000::numeric AS skew_tolerance,
        0.90::numeric AS min_support,
        5 AS min_samples
),

run_metadata AS (
    SELECT
        run_no,
        window_start,
        CASE
            WHEN COUNT(speed_factor) = COUNT(*)
             AND MIN(speed_factor) = MAX(speed_factor)
             AND MIN(speed_factor) > 0
             AND MAX(speed_factor) < 'Infinity'::float8
            THEN MIN(speed_factor)
        END AS speed_factor
    FROM raw.sim_status
    GROUP BY run_no, window_start
),

-- 02. Basic quality rules

base AS (
    SELECT
        p.position_id,
        p.b_id,
        p.run_no,
        p.run_window_start,
        p.st,
        p.dt,
        p.lt,
        p.ln,
        p.sp,
        p.ang,
        p.payload,
        m.speed_factor,

        p.st::numeric - p.dt::numeric AS delay_ms,

        b.bus_id IS NOT NULL AS known_bus,

        ARRAY_REMOVE(ARRAY[

            CASE WHEN p.b_id IS NULL
                   OR p.st IS NULL
                   OR p.dt IS NULL
                   OR p.lt IS NULL
                   OR p.ln IS NULL
                   OR p.sp IS NULL
                   OR p.ang IS NULL
                THEN 'MISSING_FIELDS' END,

            CASE WHEN p.lt NOT BETWEEN -90 AND 90
                   OR p.ln NOT BETWEEN -180 AND 180
                THEN 'INVALID_COORDINATES' END,

            CASE WHEN p.lt = 0 AND p.ln = 0
                THEN 'ZERO_ISLAND' END,

            CASE WHEN p.b_id IS NOT NULL
                   AND b.bus_id IS NULL
                THEN 'UNKNOWN_BUS' END,

            CASE WHEN p.sp < 0
                   OR p.sp >= 'Infinity'::real
                THEN 'INVALID_SPEED' END,

            CASE WHEN p.ang NOT BETWEEN 0 AND 359
                THEN 'INVALID_HEADING' END,

            CASE WHEN p.run_no IS NULL
                   OR p.run_window_start IS NULL
                   OR m.speed_factor IS NULL
                THEN 'INVALID_RUN_METADATA' END,

            CASE WHEN p.dt < p.run_window_start
                THEN 'DEVICE_TIME_BEFORE_RUN' END,

            CASE WHEN p.dt > p.st
                THEN 'FUTURE_DEVICE_TIME' END

        ], NULL::text) AS basic_reasons

    FROM raw.position p
    LEFT JOIN ref_norm.bus b
        ON b.bus_id = p.b_id
    LEFT JOIN run_metadata m
        ON m.run_no = p.run_no
       AND m.window_start = p.run_window_start
),

-- 03. Exact duplicate detection

ranked AS (
    SELECT *,
        ROW_NUMBER() OVER (
            PARTITION BY
                run_no, run_window_start, payload
            ORDER BY position_id
        ) AS exact_rank
    FROM base
),

-- 04. Estimate persistent clock offsets

bus_medians AS (
    SELECT
        run_no,
        run_window_start,
        b_id,
        COUNT(*) AS samples,
        percentile_disc(0.50)
            WITHIN GROUP (ORDER BY delay_ms)
            AS median_delay
    FROM ranked
    WHERE exact_rank = 1
      AND known_bus
      AND delay_ms IS NOT NULL
      AND run_no IS NOT NULL
      AND run_window_start IS NOT NULL
    GROUP BY run_no, run_window_start, b_id
),

clock_offsets AS (
    SELECT
        m.run_no,
        m.run_window_start,
        m.b_id,
        cfg.normal_delay - m.median_delay
            AS offset_ms
    FROM bus_medians m
    JOIN ranked r
        ON r.run_no = m.run_no
       AND r.run_window_start = m.run_window_start
       AND r.b_id = m.b_id
    CROSS JOIN settings cfg
    WHERE r.exact_rank = 1
      AND r.delay_ms IS NOT NULL
      AND m.samples >= cfg.min_samples
      AND ABS(m.median_delay - cfg.normal_delay)
          >= cfg.min_skew
    GROUP BY
        m.run_no,
        m.run_window_start,
        m.b_id,
        m.median_delay,
        m.samples,
        cfg.normal_delay,
        cfg.skew_tolerance,
        cfg.min_support
    HAVING COUNT(*) FILTER (
        WHERE ABS(r.delay_ms - m.median_delay)
              <= cfg.skew_tolerance
    ) >= cfg.min_support * m.samples
),

-- 05. Arrival order analysis

ordered AS (
    SELECT
        r.*,
        c.offset_ms,

        MAX(r.dt) FILTER (
            WHERE r.exact_rank = 1
              AND r.known_bus
              AND r.dt <= r.st
              AND r.dt >= r.run_window_start
        ) OVER (
            PARTITION BY
                r.run_no, r.run_window_start, r.b_id
            ORDER BY r.position_id
            ROWS BETWEEN UNBOUNDED PRECEDING
                     AND 1 PRECEDING
        ) AS previous_max_dt

    FROM ranked r
    LEFT JOIN clock_offsets c
        ON c.run_no = r.run_no
       AND c.run_window_start = r.run_window_start
       AND c.b_id = r.b_id
),

-- 06. Temporal rejection rules

flagged AS (
    SELECT
        o.*,

        basic_reasons || ARRAY_REMOVE(ARRAY[

            CASE WHEN exact_rank > 1
                THEN 'EXACT_DUPLICATE' END,

            CASE WHEN offset_ms IS NOT NULL
                THEN 'CLOCK_SKEW' END,

            CASE WHEN delay_ms
                     + COALESCE(offset_ms, 0)
                     > cfg.max_delay
                THEN 'LATE_ARRIVAL' END,

            CASE WHEN exact_rank = 1
                   AND known_bus
                   AND offset_ms IS NULL
                   AND dt < previous_max_dt
                THEN 'OUT_OF_ORDER' END

        ], NULL::text) AS reasons,

        run_window_start::numeric
        + (dt::numeric - run_window_start)
          * speed_factor::numeric AS sim_ms

    FROM ordered o
    CROSS JOIN settings cfg
),

-- 07. Repeated device timestamps

timestamp_ranked AS (
    SELECT *,
        ROW_NUMBER() OVER (
            PARTITION BY
                run_no, run_window_start, b_id, dt
            ORDER BY CARDINALITY(reasons), position_id
        ) AS timestamp_rank
    FROM flagged
),

time_checked AS (
    SELECT *,

        reasons || ARRAY_REMOVE(ARRAY[

            CASE WHEN timestamp_rank > 1
                   AND b_id IS NOT NULL
                   AND dt IS NOT NULL
                   AND run_no IS NOT NULL
                   AND run_window_start IS NOT NULL
                THEN 'REPEATED_TIMESTAMP' END,

            CASE WHEN sim_ms IS NULL
                   OR sim_ms NOT BETWEEN
                       0 AND 253402300799999
                THEN 'INVALID_SIMULATED_TIME' END

        ], NULL::text) AS checked_reasons,

        CASE WHEN sim_ms BETWEEN 0 AND 253402300799999
             THEN TO_TIMESTAMP(
                 sim_ms::double precision / 1000.0
             )
        END AS sim_ts

    FROM timestamp_ranked
),

-- 08. Protect strictly increasing trajectory time

sim_ranked AS (
    SELECT *,
        ROW_NUMBER() OVER (
            PARTITION BY
                run_no, run_window_start, b_id, sim_ts
            ORDER BY
                CARDINALITY(checked_reasons),
                position_id
        ) AS sim_rank
    FROM time_checked
)

SELECT
    position_id,
    b_id,
    run_no,
    run_window_start,
    st,
    dt,
    lt,
    ln,
    sp,
    ang,
    speed_factor,
    sim_ts,

    checked_reasons || ARRAY_REMOVE(ARRAY[
        CASE WHEN sim_rank > 1
               AND sim_ts IS NOT NULL
               AND CARDINALITY(checked_reasons) = 0
            THEN 'REPEATED_SIMULATED_TIME' END
    ], NULL::text) AS final_reasons

FROM sim_ranked;


-- 09. Store rejection reasons

INSERT INTO dq.rejected_position (
    position_id,
    reason
)
SELECT
    s.position_id,
    r.reason
FROM cleaning_stage s
CROSS JOIN LATERAL
    UNNEST(s.final_reasons) AS r(reason);


-- 10. Store accepted positions

INSERT INTO silver.position (
    position_id,
    b_id,
    run_no,
    run_window_start,
    st,
    dt,
    speed_factor,
    sim_ts,
    geom,
    sp,
    ang
)
SELECT
    position_id,
    b_id,
    run_no,
    run_window_start,
    st,
    dt,
    speed_factor,
    sim_ts,
    ST_SetSRID(ST_MakePoint(ln, lt), 4326),
    sp,
    ang
FROM cleaning_stage
WHERE CARDINALITY(final_reasons) = 0;


-- 11. Validate complete and exclusive classification

DO $$
DECLARE
    raw_count BIGINT;
    accepted_count BIGINT;
    rejected_count BIGINT;
BEGIN
    SELECT COUNT(*) INTO raw_count
    FROM raw.position;

    SELECT COUNT(*) INTO accepted_count
    FROM silver.position;

    SELECT COUNT(DISTINCT position_id)
    INTO rejected_count
    FROM dq.rejected_position;

    IF EXISTS (
        SELECT 1
        FROM silver.position s
        JOIN dq.rejected_position r
            ON r.position_id = s.position_id
    ) THEN
        RAISE EXCEPTION 'Accepted/rejected overlap';
    END IF;

    IF raw_count <> accepted_count + rejected_count THEN
        RAISE EXCEPTION 'Classification count mismatch';
    END IF;

    RAISE NOTICE 'Exclusive classification: PASSED';
    RAISE NOTICE 'Record reconciliation: PASSED';
END $$;


-- 12. Rejection breakdown

SELECT
    reason,
    COUNT(*) AS affected_records
FROM dq.rejected_position
GROUP BY reason
ORDER BY affected_records DESC, reason;


-- 13. Cleaning summary

WITH totals AS (
    SELECT
        (SELECT COUNT(*) FROM raw.position)
            AS raw_records,

        (SELECT COUNT(*) FROM silver.position)
            AS accepted_records,

        (SELECT COUNT(DISTINCT position_id)
         FROM dq.rejected_position)
            AS rejected_records,

        (SELECT COUNT(*) FROM dq.rejected_position)
            AS rejection_reasons
)
SELECT *,
    raw_records - accepted_records - rejected_records
        AS reconciliation_difference,

    ROUND(
        100.0 * accepted_records /
        NULLIF(raw_records, 0), 3
    ) AS acceptance_pct

FROM totals;

COMMIT;
