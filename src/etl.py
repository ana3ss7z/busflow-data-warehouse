"""ETL orchestration (WP4): opens a run, executes the SQL steps in order, logs each step.

Transformations are set-based SQL (sql/etl/*.sql); Python only orchestrates, logs and
calls them. Every step is one transaction, so a failed step leaves no partial change, and
a failed run is marked FAILED in ctl.etl_run. Because every step is idempotent, the next
run simply repeats the same steps (spec 10.8).
"""
import argparse
from datetime import UTC, date, datetime, time

import psycopg

from dq import TESTS_SQL, parse_tests, run_tests
from generate_reference import ROOT, dsn_from_env
from static_dims import load_dim_date
from timeutil import TZ

DEFAULT_LOOKBACK_DAYS = 3        # how many days back a run always reloads (late events)
DEFAULT_LATE_THRESHOLD_MIN = 5   # a stop is "late" above this many minutes

SQL_DIR = ROOT / "sql" / "etl"
STATIC_SQL = ROOT / "docker" / "initdb" / "05_dwh_static_data.sql"  # idempotent, reused as is

# Each SCD2 dimension: natural key, staged source, effective-from column, and the
# (dimension column, source column) pairs of its SCD1 and SCD2 attributes.
SCD2_DIMENSIONS = {
    "dim_student": {
        "nk": "student_id", "stg": "staging.students", "eff_from": "home_effective_from",
        "scd1": [("student_name", "full_name"), ("grade_level", "grade_level"),
                 ("student_status", "status")],
        "scd2": [("home_neighborhood", "home_neighborhood"), ("home_city", "home_city")],
    },
    "dim_stop": {
        "nk": "stop_id", "stg": "staging.stops", "eff_from": "location_effective_from",
        "scd1": [("stop_name", "stop_name"), ("stop_sequence", "stop_sequence"),
                 ("is_active", "is_active")],
        "scd2": [("route_id", "route_id"), ("latitude", "latitude"), ("longitude", "longitude")],
    },
    "dim_bus": {
        "nk": "bus_id", "stg": "staging.buses", "eff_from": "capacity_effective_from",
        "scd1": [("plate_number", "plate_number"), ("model_year", "model_year"),
                 ("bus_status", "status")],
        "scd2": [("seat_capacity", "seat_capacity")],
    },
}


def render_scd2(dim):
    """Fill the SCD2 template with the table and column names of one dimension."""
    spec = SCD2_DIMENSIONS[dim]
    cols = spec["scd1"] + spec["scd2"]
    return (SQL_DIR / "scd2.sql").read_text(encoding="utf-8").format(
        dim=dim, key=dim.removeprefix("dim_") + "_key", nk=spec["nk"], stg=spec["stg"],
        eff_from=spec["eff_from"],
        hash_parts=", ".join(f"coalesce(s.{src}::text, '~')" for _, src in spec["scd2"]),
        insert_cols=", ".join(dim_col for dim_col, _ in cols),
        select_cols=", ".join(src for _, src in cols),
        scd1_set=", ".join(f"{d} = s.{s}" for d, s in spec["scd1"]),
        scd1_dim_tuple=", ".join(f"d.{d}" for d, _ in spec["scd1"]),
        scd1_src_tuple=", ".join(f"s.{s}" for _, s in spec["scd1"]),
    )


def run_script(conn, sql):
    """Execute a multi-statement script; its last statement returns the 4 step counters."""
    with conn.cursor() as cur:
        cur.execute(sql)
        while cur.nextset():
            pass
        return tuple(cur.fetchone())


def sql_step(filename):
    return lambda conn: run_script(conn, (SQL_DIR / filename).read_text(encoding="utf-8"))


def scd2_step(dim):
    return lambda conn: run_script(conn, render_scd2(dim))


def static_dims_step(conn):
    conn.execute(STATIC_SQL.read_text(encoding="utf-8"))
    return (load_dim_date(conn), 0, 0, 0)


def data_quality_step(conn):
    """Run the data-quality tests and record failures; the run itself does not fail on them."""
    run_id = int(conn.execute("SELECT current_setting('etl.run_id')").fetchone()[0])
    failures = run_tests(conn, run_id)
    total = len(parse_tests(TESTS_SQL.read_text(encoding="utf-8")))
    return (total, 0, 0, len(failures))


STEPS = [
    ("refresh_staging", sql_step("10_refresh_staging.sql")),
    ("static_dimensions", static_dims_step),
    ("dim_route", sql_step("20_load_dim_route.sql")),
    ("dim_driver", sql_step("21_load_dim_driver.sql")),
    ("dim_student", scd2_step("dim_student")),
    ("dim_stop", scd2_step("dim_stop")),
    ("dim_bus", scd2_step("dim_bus")),
    ("reload_window", sql_step("30_reload_window.sql")),
    ("stage_facts", sql_step("40_stage_facts.sql")),
    ("fact_stop_event", sql_step("50_load_fact_stop_event.sql")),
    ("fact_trip_lifecycle", sql_step("60_load_fact_trip_lifecycle.sql")),
    ("fact_bus_daily", sql_step("70_load_fact_bus_daily.sql")),
    ("data_quality", data_quality_step),
    ("update_watermarks", sql_step("90_update_watermarks.sql")),
]


