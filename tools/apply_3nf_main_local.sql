-- Hajj Fleet Pulse | Group 3 | One-time local deployment wrapper
-- Do not run this in addition to steps 05/06/07 on the same database.
-- The original three files remain the canonical reusable migration steps.
\set ON_ERROR_STOP on
BEGIN;
SET LOCAL lock_timeout = '10s';
DO $$
BEGIN
    IF current_database() <> 'transit' THEN
        RAISE EXCEPTION 'This deployment is restricted to the local transit database';
    END IF;
    IF EXISTS (SELECT 1 FROM pg_namespace WHERE nspname = 'ref_norm') THEN
        RAISE EXCEPTION 'ref_norm already exists; inspect before proceeding';
    END IF;
END $$;
LOCK TABLE raw.position, raw.sim_status, raw.load_audit,
           ref.buses, ref.plans, ref.bus_plan IN SHARE MODE;
CREATE TEMP TABLE migration_source_baseline (
    table_name text PRIMARY KEY,
    row_count bigint NOT NULL,
    fingerprint text NOT NULL
) ON COMMIT DROP;
DO $$
DECLARE
    t text;
    n bigint;
    h text;
    expected_counts bigint[] := ARRAY[365912,55,1151,2090,57,2090]::bigint[];
    i integer := 0;
BEGIN
    FOREACH t IN ARRAY ARRAY['raw.position','raw.sim_status','raw.load_audit',
                             'ref.buses','ref.plans','ref.bus_plan'] LOOP
        i := i+1;
        EXECUTE format('SELECT count(*), md5(coalesce(string_agg(row_hash, '''' ORDER BY row_hash), '''')) FROM (SELECT md5(to_jsonb(s)::text) AS row_hash FROM %s s) x', t)
            INTO n,h;
        IF n <> expected_counts[i] THEN
            RAISE EXCEPTION 'Unexpected source baseline for %: %', t,n;
        END IF;
        INSERT INTO migration_source_baseline VALUES (t,n,h);
    END LOOP;
    IF (SELECT sum(rows_inserted) FROM raw.load_audit) IS DISTINCT FROM 365912::bigint
       OR (SELECT count(DISTINCT run_window_start) FROM raw.position) <> 11
       OR EXISTS (SELECT 1 FROM raw.position WHERE run_window_start IS NULL) THEN
        RAISE EXCEPTION 'Ingestion audit baseline mismatch';
    END IF;
    RAISE NOTICE 'Main source baseline: PASSED';
END $$;

-- Verified source: 05_normalized_reference_schema.sql
-- SHA256: 00043c256f5907bbb1ef2adb755e9c34195666d036310c655f2d9a4990ba9982
-- Hajj Fleet Pulse | Group 3
-- Candidate 3NF reference schema. Run in the isolated test database first.
-- Existing ref.* source tables and raw.* ingestion tables remain untouched.
-- A separate migration will populate and validate these tables.



CREATE SCHEMA ref_norm;

CREATE TABLE ref_norm.company (
    company_id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    company_name text NOT NULL UNIQUE CHECK (btrim(company_name) <> '')
);

CREATE TABLE ref_norm.office (
    office_id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    company_id bigint NOT NULL REFERENCES ref_norm.company(company_id),
    office_number text NOT NULL CHECK (btrim(office_number) <> ''),
    UNIQUE (company_id, office_number)
);

-- Candidate business rule: a carrier code identifies one service company.
-- The population script must reject conflicting source rows, not pick one.
CREATE TABLE ref_norm.carrier (
    carrier_code text PRIMARY KEY CHECK (btrim(carrier_code) <> ''),
    carrier_name_en text NOT NULL CHECK (btrim(carrier_name_en) <> ''),
    company_id bigint NOT NULL REFERENCES ref_norm.company(company_id)
);

