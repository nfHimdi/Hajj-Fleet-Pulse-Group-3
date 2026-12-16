BEGIN;

CREATE TABLE IF NOT EXISTS ref.bus_plan (
    b_id BIGINT PRIMARY KEY
        REFERENCES ref.buses(bus_id),
    plan_id UUID NOT NULL
        REFERENCES ref.plans(plan_id),
    synthetic BOOLEAN NOT NULL
);

CREATE INDEX IF NOT EXISTS idx_bus_plan_plan_id
    ON ref.bus_plan(plan_id);

COMMIT;
