BEGIN;

DO $$
BEGIN
    IF current_database() <> 'transit_test_142' THEN
        RAISE EXCEPTION 'Wrong database. Test database required.';
    END IF;
END $$;

CREATE VIEW dq.gps_boundary_review AS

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

SELECT
    position_id,
    b_id,
    candidate_type,
    ROUND(incoming_kmh::numeric, 2) AS in_kmh,
    ROUND(outgoing_kmh::numeric, 2) AS out_kmh,
    context_status,
    review_action

FROM dq.gps_boundary_review
ORDER BY position_id;

DO $$
BEGIN

    IF (SELECT COUNT(*)
        FROM dq.gps_boundary_review) <> 12 THEN
        RAISE EXCEPTION 'Unexpected candidate count';
    END IF;

    RAISE NOTICE 'T01 - Candidate count: PASS';

    IF (
        SELECT ARRAY_AGG(position_id::bigint ORDER BY position_id)
        FROM dq.gps_boundary_review
    ) IS DISTINCT FROM ARRAY[267,345,669,4386,16270,103475,124043,125817,137419,143848,149636,153000]::bigint[] THEN
        RAISE EXCEPTION 'Ground-truth IDs mismatch';
    END IF;

    RAISE NOTICE 'T02 - Known candidate matches: PASS';

    IF EXISTS (
        SELECT 1
        FROM dq.gps_boundary_review
        WHERE context_status IS DISTINCT FROM 'SUPPORTED'
           OR review_action IS DISTINCT FROM 'REVIEW_ONLY'
    ) THEN
        RAISE EXCEPTION 'Unexpected review classification';
    END IF;

    RAISE NOTICE 'T03 - Advisory classification: PASS';

    IF EXISTS (
        SELECT 1
        FROM dq.gps_boundary_review c
        JOIN dq.rejected_position r USING (position_id)
    ) THEN
        RAISE EXCEPTION 'Candidate overlaps rejected records';
    END IF;

    RAISE NOTICE 'T04 - Accepted candidate consistency: PASS';

    IF (SELECT COUNT(*) FROM raw.position) <> 153783
       OR (SELECT COUNT(*) FROM silver.position) <> 149167
       OR (SELECT COUNT(DISTINCT position_id)
           FROM dq.rejected_position) <> 4616
       OR (SELECT COUNT(*) FROM mob.bus_run) <> 2039 THEN
        RAISE EXCEPTION 'Baseline counts changed';
    END IF;

    RAISE NOTICE 'T05 - Baseline counts preserved: PASS';

END $$;

SELECT
    candidate_type,
    context_status,
    COUNT(*) AS candidates
FROM dq.gps_boundary_review
GROUP BY candidate_type, context_status
ORDER BY candidate_type;

SELECT 'TESTS PASSED: 5/5' AS result;

COMMIT;