CREATE TABLE ref_norm.bus (
    bus_id bigint PRIMARY KEY,
    carrier_code text NOT NULL REFERENCES ref_norm.carrier(carrier_code),
    plate text NOT NULL UNIQUE CHECK (btrim(plate) <> ''),
    category text,
    seats integer CHECK (seats > 0)
);

CREATE TABLE ref_norm.plan_type (
    plan_type_id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    plan_type_name text NOT NULL UNIQUE CHECK (btrim(plan_type_name) <> '')
);

CREATE TABLE ref_norm.transport_type (
    transport_type_id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    transport_type_name text NOT NULL UNIQUE CHECK (btrim(transport_type_name) <> '')
);

CREATE TABLE ref_norm.plan (
    plan_id uuid PRIMARY KEY,
    office_id bigint NOT NULL REFERENCES ref_norm.office(office_id),
    plan_type_id bigint NOT NULL REFERENCES ref_norm.plan_type(plan_type_id),
    transport_type_id bigint REFERENCES ref_norm.transport_type(transport_type_id),
    period text,
    number_of_buses integer CHECK (number_of_buses >= 0),
    allocated_haj integer CHECK (allocated_haj >= 0),
    timing_start_at time,
    timing_start_at_hijri integer CHECK (timing_start_at_hijri BETWEEN 1 AND 30),
    timing_end_at time,
    timing_end_at_hijri integer CHECK (timing_end_at_hijri BETWEEN 1 AND 30),
    path_geom geometry(LineString, 4326),
    internal_path geometry(LineString, 4326),
    updated_at timestamp
);

-- Source geometries are deduplicated by ST_Equals during population.
-- Do not assume that different source names imply different geometry.
CREATE TABLE ref_norm.zone_geometry (
    geometry_id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    geom geometry(Geometry, 4326) NOT NULL,
    CHECK (ST_GeometryType(geom) IN ('ST_Point', 'ST_Polygon', 'ST_MultiPolygon')),
    CHECK (NOT ST_IsEmpty(geom) AND ST_IsValid(geom))
);

-- A zone is an operational geometry plus an optional explicit source key point.
-- geom_utm is a materialized, derived analytical shape (not a source geometry).
-- Population must ensure explicit key points are points and covered by geom_utm.
CREATE TABLE ref_norm.zone (
    zone_id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    geometry_id bigint NOT NULL REFERENCES ref_norm.zone_geometry(geometry_id),
    key_point_id bigint REFERENCES ref_norm.zone_geometry(geometry_id),
    geom_utm geometry(Geometry, 32637) NOT NULL,
    UNIQUE NULLS NOT DISTINCT (geometry_id, key_point_id),
    CHECK (ST_GeometryType(geom_utm) IN ('ST_Point', 'ST_Polygon', 'ST_MultiPolygon')),
    CHECK (NOT ST_IsEmpty(geom_utm) AND ST_IsValid(geom_utm))
);

-- Keep all plan-role slots, even when a source geometry is missing.
-- Names are original labels for a particular plan-role association.
CREATE TABLE ref_norm.plan_zone (
    plan_id uuid NOT NULL REFERENCES ref_norm.plan(plan_id),
    role text NOT NULL CHECK (role IN ('get_parking', 'set_parking', 'pickup', 'entrance', 'dropoff')),
    zone_id bigint REFERENCES ref_norm.zone(zone_id),
    source_zone_name text,
    PRIMARY KEY (plan_id, role)
);

CREATE TABLE ref_norm.bus_plan (
    b_id bigint PRIMARY KEY REFERENCES ref_norm.bus(bus_id),
    plan_id uuid NOT NULL REFERENCES ref_norm.plan(plan_id),
    synthetic boolean NOT NULL
);

