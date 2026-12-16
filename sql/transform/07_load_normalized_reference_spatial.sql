-- Hajj Fleet Pulse | Group 3
-- Initial spatial normalization. Run on the isolated test DB first.
-- Source geometry is retained in ref.plans; ref_norm uses topological
-- deduplication, not necessarily identical vertex order or WKB.
-- Simulator data.py _point / geo.py vertex_mean: average exterior vertices,
-- excluding each closing vertex, in WGS84 (not an area-weighted centroid).
\set ON_ERROR_STOP on
BEGIN;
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
COMMIT;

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
