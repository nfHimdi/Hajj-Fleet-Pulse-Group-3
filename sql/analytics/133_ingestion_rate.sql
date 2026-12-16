WITH bounds AS (
    SELECT
        to_timestamp(MIN(window_start)/1000.0) AS start_at,
        MIN(polled_at) FILTER (WHERE finished) AS end_at
    FROM raw.sim_status
    WHERE run_no = 1
),
minutes AS (
    SELECT
        m AS minute_utc,
        GREATEST(m, start_at) AS interval_start,
        LEAST(m + INTERVAL '1 minute', end_at) AS interval_end
    FROM bounds
    CROSS JOIN LATERAL generate_series(
        date_trunc('minute', start_at, 'UTC'),
        date_trunc('minute', end_at, 'UTC'),
        INTERVAL '1 minute'
    ) AS g(m)
    WHERE m < end_at
),
actual AS (
    SELECT
        date_trunc('minute', ingested_at, 'UTC') AS minute_utc,
        COUNT(*) AS records
    FROM raw.position
    GROUP BY 1
),
audit AS (
    SELECT
        date_trunc('minute', batch_time, 'UTC') AS minute_utc,
        COUNT(*) AS batches,
        SUM(rows_inserted) AS audited_records
    FROM raw.load_audit
    GROUP BY 1
),
comparison AS (
    SELECT
        m.minute_utc AT TIME ZONE 'UTC' AS minute_utc,
        ROUND(EXTRACT(EPOCH FROM
            m.interval_end-m.interval_start), 3)
            AS observed_seconds,
        s.active_buses,
        s.polled_at AT TIME ZONE 'UTC' AS status_sample_utc,
        COALESCE(a.records, 0) AS actual_records,
        COALESCE(b.batches, 0) AS batches,
        COALESCE(b.audited_records, 0) AS audited_records,
        ROUND(s.active_buses / 5.0 *
            EXTRACT(EPOCH FROM
                m.interval_end-m.interval_start), 2)
            AS expected_records
    FROM minutes m
    LEFT JOIN actual a USING (minute_utc)
    LEFT JOIN audit b USING (minute_utc)
    LEFT JOIN LATERAL (
        SELECT active_buses, polled_at
        FROM raw.sim_status
        WHERE run_no = 1
        ORDER BY ABS(EXTRACT(EPOCH FROM
            polled_at -
            (m.interval_start +
             (m.interval_end-m.interval_start)/2))),
            polled_at DESC, status_id DESC
        LIMIT 1
    ) s ON TRUE
)
SELECT *,
    actual_records-audited_records AS audit_difference,
    ROUND(actual_records-expected_records, 2)
        AS expected_difference,
    ROUND(100.0*actual_records/
        NULLIF(expected_records,0), 2)
        AS actual_expected_pct
FROM comparison
ORDER BY minute_utc;
