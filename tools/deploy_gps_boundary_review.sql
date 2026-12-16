BEGIN;

SET LOCAL TIME ZONE 'UTC';
SET LOCAL extra_float_digits = 3;

DO $$
BEGIN
    IF current_database() <> 'transit_local_full' THEN
        RAISE EXCEPTION 'Wrong deployment database';
    END IF;

    IF to_regclass('dq.gps_boundary_review') IS NOT NULL THEN
        RAISE EXCEPTION 'Advisory view already exists';
    END IF;
END $$;
CREATE OR REPLACE VIEW dq.gps_boundary_review AS

WITH context AS (
    SELECT
        position_id,
        b_id,
        run_no,
        run_window_start,
        sim_ts,
        prev_position_id,
        trajectory_segment_no,
        segment_reason,
        edge_status,

        calculated_kmh AS incoming_kmh,
        delta_seconds AS incoming_gap,

        LEAD(position_id) OVER w AS next_id,
        LEAD(edge_status) OVER w AS next_edge,
        LEAD(calculated_kmh) OVER w AS outgoing_kmh,
        LEAD(delta_seconds) OVER w AS outgoing_gap,

        LAG(segment_reason) OVER w AS previous_context,
        LEAD(segment_reason, 2) OVER w AS next_context,

        COUNT(*) OVER (
            PARTITION BY b_id, run_no,
                run_window_start,
                trajectory_segment_no
        ) AS segment_size

    FROM silver.trajectory_segment_point

    WINDOW w AS (
        PARTITION BY b_id, run_no, run_window_start
        ORDER BY sim_ts, position_id
    )
)

SELECT
    position_id,
    b_id,
    run_no,
    run_window_start,
    sim_ts,
    trajectory_segment_no,
    segment_reason,
    segment_size,

    CASE
        WHEN prev_position_id IS NULL
            THEN 'START_POINT'
        WHEN next_id IS NULL
            THEN 'END_POINT'
        ELSE 'INTERNAL_BOUNDARY'
    END AS candidate_type,

    incoming_kmh,
    outgoing_kmh,
    incoming_gap,
    outgoing_gap,

    CASE
        WHEN edge_status = 'HIGH_SPEED'
             AND incoming_gap <= 120
             AND previous_context = 'CONTINUE'
            THEN 'SUPPORTED'

        WHEN next_edge = 'HIGH_SPEED'
             AND outgoing_gap <= 120
             AND next_context = 'CONTINUE'
            THEN 'SUPPORTED'

        ELSE 'AMBIGUOUS'
    END AS context_status,

    'REVIEW_ONLY'::text AS review_action

FROM context

WHERE segment_size = 1
  AND (
      edge_status = 'HIGH_SPEED'
      OR next_edge = 'HIGH_SPEED'
  );

COMMENT ON VIEW dq.gps_boundary_review IS
'Advisory GPS boundary candidates. Does not reject or delete records. Supported candidates can still be false positives.';
DO $$
DECLARE
    actual_hash text;
BEGIN

    IF (SELECT COUNT(*) FROM dq.gps_boundary_review) <> 12 THEN
        RAISE EXCEPTION 'Candidate count mismatch';
    END IF;

    RAISE NOTICE 'T01 - Candidate count: PASS';

    SELECT MD5(COALESCE(STRING_AGG(h, '' ORDER BY h), ''))
    INTO actual_hash
    FROM (
        SELECT MD5(TO_JSONB(v)::text) AS h
        FROM dq.gps_boundary_review v
    ) AS fingerprints;

    IF actual_hash IS DISTINCT FROM '937c7d0b431e48c8679b4bbe61625302' THEN
        RAISE EXCEPTION 'Advisory fingerprint mismatch';
    END IF;

    RAISE NOTICE 'T02 - Test and production view match: PASS';

    IF EXISTS (
        SELECT 1
        FROM dq.gps_boundary_review
        WHERE review_action IS DISTINCT FROM 'REVIEW_ONLY'
           OR context_status IS DISTINCT FROM 'SUPPORTED'
    ) THEN
        RAISE EXCEPTION 'Unexpected advisory classification';
    END IF;

    RAISE NOTICE 'T03 - Advisory-only classification: PASS';

    IF (SELECT COUNT(*) FROM raw.position) <> 153783
       OR (SELECT COUNT(*) FROM silver.position) <> 149167
       OR (SELECT COUNT(DISTINCT position_id)
           FROM dq.rejected_position) <> 4616
       OR (SELECT COUNT(*) FROM mob.bus_run) <> 2039
       OR (SELECT COUNT(*) FROM mob.zone_event) <> 16014
       OR (SELECT COUNT(*) FROM mob.plan_speed) <> 57 THEN
        RAISE EXCEPTION 'Baseline counts changed';
    END IF;

    RAISE NOTICE 'T04 - Baseline counts preserved: PASS';

END $$;

SELECT candidate_type, context_status, review_action,
       COUNT(*) AS candidates
FROM dq.gps_boundary_review
GROUP BY 1, 2, 3
ORDER BY 1;

SELECT 'DEPLOYMENT TESTS PASSED: 4/4' AS result;

COMMIT;
