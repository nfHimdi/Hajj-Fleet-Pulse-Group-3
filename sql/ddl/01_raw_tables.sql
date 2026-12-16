
-- ============================================================
-- HAJJ FLEET PULSE | GROUP 3
-- Umm Al-Qura University
-- CEN2901 - Data Engineering
-- Instructor: Dr. Thamir Qadah
-- Milestone 1: Data Ingestion
-- File: 01_raw_tables.sql
-- ============================================================

BEGIN;

CREATE SCHEMA IF NOT EXISTS raw;

-- 01. Raw GPS positions

CREATE TABLE IF NOT EXISTS raw.position (
    position_id BIGSERIAL PRIMARY KEY,
    b_id        BIGINT,
    st          BIGINT,
    dt          BIGINT,
    lt          DOUBLE PRECISION,
    ln          DOUBLE PRECISION,
    sp          REAL,
    ang         SMALLINT,
    run_no      INTEGER,
    payload     JSONB NOT NULL,
    ingested_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

-- 02. Simulator status history

CREATE TABLE IF NOT EXISTS raw.sim_status (
    status_id    BIGSERIAL PRIMARY KEY,
    run_no       INTEGER,
    window_start BIGINT,
    window_end   BIGINT,
    speed_factor DOUBLE PRECISION,
    active_buses INTEGER,
    run_buses    INTEGER,
    reports_sent BIGINT,
    running      BOOLEAN,
    finished     BOOLEAN,
    payload      JSONB NOT NULL,
    polled_at    TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

-- 03. Micro-batch loading audit

CREATE TABLE IF NOT EXISTS raw.load_audit (
    batch_id      BIGSERIAL PRIMARY KEY,
    batch_time    TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    rows_inserted INTEGER NOT NULL CHECK (rows_inserted > 0),
    first_st      BIGINT,
    last_st       BIGINT
);

COMMIT;

-- ============================================================
-- END OF FILE | GROUP 3
-- ============================================================