CREATE INDEX idx_norm_office_company ON ref_norm.office(company_id);
CREATE INDEX idx_norm_carrier_company ON ref_norm.carrier(company_id);
CREATE INDEX idx_norm_bus_carrier ON ref_norm.bus(carrier_code);
CREATE INDEX idx_norm_plan_office ON ref_norm.plan(office_id);
CREATE INDEX idx_norm_plan_type ON ref_norm.plan(plan_type_id);
CREATE INDEX idx_norm_plan_transport ON ref_norm.plan(transport_type_id);
CREATE INDEX idx_norm_bus_plan_plan ON ref_norm.bus_plan(plan_id);
CREATE INDEX idx_norm_plan_zone_zone ON ref_norm.plan_zone(zone_id);
CREATE INDEX idx_norm_zone_key_point ON ref_norm.zone(key_point_id);
CREATE INDEX idx_norm_zone_source_geom ON ref_norm.zone_geometry USING gist (geom);
CREATE INDEX idx_norm_zone_utm ON ref_norm.zone USING gist (geom_utm);




-- Verified source: 06_load_normalized_reference_core.sql
-- SHA256: cdabdf9e6b711b9e5eafae914f26ca3bf1f6bcc7a03d45dd1aa1151bb637a4f1
-- Hajj Fleet Pulse | Group 3
-- Step 06: populate the non-zone reference model from the staging tables.
-- Execute against the isolated test database first.
-- This is a one-time initial load, not an incremental refresh.



-- A consistent source snapshot, and no concurrent changes to target tables.
LOCK TABLE ref.buses, ref.plans, ref.bus_plan IN SHARE MODE;
LOCK TABLE ref_norm.company, ref_norm.office, ref_norm.carrier,
    ref_norm.bus, ref_norm.plan_type, ref_norm.transport_type,
    ref_norm.plan, ref_norm.bus_plan IN SHARE ROW EXCLUSIVE MODE;

DO $$
BEGIN
    IF EXISTS (SELECT 1 FROM ref_norm.company)
       OR EXISTS (SELECT 1 FROM ref_norm.office)
       OR EXISTS (SELECT 1 FROM ref_norm.carrier)
       OR EXISTS (SELECT 1 FROM ref_norm.bus)
       OR EXISTS (SELECT 1 FROM ref_norm.plan_type)
       OR EXISTS (SELECT 1 FROM ref_norm.transport_type)
       OR EXISTS (SELECT 1 FROM ref_norm.plan)
       OR EXISTS (SELECT 1 FROM ref_norm.bus_plan) THEN
        RAISE EXCEPTION 'Initial load requires empty core target tables';
    END IF;

    IF NOT EXISTS (SELECT 1 FROM ref.buses)
       OR NOT EXISTS (SELECT 1 FROM ref.plans) THEN
        RAISE EXCEPTION 'Reference staging tables are empty';
    END IF;

    -- Validate the functional dependency before moving company to carrier.
    IF EXISTS (
        SELECT carrier_code
        FROM ref.buses
        GROUP BY carrier_code
        HAVING COUNT(DISTINCT (carrier_name_en, service_company)) <> 1
    ) THEN
        RAISE EXCEPTION 'Carrier functional dependency conflict';
    END IF;
END $$;

INSERT INTO ref_norm.company (company_name)
SELECT service_company FROM ref.buses
UNION
SELECT owner_company_name FROM ref.plans;

INSERT INTO ref_norm.office (company_id, office_number)
SELECT DISTINCT c.company_id, p.owner_office_number
FROM ref.plans p
JOIN ref_norm.company c ON c.company_name = p.owner_company_name;

INSERT INTO ref_norm.carrier (carrier_code, carrier_name_en, company_id)
SELECT DISTINCT b.carrier_code, b.carrier_name_en, c.company_id
FROM ref.buses b
JOIN ref_norm.company c ON c.company_name = b.service_company;

INSERT INTO ref_norm.bus (bus_id, carrier_code, plate, category, seats)
SELECT bus_id, carrier_code, plate, category, seats
FROM ref.buses;

INSERT INTO ref_norm.plan_type (plan_type_name)
SELECT DISTINCT plan_type_name FROM ref.plans;

