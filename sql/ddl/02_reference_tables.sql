BEGIN;

CREATE SCHEMA IF NOT EXISTS ref;

CREATE TABLE IF NOT EXISTS ref.plans (
    plan_id UUID PRIMARY KEY,
    owner_company_name TEXT NOT NULL,
    owner_office_number TEXT NOT NULL,
    plan_type_name TEXT NOT NULL,
    period TEXT,
    transport_type_name TEXT,
    number_of_buses INTEGER,
    allocated_haj INTEGER,
    timing_start_at TIME,
    timing_start_at_hijri INTEGER,
    timing_end_at TIME,
    timing_end_at_hijri INTEGER,
    get_parking_name TEXT,
    get_parking_geom geometry(MultiPolygon, 4326),
    set_parking_name TEXT,
    set_parking_geom geometry(MultiPolygon, 4326),
    start_point_name TEXT,
    start_point_geom geometry(Point, 4326),
    entrance_name TEXT,
    entrance_point_geom geometry(Point, 4326),
    entrance_polygon geometry(Polygon, 4326),
    end_point_name TEXT,
    end_geom geometry(Geometry, 4326),
    path_geom geometry(LineString, 4326),
    internal_path geometry(LineString, 4326),
    updated_at TIMESTAMP
);

CREATE TABLE IF NOT EXISTS ref.buses (
    service_company TEXT NOT NULL,
    bus_id BIGINT PRIMARY KEY,
    carrier_code TEXT NOT NULL,
    carrier_name_en TEXT NOT NULL,
    plate TEXT NOT NULL UNIQUE,
    category TEXT,
    seats INTEGER CHECK (seats > 0)
);

COMMIT;
