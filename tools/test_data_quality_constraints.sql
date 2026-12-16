BEGIN;

DO $$
DECLARE
    p RECORD;
    t RECORD;
    spare_id BIGINT;
    actual_state TEXT;
    actual_constraint TEXT;
    passed INTEGER := 0;
BEGIN

    -- Safety checks

    IF current_database() <> 'transit_3nf_test_20261210_235823' THEN
        RAISE EXCEPTION 'Incorrect test database';
    END IF;

    IF EXISTS (SELECT 1 FROM silver.position)
       OR EXISTS (SELECT 1 FROM dq.rejected_position) THEN
        RAISE EXCEPTION 'Test tables must be empty';
    END IF;

    IF EXISTS (
        SELECT 1 FROM raw.position WHERE position_id = -1
    ) OR EXISTS (
        SELECT 1 FROM ref_norm.bus WHERE bus_id = -1
    ) THEN
        RAISE EXCEPTION 'Invalid test identifiers';
    END IF;

    -- Select a valid source record

    SELECT r.* INTO p
    FROM raw.position r
    JOIN ref_norm.bus b ON b.bus_id = r.b_id
    WHERE r.run_no IS NOT NULL
      AND r.dt >= r.run_window_start
      AND r.st-r.dt = 500
      AND r.lt BETWEEN -90 AND 90
      AND r.ln BETWEEN -180 AND 180
      AND NOT (r.lt = 0 AND r.ln = 0)
      AND r.sp >= 0
      AND r.sp < 'Infinity'::real
      AND r.ang BETWEEN 0 AND 359
    ORDER BY r.position_id
    LIMIT 1;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'No valid test record found';
    END IF;

    SELECT MIN(position_id) INTO spare_id
    FROM raw.position
    WHERE position_id <> p.position_id;

    IF spare_id IS NULL THEN
        RAISE EXCEPTION 'No spare test identifier';
    END IF;

    -- Valid record insertion

    INSERT INTO silver.position (
        position_id, b_id, run_no, run_window_start,
        st, dt, speed_factor, sim_ts, geom, sp, ang
    )
    VALUES (
        p.position_id,
        p.b_id,
        p.run_no,
        p.run_window_start,
        p.st,
        p.dt,
        10,
        TO_TIMESTAMP(
            (p.run_window_start::numeric
             + (p.dt::numeric-p.run_window_start)*10)
            ::double precision / 1000.0
        ),
        ST_SetSRID(ST_MakePoint(p.ln, p.lt), 4326),
        p.sp,
        p.ang
    );

    RAISE NOTICE 'Valid Position Insertion: PASSED';

    -- Multiple rejection reasons

    INSERT INTO dq.rejected_position (position_id, reason)
    VALUES
        (spare_id, 'TEST_REASON_A'),
        (spare_id, 'TEST_REASON_B');

    IF (
        SELECT COUNT(*)
        FROM dq.rejected_position
        WHERE position_id = spare_id
    ) <> 2 THEN
        RAISE EXCEPTION 'Multiple reason test failed';
    END IF;

    RAISE NOTICE 'Multiple Rejection Reasons: PASSED';

    -- Negative constraint tests

    FOR t IN
        SELECT * FROM (VALUES

        ('Unknown Bus',
         'UPDATE silver.position SET b_id = -1',
         '23503', 'position_b_id_fkey'),

        ('Unknown Raw Position',
         'UPDATE silver.position SET position_id = -1',
         '23503', 'position_position_id_fkey'),

        ('Negative Speed',
         'UPDATE silver.position SET sp = -1',
         '23514', 'position_sp_check'),

        ('Invalid Heading',
         'UPDATE silver.position SET ang = 360',
         '23514', 'position_ang_check'),

        ('Invalid Speed Factor',
         'UPDATE silver.position SET speed_factor = 0',
         '23514', 'position_speed_factor_check'),

        ('Future Device Time',
         'UPDATE silver.position SET dt = st + 1',
         '23514', 'silver_valid_device_time'),

        ('Time Before Run Start',
         'UPDATE silver.position SET dt = run_window_start - 1',
         '23514', 'silver_valid_device_time'),

        ('Zero Island',
         'UPDATE silver.position SET geom =
          ST_SetSRID(ST_MakePoint(0,0),4326)',
         '23514', 'silver_valid_coordinates'),

        ('Invalid Coordinates',
         'UPDATE silver.position SET geom =
          ST_SetSRID(ST_MakePoint(200,100),4326)',
         '23514', 'silver_valid_coordinates'),

        ('Missing Geometry',
         'UPDATE silver.position SET geom = NULL',
         '23502', NULL),

        ('Duplicate Device Time',
         FORMAT(
           'INSERT INTO silver.position
            (position_id,b_id,run_no,run_window_start,
             st,dt,speed_factor,sim_ts,geom,sp,ang)
            SELECT %s,b_id,run_no,run_window_start,
             st,dt,speed_factor,
             sim_ts + INTERVAL ''1 second'',geom,sp,ang
            FROM silver.position', spare_id),
         '23505', 'silver_unique_device_time'),

        ('Duplicate Simulated Time',
         FORMAT(
           'INSERT INTO silver.position
            (position_id,b_id,run_no,run_window_start,
             st,dt,speed_factor,sim_ts,geom,sp,ang)
            SELECT %s,b_id,run_no,run_window_start,
             st+1,dt+1,speed_factor,sim_ts,geom,sp,ang
            FROM silver.position', spare_id),
         '23505', 'silver_unique_sim_time'),

        ('Empty Rejection Reason',
         FORMAT(
           'INSERT INTO dq.rejected_position
            (position_id,reason) VALUES (%s,'''')',
           spare_id),
         '23514', 'rejected_position_reason_check'),

        ('Duplicate Rejection Reason',
         FORMAT(
           'INSERT INTO dq.rejected_position
            (position_id,reason)
            VALUES (%s,''TEST_REASON_A'')',
           spare_id),
         '23505', 'rejected_position_pkey')

        ) AS tests(
            test_name, statement,
            expected_state, expected_constraint
        )
    LOOP

        BEGIN
            EXECUTE t.statement;

            RAISE EXCEPTION
                'Expected violation did not occur: %',
                t.test_name;

        EXCEPTION WHEN OTHERS THEN

            GET STACKED DIAGNOSTICS
                actual_state = RETURNED_SQLSTATE,
                actual_constraint = CONSTRAINT_NAME;

            IF actual_state <> t.expected_state
               OR (
                   t.expected_constraint IS NOT NULL
                   AND actual_constraint IS DISTINCT FROM
                       t.expected_constraint
               )
            THEN
                RAISE EXCEPTION
                    'Test failed: %, SQLSTATE: %, Constraint: %',
                    t.test_name,
                    actual_state,
                    actual_constraint;
            END IF;

        END;

        passed := passed + 1;

        RAISE NOTICE '%: PASSED', t.test_name;

    END LOOP;

    IF passed <> 14 THEN
        RAISE EXCEPTION 'Incomplete constraint tests';
    END IF;

    RAISE NOTICE 'Negative Constraint Tests: %/14 PASSED', passed;
    RAISE NOTICE 'Total Tests: 16/16 PASSED';

END $$;

ROLLBACK;

-- Verify experimental data removal

DO $$
BEGIN
    IF EXISTS (SELECT 1 FROM silver.position)
       OR EXISTS (SELECT 1 FROM dq.rejected_position) THEN
        RAISE EXCEPTION 'Rollback verification failed';
    END IF;

    RAISE NOTICE 'Experimental Data Rollback: PASSED';
END $$;

SELECT
    (SELECT COUNT(*) FROM raw.position) AS raw_records,
    (SELECT COUNT(*) FROM silver.position) AS silver_records,
    (SELECT COUNT(*) FROM dq.rejected_position) AS rejected_records;

