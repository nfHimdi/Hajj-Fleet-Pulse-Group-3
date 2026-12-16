# Hajj Fleet Pulse — Group 3
## Normalized reference schema | implementation record
Source: `ref_norm_schema_inventory.sql` (PostgreSQL 17.5 schema-only dump from `transit_3nf_test_20261210_235823`). Scope: `ref_norm` only. Counts from successful local migration evidence 47–50, not from the schema-only dump.

### Physical relationships

| Child foreign key | Parent key | Parent per child | Children per parent |
|---|---|---|---|
| `bus.carrier_code` | `carrier.carrier_code` | 1 | 0..many |
| `bus_plan.b_id` | `bus.bus_id` | 1 | 0..1 |
| `bus_plan.plan_id` | `plan.plan_id` | 1 | 0..many |
| `carrier.company_id` | `company.company_id` | 1 | 0..many |
| `office.company_id` | `company.company_id` | 1 | 0..many |
| `plan.office_id` | `office.office_id` | 1 | 0..many |
| `plan.plan_type_id` | `plan_type.plan_type_id` | 1 | 0..many |
| `plan.transport_type_id` | `transport_type.transport_type_id` | 0..1 | 0..many |
| `plan_zone.plan_id` | `plan.plan_id` | 1 | 0..many |
| `plan_zone.zone_id` | `zone.zone_id` | 0..1 | 0..many |
| `zone.geometry_id` | `zone_geometry.geometry_id` | 1 | 0..many |
| `zone.key_point_id` | `zone_geometry.geometry_id` | 0..1 | 0..many |

### Normalization rationale

- Carrier code identifies carrier name and service company in the tested source; the migration validates this dependency. Company name is unique. The bus refers to the carrier rather than repeating these attributes. If the official source violates the dependency, revise the model rather than discard conflicting rows.
- An office is identified by the pair (company_id, office_number), not by office number alone. Office 132 was shared by two companies in the local source. Plans reference offices; bus service company and plan owner company remain independent (61 observed differences).
- Plan and transport types have separate unique lookup names. Plan counts and timings remain plan attributes.
- The bus_plan primary key is b_id: at most one mapping per bus; a plan may have many buses. The synthetic flag remains a mapping attribute.
- plan_zone is keyed by (plan_id, role); source names remain attached to the original role. zone_id is nullable. Five role slots per plan are produced by the migration, not guaranteed by PK alone.
- zone is uniquely identified by (geometry_id, key_point_id) with NULLS NOT DISTINCT, as well as zone_id. Source geometry is stored in zone_geometry (EPSG:4326); geom_utm (EPSG:32637) is a materialized analytical geometry derived from source shapes and key points. Treat it as controlled derived data, refreshed by the migration; do not claim the database enforces all derivation or point-coverage rules.
- Deduplication by ST_Equals is a load-time rule, not a uniqueness constraint in this DDL. Optional key_point_id is a foreign key to zone_geometry; the FK alone does not enforce Point type.
- 3NF is justified for the modeled functional dependencies, not by row counts or foreign keys alone. The derived geom_utm is a documented materialization; its consistency must be maintained.

### Verified local snapshot

| Table | Rows |
|---|---:|
| `bus` | 2,090 |
| `bus_plan` | 2,090 |
| `carrier` | 15 |
| `company` | 3 |
| `office` | 22 |
| `plan` | 57 |
| `plan_type` | 2 |
| `plan_zone` | 285 |
| `transport_type` | 1 |
| `zone` | 36 |
| `zone_geometry` | 65 |
| Total | 4,666 |

11 primary keys, 12 foreign keys, 6 UNIQUE constraints, 17 explicit CHECK constraints; information_schema reported 45 CHECK entries including NOT NULL entries (74 total entries). 11 explicit secondary indexes, including 2 GiST.

Local migration: 285 plan-role links, 284 available, 1 missing; 36 unique base geometries out of 284 references (87.32% potential redundancy reduction), 65 stored geometries including key points, 36 operational zones, 30 expanded links and 0 uncovered key points. Six representative negative constraint tests passed and rolled back; six original source tables matched by counts and MD5 fingerprints (371,355 rows).

