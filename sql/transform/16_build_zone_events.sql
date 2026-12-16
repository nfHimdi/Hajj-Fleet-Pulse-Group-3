BEGIN;

SET LOCAL TIME ZONE 'UTC';

LOCK TABLE
    silver.position,
    mob.bus_run,
    ref_norm.bus_plan,
    ref_norm.plan_zone,
    ref_norm.zone
IN SHARE MODE;


-- 01. Controlled temporal-spatial tests

DO $$
DECLARE
    p0 tgeompoint;
    p1 tgeompoint;
    pm tgeompoint;

    crossing tgeompoint;
    disconnected tgeompoint;

    buffered_zone geometry;

    periods tstzspan[];

    t0 timestamptz :=
        '2026-01-01 00:00:00+00';

BEGIN

    buffered_zone := ST_Buffer(
        ST_MakeEnvelope(
            500040, 2399990,
            500060, 2400010,
            32637
        ),
        30
    );

    p0 := tgeompoint(
        ST_SetSRID(
            ST_MakePoint(500000, 2400000),
            32637
        ),
        t0
    );

    p1 := tgeompoint(
        ST_SetSRID(
            ST_MakePoint(500100, 2400000),
            32637
        ),
        t0 + INTERVAL '100 seconds'
    );

    pm := tgeompoint(
        ST_SetSRID(
            ST_MakePoint(500050, 2400000),
            32637
        ),
        t0 + INTERVAL '50 seconds'
    );


    -- Test 1: Known zone crossing

    crossing := tgeompointSeq(
        ARRAY[p0, p1],
        'Linear', TRUE, TRUE
    );

    periods := spans(
        whenTrue(
            tIntersects(crossing, buffered_zone)
        )
    );

    IF cardinality(periods) IS DISTINCT FROM 1 THEN
        RAISE EXCEPTION 'Crossing period count failed';
    END IF;

    IF ABS(EXTRACT(EPOCH FROM
        lower(periods[1]) - t0
    )) IS NULL
    OR ABS(EXTRACT(EPOCH FROM
        lower(periods[1]) - t0
    ) - 10) > 0.001 THEN
        RAISE EXCEPTION 'Entry time validation failed';
    END IF;

    IF ABS(EXTRACT(EPOCH FROM
        upper(periods[1]) - t0
    ) - 90) > 0.001 THEN
        RAISE EXCEPTION 'Exit time validation failed';
    END IF;

    RAISE NOTICE 'Controlled Crossing: PASSED';
    RAISE NOTICE 'Expected Entry: 10 seconds';
    RAISE NOTICE 'Expected Exit: 90 seconds';
    RAISE NOTICE 'Expected Dwell: 80 seconds';


    -- Test 2: No interpolation across disconnected points

    disconnected := tgeompointSeqSet(
        ARRAY[
            tgeompointSeq(
                ARRAY[p0], 'Linear', TRUE, TRUE
            ),
            tgeompointSeq(
                ARRAY[p1], 'Linear', TRUE, TRUE
            )
        ]
    );

    periods := spans(
        whenTrue(
            tIntersects(
                disconnected,
                buffered_zone
            )
        )
    );

    IF COALESCE(cardinality(periods), 0) <> 0 THEN
        RAISE EXCEPTION 'False visit across gap';
    END IF;

    RAISE NOTICE 'Disconnected Gap Test: PASSED';


    -- Test 3: Singleton inside a zone

    periods := spans(
        whenTrue(
            tIntersects(pm, buffered_zone)
        )
    );

    IF cardinality(periods) IS DISTINCT FROM 1 THEN
        RAISE EXCEPTION 'Singleton visit missing';
    END IF;

    IF lower(periods[1])
        IS DISTINCT FROM upper(periods[1]) THEN
        RAISE EXCEPTION 'Singleton duration failed';
    END IF;

    RAISE NOTICE 'Singleton Zero-Dwell Test: PASSED';

END $$;


-- 02. Create the zone-event table

CREATE TABLE mob.zone_event (

    b_id bigint NOT NULL,

    run_no integer NOT NULL,

    run_window_start bigint NOT NULL,

    plan_id uuid NOT NULL,

    zone_id bigint NOT NULL
        REFERENCES ref_norm.zone(zone_id),

    role text NOT NULL,

    visit_no bigint NOT NULL
        CHECK (visit_no > 0),

    inside_period tstzspan NOT NULL,

    enter_ts timestamptz NOT NULL,

    exit_ts timestamptz NOT NULL,

    dwell_seconds numeric NOT NULL
        CHECK (dwell_seconds >= 0),

    start_on_boundary boolean NOT NULL,

    end_on_boundary boolean NOT NULL,

    PRIMARY KEY (
        run_no,
        run_window_start,
        b_id,
        role,
        visit_no
    ),

    FOREIGN KEY (
        run_no, run_window_start, b_id
    )
    REFERENCES mob.bus_run(
        run_no, run_window_start, b_id
    ),

    FOREIGN KEY (plan_id, role)
        REFERENCES ref_norm.plan_zone(plan_id, role),

    CHECK (enter_ts <= exit_ts),

    CHECK (enter_ts = lower(inside_period)),

    CHECK (exit_ts = upper(inside_period)),

    CHECK (
        dwell_seconds =
        EXTRACT(EPOCH FROM exit_ts-enter_ts)
    )
);


