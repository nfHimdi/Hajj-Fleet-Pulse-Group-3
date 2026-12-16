\set ON_ERROR_STOP on
DO $$ BEGIN
    IF current_database() <> 'transit_3nf_test_20261210_235823' THEN
        RAISE EXCEPTION 'This test must run in the isolated 3NF test database';
    END IF;
END $$;
CREATE TEMP TABLE refresh_baseline (table_name text PRIMARY KEY, fingerprint text);
DO $$
DECLARE t text; sig text;
BEGIN
    FOREACH t IN ARRAY ARRAY['ref.buses','ref.plans','ref.bus_plan',
      'ref_norm.company','ref_norm.office','ref_norm.carrier','ref_norm.bus',
      'ref_norm.plan_type','ref_norm.transport_type','ref_norm.plan',
      'ref_norm.bus_plan','ref_norm.zone_geometry','ref_norm.zone','ref_norm.plan_zone']
    LOOP
        EXECUTE format($q$SELECT count(*)::text || '|' || md5(coalesce(string_agg(h, '' ORDER BY h), '')) FROM (SELECT md5(to_jsonb(x)::text) h FROM %s x) s$q$,t) INTO sig;
        INSERT INTO refresh_baseline VALUES(t,sig);
    END LOOP;
END $$;
BEGIN;
LOCK TABLE ref.buses, ref.plans, ref.bus_plan IN SHARE ROW EXCLUSIVE MODE;
CREATE TEMP TABLE refresh_change_bus ON COMMIT DROP AS
SELECT bus_id, coalesce(seats,0)+1 AS new_seats FROM ref.buses ORDER BY bus_id LIMIT 1;
CREATE TEMP TABLE refresh_change_plan ON COMMIT DROP AS
SELECT plan_id, coalesce(start_point_name,'') || ' [refresh-test]' AS new_name
FROM ref.plans ORDER BY plan_id LIMIT 1;
DO $$ BEGIN
    IF (SELECT count(*) FROM refresh_change_bus) <> 1 OR
       (SELECT count(*) FROM refresh_change_plan) <> 1 THEN
        RAISE EXCEPTION 'Missing test fixtures';
    END IF;
END $$;
UPDATE ref.buses b SET seats=c.new_seats FROM refresh_change_bus c WHERE b.bus_id=c.bus_id;
UPDATE ref.plans p SET start_point_name=c.new_name FROM refresh_change_plan c WHERE p.plan_id=c.plan_id;
DO $$ BEGIN
    IF NOT EXISTS (SELECT 1 FROM refresh_change_bus c JOIN ref_norm.bus b USING(bus_id)
        WHERE b.seats IS DISTINCT FROM c.new_seats) OR NOT EXISTS (
        SELECT 1 FROM refresh_change_plan c JOIN ref_norm.plan_zone z USING(plan_id)
        WHERE z.role='pickup' AND z.source_zone_name IS DISTINCT FROM c.new_name
    ) THEN RAISE EXCEPTION 'Expected pre-refresh drift not observed'; END IF;
    RAISE NOTICE 'Controlled source changes and pre-refresh drift: PASSED';
END $$;
-- Controlled full reference rebuild, before dependent objects are created.
-- Call inside a transaction. No CASCADE. Surrogate IDs may change.
LOCK TABLE ref.buses, ref.plans, ref.bus_plan IN SHARE MODE;
LOCK TABLE ref_norm.company, ref_norm.office, ref_norm.carrier,
    ref_norm.bus, ref_norm.plan_type, ref_norm.transport_type,
    ref_norm.plan, ref_norm.bus_plan, ref_norm.zone_geometry,
    ref_norm.zone, ref_norm.plan_zone IN ACCESS EXCLUSIVE MODE;
DO $$
BEGIN
    IF EXISTS (
        SELECT 1 FROM pg_class c JOIN pg_namespace n ON n.oid=c.relnamespace
        WHERE n.nspname IN ('silver','dq','mob','dw')
          AND c.relkind IN ('r','p','v','m','f')
    ) THEN
        RAISE EXCEPTION 'Downstream objects exist: full rebuild is not permitted';
    END IF;
    IF EXISTS (
        SELECT bus_id FROM ref.buses EXCEPT SELECT b_id FROM ref.bus_plan
    ) OR EXISTS (
        SELECT b_id FROM ref.bus_plan EXCEPT SELECT bus_id FROM ref.buses
    ) THEN
        RAISE EXCEPTION 'Staging bus mapping coverage mismatch';
    END IF;
END $$;
TRUNCATE TABLE ref_norm.plan_zone, ref_norm.bus_plan, ref_norm.zone,
    ref_norm.zone_geometry, ref_norm.bus, ref_norm.plan,
    ref_norm.carrier, ref_norm.office, ref_norm.company,
    ref_norm.plan_type, ref_norm.transport_type RESTART IDENTITY RESTRICT;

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

DO $$ BEGIN
    IF NOT EXISTS (SELECT 1 FROM refresh_change_bus c JOIN ref_norm.bus b USING(bus_id)
        WHERE b.seats=c.new_seats) OR NOT EXISTS (
        SELECT 1 FROM refresh_change_plan c JOIN ref_norm.plan_zone z USING(plan_id)
        WHERE z.role='pickup' AND z.source_zone_name=c.new_name
    ) THEN RAISE EXCEPTION 'Changed source values did not propagate'; END IF;
    RAISE NOTICE 'Changed bus and zone label propagation: PASSED';
END $$;
SELECT c.bus_id,c.new_seats AS source_seats,b.seats AS normalized_seats
FROM refresh_change_bus c JOIN ref_norm.bus b USING(bus_id);
SELECT c.plan_id,c.new_name AS source_label,z.source_zone_name AS normalized_label
FROM refresh_change_plan c JOIN ref_norm.plan_zone z USING(plan_id) WHERE z.role='pickup';
ROLLBACK;
DO $$
DECLARE r record; sig text; passed int:=0;
BEGIN
    FOR r IN SELECT * FROM refresh_baseline ORDER BY table_name LOOP
        EXECUTE format($q$SELECT count(*)::text || '|' || md5(coalesce(string_agg(h, '' ORDER BY h), '')) FROM (SELECT md5(to_jsonb(x)::text) h FROM %s x) s$q$,r.table_name) INTO sig;
        IF sig IS DISTINCT FROM r.fingerprint THEN
            RAISE EXCEPTION 'Rollback fingerprint mismatch: %',r.table_name;
        END IF;
        passed:=passed+1;
    END LOOP;
    IF passed<>14 THEN RAISE EXCEPTION 'Incomplete verification'; END IF;
    RAISE NOTICE 'Reference rollback fingerprints (14/14): PASSED';
END $$;
SELECT 'Controlled reference refresh test: PASSED' AS result;
