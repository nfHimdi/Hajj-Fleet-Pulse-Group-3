BEGIN TRANSACTION READ ONLY;
SET LOCAL TIME ZONE 'UTC';
SET LOCAL extra_float_digits = 3;
SET LOCAL max_parallel_workers_per_gather = 0;
SELECT
    'raw.position',
    COUNT(*),
    MD5(COALESCE(STRING_AGG(h, '' ORDER BY h), ''))
FROM (
    SELECT MD5(TO_JSONB(t)::text) AS h
    FROM raw.position t
) AS fingerprints;
SELECT
    'raw.sim_status',
    COUNT(*),
    MD5(COALESCE(STRING_AGG(h, '' ORDER BY h), ''))
FROM (
    SELECT MD5(TO_JSONB(t)::text) AS h
    FROM raw.sim_status t
) AS fingerprints;
SELECT
    'raw.load_audit',
    COUNT(*),
    MD5(COALESCE(STRING_AGG(h, '' ORDER BY h), ''))
FROM (
    SELECT MD5(TO_JSONB(t)::text) AS h
    FROM raw.load_audit t
) AS fingerprints;
SELECT
    'silver.position',
    COUNT(*),
    MD5(COALESCE(STRING_AGG(h, '' ORDER BY h), ''))
FROM (
    SELECT MD5(TO_JSONB(t)::text) AS h
    FROM silver.position t
) AS fingerprints;
SELECT
    'dq.rejected_position',
    COUNT(*),
    MD5(COALESCE(STRING_AGG(h, '' ORDER BY h), ''))
FROM (
    SELECT MD5(TO_JSONB(t)::text) AS h
    FROM dq.rejected_position t
) AS fingerprints;
SELECT
    'dq.summary',
    COUNT(*),
    MD5(COALESCE(STRING_AGG(h, '' ORDER BY h), ''))
FROM (
    SELECT MD5(TO_JSONB(t)::text) AS h
    FROM dq.summary t
) AS fingerprints;
SELECT
    'silver.trajectory_segment_point',
    COUNT(*),
    MD5(COALESCE(STRING_AGG(h, '' ORDER BY h), ''))
FROM (
    SELECT MD5(TO_JSONB(t)::text) AS h
    FROM silver.trajectory_segment_point t
) AS fingerprints;
SELECT
    'mob.bus_run',
    COUNT(*),
    MD5(COALESCE(STRING_AGG(h, '' ORDER BY h), ''))
FROM (
    SELECT MD5(TO_JSONB(t)::text) AS h
    FROM mob.bus_run t
) AS fingerprints;
SELECT
    'mob.zone_event',
    COUNT(*),
    MD5(COALESCE(STRING_AGG(h, '' ORDER BY h), ''))
FROM (
    SELECT MD5(TO_JSONB(t)::text) AS h
    FROM mob.zone_event t
) AS fingerprints;
SELECT
    'mob.bus_speed',
    COUNT(*),
    MD5(COALESCE(STRING_AGG(h, '' ORDER BY h), ''))
FROM (
    SELECT MD5(TO_JSONB(t)::text) AS h
    FROM mob.bus_speed t
) AS fingerprints;
SELECT
    'mob.plan_speed',
    COUNT(*),
    MD5(COALESCE(STRING_AGG(h, '' ORDER BY h), ''))
FROM (
    SELECT MD5(TO_JSONB(t)::text) AS h
    FROM mob.plan_speed t
) AS fingerprints;
SELECT
    'dq.gps_boundary_review',
    COUNT(*),
    MD5(COALESCE(STRING_AGG(h, '' ORDER BY h), ''))
FROM (
    SELECT MD5(TO_JSONB(t)::text) AS h
    FROM dq.gps_boundary_review t
) AS fingerprints;
ROLLBACK;
