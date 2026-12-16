--
-- PostgreSQL database dump
--

-- Dumped from database version 17.5 (Debian 17.5-1.pgdg110+1)
-- Dumped by pg_dump version 17.5 (Debian 17.5-1.pgdg110+1)

SET statement_timeout = 0;
SET lock_timeout = 0;
SET idle_in_transaction_session_timeout = 0;
SET transaction_timeout = 0;
SET client_encoding = 'UTF8';
SET standard_conforming_strings = on;
SELECT pg_catalog.set_config('search_path', '', false);
SET check_function_bodies = false;
SET xmloption = content;
SET client_min_messages = warning;
SET row_security = off;

--
-- Name: ref_norm; Type: SCHEMA; Schema: -; Owner: -
--

CREATE SCHEMA ref_norm;


SET default_tablespace = '';

SET default_table_access_method = heap;

--
-- Name: bus; Type: TABLE; Schema: ref_norm; Owner: -
--

CREATE TABLE ref_norm.bus (
    bus_id bigint NOT NULL,
    carrier_code text NOT NULL,
    plate text NOT NULL,
    category text,
    seats integer,
    CONSTRAINT bus_plate_check CHECK ((btrim(plate) <> ''::text)),
    CONSTRAINT bus_seats_check CHECK ((seats > 0))
);


--
-- Name: bus_plan; Type: TABLE; Schema: ref_norm; Owner: -
--

CREATE TABLE ref_norm.bus_plan (
    b_id bigint NOT NULL,
    plan_id uuid NOT NULL,
    synthetic boolean NOT NULL
);


--
-- Name: carrier; Type: TABLE; Schema: ref_norm; Owner: -
--

CREATE TABLE ref_norm.carrier (
    carrier_code text NOT NULL,
    carrier_name_en text NOT NULL,
    company_id bigint NOT NULL,
    CONSTRAINT carrier_carrier_code_check CHECK ((btrim(carrier_code) <> ''::text)),
    CONSTRAINT carrier_carrier_name_en_check CHECK ((btrim(carrier_name_en) <> ''::text))
);


--
-- Name: company; Type: TABLE; Schema: ref_norm; Owner: -
--

CREATE TABLE ref_norm.company (
    company_id bigint NOT NULL,
    company_name text NOT NULL,
    CONSTRAINT company_company_name_check CHECK ((btrim(company_name) <> ''::text))
);


--
-- Name: company_company_id_seq; Type: SEQUENCE; Schema: ref_norm; Owner: -
--

ALTER TABLE ref_norm.company ALTER COLUMN company_id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME ref_norm.company_company_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);


--
-- Name: office; Type: TABLE; Schema: ref_norm; Owner: -
--

CREATE TABLE ref_norm.office (
    office_id bigint NOT NULL,
    company_id bigint NOT NULL,
    office_number text NOT NULL,
    CONSTRAINT office_office_number_check CHECK ((btrim(office_number) <> ''::text))
);


--
-- Name: office_office_id_seq; Type: SEQUENCE; Schema: ref_norm; Owner: -
--

ALTER TABLE ref_norm.office ALTER COLUMN office_id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME ref_norm.office_office_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);


--
-- Name: plan; Type: TABLE; Schema: ref_norm; Owner: -
--

CREATE TABLE ref_norm.plan (
    plan_id uuid NOT NULL,
    office_id bigint NOT NULL,
    plan_type_id bigint NOT NULL,
    transport_type_id bigint,
    period text,
    number_of_buses integer,
    allocated_haj integer,
    timing_start_at time without time zone,
    timing_start_at_hijri integer,
    timing_end_at time without time zone,
    timing_end_at_hijri integer,
    path_geom public.geometry(LineString,4326),
    internal_path public.geometry(LineString,4326),
    updated_at timestamp without time zone,
    CONSTRAINT plan_allocated_haj_check CHECK ((allocated_haj >= 0)),
    CONSTRAINT plan_number_of_buses_check CHECK ((number_of_buses >= 0)),
    CONSTRAINT plan_timing_end_at_hijri_check CHECK (((timing_end_at_hijri >= 1) AND (timing_end_at_hijri <= 30))),
    CONSTRAINT plan_timing_start_at_hijri_check CHECK (((timing_start_at_hijri >= 1) AND (timing_start_at_hijri <= 30)))
);


--
-- Name: plan_type; Type: TABLE; Schema: ref_norm; Owner: -
--

CREATE TABLE ref_norm.plan_type (
    plan_type_id bigint NOT NULL,
    plan_type_name text NOT NULL,
    CONSTRAINT plan_type_plan_type_name_check CHECK ((btrim(plan_type_name) <> ''::text))
);


--
-- Name: plan_type_plan_type_id_seq; Type: SEQUENCE; Schema: ref_norm; Owner: -
--