### Deployment boundary

These results apply to the restored local test database. Production/local-main migration and an explicit refresh path from staging loaders remain pending. Existing `ref.buses`, `ref.plans` and `ref.bus_plan` are staging sources; `ref_norm` is the analytical reference model. Do not execute the schema inventory as a migration. Official feed verification is separate.

### Full field inventory

#### `bus`

| Column | PostgreSQL type | Nullable | Key |
|---|---|---|---|
| `bus_id` | `bigint` | No | PK |
| `carrier_code` | `text` | No | FK |
| `plate` | `text` | No | UQ |
| `category` | `text` | Yes | — |
| `seats` | `integer` | Yes | — |

#### `bus_plan`

| Column | PostgreSQL type | Nullable | Key |
|---|---|---|---|
| `b_id` | `bigint` | No | PK, FK |
| `plan_id` | `uuid` | No | FK |
| `synthetic` | `boolean` | No | — |

#### `carrier`

| Column | PostgreSQL type | Nullable | Key |
|---|---|---|---|
| `carrier_code` | `text` | No | PK |
| `carrier_name_en` | `text` | No | — |
| `company_id` | `bigint` | No | FK |

#### `company`

| Column | PostgreSQL type | Nullable | Key |
|---|---|---|---|
| `company_id` | `bigint` | No | PK |
| `company_name` | `text` | No | UQ |

#### `office`

| Column | PostgreSQL type | Nullable | Key |
|---|---|---|---|
| `office_id` | `bigint` | No | PK |
| `company_id` | `bigint` | No | FK |
| `office_number` | `text` | No | — |

Composite unique: `(company_id, office_number)`.

#### `plan`

| Column | PostgreSQL type | Nullable | Key |
|---|---|---|---|
| `plan_id` | `uuid` | No | PK |
| `office_id` | `bigint` | No | FK |
| `plan_type_id` | `bigint` | No | FK |
| `transport_type_id` | `bigint` | Yes | FK |
| `period` | `text` | Yes | — |
| `number_of_buses` | `integer` | Yes | — |
| `allocated_haj` | `integer` | Yes | — |
| `timing_start_at` | `time` | Yes | — |
| `timing_start_at_hijri` | `integer` | Yes | — |
| `timing_end_at` | `time` | Yes | — |
| `timing_end_at_hijri` | `integer` | Yes | — |
| `path_geom` | `geometry(LineString,4326)` | Yes | — |
| `internal_path` | `geometry(LineString,4326)` | Yes | — |
| `updated_at` | `timestamp` | Yes | — |

#### `plan_type`

| Column | PostgreSQL type | Nullable | Key |
|---|---|---|---|
| `plan_type_id` | `bigint` | No | PK |
| `plan_type_name` | `text` | No | UQ |

#### `plan_zone`

| Column | PostgreSQL type | Nullable | Key |
|---|---|---|---|
| `plan_id` | `uuid` | No | PK, FK |
| `role` | `text` | No | PK |
| `zone_id` | `bigint` | Yes | FK |
| `source_zone_name` | `text` | Yes | — |

#### `transport_type`

| Column | PostgreSQL type | Nullable | Key |
|---|---|---|---|
| `transport_type_id` | `bigint` | No | PK |
| `transport_type_name` | `text` | No | UQ |

#### `zone`

| Column | PostgreSQL type | Nullable | Key |
|---|---|---|---|
| `zone_id` | `bigint` | No | PK |
| `geometry_id` | `bigint` | No | FK |
| `key_point_id` | `bigint` | Yes | FK |
| `geom_utm` | `geometry(Geometry,32637)` | No | — |

Composite unique: `(geometry_id, key_point_id)` NULLS NOT DISTINCT.

#### `zone_geometry`

| Column | PostgreSQL type | Nullable | Key |
|---|---|---|---|
| `geometry_id` | `bigint` | No | PK |
| `geom` | `geometry(Geometry,4326)` | No | — |
