param(
    [Parameter(Mandatory=$true)]
    [string]$Database
)

$ErrorActionPreference = "Stop"

if ($Database -notmatch '^transit_rebuild_[0-9]{8}_[0-9]{6}$') {
    throw "Only isolated rebuild databases are allowed"
}

$oldEncoding = $OutputEncoding
$OutputEncoding = New-Object System.Text.UTF8Encoding($false)

Push-Location (Split-Path -Parent $PSScriptRoot)

try {

    function Query([string]$db, [string]$sql) {
        $r = docker compose exec -T db psql `
            -X -U student -d $db `
            -At -v ON_ERROR_STOP=1 -c $sql

        if ($LASTEXITCODE -ne 0) {
            throw "Database query failed: $db"
        }

        return ($r -join "`n").Trim()
    }

    $preflight = Query $Database "
        SELECT current_database(),
        (SELECT COUNT(*) FROM raw.position),
        (SELECT COUNT(*) FROM ref.bus_plan),
        to_regnamespace('ref_norm') IS NULL,
        to_regclass('silver.position') IS NULL,
        to_regclass('dq.rejected_position') IS NULL,
        to_regclass('mob.bus_run') IS NULL;
    "

    if ($preflight -ne "$Database|153783|2090|t|t|t|t") {
        throw "Rebuild preflight failed: $preflight"
    }

    Write-Host "Rebuild Preflight: PASSED" `
        -ForegroundColor Green

    $files = @(
        "sql\ddl\05_normalized_reference_schema.sql"
        "sql\transform\06_load_normalized_reference_core.sql"
        "sql\transform\07_load_normalized_reference_spatial.sql"
        "sql\ddl\09_data_quality_schema.sql"
        "sql\transform\10_clean_positions.sql"
        "sql\transform\11_reject_gps_jumps.sql"
        "sql\transform\12_isolate_gps_edges.sql"
        "sql\transform\13_dq_hourly_summary.sql"
        "sql\transform\14_segment_trajectory_points.sql"
        "sql\transform\15_build_bus_trajectories.sql"
        "sql\transform\16_build_zone_events.sql"
        "sql\transform\17_gps_boundary_review.sql"
        "sql\analytics\01_bus_speed.sql"
        "sql\analytics\01b_plan_speed.sql"
    )

    foreach ($file in $files) {
        if (-not (Test-Path $file -PathType Leaf)) {
            throw "Missing SQL file: $file"
        }
    }

    $passed = 0

    foreach ($file in $files) {

        Write-Host "`nExecuting: $file" `
            -ForegroundColor Cyan

        Get-Content -Raw -Encoding UTF8 $file |
            docker compose exec -T db psql `
            -X -U student -d $Database `
            -v ON_ERROR_STOP=1 -P pager=off

        if ($LASTEXITCODE -ne 0) {
            throw "SQL execution failed: $file"
        }

        $passed++

        Write-Host "SQL Stage $passed/$($files.Count): PASSED" `
            -ForegroundColor Green
    }

    Write-Host "`n=== SPATIAL INDEX ===" `
        -ForegroundColor Cyan

    docker compose exec -T db psql `
        -X -U student -d $Database `
        -v ON_ERROR_STOP=1 `
        -c "CREATE INDEX idx_position_geom_utm_gist ON silver.position USING gist (ST_Transform(geom,32637)); ANALYZE silver.position;"

    if ($LASTEXITCODE -ne 0) {
        throw "Spatial index deployment failed"
    }

    $metrics = "
        SELECT
        (SELECT COUNT(*) FROM raw.position),
        (SELECT COUNT(*) FROM silver.position),
        (SELECT COUNT(DISTINCT position_id)
            FROM dq.rejected_position),
        (SELECT COUNT(*) FROM dq.rejected_position),
        (SELECT COUNT(*) FROM mob.bus_run),
        (SELECT SUM(segment_count) FROM mob.bus_run),
        (SELECT COUNT(*) FROM mob.zone_event),
        (SELECT COUNT(*) FROM mob.bus_speed),
        (SELECT COUNT(*) FROM mob.plan_speed);
    "

    $original = Query "transit_local_full" $metrics
    $rebuilt = Query $Database $metrics
    $expected = "153783|149167|4616|8188|2039|3245|16014|2039|57"

    if ($original -ne $expected -or
        $rebuilt -ne $original) {
        throw "Final row-count reconciliation failed"
    }

    # Compare deterministic record contents.
    # Exclude timestamps generated during transformation.

    $fingerprints = "
        SELECT
        (SELECT md5(string_agg(
            md5(to_jsonb(p)::text), ''
            ORDER BY position_id))
            FROM raw.position p),
        (SELECT md5(string_agg(
            md5((to_jsonb(p)-'cleaned_at')::text), ''
            ORDER BY position_id))
            FROM silver.position p),
        (SELECT md5(string_agg(
            md5((to_jsonb(p)-'rejected_at')::text), ''
            ORDER BY position_id, reason))
            FROM dq.rejected_position p),
        (SELECT md5(string_agg(
            md5(to_jsonb(p)::text), ''
            ORDER BY run_no, run_window_start, b_id))
            FROM mob.bus_run p),
        (SELECT md5(COALESCE(string_agg(
            md5(to_jsonb(v)::text), ''
            ORDER BY position_id), ''))
            FROM dq.gps_boundary_review v);
    "

    $originalHash = Query "transit_local_full" $fingerprints
    $rebuiltHash = Query $Database $fingerprints

    if ($originalHash -ne $rebuiltHash) {
        throw "Rebuilt data fingerprints differ"
    }

    $report = @(
        "=== REPRODUCIBLE SQL PIPELINE ==="
        "Source: transit_local_full"
        "Rebuilt: $Database"
        "SQL Files Passed: $passed/$($files.Count)"
        "Spatial Index: PASSED"
        ""
        "Raw|Clean|Rejected|Reasons|Trajectories|Sequences|Zones|BusSpeed|Plans"
        "Original: $original"
        "Rebuilt:  $rebuilt"
        ""
        "Original Fingerprints: $originalHash"
        "Rebuilt Fingerprints:  $rebuiltHash"
        "Raw Data Fingerprint: PASSED"
        "Clean Data Fingerprint: PASSED"
        "Rejection Fingerprint: PASSED"
        "Trajectory Fingerprint: PASSED"
        "GPS Advisory Fingerprint: PASSED"
        "Row Count Reconciliation: PASSED"
        "REPRODUCIBLE SQL PIPELINE: PASSED"
    )

    $report | Tee-Object `
        -FilePath ".\docs\evidence\142_6_B_Reproducible_SQL_Pipeline.log"

    Write-Host "`nREPRODUCIBLE SQL PIPELINE: PASSED" `
        -ForegroundColor Green
}
finally {
    $OutputEncoding = $oldEncoding
    Pop-Location
}