INSERT INTO ref_norm.transport_type (transport_type_name)
SELECT DISTINCT transport_type_name FROM ref.plans
WHERE transport_type_name IS NOT NULL;

INSERT INTO ref_norm.plan (
    plan_id, office_id, plan_type_id, transport_type_id, period,
    number_of_buses, allocated_haj, timing_start_at, timing_start_at_hijri,
    timing_end_at, timing_end_at_hijri, path_geom, internal_path, updated_at
)
SELECT p.plan_id, o.office_id, pt.plan_type_id, tt.transport_type_id, p.period,
    p.number_of_buses, p.allocated_haj, p.timing_start_at, p.timing_start_at_hijri,
    p.timing_end_at, p.timing_end_at_hijri, p.path_geom, p.internal_path, p.updated_at
FROM ref.plans p
JOIN ref_norm.company c ON c.company_name = p.owner_company_name
JOIN ref_norm.office o ON o.company_id = c.company_id
    AND o.office_number = p.owner_office_number
JOIN ref_norm.plan_type pt ON pt.plan_type_name = p.plan_type_name
LEFT JOIN ref_norm.transport_type tt ON tt.transport_type_name = p.transport_type_name;

INSERT INTO ref_norm.bus_plan (b_id, plan_id, synthetic)
SELECT b_id, plan_id, synthetic FROM ref.bus_plan;

-- Count and full value round-trip checks for migrated attributes.
-- Equal counts + an empty source EXCEPT ALL reconstructed result imply
-- equality of the corresponding multisets, including NULLs.
DO $$
BEGIN
    IF (SELECT COUNT(*) FROM ref_norm.bus) <> (SELECT COUNT(*) FROM ref.buses)
       OR (SELECT COUNT(*) FROM ref_norm.plan) <> (SELECT COUNT(*) FROM ref.plans)
       OR (SELECT COUNT(*) FROM ref_norm.bus_plan) <> (SELECT COUNT(*) FROM ref.bus_plan)
    THEN
        RAISE EXCEPTION 'Core reference row counts differ';
    END IF;

    IF EXISTS (
        SELECT service_company, bus_id, carrier_code, carrier_name_en,
               plate, category, seats
        FROM ref.buses
        EXCEPT ALL
        SELECT co.company_name, b.bus_id, b.carrier_code, ca.carrier_name_en,
               b.plate, b.category, b.seats
        FROM ref_norm.bus b
        JOIN ref_norm.carrier ca ON ca.carrier_code = b.carrier_code
        JOIN ref_norm.company co ON co.company_id = ca.company_id
    ) THEN
        RAISE EXCEPTION 'Bus attribute round-trip mismatch';
    END IF;

    IF EXISTS (
        SELECT plan_id, owner_company_name, owner_office_number, plan_type_name,
               period, transport_type_name, number_of_buses, allocated_haj,
               timing_start_at, timing_start_at_hijri,
               timing_end_at, timing_end_at_hijri,
               ST_AsEWKB(path_geom), ST_AsEWKB(internal_path), updated_at
        FROM ref.plans
        EXCEPT ALL
        SELECT p.plan_id, co.company_name, o.office_number, pt.plan_type_name,
               p.period, tt.transport_type_name, p.number_of_buses, p.allocated_haj,
               p.timing_start_at, p.timing_start_at_hijri,
               p.timing_end_at, p.timing_end_at_hijri,
               ST_AsEWKB(p.path_geom), ST_AsEWKB(p.internal_path), p.updated_at
        FROM ref_norm.plan p
        JOIN ref_norm.office o ON o.office_id = p.office_id
        JOIN ref_norm.company co ON co.company_id = o.company_id
        JOIN ref_norm.plan_type pt ON pt.plan_type_id = p.plan_type_id
        LEFT JOIN ref_norm.transport_type tt ON tt.transport_type_id = p.transport_type_id
    ) THEN
        RAISE EXCEPTION 'Plan attribute round-trip mismatch';
    END IF;

    IF EXISTS (
        SELECT b_id, plan_id, synthetic FROM ref.bus_plan
        EXCEPT ALL
        SELECT b_id, plan_id, synthetic FROM ref_norm.bus_plan
    ) THEN
        RAISE EXCEPTION 'Bus-plan assignment round-trip mismatch';
    END IF;
    RAISE NOTICE 'Core reference round-trip checks: PASSED';
