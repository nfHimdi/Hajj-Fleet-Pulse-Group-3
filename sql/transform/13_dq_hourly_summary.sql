BEGIN;

SET LOCAL TIME ZONE 'UTC';

LOCK TABLE raw.position, silver.position,
    dq.rejected_position IN SHARE MODE;

-- 01. Create hourly data quality summary

CREATE VIEW dq.summary AS

WITH rejection_events AS (
    SELECT
        r.position_id,
        r.reason,

        CASE
            WHEN p.st BETWEEN 0 AND 253402300799999
                THEN TO_TIMESTAMP(
                    p.st::double precision / 1000.0
                )
            ELSE p.ingested_at
        END AS event_ts,

        CASE
            WHEN p.st BETWEEN 0 AND 253402300799999
                THEN FALSE
            ELSE TRUE
        END AS used_fallback

    FROM dq.rejected_position r

    JOIN raw.position p
      ON p.position_id = r.position_id
)

SELECT
    DATE_TRUNC('hour', event_ts, 'UTC') AS hour_utc,
    reason,
    COUNT(*) AS affected_records,

    COUNT(*) FILTER (
        WHERE used_fallback
    ) AS fallback_records

FROM rejection_events

GROUP BY
    DATE_TRUNC('hour', event_ts, 'UTC'),
    reason;


-- 02. Validate the summary

DO $$
BEGIN

    IF (
        SELECT COALESCE(SUM(affected_records), 0)
        FROM dq.summary
    ) <> (
        SELECT COUNT(*)
        FROM dq.rejected_position
    ) THEN
        RAISE EXCEPTION 'Hourly summary count mismatch';
    END IF;

    IF EXISTS (
        WITH source_counts AS (
            SELECT reason, COUNT(*) AS records
            FROM dq.rejected_position
            GROUP BY reason
        ),
        summary_counts AS (
            SELECT
                reason,
                SUM(affected_records) AS records
            FROM dq.summary
            GROUP BY reason
        )
        SELECT 1
        FROM source_counts s
        FULL JOIN summary_counts d USING (reason)
        WHERE s.records IS DISTINCT FROM d.records
    ) THEN
        RAISE EXCEPTION 'Per-rule count mismatch';
    END IF;

    IF EXISTS (
        SELECT 1
        FROM dq.summary
        WHERE hour_utc IS NULL
           OR affected_records <= 0
           OR fallback_records > affected_records
    ) THEN
        RAISE EXCEPTION 'Invalid hourly summary row';
    END IF;

    IF EXISTS (
        SELECT hour_utc, reason
        FROM dq.summary
        GROUP BY hour_utc, reason
        HAVING COUNT(*) > 1
    ) THEN
        RAISE EXCEPTION 'Duplicate hour/rule group';
    END IF;

    IF EXISTS (
        SELECT 1
        FROM silver.position s
        JOIN dq.rejected_position r
          ON s.position_id = r.position_id
    ) THEN
        RAISE EXCEPTION 'Accepted/rejected overlap';
    END IF;

    IF (
        SELECT COUNT(*) FROM raw.position
    ) <> (
        SELECT COUNT(*) FROM silver.position
    ) + (
        SELECT COUNT(DISTINCT position_id)
        FROM dq.rejected_position
    ) THEN
        RAISE EXCEPTION 'Record reconciliation failed';
    END IF;

    RAISE NOTICE 'Hourly Summary Reconciliation: PASSED';
    RAISE NOTICE 'Per-Rule Count Consistency: PASSED';
    RAISE NOTICE 'Hourly Group Validation: PASSED';
    RAISE NOTICE 'Exclusive Classification: PASSED';
    RAISE NOTICE 'Record Reconciliation: PASSED';

END $$;


-- 03. Hourly summary

SELECT
    hour_utc,
    reason,
    affected_records,
    fallback_records
FROM dq.summary
ORDER BY hour_utc, reason;


-- 04. Aggregate quality counts

SELECT
    reason,
    SUM(affected_records) AS total_records,
    SUM(fallback_records) AS fallback_records
FROM dq.summary
GROUP BY reason
ORDER BY total_records DESC, reason;


-- 05. Summary coverage

SELECT
    COUNT(*) AS hourly_rule_groups,

    COUNT(DISTINCT hour_utc)
        AS distinct_hours,

    COUNT(DISTINCT reason)
        AS distinct_rules,

    SUM(affected_records)
        AS total_rejection_reasons,

    SUM(fallback_records)
        AS timestamp_fallbacks,

    MIN(hour_utc) AS first_hour,
    MAX(hour_utc) AS last_hour

FROM dq.summary;


-- 06. Final reconciliation

SELECT
    (SELECT COUNT(*) FROM raw.position)
        AS raw_records,

    (SELECT COUNT(*) FROM silver.position)
        AS accepted_records,

    (SELECT COUNT(DISTINCT position_id)
     FROM dq.rejected_position)
        AS rejected_records,

    (SELECT COUNT(*) FROM dq.rejected_position)
        AS rejection_reasons,

    (SELECT COALESCE(SUM(affected_records), 0)
     FROM dq.summary)
        AS summarized_reasons,

    (SELECT COUNT(*) FROM dq.rejected_position)
    -
    (SELECT COALESCE(SUM(affected_records), 0)
     FROM dq.summary)
        AS summary_difference;

COMMIT;