def run_etl(conn, as_of_ts, steps=None, mode="INCREMENTAL",
            lookback_days=DEFAULT_LOOKBACK_DAYS, late_threshold_min=DEFAULT_LATE_THRESHOLD_MIN):
    """Run all steps; `conn` must be in autocommit mode (each step opens its own transaction)."""
    steps = STEPS if steps is None else steps
    with conn.transaction():
        run_id = conn.execute(
            "INSERT INTO ctl.etl_run (status, as_of_ts, mode) VALUES ('RUNNING', %s, %s) "
            "RETURNING run_id", (as_of_ts, mode)).fetchone()[0]
    try:
        for name, step in steps:
            with conn.transaction():
                conn.execute("SELECT set_config('etl.run_id', %s, true), "
                             "set_config('etl.as_of_ts', %s, true), "
                             "set_config('etl.lookback_days', %s, true), "
                             "set_config('etl.late_threshold_min', %s, true)",
                             (str(run_id), as_of_ts.isoformat(), str(lookback_days),
                              str(late_threshold_min)))
                read, inserted, updated, rejected = step(conn)
                conn.execute(
                    "INSERT INTO ctl.etl_step_log (run_id, step_name, rows_read, rows_inserted, "
                    "rows_updated, rows_rejected, finished_at) VALUES (%s, %s, %s, %s, %s, %s, now())",
                    (run_id, name, read, inserted, updated, rejected))
    except Exception as exc:
        with conn.transaction():
            conn.execute("UPDATE ctl.etl_run SET status = 'FAILED', finished_at = now(), "
                         "notes = %s WHERE run_id = %s", (str(exc)[:500], run_id))
        raise
    with conn.transaction():
        conn.execute("UPDATE ctl.etl_run SET status = 'SUCCESS', finished_at = now() "
                     "WHERE run_id = %s", (run_id,))
    return run_id


def reset_warehouse(conn):
    """Development helper: empty everything the ETL wrote, keep the special members."""
    with conn.transaction():
        conn.execute("TRUNCATE dwh.fact_stop_event, dwh.fact_trip_lifecycle, dwh.fact_bus_daily, "
                     "dwh.reject_record, dwh.dq_issue, ctl.etl_step_log")
        conn.execute("DELETE FROM ctl.etl_watermark")
        for table, key in (("dim_student", "student_key"), ("dim_stop", "stop_key"),
                           ("dim_bus", "bus_key"), ("dim_route", "route_key"),
                           ("dim_driver", "driver_key")):
            conn.execute(f"DELETE FROM dwh.{table} WHERE {key} > 0")
        conn.execute("DELETE FROM ctl.etl_run WHERE run_id > 0")


def parse_as_of(text):
    """A date means the end of that business day (Casablanca); a datetime is taken as given."""
    if text is None:
        return datetime.now(UTC)
    if "T" in text or " " in text:
        parsed = datetime.fromisoformat(text)
        return parsed if parsed.tzinfo else parsed.replace(tzinfo=TZ)
    return datetime.combine(date.fromisoformat(text), time(23, 59, 59), tzinfo=TZ)


def main():
    parser = argparse.ArgumentParser(description="Run the warehouse ETL")
    parser.add_argument("--as-of", help="simulated 'now': YYYY-MM-DD (end of day) or a datetime")
    parser.add_argument("--lookback-days", type=int, default=DEFAULT_LOOKBACK_DAYS,
                        help="days always reloaded before the as-of date (default 3)")
    parser.add_argument("--late-threshold-min", type=int, default=DEFAULT_LATE_THRESHOLD_MIN,
                        help="minutes above which a stop counts as late (default 5)")
    args = parser.parse_args()
    as_of = parse_as_of(args.as_of)
    with psycopg.connect(dsn_from_env(), autocommit=True) as conn:
        run_id = run_etl(conn, as_of, lookback_days=args.lookback_days,
                         late_threshold_min=args.late_threshold_min)
        print(f"ETL run {run_id} succeeded (as of {as_of.isoformat()})")
        for row in conn.execute(
                "SELECT step_name, rows_read, rows_inserted, rows_updated, rows_rejected "
                "FROM ctl.etl_step_log WHERE run_id = %s ORDER BY started_at, step_name", (run_id,)):
            print("  {:<18} read {:>5}  inserted {:>5}  updated {:>5}  rejected {:>3}".format(*row))


if __name__ == "__main__":
    main()