END $$;



SELECT 'company' AS table_name, COUNT(*) AS records FROM ref_norm.company
UNION ALL SELECT 'office', COUNT(*) FROM ref_norm.office
UNION ALL SELECT 'carrier', COUNT(*) FROM ref_norm.carrier
UNION ALL SELECT 'bus', COUNT(*) FROM ref_norm.bus
UNION ALL SELECT 'plan_type', COUNT(*) FROM ref_norm.plan_type
UNION ALL SELECT 'transport_type', COUNT(*) FROM ref_norm.transport_type
UNION ALL SELECT 'plan', COUNT(*) FROM ref_norm.plan
UNION ALL SELECT 'bus_plan', COUNT(*) FROM ref_norm.bus_plan
UNION ALL SELECT 'zone_geometry', COUNT(*) FROM ref_norm.zone_geometry
UNION ALL SELECT 'zone', COUNT(*) FROM ref_norm.zone
UNION ALL SELECT 'plan_zone', COUNT(*) FROM ref_norm.plan_zone;

SELECT COUNT(*) AS company_differences
FROM ref_norm.bus_plan bp
JOIN ref_norm.bus b ON b.bus_id = bp.b_id
JOIN ref_norm.carrier ca ON ca.carrier_code = b.carrier_code
JOIN ref_norm.plan p ON p.plan_id = bp.plan_id
JOIN ref_norm.office o ON o.office_id = p.office_id
WHERE ca.company_id IS DISTINCT FROM o.company_id;


-- Verified source: 07_load_normalized_reference_spatial.sql
-- SHA256: 640100ad58705a1f3eace76574c4afe757444e5c6ad98cc98e637fab95e3c1ec
-- Hajj Fleet Pulse | Group 3
-- Initial spatial normalization. Run on the isolated test DB first.
-- Source geometry is retained in ref.plans; ref_norm uses topological
-- deduplication, not necessarily identical vertex order or WKB.
-- Simulator data.py _point / geo.py vertex_mean: average exterior vertices,
-- excluding each closing vertex, in WGS84 (not an area-weighted centroid).


LOCK TABLE ref.plans IN SHARE MODE;
LOCK TABLE ref_norm.plan IN SHARE MODE;
LOCK TABLE ref_norm.zone_geometry, ref_norm.zone, ref_norm.plan_zone
    IN SHARE ROW EXCLUSIVE MODE;

DO $$
BEGIN
    IF EXISTS (SELECT 1 FROM ref_norm.zone_geometry)
       OR EXISTS (SELECT 1 FROM ref_norm.zone)
       OR EXISTS (SELECT 1 FROM ref_norm.plan_zone) THEN
        RAISE EXCEPTION 'Initial spatial load requires empty target tables';
    END IF;
    IF NOT EXISTS (SELECT 1 FROM ref.plans) OR EXISTS (
        SELECT plan_id FROM ref.plans EXCEPT SELECT plan_id FROM ref_norm.plan
    ) OR EXISTS (
        SELECT plan_id FROM ref_norm.plan EXCEPT SELECT plan_id FROM ref.plans
    ) THEN
        RAISE EXCEPTION 'Core plan migration is incomplete or inconsistent';
    END IF;
    -- Current dataset has both entrance fields present or both absent.
    -- Do not silently conflate a missing polygon with a missing point.
    IF EXISTS (SELECT 1 FROM ref.plans
        WHERE (entrance_polygon IS NULL) <> (entrance_point_geom IS NULL)) THEN
        RAISE EXCEPTION 'Partial entrance geometry requires an explicit migration policy';
    END IF;
