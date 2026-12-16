BEGIN TRANSACTION READ ONLY;

SELECT current_database() AS database_name;

WITH segments AS (
    SELECT
        position_id,
        b_id,
        run_no,
        run_window_start,
        trajectory_segment_no,
        segment_reason,

        COUNT(*) OVER (
            PARTITION BY
                b_id,
                run_no,
                run_window_start,
                trajectory_segment_no
        ) AS segment_size

    FROM silver.trajectory_segment_point
)

SELECT
    position_id,
    b_id,
    trajectory_segment_no,
    segment_reason,
    segment_size,

    CASE
        WHEN segment_size = 1 THEN 'ISOLATED'
        ELSE 'REVIEW'
    END AS isolation_status

FROM segments
WHERE position_id IN (267,345,669,4386,16270,103475,124043,125817,137419,143848,149636,153000)
ORDER BY position_id;


WITH segments AS (
    SELECT
        position_id,

        COUNT(*) OVER (
            PARTITION BY
                b_id,
                run_no,
                run_window_start,
                trajectory_segment_no
        ) AS segment_size

    FROM silver.trajectory_segment_point
)

SELECT
    COUNT(*) AS candidates_found,

    COUNT(*) FILTER (
        WHERE segment_size = 1
    ) AS isolated_points,

    COUNT(*) FILTER (
        WHERE segment_size > 1
    ) AS non_isolated_points

FROM segments
WHERE position_id IN (267,345,669,4386,16270,103475,124043,125817,137419,143848,149636,153000);


SELECT
    (SELECT COUNT(*) FROM raw.position)
        AS raw_records,

    (SELECT COUNT(*) FROM silver.position)
        AS accepted_records,

    (SELECT COUNT(DISTINCT position_id)
     FROM dq.rejected_position)
        AS rejected_records,

    (SELECT COUNT(*)
     FROM dq.rejected_position
     WHERE reason = 'GPS_JUMP')
        AS gps_jump_rejections;

ROLLBACK;
