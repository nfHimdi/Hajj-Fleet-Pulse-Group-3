"""Load the supplied reference CSVs into ref.plans and ref.buses atomically."""
import argparse
import csv
import os
from datetime import datetime, time
from pathlib import Path
from uuid import UUID

PLAN_COLS = '''plan_id owner_company_name owner_office_number plan_type_name period
transport_type_name number_of_buses allocated_haj timing_start_at timing_start_at_hijri
 timing_end_at timing_end_at_hijri get_parking_name get_parking_geom set_parking_name
 set_parking_geom start_point_name start_point_geom entrance_name entrance_point_geom
 entrance_polygon end_point_name end_geom path_geom internal_path updated_at'''.split()
BUS_COLS = 'service_company bus_id carrier_code carrier_name_en plate category seats'.split()
GEOM_COLS = {'get_parking_geom', 'set_parking_geom', 'start_point_geom',
             'entrance_point_geom', 'entrance_polygon', 'end_geom', 'path_geom', 'internal_path'}
INT_COLS = {'number_of_buses', 'allocated_haj', 'timing_start_at_hijri',
            'timing_end_at_hijri', 'bus_id', 'seats'}


def convert(key, value):
    if value is None or not value.strip():
        return None
    if key in INT_COLS:
        return int(value)
    if key == 'plan_id':
        return UUID(value)
    if key in {'timing_start_at', 'timing_end_at'}:
        return time.fromisoformat(value)
    if key == 'updated_at':
        return datetime.fromisoformat(value)
    return value


def read_csv(path, cols, pk):
    with path.open(encoding='utf-8-sig', newline='') as f:
        reader = csv.DictReader(f)
        if reader.fieldnames != cols:
            raise ValueError(f'Unexpected CSV header: {path}')
        rows = []
        for line, record in enumerate(reader, start=2):
            if None in record or any(record[c] is None for c in cols):
                raise ValueError(f'Malformed CSV row: {path}:{line}')
            rows.append(tuple(convert(c, record[c]) for c in cols))
    keys = {row[cols.index(pk)] for row in rows}
    if None in keys or len(keys) != len(rows):
        raise ValueError(f'Missing or duplicate {pk}: {path}')
    return rows


def upsert(cur, table, cols, pk, rows):
    # SQL identifiers come exclusively from the fixed constants above.
    values = ', '.join('ST_GeomFromText(%s::text, 4326)' if c in GEOM_COLS else '%s' for c in cols)
    updates = ', '.join(f'{c} = EXCLUDED.{c}' for c in cols if c != pk)
    query = (f'INSERT INTO {table} ({", ".join(cols)}) VALUES ({values}) '
             f'ON CONFLICT ({pk}) DO UPDATE SET {updates}')
    cur.executemany(query, rows)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--data-dir', type=Path, default=Path(__file__).resolve().parents[1] / 'data')
    parser.add_argument('--dsn', default=os.environ.get('DATABASE_URL', 'postgresql://student:student@127.0.0.1:5432/transit'))
    parser.add_argument('--check-only', action='store_true', help='Validate CSVs without connecting to PostgreSQL')
    args = parser.parse_args()
    plans = read_csv(args.data_dir / 'plans.csv', PLAN_COLS, 'plan_id')
    buses = read_csv(args.data_dir / 'buses.csv', BUS_COLS, 'bus_id')
    print(f'CSV plans: {len(plans)} | buses: {len(buses)}')
    if not plans or not buses:
        raise ValueError('Reference CSVs must not be empty')
    if args.check_only:
        print('CSV validation: PASSED')
        return
    import psycopg
    with psycopg.connect(args.dsn) as conn:
        with conn.cursor() as cur:
            upsert(cur, 'ref.plans', PLAN_COLS, 'plan_id', plans)
            upsert(cur, 'ref.buses', BUS_COLS, 'bus_id', buses)
            for table, pk, cols, rows in [('ref.plans', 'plan_id', PLAN_COLS, plans), ('ref.buses', 'bus_id', BUS_COLS, buses)]:
                cur.execute(f'SELECT {pk} FROM {table}')
                actual = {row[0] for row in cur.fetchall()}
                expected = {row[cols.index(pk)] for row in rows}
                if actual != expected:
                    raise ValueError(f'{table}: database keys differ from CSV; load rolled back')
            cur.execute('''SELECT count(*), count(entrance_point_geom), count(entrance_polygon),
                                  count(path_geom), count(internal_path),
                                  sum(number_of_buses) FROM ref.plans''')
            stats = cur.fetchone()
            cur.execute('SELECT count(*) FROM ref.buses')
            bus_count = cur.fetchone()[0]
    print('COMMIT: SUCCESS')
    print(f'ref.plans: {stats[0]} | ref.buses: {bus_count}')
    print(f'Entrance points: {stats[1]} | Entrance polygons: {stats[2]}')
    print(f'Path geometries: {stats[3]} | Internal paths: {stats[4]}')
    print(f'Planned buses: {stats[5]}')
    print('Reference key consistency: PASSED')


if __name__ == '__main__':
    main()