END $$;

CREATE TEMP TABLE zone_source ON COMMIT DROP AS
SELECT p.plan_id, v.role, v.source_zone_name, v.geom,
       CASE WHEN v.role = 'entrance' THEN p.entrance_point_geom
            WHEN ST_GeometryType(v.geom) = 'ST_Point' THEN v.geom
            WHEN v.geom IS NOT NULL THEN k.key_geom
       END AS key_geom
FROM ref.plans p
CROSS JOIN LATERAL (VALUES
    ('get_parking', p.get_parking_name, p.get_parking_geom::geometry),
    ('set_parking', p.set_parking_name, p.set_parking_geom::geometry),
    ('pickup', p.start_point_name, p.start_point_geom::geometry),
    ('entrance', p.entrance_name, p.entrance_polygon::geometry),
    ('dropoff', p.end_point_name, p.end_geom::geometry)
) AS v(role, source_zone_name, geom)
LEFT JOIN LATERAL (
    SELECT ST_SetSRID(ST_MakePoint(
        avg(ST_X(vertex.geom) ORDER BY part.path, vertex.path),
        avg(ST_Y(vertex.geom) ORDER BY part.path, vertex.path)
    ), 4326) AS key_geom
    FROM ST_Dump(ST_CollectionExtract(v.geom, 3)) AS part
    CROSS JOIN LATERAL ST_DumpPoints(ST_ExteriorRing(part.geom)) AS vertex
    WHERE vertex.path[1] < ST_NPoints(ST_ExteriorRing(part.geom))
) k ON true;
ALTER TABLE zone_source ADD PRIMARY KEY (plan_id, role);

DO $$
BEGIN
    IF EXISTS (SELECT 1 FROM zone_source WHERE
        (geom IS NULL) <> (key_geom IS NULL)
        OR (geom IS NOT NULL AND (
            ST_SRID(geom) <> 4326 OR ST_IsEmpty(geom) OR NOT ST_IsValid(geom)
            OR ST_GeometryType(geom) NOT IN ('ST_Point','ST_Polygon','ST_MultiPolygon')
            OR ST_SRID(key_geom) <> 4326 OR ST_IsEmpty(key_geom)
            OR NOT ST_IsValid(key_geom) OR ST_GeometryType(key_geom) <> 'ST_Point'
        ))) THEN
        RAISE EXCEPTION 'Invalid source geometry or operational key point';
    END IF;
END $$;

-- Deduplicate BOTH source shapes and operational points, across all roles.
-- First collapse identical EWKB, then use topological equality for variants.
CREATE TEMP TABLE geometry_candidates ON COMMIT DROP AS
WITH candidates AS (
    SELECT ST_AsEWKB(geom) AS wkb FROM zone_source WHERE geom IS NOT NULL
    UNION
    SELECT ST_AsEWKB(key_geom) FROM zone_source WHERE key_geom IS NOT NULL
)
SELECT row_number() OVER (ORDER BY wkb) AS candidate_id,
       ST_GeomFromEWKB(wkb) AS geom
FROM candidates;

INSERT INTO ref_norm.zone_geometry (geom)
SELECT a.geom FROM geometry_candidates a
WHERE NOT EXISTS (
    SELECT 1 FROM geometry_candidates b
    WHERE b.candidate_id < a.candidate_id AND ST_Equals(a.geom, b.geom)
)
ORDER BY a.candidate_id;

CREATE TEMP TABLE zone_map ON COMMIT DROP AS
SELECT s.plan_id, s.role, s.source_zone_name,
       g.geometry_id, k.geometry_id AS key_point_id
