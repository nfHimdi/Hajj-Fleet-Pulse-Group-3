DO $$
BEGIN
    IF current_database() <> 'transit_test_141' THEN
        RAISE EXCEPTION 'Wrong test database';
    END IF;

    IF (SELECT COUNT(*) FROM raw.position) <> 9 THEN
        RAISE EXCEPTION 'Unexpected test data';
    END IF;

    IF to_regnamespace('ref_norm') IS NOT NULL
       OR to_regnamespace('silver') IS NOT NULL
       OR to_regnamespace('dq') IS NOT NULL THEN
        RAISE EXCEPTION 'Test schemas already exist';
    END IF;
END $$;

CREATE EXTENSION IF NOT EXISTS postgis;
-- Hajj Fleet Pulse | Group 3
-- Candidate 3NF reference schema. Run in the isolated test database first.
-- Existing ref.* source tables and raw.* ingestion tables remain untouched.
-- A separate migration will populate and validate these tables.
\set ON_ERROR_STOP on
BEGIN;

CREATE SCHEMA ref_norm;

CREATE TABLE ref_norm.company (
    company_id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    company_name text NOT NULL UNIQUE CHECK (btrim(company_name) <> '')
);

CREATE TABLE ref_norm.office (
    office_id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    company_id bigint NOT NULL REFERENCES ref_norm.company(company_id),
    office_number text NOT NULL CHECK (btrim(office_number) <> ''),
    UNIQUE (company_id, office_number)
);

-- Candidate business rule: a carrier code identifies one service company.
-- The population script must reject conflicting source rows, not pick one.
CREATE TABLE ref_norm.carrier (
    carrier_code text PRIMARY KEY CHECK (btrim(carrier_code) <> ''),
    carrier_name_en text NOT NULL CHECK (btrim(carrier_name_en) <> ''),
    company_id bigint NOT NULL REFERENCES ref_norm.company(company_id)
);

CREATE TABLE ref_norm.bus (
    bus_id bigint PRIMARY KEY,
    carrier_code text NOT NULL REFERENCES ref_norm.carrier(carrier_code),
    plate text NOT NULL UNIQUE CHECK (btrim(plate) <> ''),
    category text,
    seats integer CHECK (seats > 0)
);

CREATE TABLE ref_norm.plan_type (
    plan_type_id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    plan_type_name text NOT NULL UNIQUE CHECK (btrim(plan_type_name) <> '')
);

CREATE TABLE ref_norm.transport_type (
    transport_type_id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    transport_type_name text NOT NULL UNIQUE CHECK (btrim(transport_type_name) <> '')
);

CREATE TABLE ref_norm.plan (
    plan_id uuid PRIMARY KEY,
    office_id bigint NOT NULL REFERENCES ref_norm.office(office_id),
    plan_type_id bigint NOT NULL REFERENCES ref_norm.plan_type(plan_type_id),
    transport_type_id bigint REFERENCES ref_norm.transport_type(transport_type_id),
    period text,
    number_of_buses integer CHECK (number_of_buses >= 0),
    allocated_haj integer CHECK (allocated_haj >= 0),
    timing_start_at time,
    timing_start_at_hijri integer CHECK (timing_start_at_hijri BETWEEN 1 AND 30),
    timing_end_at time,
    timing_end_at_hijri integer CHECK (timing_end_at_hijri BETWEEN 1 AND 30),
    path_geom geometry(LineString, 4326),
    internal_path geometry(LineString, 4326),
    updated_at timestamp
);

-- Source geometries are deduplicated by ST_Equals during population.
-- Do not assume that different source names imply different geometry.
CREATE TABLE ref_norm.zone_geometry (
    geometry_id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    geom geometry(Geometry, 4326) NOT NULL,
    CHECK (ST_GeometryType(geom) IN ('ST_Point', 'ST_Polygon', 'ST_MultiPolygon')),
    CHECK (NOT ST_IsEmpty(geom) AND ST_IsValid(geom))
);

-- A zone is an operational geometry plus an optional explicit source key point.
-- geom_utm is a materialized, derived analytical shape (not a source geometry).
-- Population must ensure explicit key points are points and covered by geom_utm.
CREATE TABLE ref_norm.zone (
    zone_id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    geometry_id bigint NOT NULL REFERENCES ref_norm.zone_geometry(geometry_id),
    key_point_id bigint REFERENCES ref_norm.zone_geometry(geometry_id),
    geom_utm geometry(Geometry, 32637) NOT NULL,
    UNIQUE NULLS NOT DISTINCT (geometry_id, key_point_id),
    CHECK (ST_GeometryType(geom_utm) IN ('ST_Point', 'ST_Polygon', 'ST_MultiPolygon')),
    CHECK (NOT ST_IsEmpty(geom_utm) AND ST_IsValid(geom_utm))
);

