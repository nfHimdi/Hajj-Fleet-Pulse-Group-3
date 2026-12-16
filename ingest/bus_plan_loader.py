"""Load the local simulator bus-to-plan mapping using paginated REST requests."""
import argparse
import os
from collections import Counter
from uuid import UUID


def fetch_mapping(session, base_url, page_size=5000):
    offset = 0
    expected_total = None
    rows = {}
    pages = 0
    while True:
        response = session.get(base_url.rstrip("/") + "/buses",
                               params={"limit": page_size, "offset": offset}, timeout=30)
        response.raise_for_status()
        page = response.json()
        total = page["total"]
        items = page["items"]
        if type(total) is not int or total <= 0 or not isinstance(items, list):
            raise ValueError("Invalid or empty fleet response")
        if page["offset"] != offset or page["limit"] != page_size:
            raise ValueError("API paging metadata differs from request")
        if expected_total is None:
            expected_total = total
        if total != expected_total:
            raise ValueError("API total changed while paging")
        if len(items) != min(page_size, total - offset):
            raise ValueError("Unexpected page length")
        for item in items:
            bid = item["bId"]
            synthetic = item["synthetic"]
            if type(bid) is not int or bid <= 0 or type(synthetic) is not bool:
                raise ValueError("Invalid bus identifier or synthetic flag")
            if bid in rows:
                raise ValueError(f"Duplicate API bus id: {bid}")
            rows[bid] = (UUID(item["planId"]), synthetic)
        pages += 1
        print(f"Page {pages}: offset={offset} rows={len(items)} total={total}")
        offset += len(items)
        if offset == total:
            break
    return rows, pages


def verify_reference(rows, bus_ids, planned_counts):
    if set(rows) != bus_ids:
        raise ValueError(f"API/CSV bus ID mismatch: API-only={len(set(rows)-bus_ids)}, "
                         f"CSV-only={len(bus_ids-set(rows))}")
    counts = Counter(plan for plan, _ in rows.values())
    if set(counts) - set(planned_counts):
        raise ValueError("Unknown plan IDs in API")
    mismatches = [(str(p), n, counts[p]) for p, n in planned_counts.items() if n != counts[p]]
    if mismatches:
        raise ValueError(f"Plan fleet counts differ: {mismatches[:5]}")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--base-url", default="http://127.0.0.1:8080")
    parser.add_argument("--page-size", type=int, default=5000, choices=range(1, 5001),
                        metavar="1..5000")
    parser.add_argument("--dsn", default=os.environ.get(
        "DATABASE_URL", "postgresql://student:student@127.0.0.1:5432/transit"))
    args = parser.parse_args()
    import requests
    import psycopg
    with requests.Session() as session:
        token = os.environ.get("API_TOKEN")
        if token:
            session.headers["Authorization"] = "Bearer " + token
        rows, pages = fetch_mapping(session, args.base_url, args.page_size)
    print(f"API records: {len(rows)} | pages: {pages}")
    with psycopg.connect(args.dsn) as conn:
        with conn.cursor() as cur:
            cur.execute("SELECT bus_id FROM ref.buses")
            bus_ids = {r[0] for r in cur.fetchall()}
            cur.execute("SELECT plan_id, number_of_buses FROM ref.plans")
            planned_counts = dict(cur.fetchall())
            verify_reference(rows, bus_ids, planned_counts)
            cur.executemany("""
                INSERT INTO ref.bus_plan (b_id, plan_id, synthetic)
                VALUES (%s, %s, %s)
                ON CONFLICT (b_id) DO UPDATE SET
                    plan_id = EXCLUDED.plan_id,
                    synthetic = EXCLUDED.synthetic
            """, [(bid, p, s) for bid, (p, s) in rows.items()])
            cur.execute("SELECT b_id, plan_id, synthetic FROM ref.bus_plan")
            actual = {bid: (p, s) for bid, p, s in cur.fetchall()}
            if actual != rows:
                raise ValueError("Stored mapping differs from API; transaction rolled back")
            cur.execute("""
                SELECT COUNT(*), COUNT(DISTINCT plan_id),
                       COUNT(*) FILTER (WHERE synthetic)
                FROM ref.bus_plan
            """)
            n, plans, synthetic = cur.fetchone()
    print("COMMIT: SUCCESS")
    print(f"ref.bus_plan: {n} | distinct plans: {plans} | synthetic: {synthetic}")
    print("API/CSV bus ID consistency: PASSED")
    print("Plan fleet counts: PASSED")
    print("Stored mapping consistency: PASSED")


if __name__ == "__main__":
    main()