FROM zone_source s
LEFT JOIN ref_norm.zone_geometry g ON ST_Equals(s.geom, g.geom)
LEFT JOIN ref_norm.zone_geometry k ON ST_Equals(s.key_geom, k.geom);
ALTER TABLE zone_map ADD PRIMARY KEY (plan_id, role);

-- Analytical geometry: metric projection; expand only when the simulator's
-- key point is not covered. Union with a 50 m point buffer preserves the
-- original area, unlike replacing it with a buffer or moving the key point.
WITH pairs AS (
    SELECT DISTINCT geometry_id, key_point_id FROM zone_map
    WHERE geometry_id IS NOT NULL AND key_point_id IS NOT NULL
), projected AS (
    SELECT p.*, ST_Transform(g.geom,32637) AS shape_m,
           ST_Transform(k.geom,32637) AS point_m
    FROM pairs p
    JOIN ref_norm.zone_geometry g ON g.geometry_id=p.geometry_id
    JOIN ref_norm.zone_geometry k ON k.geometry_id=p.key_point_id
)
INSERT INTO ref_norm.zone (geometry_id,key_point_id,geom_utm)
SELECT geometry_id,key_point_id,
       CASE WHEN ST_Covers(shape_m,point_m) THEN shape_m
            ELSE ST_Union(shape_m,ST_Buffer(point_m,50.0)) END
FROM projected ORDER BY geometry_id,key_point_id;

INSERT INTO ref_norm.plan_zone (plan_id,role,zone_id,source_zone_name)
SELECT m.plan_id,m.role,z.zone_id,m.source_zone_name
FROM zone_map m
LEFT JOIN ref_norm.zone z ON z.geometry_id=m.geometry_id
    AND z.key_point_id IS NOT DISTINCT FROM m.key_point_id;

DO $$
BEGIN
    IF (SELECT count(*) FROM ref_norm.plan_zone) <> 5*(SELECT count(*) FROM ref.plans)
       OR (SELECT count(*) FROM zone_source) <> (SELECT count(*) FROM ref_norm.plan_zone) THEN
        RAISE EXCEPTION 'Plan-role count mismatch';
    END IF;
    IF EXISTS (
        SELECT 1 FROM zone_source s
        LEFT JOIN ref_norm.plan_zone p ON p.plan_id=s.plan_id AND p.role=s.role
        LEFT JOIN ref_norm.zone z ON z.zone_id=p.zone_id
        LEFT JOIN ref_norm.zone_geometry g ON g.geometry_id=z.geometry_id
        LEFT JOIN ref_norm.zone_geometry k ON k.geometry_id=z.key_point_id
        WHERE p.plan_id IS NULL OR p.source_zone_name IS DISTINCT FROM s.source_zone_name
          OR (s.geom IS NULL) <> (p.zone_id IS NULL)
          OR (s.geom IS NOT NULL AND (
            ST_Equals(s.geom,g.geom) IS DISTINCT FROM true
            OR ST_Equals(s.key_geom,k.geom) IS DISTINCT FROM true
          ))
    ) THEN RAISE EXCEPTION 'Spatial round-trip mismatch'; END IF;
    IF EXISTS (
        SELECT 1 FROM ref_norm.zone_geometry a JOIN ref_norm.zone_geometry b
        ON a.geometry_id < b.geometry_id AND ST_Equals(a.geom,b.geom)
    ) THEN RAISE EXCEPTION 'Duplicate spatial geometries remain'; END IF;
    IF EXISTS (
        SELECT 1 FROM ref_norm.zone z
        JOIN ref_norm.zone_geometry g ON g.geometry_id=z.geometry_id
        LEFT JOIN ref_norm.zone_geometry k ON k.geometry_id=z.key_point_id
        WHERE k.geometry_id IS NULL OR ST_GeometryType(k.geom) <> 'ST_Point'
          OR ST_Covers(z.geom_utm,ST_Transform(k.geom,32637)) IS DISTINCT FROM true
          OR ST_Area(ST_Difference(ST_Transform(g.geom,32637),z.geom_utm)) > 0.0001
    ) THEN RAISE EXCEPTION 'Metric zone coverage validation failed'; END IF;
    RAISE NOTICE 'Spatial round-trip, deduplication and key-point coverage: PASSED';
