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
