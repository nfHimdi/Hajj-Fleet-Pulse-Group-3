# Hajj Fleet Pulse - Group 3

Data Engineering | CEN2901
Umm Al-Qura University

## Project Overview

An end-to-end data engineering pipeline for simulated Hajj
bus GPS reports using PostgreSQL, PostGIS and MobilityDB.

The pipeline includes WebSocket ingestion, micro-batching,
reference data normalization, data quality validation,
temporal trajectories, zone events and analytical queries.

## Requirements

- Docker Desktop with Docker Compose
- Windows PowerShell
- Python 3.13 for ingestion and reference loaders
- PostgreSQL 17
- PostGIS 3.5.2
- MobilityDB 1.3.0

## Quick Start - Restore Completed Results

Run from the project root:

```powershell
.\tools\restore_final.ps1
```

This starts the database service and restores the final
database into transit_demo_group3.

Use a new database name for subsequent restores:

```powershell
.\tools\restore_final.ps1 -Database transit_demo_group3_v2
```

The final dump must be available at:

backup/Hajj_Fleet_Pulse_Group3_Final_20261216_194857.dump

No simulator replay is required for this restore workflow.

## Run the Project from Scratch (PowerShell)

Use a separate Docker Compose project with free host ports 5432 and 8080.
Stop any conflicting local containers without deleting their volumes. Do not
run initial-load or transformation scripts on the restored demonstration database.
The following is a source-based runbook derived from the submitted scripts;
the recorded full local capture and saved-data rebuild are the validated results,
not a new end-to-end execution of this runbook on another computer.

### A. Environment and empty capture database

From the repository root, in a fresh PowerShell session:

```powershell
$ErrorActionPreference = 'Stop'
$env:COMPOSE_PROJECT_NAME = 'group3_capture'
$env:SIM_CONFIG_FILE = '/config/course.json'
$env:SIM_AUTOSTART = 'false'
$env:SIM_SPEED_FACTOR = '10'
$env:REPORT_MEAN_SEC = '5'
$env:REPORT_SEED = '2901'
# Use an unprotected LOCAL simulator only; do not reuse shared credentials.
Remove-Item Env:API_TOKEN, Env:ADMIN_TOKEN, Env:SIM_TOKEN -ErrorAction SilentlyContinue

docker compose up -d --build db sim
if ($LASTEXITCODE -ne 0) { throw 'Compose startup failed' }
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
    throw 'PostgreSQL is not ready'
}
```

Wait until PostgreSQL accepts connections and `Invoke-RestMethod
http://localhost:8080/health` reports `ok: true`. Use a new database name for
each capture (including a shared capture); never truncate historical raw data.

```powershell
$Db = 'transit_capture_' + (Get-Date -Format yyyyMMdd_HHmmss)
docker compose exec -T db createdb -U student -T template0 $Db
if ($LASTEXITCODE -ne 0) { throw 'New database creation failed' }
$env:DATABASE_URL = "postgresql://student:student@127.0.0.1:5432/$Db"
$env:PGCLIENTENCODING = 'UTF8'
$OutputEncoding = New-Object System.Text.UTF8Encoding($false)

function Run-Sql([string]$File, [string]$Database = $Db) {
    Get-Content -LiteralPath $File -Raw -Encoding UTF8 |
        docker compose exec -T db psql -X -U student -d $Database -v ON_ERROR_STOP=1 -P pager=off
    if ($LASTEXITCODE -ne 0) { throw "SQL failed: $File" }
}

Run-Sql 'sql/00-init.sql'
Run-Sql 'sql/ddl/01_raw_tables.sql'
Run-Sql 'sql/ddl/02_reference_tables.sql'
Run-Sql 'sql/ddl/03_bus_plan_bridge.sql'
Run-Sql 'sql/ddl/04_run_identity.sql'

py -3.13 -m venv .venv
if ($LASTEXITCODE -ne 0) { throw 'Python environment creation failed' }
$Python = '.\.venv\Scripts\python.exe'
& $Python -m pip install -r ingest/requirements.txt
if ($LASTEXITCODE -ne 0) { throw 'Dependency installation failed' }
& $Python ingest/reference_loader.py
if ($LASTEXITCODE -ne 0) { throw 'CSV loading failed' }
& $Python ingest/bus_plan_loader.py --base-url http://localhost:8080 --page-size 5000
if ($LASTEXITCODE -ne 0) { throw 'Bus-plan loading failed' }
```