ALTER TABLE ref_norm.plan_type ALTER COLUMN plan_type_id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME ref_norm.plan_type_plan_type_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);


--
-- Name: plan_zone; Type: TABLE; Schema: ref_norm; Owner: -
--

CREATE TABLE ref_norm.plan_zone (
    plan_id uuid NOT NULL,
    role text NOT NULL,
    zone_id bigint,
    source_zone_name text,
    CONSTRAINT plan_zone_role_check CHECK ((role = ANY (ARRAY['get_parking'::text, 'set_parking'::text, 'pickup'::text, 'entrance'::text, 'dropoff'::text])))
);


--
-- Name: transport_type; Type: TABLE; Schema: ref_norm; Owner: -
--

CREATE TABLE ref_norm.transport_type (
    transport_type_id bigint NOT NULL,
    transport_type_name text NOT NULL,
    CONSTRAINT transport_type_transport_type_name_check CHECK ((btrim(transport_type_name) <> ''::text))
);


--
-- Name: transport_type_transport_type_id_seq; Type: SEQUENCE; Schema: ref_norm; Owner: -
--

ALTER TABLE ref_norm.transport_type ALTER COLUMN transport_type_id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME ref_norm.transport_type_transport_type_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);


--
-- Name: zone; Type: TABLE; Schema: ref_norm; Owner: -
--

CREATE TABLE ref_norm.zone (
    zone_id bigint NOT NULL,
    geometry_id bigint NOT NULL,
    key_point_id bigint,
    geom_utm public.geometry(Geometry,32637) NOT NULL,
    CONSTRAINT zone_geom_utm_check CHECK ((public.st_geometrytype(geom_utm) = ANY (ARRAY['ST_Point'::text, 'ST_Polygon'::text, 'ST_MultiPolygon'::text]))),
    CONSTRAINT zone_geom_utm_check1 CHECK (((NOT public.st_isempty(geom_utm)) AND public.st_isvalid(geom_utm)))
);


--
-- Name: zone_geometry; Type: TABLE; Schema: ref_norm; Owner: -
--

CREATE TABLE ref_norm.zone_geometry (
    geometry_id bigint NOT NULL,
    geom public.geometry(Geometry,4326) NOT NULL,
    CONSTRAINT zone_geometry_geom_check CHECK ((public.st_geometrytype(geom) = ANY (ARRAY['ST_Point'::text, 'ST_Polygon'::text, 'ST_MultiPolygon'::text]))),
    CONSTRAINT zone_geometry_geom_check1 CHECK (((NOT public.st_isempty(geom)) AND public.st_isvalid(geom)))
);


--
-- Name: zone_geometry_geometry_id_seq; Type: SEQUENCE; Schema: ref_norm; Owner: -
--

ALTER TABLE ref_norm.zone_geometry ALTER COLUMN geometry_id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME ref_norm.zone_geometry_geometry_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);


--
-- Name: zone_zone_id_seq; Type: SEQUENCE; Schema: ref_norm; Owner: -
--

ALTER TABLE ref_norm.zone ALTER COLUMN zone_id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME ref_norm.zone_zone_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);


--
-- Name: bus bus_pkey; Type: CONSTRAINT; Schema: ref_norm; Owner: -
--

ALTER TABLE ONLY ref_norm.bus
    ADD CONSTRAINT bus_pkey PRIMARY KEY (bus_id);


--
-- Name: bus_plan bus_plan_pkey; Type: CONSTRAINT; Schema: ref_norm; Owner: -
--

ALTER TABLE ONLY ref_norm.bus_plan
    ADD CONSTRAINT bus_plan_pkey PRIMARY KEY (b_id);


--
-- Name: bus bus_plate_key; Type: CONSTRAINT; Schema: ref_norm; Owner: -
--

ALTER TABLE ONLY ref_norm.bus
    ADD CONSTRAINT bus_plate_key UNIQUE (plate);


--
-- Name: carrier carrier_pkey; Type: CONSTRAINT; Schema: ref_norm; Owner: -
--

ALTER TABLE ONLY ref_norm.carrier
    ADD CONSTRAINT carrier_pkey PRIMARY KEY (carrier_code);


--
-- Name: company company_company_name_key; Type: CONSTRAINT; Schema: ref_norm; Owner: -
--

ALTER TABLE ONLY ref_norm.company
    ADD CONSTRAINT company_company_name_key UNIQUE (company_name);


--
-- Name: company company_pkey; Type: CONSTRAINT; Schema: ref_norm; Owner: -
--

ALTER TABLE ONLY ref_norm.company
    ADD CONSTRAINT company_pkey PRIMARY KEY (company_id);


--
-- Name: office office_company_id_office_number_key; Type: CONSTRAINT; Schema: ref_norm; Owner: -
--

