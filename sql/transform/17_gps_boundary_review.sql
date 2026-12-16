-- GPS Boundary Advisory Review
-- Advisory only: no rejection or deletion.
-- Apply after trajectory segmentation.
BEGIN;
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
COMMIT;