The loaders read the supplied UTF-8 CSV files and page through `/buses`.
The local simulator must expose the full reference fleet (not a filtered subset).

### B. Capture the full feed

For the instructor's graded run, obtain the actual shared HTTP base URL,
WebSocket URL, access token and start schedule from the instructor. Use the
same empty database preparation above, but start only the local `db` service
and replace the local bus-plan loader call with the shared one below.
Set credentials in the current shell only; do not put them in URLs, README,
Git, screenshots, or logs. The shared instance is read-only.

```powershell
# Shared run only: enter the instructor-provided endpoints and token.
$Base = Read-Host 'Shared HTTP base URL'
$Ws = Read-Host 'Shared WebSocket positions URL'
$secure = Read-Host 'Shared access token' -AsSecureString
$env:SIM_TOKEN = [System.Net.NetworkCredential]::new('', $secure).Password
$env:API_TOKEN = $env:SIM_TOKEN
& $Python ingest/bus_plan_loader.py --base-url $Base --page-size 5000
if ($LASTEXITCODE -ne 0) { throw 'Shared bus-plan loading failed' }
& $Python ingest/ingester.py --status-url "$($Base.TrimEnd('/'))/status" --ws-url $Ws --run-clock dt
# After the run has ended and the ingester has exited:
Remove-Item Env:SIM_TOKEN, Env:API_TOKEN -ErrorAction SilentlyContinue
```

For a **local** practice run instead, start the ingester first:

```powershell
& $Python ingest/ingester.py --run-clock dt
```

Wait for `WebSocket connected`. In a second PowerShell window start the local
simulator (do not use this command on a shared instance):

```powershell
Invoke-RestMethod -Method Post -Uri http://localhost:8080/simulator/start -ContentType 'application/json' -Body '{}'
```

The ingester defaults to the assignment's device-time (`dt`) run selection;
`--run-clock st` is only the alternative used in the archived local experiment.
It polls status, preserves original JSON, writes transactional micro-batches,
and reconnects automatically. It keeps waiting by default after the feed ends.
For the graded capture, connect before the first report, keep the process running
unattended through the end and late-report drain, verify final simulator status
and counts, then stop with Ctrl+C (the program flushes pending rows on a normal
stop). Do not use a short `--seconds` limit for the graded run. A fresh run can
have different counts; do not substitute archived counts for its actual results.

Back in the first shell, check ingestion reconciliation before transformations:

```powershell
docker compose exec -T db psql -X -U student -d $Db -v ON_ERROR_STOP=1 -c "SELECT (SELECT COUNT(*) FROM raw.position) AS captured, (SELECT COALESCE(SUM(rows_inserted),0) FROM raw.load_audit) AS audited; SELECT run_no, running, finished, reports_sent FROM raw.sim_status ORDER BY status_id DESC LIMIT 5;"
```

Compare against the actual final simulator counter and keep the run evidence.
For the archived single-run dataset, `sql/analytics/133_ingestion_rate.sql`
compares records per minute with active buses / 5 (scaled by observed seconds).
That script is scoped to run 1; adapt the run filter for other runs.

### C. Transform and analyze the new capture

Run each file once in the following order against the fresh capture database.
Stop on any failed assertion; do not bypass checks or apply historical migrations
indiscriminately. These scripts include data-dependent checks (for example, fleet
and slowest-plan coverage), so a new feed must be validated on its own merits.

```powershell
$Stages = @(
    'sql/ddl/05_normalized_reference_schema.sql'
    'sql/transform/06_load_normalized_reference_core.sql'
    'sql/transform/07_load_normalized_reference_spatial.sql'
    'sql/ddl/09_data_quality_schema.sql'
    'sql/transform/10_clean_positions.sql'
    'sql/transform/11_reject_gps_jumps.sql'
    'sql/transform/12_isolate_gps_edges.sql'
    'sql/transform/13_dq_hourly_summary.sql'
    'sql/transform/14_segment_trajectory_points.sql'
    'sql/transform/15_build_bus_trajectories.sql'
    'sql/transform/16_build_zone_events.sql'
    'sql/transform/17_gps_boundary_review.sql'
    'sql/analytics/01_bus_speed.sql'
    'sql/analytics/01b_plan_speed.sql'
)
foreach ($Stage in $Stages) { Run-Sql $Stage }

docker compose exec -T db psql -X -U student -d $Db -v ON_ERROR_STOP=1 -c "CREATE INDEX idx_position_geom_utm_gist ON silver.position USING gist (ST_Transform(geom,32637)); ANALYZE silver.position;"
if ($LASTEXITCODE -ne 0) { throw 'Spatial index deployment failed' }
Run-Sql 'sql/analytics/140_demo_queries.sql'
```

