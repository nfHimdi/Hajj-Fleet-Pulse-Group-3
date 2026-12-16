-- Hajj Fleet Pulse | Group 3
-- Step 06: populate the non-zone reference model from the staging tables.
-- Execute against the isolated test database first.
-- This is a one-time initial load, not an incremental refresh.
\set ON_ERROR_STOP on
BEGIN;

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

COMMIT;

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