-- Keep all plan-role slots, even when a source geometry is missing.
-- Names are original labels for a particular plan-role association.
CREATE TABLE ref_norm.plan_zone (
    plan_id uuid NOT NULL REFERENCES ref_norm.plan(plan_id),
    role text NOT NULL CHECK (role IN ('get_parking', 'set_parking', 'pickup', 'entrance', 'dropoff')),
    zone_id bigint REFERENCES ref_norm.zone(zone_id),
    source_zone_name text,
    PRIMARY KEY (plan_id, role)
);

CREATE TABLE ref_norm.bus_plan (
    b_id bigint PRIMARY KEY REFERENCES ref_norm.bus(bus_id),
    plan_id uuid NOT NULL REFERENCES ref_norm.plan(plan_id),
    synthetic boolean NOT NULL
);

CREATE INDEX idx_norm_office_company ON ref_norm.office(company_id);
CREATE INDEX idx_norm_carrier_company ON ref_norm.carrier(company_id);
CREATE INDEX idx_norm_bus_carrier ON ref_norm.bus(carrier_code);
CREATE INDEX idx_norm_plan_office ON ref_norm.plan(office_id);
CREATE INDEX idx_norm_plan_type ON ref_norm.plan(plan_type_id);
CREATE INDEX idx_norm_plan_transport ON ref_norm.plan(transport_type_id);
CREATE INDEX idx_norm_bus_plan_plan ON ref_norm.bus_plan(plan_id);
CREATE INDEX idx_norm_plan_zone_zone ON ref_norm.plan_zone(zone_id);
CREATE INDEX idx_norm_zone_key_point ON ref_norm.zone(key_point_id);
CREATE INDEX idx_norm_zone_source_geom ON ref_norm.zone_geometry USING gist (geom);
CREATE INDEX idx_norm_zone_utm ON ref_norm.zone USING gist (geom_utm);

COMMIT;

BEGIN;

CREATE SCHEMA IF NOT EXISTS silver;
CREATE SCHEMA IF NOT EXISTS dq;

-- 01. Accepted GPS positions

CREATE TABLE silver.position (
    position_id BIGINT PRIMARY KEY
        REFERENCES raw.position(position_id),

    b_id BIGINT NOT NULL
        REFERENCES ref_norm.bus(bus_id),

    run_no INTEGER NOT NULL,
    run_window_start BIGINT NOT NULL,

    st BIGINT NOT NULL,
    dt BIGINT NOT NULL,

    speed_factor DOUBLE PRECISION NOT NULL
        CHECK (
            speed_factor > 0
            AND speed_factor < 'Infinity'::float8
        ),

    sim_ts TIMESTAMPTZ NOT NULL,

    geom geometry(Point, 4326) NOT NULL,

    sp REAL NOT NULL
        CHECK (
            sp >= 0
            AND sp < 'Infinity'::real
        ),

    ang SMALLINT NOT NULL
        CHECK (ang BETWEEN 0 AND 359),

    cleaned_at TIMESTAMPTZ NOT NULL
        DEFAULT NOW(),

    CONSTRAINT silver_valid_device_time
        CHECK (
            dt >= run_window_start
            AND dt <= st
        ),

    CONSTRAINT silver_valid_coordinates
        CHECK (
            NOT ST_IsEmpty(geom)
            AND ST_X(geom) BETWEEN -180 AND 180
            AND ST_Y(geom) BETWEEN -90 AND 90
            AND NOT (
                ST_X(geom) = 0
                AND ST_Y(geom) = 0
            )
        ),

    CONSTRAINT silver_unique_device_time
        UNIQUE (
            run_no,
            run_window_start,
            b_id,
            dt
        ),

    CONSTRAINT silver_unique_sim_time
        UNIQUE (
            run_no,
            run_window_start,
            b_id,
            sim_ts
        )
);

-- 02. Rejected GPS positions

CREATE TABLE dq.rejected_position (
    position_id BIGINT NOT NULL
        REFERENCES raw.position(position_id),

    reason TEXT NOT NULL
        CHECK (BTRIM(reason) <> ''),

    rejected_at TIMESTAMPTZ NOT NULL
        DEFAULT NOW(),

    PRIMARY KEY (position_id, reason)
);

COMMIT;

INSERT INTO ref_norm.company (company_name)
VALUES ('Synthetic Test Company');

INSERT INTO ref_norm.carrier
    (carrier_code, carrier_name_en, company_id)
SELECT 'TEST', 'Synthetic Carrier', company_id
FROM ref_norm.company;

INSERT INTO ref_norm.bus
    (bus_id, carrier_code, plate, seats)
SELECT DISTINCT b_id, 'TEST', 'TEST-' || b_id, 49
FROM raw.position;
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