-- 03. Prepare buffered operational zones

CREATE TEMP TABLE buffered_zones
ON COMMIT DROP AS

SELECT
    zone_id,

    ST_Buffer(geom_utm, 30)
        AS buffered_geom

FROM ref_norm.zone;


-- 04. Prepare trajectory sequence boundaries

CREATE TEMP TABLE sequence_bounds
ON COMMIT DROP AS

SELECT
    b_id,
    run_no,
    run_window_start,
    trajectory_segment_no,

    MIN(sim_ts) AS first_ts,

    MAX(sim_ts) AS last_ts

FROM silver.trajectory_segment_point

GROUP BY 1, 2, 3, 4;


CREATE INDEX ON sequence_bounds (
    run_no, run_window_start, b_id
);

ANALYZE sequence_bounds;


-- 05. Extract actual zone visits

CREATE TEMP TABLE extracted_visits
ON COMMIT DROP AS

SELECT
    r.b_id,
    r.run_no,
    r.run_window_start,

    bp.plan_id,
    pz.zone_id,
    pz.role,

    v.visit_no,

    v.period AS inside_period,

    lower(v.period) AS enter_ts,

    upper(v.period) AS exit_ts,

    EXTRACT(
        EPOCH FROM
        upper(v.period)-lower(v.period)
    ) AS dwell_seconds

FROM mob.bus_run r

JOIN ref_norm.bus_plan bp
  ON bp.b_id = r.b_id

JOIN ref_norm.plan_zone pz
  ON pz.plan_id = bp.plan_id

JOIN buffered_zones z
  ON z.zone_id = pz.zone_id

CROSS JOIN LATERAL unnest(
    spans(
        whenTrue(
            tIntersects(
                r.traj,
                z.buffered_geom
            )
        )
    )
) WITH ORDINALITY AS v(period, visit_no)

WHERE eIntersects(
    r.traj,
    z.buffered_geom
);


-- 06. Store visits and identify sequence boundaries

INSERT INTO mob.zone_event (
    b_id,
    run_no,
    run_window_start,
    plan_id,
    zone_id,
    role,
    visit_no,
    inside_period,
    enter_ts,
    exit_ts,
    dwell_seconds,
    start_on_boundary,
    end_on_boundary
)

SELECT
    v.b_id,
    v.run_no,
    v.run_window_start,
    v.plan_id,
    v.zone_id,
    v.role,
    v.visit_no,
    v.inside_period,
    v.enter_ts,
    v.exit_ts,
    v.dwell_seconds,

    v.enter_ts = s.first_ts,

    v.exit_ts = s.last_ts

FROM extracted_visits v

LEFT JOIN sequence_bounds s
  ON s.b_id = v.b_id
 AND s.run_no = v.run_no
 AND s.run_window_start = v.run_window_start
 AND v.enter_ts >= s.first_ts
 AND v.exit_ts <= s.last_ts;


-- 07. Index the zone-event table

CREATE INDEX idx_zone_event_plan_role
ON mob.zone_event (plan_id, role);

CREATE INDEX idx_zone_event_zone
ON mob.zone_event (zone_id);

ANALYZE mob.zone_event;


-- 08. Validate the event layer

