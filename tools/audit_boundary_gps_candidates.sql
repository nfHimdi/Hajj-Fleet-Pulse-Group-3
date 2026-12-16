BEGIN TRANSACTION READ ONLY;

WITH context AS (
    SELECT
        position_id,
        b_id,
        run_no,
        run_window_start,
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
                run_window_start, trajectory_segment_no
        ) AS segment_size

    FROM silver.trajectory_segment_point

    WINDOW w AS (
        PARTITION BY b_id, run_no, run_window_start
        ORDER BY sim_ts, position_id
    )
),

candidates AS (
    SELECT *,

        CASE
            WHEN prev_position_id IS NULL
                THEN 'START_POINT'
            WHEN next_id IS NULL
                THEN 'END_POINT'
            ELSE 'INTERNAL_BOUNDARY'
        END AS candidate_type,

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
        END AS context_status

    FROM context

    WHERE segment_size = 1
      AND (
          edge_status = 'HIGH_SPEED'
          OR next_edge = 'HIGH_SPEED'
      )
),

ground_truth AS (
    SELECT UNNEST(
        ARRAY[267,345,669,4386,16270,103475,124043,125817,137419,143848,149636,153000]::bigint[]
    ) AS position_id
)

SELECT
    COALESCE(c.position_id, g.position_id) AS position_id,
    c.b_id,
    c.candidate_type,
    ROUND(c.incoming_kmh::numeric, 2) AS in_kmh,
    ROUND(c.outgoing_kmh::numeric, 2) AS out_kmh,
    ROUND(c.incoming_gap::numeric, 2) AS in_gap,
    ROUND(c.outgoing_gap::numeric, 2) AS out_gap,
    c.context_status,

    CASE
        WHEN c.position_id IS NULL
            THEN 'MISSED'
        WHEN g.position_id IS NOT NULL
            THEN 'KNOWN_MATCH'
        ELSE 'REVIEW_NEW'
    END AS evaluation,

    COUNT(c.position_id) OVER () AS total_candidates,

    COUNT(*) FILTER (
        WHERE c.position_id IS NOT NULL
          AND g.position_id IS NOT NULL
    ) OVER () AS known_matches,

    COUNT(*) FILTER (
        WHERE c.position_id IS NOT NULL
          AND g.position_id IS NULL
    ) OVER () AS additional_candidates

FROM candidates c
FULL JOIN ground_truth g USING (position_id)

ORDER BY position_id;

ROLLBACK;