The DQ stage preserves raw rows, assigns accepted/rejected records, and uses
simulated time. Trajectory segmentation precedes zone events and analytics.
Q1 is implemented by `01_bus_speed.sql` and `01b_plan_speed.sql`.
Q2's full local-run benchmark is `125_full_run_q2_benchmarks.sql` (see below).
`08_refresh_normalized_reference.sql` is a controlled reference refresh, not an
additional initial-load step. The older 02a/02b/02c/03/04/05 analytics scripts
are historical experiments and audits, not required fresh-capture stages.

## Reproduce the Saved Local Dataset (No New Capture)

This is distinct from the shared graded run and from a fresh local capture.
For the portable demo, use the Quick Start restore command. For the historical
14-stage SQL rebuild and five fingerprint checks, use a separate checkout and
Docker Compose project, with the original project's containers stopped if they
occupy the same host ports. Do not delete any volumes. In that clean environment:

```powershell
$ErrorActionPreference = 'Stop'
$env:COMPOSE_PROJECT_NAME = 'group3_reproduce'
.\tools\restore_final.ps1 -Database transit_demo_group3
# Create the fixed baseline name required by rebuild_pipeline.ps1.
# createdb refuses an existing target; never overwrite an existing database.
docker compose exec -T db createdb -U student -T transit_demo_group3 transit_local_full
if ($LASTEXITCODE -ne 0) { throw 'Baseline clone failed' }

$Rebuild = 'transit_rebuild_' + (Get-Date -Format yyyyMMdd_HHmmss)
$Dump = '/tmp/group3_raw_ref_' + [guid]::NewGuid().ToString('N') + '.dump'
docker compose exec -T db pg_dump -U student -d transit_local_full -Fc -n raw -n ref -f $Dump
if ($LASTEXITCODE -ne 0) { throw 'Raw/reference export failed' }
docker compose exec -T db createdb -U student -T template0 $Rebuild
if ($LASTEXITCODE -ne 0) { throw 'Rebuild database creation failed' }
docker compose exec -T db psql -X -U student -d $Rebuild -v ON_ERROR_STOP=1 -c "CREATE EXTENSION IF NOT EXISTS mobilitydb CASCADE; CREATE SCHEMA silver; CREATE SCHEMA dq; CREATE SCHEMA mob; CREATE SCHEMA dw;"
if ($LASTEXITCODE -ne 0) { throw 'Rebuild initialization failed' }
docker compose exec -T db pg_restore -U student -d $Rebuild --exit-on-error --no-owner --no-privileges $Dump
if ($LASTEXITCODE -ne 0) { throw 'Raw/reference restore failed' }
docker compose exec -T db rm -f $Dump
if ($LASTEXITCODE -ne 0) { throw 'Temporary dump cleanup failed' }
.\tools\rebuild_pipeline.ps1 -Database $Rebuild
```

The rebuild script checks the archived local baseline counts and compares the
new database with `transit_local_full`. It writes a new run log to
`docs/evidence/142_6_B_Reproducible_SQL_Pipeline.log`; preserve the submitted
historical log by using a separate checkout. Expected historical results:
14/14 stages, 5/5 matching fingerprints and 12 GPS advisory candidates.
The database preparation commands above are a documented reproduction procedure;
the submitted historical evidence records the successful rebuild itself.

### Q2 benchmark reproduction on a disposable clone

The saved local dataset contains the deployed GiST index, whereas the original
benchmark began without that index. Run the benchmark on a disposable clone only,
with its database-name guard and the extra index removal adjusted in memory.
No submitted SQL file is edited. The benchmark itself drops the constraint-backed
indexes inside a transaction, checks the zero-index baseline, performs one
warm-up plus five measured trials per phase, and rolls back. Do not run this
against a live ingestion database. Timing will vary by machine.