DO $$
BEGIN

    IF EXISTS (
        SELECT 1
        FROM buffered_zones
        WHERE buffered_geom IS NULL
           OR ST_IsEmpty(buffered_geom)
           OR NOT ST_IsValid(buffered_geom)
           OR ST_SRID(buffered_geom) <> 32637
    ) THEN
        RAISE EXCEPTION 'Invalid buffered geometry';
    END IF;

    IF (
        SELECT COUNT(*)
        FROM mob.zone_event
    ) = 0 THEN
        RAISE EXCEPTION 'No zone events generated';
    END IF;

    IF (
        SELECT COUNT(*)
        FROM mob.zone_event
    ) <> (
        SELECT COUNT(*)
        FROM extracted_visits
    ) THEN
        RAISE EXCEPTION 'Zone visit count mismatch';
    END IF;

    IF EXISTS (
        SELECT 1
        FROM mob.zone_event e
        LEFT JOIN ref_norm.bus_plan bp
          ON bp.b_id = e.b_id
        LEFT JOIN ref_norm.plan_zone pz
          ON pz.plan_id = e.plan_id
         AND pz.role = e.role
        WHERE bp.plan_id IS DISTINCT FROM e.plan_id
           OR pz.zone_id IS DISTINCT FROM e.zone_id
    ) THEN
        RAISE EXCEPTION 'Incorrect plan-zone assignment';
    END IF;

    IF EXISTS (
        SELECT 1
        FROM mob.zone_event e
        WHERE NOT EXISTS (
            SELECT 1
            FROM sequence_bounds s
            WHERE s.b_id = e.b_id
              AND s.run_no = e.run_no
              AND s.run_window_start =
                  e.run_window_start
              AND e.enter_ts >= s.first_ts
              AND e.exit_ts <= s.last_ts
        )
    ) THEN
        RAISE EXCEPTION 'Visit crosses trajectory gap';
    END IF;

    IF EXISTS (
        SELECT 1
        FROM (
            SELECT
                enter_ts,

                LAG(exit_ts) OVER (
                    PARTITION BY
                        b_id, run_no,
                        run_window_start, role
                    ORDER BY visit_no
                ) AS prev_exit

            FROM mob.zone_event
        ) q
        WHERE enter_ts < prev_exit
    ) THEN
        RAISE EXCEPTION 'Overlapping visits in same role';
    END IF;

    IF (
        SELECT COUNT(*)
        FROM raw.position
    ) <> (
        SELECT COUNT(*)
        FROM silver.position
    ) + (
        SELECT COUNT(DISTINCT position_id)
        FROM dq.rejected_position
    ) THEN
        RAISE EXCEPTION 'Source reconciliation failed';
    END IF;

    RAISE NOTICE 'Buffered Geometry Validation: PASSED';
    RAISE NOTICE 'Zone Visit Preservation: PASSED';
    RAISE NOTICE 'Plan-Zone Assignment: PASSED';
    RAISE NOTICE 'Gap-Aware Visits: PASSED';
    RAISE NOTICE 'Visit Ordering: PASSED';
    RAISE NOTICE 'Source Reconciliation: PASSED';

END $$;


-- 09. Assignment and zone coverage

SELECT
    COUNT(*) AS trajectories,

    COUNT(*) FILTER (
        WHERE bp.b_id IS NULL
    ) AS missing_plan_assignments

FROM mob.bus_run r

LEFT JOIN ref_norm.bus_plan bp
  ON bp.b_id = r.b_id;


SELECT
    pz.role,

    COUNT(*) AS assigned_role_slots,

    COUNT(*) FILTER (
        WHERE pz.zone_id IS NULL
    ) AS missing_zone_slots

FROM mob.bus_run r

JOIN ref_norm.bus_plan bp
  ON bp.b_id = r.b_id

JOIN ref_norm.plan_zone pz
  ON pz.plan_id = bp.plan_id

GROUP BY pz.role

ORDER BY pz.role;


-- 10. Zone-event summary

SELECT
    role,

    COUNT(*) AS visits,

    COUNT(DISTINCT (
        b_id, run_no, run_window_start
    )) AS bus_runs,

    COUNT(*) FILTER (
        WHERE dwell_seconds = 0
    ) AS zero_dwell_visits,

    ROUND(AVG(dwell_seconds), 2)
        AS avg_dwell_sec,

    ROUND(MAX(dwell_seconds), 2)
        AS max_dwell_sec,

    ROUND(SUM(dwell_seconds)/3600, 2)
        AS total_dwell_hours

FROM mob.zone_event

GROUP BY role

ORDER BY role;


-- 11. Visit boundary statistics

SELECT
    COUNT(*) AS total_visits,

    COUNT(*) FILTER (
        WHERE start_on_boundary
    ) AS boundary_start_visits,

    COUNT(*) FILTER (
        WHERE end_on_boundary
    ) AS boundary_end_visits,

    COUNT(*) FILTER (
        WHERE NOT start_on_boundary
          AND NOT end_on_boundary
    ) AS interior_visits,

    COUNT(*) FILTER (
        WHERE dwell_seconds = 0
    ) AS zero_dwell_visits

FROM mob.zone_event;


-- 12. Example zone events

SELECT
    b_id,
    run_no,
    role,
    visit_no,
    enter_ts,
    exit_ts,
    ROUND(dwell_seconds, 2) AS dwell_sec,
    start_on_boundary,
    end_on_boundary

FROM mob.zone_event

WHERE dwell_seconds > 0

ORDER BY dwell_seconds DESC,
    run_window_start, b_id, role, visit_no

LIMIT 5;


-- 13. Verify source preservation

SELECT
    current_database() AS database_name,

    (SELECT COUNT(*) FROM raw.position)
        AS raw_records,

    (SELECT COUNT(*) FROM silver.position)
        AS silver_records,

    (SELECT COUNT(DISTINCT position_id)
     FROM dq.rejected_position)
        AS rejected_records,

    (SELECT COUNT(*) FROM mob.bus_run)
        AS trajectories,

    (SELECT COUNT(*) FROM mob.zone_event)
        AS zone_events;

COMMIT;
