-- Hajj Fleet Pulse | Group 3
-- Candidate 3NF reference schema. Run in the isolated test database first.
-- Existing ref.* source tables and raw.* ingestion tables remain untouched.
-- A separate migration will populate and validate these tables.
\set ON_ERROR_STOP on
BEGIN;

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

COMMIT;