```powershell
$Bench = 'transit_bench_' + (Get-Date -Format yyyyMMdd_HHmmss)
docker compose exec -T db createdb -U student -T transit_local_full $Bench
if ($LASTEXITCODE -ne 0) { throw 'Benchmark clone failed' }
$OutputEncoding = New-Object System.Text.UTF8Encoding($false)
$Sql = Get-Content 'sql/analytics/125_full_run_q2_benchmarks.sql' -Raw -Encoding UTF8
$Sql = $Sql.Replace("current_database() <> 'transit_local_full'", "current_database() <> '$Bench'")
$Lock = 'LOCK TABLE silver.position IN ACCESS EXCLUSIVE MODE;'
if (-not $Sql.Contains($Lock)) { throw 'Benchmark anchor missing' }
$Sql = $Sql.Replace($Lock, $Lock + "`nDROP INDEX IF EXISTS silver.idx_position_geom_utm_gist;")
$Sql | docker compose exec -T db psql -X -U student -d $Bench -v ON_ERROR_STOP=1 -P pager=off
if ($LASTEXITCODE -ne 0) { throw 'Benchmark execution failed' }
```

See `docs/evidence/125_Full_Run_Q2_Benchmarks.log` for the original measured
results and `docs/evidence/133_Ingestion_Rate.csv` for the row-count report.
The exact reproduction commands above have not been rerun on an independent
computer; the existing evidence refers to the team's local environment.

## Explore Results

```powershell
docker compose exec db psql -U student -d transit_demo_group3
```

```sql
SELECT * FROM dq.summary;
SELECT * FROM dq.gps_boundary_review;
SELECT * FROM mob.bus_speed LIMIT 10;
SELECT * FROM mob.plan_speed WHERE mean_bus_run_kmh IS NOT NULL
ORDER BY mean_bus_run_kmh LIMIT 5;
SELECT * FROM mob.zone_event LIMIT 10;
```

## Project Structure

- ingest/       Python ingestion and reference loaders
- sql/ddl/      Database schemas and constraints
- sql/transform/ Data cleaning and temporal processing
- sql/analytics/ Analytical queries and index benchmarks
- simulator/    Local simulator source and Dockerfile
- data/         Reference datasets
- tools/        Utilities and database restoration
- docs/diagrams/ ER diagrams and system architecture
- docs/evidence/ Validation evidence
- backup/       Database backup files

## Pipeline Order

1. Raw schema and run identity
2. CSV reference loading and API bus-plan mapping
3. Relational normalization to 3NF
4. GPS validation and rejection classification
5. GPS edge and temporal gap segmentation
6. MobilityDB trajectory construction
7. Zone entry, exit and dwell-time extraction
8. Bus and plan analytics
9. Index benchmarking and deployment
10. Integration audit and database backup

Historical SQL scripts may contain dataset-specific checks.
They must not be executed indiscriminately against the
restored database. The restore workflow is the tested demo path.

## Final Local Run Results

| Metric | Result |
|---|---:|
| Simulator reports | 153783 |
| Captured records | 153783 |
| Capture reconciliation | 100% |
| Micro-batches | 1058 |
| Reference buses | 2090 |
| Reference plans | 57 |
| Clean GPS records | 149167 |
| Rejected records | 4616 |
| Acceptance rate | 96.998% |
| MobilityDB trajectories | 2039 |
| Temporal sequences | 3245 |
| Zone events | 16014 |
| Observed fleet distance | 61586.659 km |
| Integration checks | 27/27 |
| Backup table verification | 21/21 |

## Index Benchmark Results

Median execution times from five measured trials per phase.

| Query | Before (ms) | After (ms) | Speedup |
|---|---:|---:|---:|
| Q2-A B-tree | 5.356 | 0.014 | 382.57x |
| Q2-B GiST | 30.188 | 7.550 | 4.00x |
| Q2-C Speed Filter | 15.998 | 15.941 | 1.00x |

The existing unique simulated-time B-tree was retained.
The spatial GiST index was deployed.
The speed-filter index was not retained because the
predicate matched 95.667% of the clean records.

## Validation and Limitations

The final dataset comes from a complete local simulator run.
It is not a capture from the shared course simulator.

The local run uses server time for run identity.
The ingestion program also supports device-time assignment.

Capture completeness is based on simulator report counts.
Ground-truth fault rule matching was 98.1404%.
One reference entrance-zone link is unavailable.

Twelve residual GPS jump points were isolated into singleton
trajectory segments to prevent invalid interpolated edges.

Database restoration was verified in independent databases
within the original Docker environment. Testing on a
separate computer remains outstanding.

## Evidence

See docs/evidence for execution logs and validation results,
including the final integration and backup recovery audits.

## Group

Hajj Fleet Pulse - Group 3

## December 16 Validation Update

### Device-Time Run Assignment

- Ingester V4 unit tests: 12/12 passed.
- Python/PostgreSQL integration tests: 10/10 passed.
- Simulated-time and SQL cleaning validation: 5/5 passed.
- All 28 local clock-disagreement records were rejected.
- Device-time assignment was tested using synthetic data.
- Shared simulator validation remains outstanding.

### GPS Boundary Advisory Review

The new dq.gps_boundary_review view identifies suspicious
singleton trajectory points near high-speed edges.

It is advisory only and does not automatically reject,
delete, or modify GPS records.

Local validation identified all 12 known residual points:
5 start points, 6 end points, and 1 internal boundary.

No additional candidates were found in this local dataset.
Synthetic robustness testing demonstrated a potential
false-positive case involving consecutive GPS faults.

The existing GPS rejection rate and analytical results
remain unchanged.

Migration:

    sql/transform/17_gps_boundary_review.sql

Query on the updated database:

    SELECT * FROM dq.gps_boundary_review;

### Updated SQL Reproducibility

- SQL transformation stages: 14/14 passed.
- Rebuild data fingerprints: 5/5 identical.
- Regression fingerprints: 11/11 identical.
- Deployment checks: 4/4 passed.
- GPS advisory candidates: 12.
- Spatial index and row reconciliation: passed.

The rebuild starts from the saved raw and reference
schemas, not a new simulator capture.

Evidence:

    docs/evidence/141_1_Ingester_V4_Validation.log
    docs/evidence/141_3_B_Clock_Disagreement_Validation.log
    docs/evidence/141_3_C_2_Device_Time_Integration.log
    docs/evidence/141_4_R_Corrected_Validation.log
    docs/evidence/142_3_GPS_Robustness_Analysis.log
    docs/evidence/142_5_A_Regression_Validation.log
    docs/evidence/142_5_B_GPS_Advisory_Deployment.log
    docs/evidence/142_6_B_Reproducible_SQL_Pipeline.log

The updated December 16 backup passed local recovery validation: 7/7 baseline counts and 12/12 data fingerprints.
Independent-computer testing remains outstanding.

## Historical Reproducibility Validation - December 15

Validated on December 15, 2026.

The complete SQL transformation pipeline was executed
against an isolated database restored from the original
raw and reference data.

- SQL scripts passed: 13/13
- Raw GPS records: 153,783
- Clean GPS records: 149,167
- Rejected records: 4,616
- Rejection reasons: 8,188
- MobilityDB trajectories: 2,039
- Temporal sequences: 3,245
- Zone events: 16,014
- Bus analytics rows: 2,039
- Plan analytics rows: 57
- Spatial index deployment: PASSED
- Row-count reconciliation: PASSED
- Four data fingerprints: IDENTICAL

The rebuild script is available at:

    tools/rebuild_pipeline.ps1

It requires an isolated database containing the raw and
reference schemas from the validated local capture, plus the fixed
comparison database `transit_local_full` (see the reproduction runbook above).

Evidence:

    docs/evidence/134_Reproducible_SQL_Pipeline.log

## Dataset Scope and Limitations

The reported results are based on a complete local
simulator run using the course fault configuration.

The simulator emitted 153,783 reports, and all 153,783
were captured and reconciled against the load audit.

The estimated ingestion-rate model is not the actual
simulator report count.

Local validation does not independently establish
completion of the instructor's shared graded feed.

## AI Assistance and Development Tools

ChatGPT by OpenAI was used to assist with:

- Python ingestion design and code generation.
- SQL schema design and normalization.
- Data-quality rules and debugging.
- MobilityDB trajectory and zone-event construction.
- Analytics and index benchmarking.
- PowerShell automation and validation scripts.
- Documentation and report preparation.

Generated code was executed and iteratively tested
in the team's local development environment.

Development tools include Python, PostgreSQL, PostGIS,
MobilityDB, Docker Desktop, Docker Compose, WSL2,
PowerShell, Visual Studio Code, DBeaver, and Git.

Team members are responsible for understanding,
reviewing, and explaining all submitted code and results. 

## 👥 Project Team — Group 3

| [@nfHimdi](https://github.com/nfHimdi) | [@Alaa-Alnour](https://github.com/Alaa-Alnour) | [@ziadfAlharish](https://github.com/ziadfAlharish) | [@zyad](https://github.com/zyad) |
| :---: | :---: | :---: | :---: |
| ![](https://github.com/nfHimdi.png?size=100) | ![](https://github.com/Alaa-Alnour.png?size=100) | ![](https://github.com/ziadfAlharish.png?size=100) | ![](https://github.com/zyad.png?size=100) |
| Team Member | Team Member | Team Member | Team Member |

