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

## Explore Results

```powershell
docker compose exec db psql -U student -d transit_demo_group3
```

```sql
SELECT * FROM dq.summary;
SELECT * FROM dq.gps_boundary_review;
SELECT * FROM mob.bus_speed LIMIT 10;
SELECT * FROM mob.plan_speed ORDER BY mean_bus_run_kmh LIMIT 5;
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
reference schemas from the validated local capture.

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