ALTER TABLE ONLY ref_norm.office
    ADD CONSTRAINT office_company_id_office_number_key UNIQUE (company_id, office_number);


--
-- Name: office office_pkey; Type: CONSTRAINT; Schema: ref_norm; Owner: -
--

ALTER TABLE ONLY ref_norm.office
    ADD CONSTRAINT office_pkey PRIMARY KEY (office_id);


--
-- Name: plan plan_pkey; Type: CONSTRAINT; Schema: ref_norm; Owner: -
--

ALTER TABLE ONLY ref_norm.plan
    ADD CONSTRAINT plan_pkey PRIMARY KEY (plan_id);


--
-- Name: plan_type plan_type_pkey; Type: CONSTRAINT; Schema: ref_norm; Owner: -
--

ALTER TABLE ONLY ref_norm.plan_type
    ADD CONSTRAINT plan_type_pkey PRIMARY KEY (plan_type_id);


--
-- Name: plan_type plan_type_plan_type_name_key; Type: CONSTRAINT; Schema: ref_norm; Owner: -
--

ALTER TABLE ONLY ref_norm.plan_type
    ADD CONSTRAINT plan_type_plan_type_name_key UNIQUE (plan_type_name);


--
-- Name: plan_zone plan_zone_pkey; Type: CONSTRAINT; Schema: ref_norm; Owner: -
--

ALTER TABLE ONLY ref_norm.plan_zone
    ADD CONSTRAINT plan_zone_pkey PRIMARY KEY (plan_id, role);


--
-- Name: transport_type transport_type_pkey; Type: CONSTRAINT; Schema: ref_norm; Owner: -
--

ALTER TABLE ONLY ref_norm.transport_type
    ADD CONSTRAINT transport_type_pkey PRIMARY KEY (transport_type_id);


--
-- Name: transport_type transport_type_transport_type_name_key; Type: CONSTRAINT; Schema: ref_norm; Owner: -
--

ALTER TABLE ONLY ref_norm.transport_type
    ADD CONSTRAINT transport_type_transport_type_name_key UNIQUE (transport_type_name);


--
-- Name: zone zone_geometry_id_key_point_id_key; Type: CONSTRAINT; Schema: ref_norm; Owner: -
--

ALTER TABLE ONLY ref_norm.zone
    ADD CONSTRAINT zone_geometry_id_key_point_id_key UNIQUE NULLS NOT DISTINCT (geometry_id, key_point_id);


--
-- Name: zone_geometry zone_geometry_pkey; Type: CONSTRAINT; Schema: ref_norm; Owner: -
--

ALTER TABLE ONLY ref_norm.zone_geometry
    ADD CONSTRAINT zone_geometry_pkey PRIMARY KEY (geometry_id);


--
-- Name: zone zone_pkey; Type: CONSTRAINT; Schema: ref_norm; Owner: -
--

ALTER TABLE ONLY ref_norm.zone
    ADD CONSTRAINT zone_pkey PRIMARY KEY (zone_id);


--
-- Name: idx_norm_bus_carrier; Type: INDEX; Schema: ref_norm; Owner: -
--

CREATE INDEX idx_norm_bus_carrier ON ref_norm.bus USING btree (carrier_code);


--
-- Name: idx_norm_bus_plan_plan; Type: INDEX; Schema: ref_norm; Owner: -
--

CREATE INDEX idx_norm_bus_plan_plan ON ref_norm.bus_plan USING btree (plan_id);


--
-- Name: idx_norm_carrier_company; Type: INDEX; Schema: ref_norm; Owner: -
--

CREATE INDEX idx_norm_carrier_company ON ref_norm.carrier USING btree (company_id);


--
-- Name: idx_norm_office_company; Type: INDEX; Schema: ref_norm; Owner: -
--

CREATE INDEX idx_norm_office_company ON ref_norm.office USING btree (company_id);


--
-- Name: idx_norm_plan_office; Type: INDEX; Schema: ref_norm; Owner: -
--

CREATE INDEX idx_norm_plan_office ON ref_norm.plan USING btree (office_id);


--
-- Name: idx_norm_plan_transport; Type: INDEX; Schema: ref_norm; Owner: -
--

CREATE INDEX idx_norm_plan_transport ON ref_norm.plan USING btree (transport_type_id);


--
-- Name: idx_norm_plan_type; Type: INDEX; Schema: ref_norm; Owner: -
--

CREATE INDEX idx_norm_plan_type ON ref_norm.plan USING btree (plan_type_id);


--
-- Name: idx_norm_plan_zone_zone; Type: INDEX; Schema: ref_norm; Owner: -
--

CREATE INDEX idx_norm_plan_zone_zone ON ref_norm.plan_zone USING btree (zone_id);


--
-- Name: idx_norm_zone_key_point; Type: INDEX; Schema: ref_norm; Owner: -
--