END $$;


SELECT 'plan_zone' AS metric,count(*) AS result FROM ref_norm.plan_zone
UNION ALL SELECT 'available_zone_links',count(*) FROM ref_norm.plan_zone WHERE zone_id IS NOT NULL
UNION ALL SELECT 'missing_zone_links',count(*) FROM ref_norm.plan_zone WHERE zone_id IS NULL
UNION ALL SELECT 'unique_base_geometries',count(DISTINCT geometry_id) FROM ref_norm.zone
UNION ALL SELECT 'zone_geometry_including_key_points',count(*) FROM ref_norm.zone_geometry
UNION ALL SELECT 'operational_zones',count(*) FROM ref_norm.zone
UNION ALL SELECT 'uncovered_key_points',count(*) FROM ref_norm.zone z
    JOIN ref_norm.zone_geometry k ON k.geometry_id=z.key_point_id
    WHERE NOT ST_Covers(z.geom_utm,ST_Transform(k.geom,32637));

SELECT p.role,count(*) AS plan_roles,count(p.zone_id) AS available_zones,
       count(*) FILTER (WHERE p.zone_id IS NOT NULL AND
           NOT ST_Covers(ST_Transform(g.geom,32637),ST_Transform(k.geom,32637))) AS expanded_links
FROM ref_norm.plan_zone p
LEFT JOIN ref_norm.zone z ON z.zone_id=p.zone_id
LEFT JOIN ref_norm.zone_geometry g ON g.geometry_id=z.geometry_id
LEFT JOIN ref_norm.zone_geometry k ON k.geometry_id=z.key_point_id
GROUP BY p.role ORDER BY p.role;

-- Pre-commit checks: local test snapshot counts, and six source fingerprints.
DO $$
DECLARE
    r record;
    n bigint;
    h text;
BEGIN
    FOR r IN SELECT * FROM (VALUES
        ('company',3),('office',22),('carrier',15),('bus',2090),
        ('plan_type',2),('transport_type',1),('plan',57),('bus_plan',2090),
        ('zone_geometry',65),('zone',36),('plan_zone',285)
    ) AS x(table_name,expected_count) LOOP
        EXECUTE format('SELECT count(*) FROM ref_norm.%I',r.table_name) INTO n;
        IF n <> r.expected_count THEN
            RAISE EXCEPTION 'Normalized count mismatch: % expected %, got %',r.table_name,r.expected_count,n;
        END IF;
    END LOOP;
    IF (SELECT count(*) FROM ref_norm.plan_zone WHERE zone_id IS NULL) <> 1
       OR (SELECT count(DISTINCT geometry_id) FROM ref_norm.zone) <> 36 THEN
        RAISE EXCEPTION 'Spatial baseline mismatch';
    END IF;
    FOR r IN SELECT * FROM migration_source_baseline LOOP
        EXECUTE format('SELECT count(*), md5(coalesce(string_agg(row_hash, '''' ORDER BY row_hash), '''')) FROM (SELECT md5(to_jsonb(s)::text) AS row_hash FROM %s s) x',r.table_name)
            INTO n,h;
        IF n IS DISTINCT FROM r.row_count OR h IS DISTINCT FROM r.fingerprint THEN
            RAISE EXCEPTION 'Source preservation mismatch: %',r.table_name;
        END IF;
    END LOOP;
    RAISE NOTICE 'Normalized table counts (11/11): PASSED';
    RAISE NOTICE 'Source data preservation (6/6): PASSED';
END $$;
SELECT table_name,row_count,fingerprint FROM migration_source_baseline ORDER BY table_name;
COMMIT;
