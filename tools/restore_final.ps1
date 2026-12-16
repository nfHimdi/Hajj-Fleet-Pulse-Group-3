param(
    [ValidatePattern('^transit_demo_[a-zA-Z0-9_]+$')]
    [string]$Database = "transit_demo_group3"
)

$ErrorActionPreference = "Stop"

Push-Location (Split-Path -Parent $PSScriptRoot)

try {
    $backup = ".\backup\Hajj_Fleet_Pulse_Group3_Final_20261216_194857.dump"
    $remote = "/tmp/group3_restore_$([guid]::NewGuid().ToString('N')).dump"

    if (-not (Test-Path $backup)) {
        throw "Final backup not found"
    }

    $expectedHash = "e938240f91087007599b4c1d7b832cb88fa927ea581b0af91b22b6e86f917780"

    $actualHash = (
        Get-FileHash $backup -Algorithm SHA256
    ).Hash.ToLowerInvariant()

    if ($actualHash -cne $expectedHash) {
        throw "Backup SHA-256 verification failed"
    }

    Write-Host "Backup SHA-256: PASSED" -ForegroundColor Green

    docker compose up -d db
    if ($LASTEXITCODE -ne 0) {
        throw "Docker startup failed"
    }

    $ready = $false

    for ($i = 0; $i -lt 90; $i++) {
        docker compose exec -T db pg_isready -h 127.0.0.1 -p 5432 -U student -d postgres -q

        if ($LASTEXITCODE -eq 0) {
            $ready = $true
            break
        }

        Start-Sleep -Seconds 2
    }

    if (-not $ready) {
        throw "Database is not ready"
    }

    docker compose exec -T db createdb -U student -T template0 $Database

    if ($LASTEXITCODE -ne 0) {
        throw "Cannot create target database"
    }

    docker compose cp $backup "db:$remote"

    if ($LASTEXITCODE -ne 0) {
        throw "Backup copy failed"
    }

    $remoteResult = docker compose exec -T db sha256sum $remote

    if ($LASTEXITCODE -ne 0) {
        throw "Transferred backup checksum failed"
    }

    $remoteHash = ("$remoteResult" -split '\s+')[0]

    if ($remoteHash -cne $expectedHash) {
        throw "Transferred backup checksum mismatch"
    }

    Write-Host "Transferred backup SHA-256: PASSED" -ForegroundColor Green

    docker compose exec -T db pg_restore `
        -U student -d $Database `
        --exit-on-error --single-transaction `
        --no-owner --no-acl $remote

    if ($LASTEXITCODE -ne 0) {
        throw "Database restore failed"
    }

    $sql = "SELECT current_database(), (SELECT COUNT(*) FROM raw.position), (SELECT COUNT(*) FROM silver.position), (SELECT COUNT(DISTINCT position_id) FROM dq.rejected_position), (SELECT COUNT(*) FROM mob.bus_run), (SELECT COUNT(*) FROM mob.zone_event), (SELECT COUNT(*) FROM mob.bus_speed), (SELECT COUNT(*) FROM mob.plan_speed), (SELECT COUNT(*) FROM dq.gps_boundary_review);"

    $result = docker compose exec -T db psql `
        -X -U student -d $Database `
        -At -v ON_ERROR_STOP=1 -c $sql

    if ($LASTEXITCODE -ne 0 -or
        $result -ne "$Database|153783|149167|4616|2039|16014|2039|57|12") {
        throw "Restored database verification failed"
    }

    Write-Host "`nDatabase|Raw|Clean|Rejected|Trajectories|Zones|BusSpeed|Plans|GPSAdvisory"
    Write-Host $result

    Write-Host "`nPORTABLE DATABASE RESTORE: PASSED" -ForegroundColor Green
}
finally {
    if ($remote) {
        docker compose exec -T db rm -f $remote
    }

    Pop-Location
}