CREATE INDEX idx_norm_zone_key_point ON ref_norm.zone USING btree (key_point_id);


--
-- Name: idx_norm_zone_source_geom; Type: INDEX; Schema: ref_norm; Owner: -
--

CREATE INDEX idx_norm_zone_source_geom ON ref_norm.zone_geometry USING gist (geom);


--
-- Name: idx_norm_zone_utm; Type: INDEX; Schema: ref_norm; Owner: -
--

CREATE INDEX idx_norm_zone_utm ON ref_norm.zone USING gist (geom_utm);


--
-- Name: bus bus_carrier_code_fkey; Type: FK CONSTRAINT; Schema: ref_norm; Owner: -
--

ALTER TABLE ONLY ref_norm.bus
    ADD CONSTRAINT bus_carrier_code_fkey FOREIGN KEY (carrier_code) REFERENCES ref_norm.carrier(carrier_code);


--
-- Name: bus_plan bus_plan_b_id_fkey; Type: FK CONSTRAINT; Schema: ref_norm; Owner: -
--

ALTER TABLE ONLY ref_norm.bus_plan
    ADD CONSTRAINT bus_plan_b_id_fkey FOREIGN KEY (b_id) REFERENCES ref_norm.bus(bus_id);


--
-- Name: bus_plan bus_plan_plan_id_fkey; Type: FK CONSTRAINT; Schema: ref_norm; Owner: -
--

ALTER TABLE ONLY ref_norm.bus_plan
    ADD CONSTRAINT bus_plan_plan_id_fkey FOREIGN KEY (plan_id) REFERENCES ref_norm.plan(plan_id);


--
-- Name: carrier carrier_company_id_fkey; Type: FK CONSTRAINT; Schema: ref_norm; Owner: -
--

ALTER TABLE ONLY ref_norm.carrier
    ADD CONSTRAINT carrier_company_id_fkey FOREIGN KEY (company_id) REFERENCES ref_norm.company(company_id);


--
-- Name: office office_company_id_fkey; Type: FK CONSTRAINT; Schema: ref_norm; Owner: -
--

ALTER TABLE ONLY ref_norm.office
    ADD CONSTRAINT office_company_id_fkey FOREIGN KEY (company_id) REFERENCES ref_norm.company(company_id);


--
-- Name: plan plan_office_id_fkey; Type: FK CONSTRAINT; Schema: ref_norm; Owner: -
--

ALTER TABLE ONLY ref_norm.plan
    ADD CONSTRAINT plan_office_id_fkey FOREIGN KEY (office_id) REFERENCES ref_norm.office(office_id);


--
-- Name: plan plan_plan_type_id_fkey; Type: FK CONSTRAINT; Schema: ref_norm; Owner: -
--

ALTER TABLE ONLY ref_norm.plan
    ADD CONSTRAINT plan_plan_type_id_fkey FOREIGN KEY (plan_type_id) REFERENCES ref_norm.plan_type(plan_type_id);


--
-- Name: plan plan_transport_type_id_fkey; Type: FK CONSTRAINT; Schema: ref_norm; Owner: -
--

ALTER TABLE ONLY ref_norm.plan
    ADD CONSTRAINT plan_transport_type_id_fkey FOREIGN KEY (transport_type_id) REFERENCES ref_norm.transport_type(transport_type_id);


--
-- Name: plan_zone plan_zone_plan_id_fkey; Type: FK CONSTRAINT; Schema: ref_norm; Owner: -
--

ALTER TABLE ONLY ref_norm.plan_zone
    ADD CONSTRAINT plan_zone_plan_id_fkey FOREIGN KEY (plan_id) REFERENCES ref_norm.plan(plan_id);


--
-- Name: plan_zone plan_zone_zone_id_fkey; Type: FK CONSTRAINT; Schema: ref_norm; Owner: -
--

ALTER TABLE ONLY ref_norm.plan_zone
    ADD CONSTRAINT plan_zone_zone_id_fkey FOREIGN KEY (zone_id) REFERENCES ref_norm.zone(zone_id);


--
-- Name: zone zone_geometry_id_fkey; Type: FK CONSTRAINT; Schema: ref_norm; Owner: -
--

ALTER TABLE ONLY ref_norm.zone
    ADD CONSTRAINT zone_geometry_id_fkey FOREIGN KEY (geometry_id) REFERENCES ref_norm.zone_geometry(geometry_id);


--
-- Name: zone zone_key_point_id_fkey; Type: FK CONSTRAINT; Schema: ref_norm; Owner: -
--

ALTER TABLE ONLY ref_norm.zone
    ADD CONSTRAINT zone_key_point_id_fkey FOREIGN KEY (key_point_id) REFERENCES ref_norm.zone_geometry(geometry_id);


--
-- PostgreSQL database dump complete
--

