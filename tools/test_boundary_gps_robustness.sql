BEGIN TRANSACTION READ ONLY;

WITH fixtures(test_id, point_no, t, x) AS (
    VALUES
        ('T01', 1,   0,    0),
        ('T01', 2,  50,  100),
        ('T01', 3, 100,  200),

        ('T02', 1,   0,    0),
        ('T02', 2, 200,  200),

        ('T03', 1,   0,    0),

        ('T04', 1,   0, 5000),
        ('T04', 2,  50,    0),
        ('T04', 3, 100,  100),

        ('T05', 1,   0,    0),
        ('T05', 2,  50,  100),
        ('T05', 3, 100, 5100),

        ('T06', 1,   0,    0),
        ('T06', 2,  50,  100),
        ('T06', 3, 100, 5100),
        ('T06', 4, 250,  200),

        ('T07', 1,   0,    0),
        ('T07', 2,  50, 5000),

        ('T08', 1,   0,    0),
        ('T08', 2,  50, 5000),
        ('T08', 3, 100, 5100)
),

neighbors AS (
    SELECT *,
        t - LAG(t) OVER w AS gap_sec,

        ABS(x - LAG(x) OVER w) * 3.6 /
        NULLIF(t - LAG(t) OVER w, 0) AS kmh

    FROM fixtures

    WINDOW w AS (
        PARTITION BY test_id
        ORDER BY point_no
    )
),

edges AS (
    SELECT *,
        CASE
            WHEN gap_sec IS NULL THEN 'START'
            WHEN gap_sec <= 0 THEN 'INVALID_EDGE'
            WHEN kmh > 120 THEN 'HIGH_SPEED'
            ELSE 'OK'
        END AS edge_status
    FROM neighbors
),

classified AS (
    SELECT *,
        CASE
            WHEN edge_status = 'START' THEN 'START'
            WHEN edge_status = 'HIGH_SPEED' THEN 'HIGH_SPEED'
            WHEN edge_status <> 'OK' THEN 'INVALID_EDGE'
            WHEN gap_sec > 120 THEN 'LONG_GAP'
            ELSE 'CONTINUE'
        END AS segment_reason
    FROM edges
),

segments AS (
    SELECT *,
        SUM(
            CASE WHEN segment_reason <> 'CONTINUE'
                THEN 1 ELSE 0 END
        ) OVER (
            PARTITION BY test_id
            ORDER BY point_no
            ROWS UNBOUNDED PRECEDING
        ) AS segment_no
    FROM classified
),

context AS (
    SELECT *,
        COUNT(*) OVER (
            PARTITION BY test_id, segment_no
        ) AS segment_size,

        LAG(segment_reason) OVER w AS previous_context,
        LEAD(segment_reason, 2) OVER w AS next_context,
        LEAD(edge_status) OVER w AS next_edge,
        LEAD(gap_sec) OVER w AS outgoing_gap

    FROM segments

    WINDOW w AS (
        PARTITION BY test_id
        ORDER BY point_no
    )
),

candidates AS (
    SELECT *,
        CASE
            WHEN edge_status = 'HIGH_SPEED'
                AND gap_sec <= 120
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

expected(test_id, expected_candidates,
         expected_supported, true_faults) AS (
    VALUES
        ('T01', '{}'::int[], '{}'::int[], '{}'::int[]),
        ('T02', '{}', '{}', '{}'),
        ('T03', '{}', '{}', '{}'),
        ('T04', '{1}', '{1}', '{1}'),
        ('T05', '{3}', '{3}', '{3}'),
        ('T06', '{3}', '{3}', '{3}'),
        ('T07', '{1,2}', '{}', NULL),
        ('T08', '{1}', '{1}', '{2,3}')
),

results AS (
    SELECT
        e.*,

        ARRAY(
            SELECT c.point_no
            FROM candidates c
            WHERE c.test_id = e.test_id
            ORDER BY c.point_no
        ) AS actual_candidates,

        ARRAY(
            SELECT c.point_no
            FROM candidates c
            WHERE c.test_id = e.test_id
              AND c.context_status = 'SUPPORTED'
            ORDER BY c.point_no
        ) AS actual_supported

    FROM expected e
)

SELECT
    test_id,
    actual_candidates,
    actual_supported,
    true_faults,

    CASE
        WHEN actual_candidates = expected_candidates
         AND actual_supported = expected_supported
            THEN 'PASS'
        ELSE 'FAIL'
    END AS behavior_check,

    CASE
        WHEN true_faults IS NULL THEN 'AMBIGUOUS'
        WHEN actual_supported <@ true_faults
            THEN 'NO_WRONG_SUPPORTED_POINT'
        ELSE 'FALSE_POSITIVE_RISK'
    END AS safety_check

FROM results
ORDER BY test_id;

ROLLBACK;
