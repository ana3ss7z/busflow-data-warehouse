"""Integration tests of the dimension loads (WP4).

The source is moved through time exactly as the simulator would (state as of each date) and
the ETL runs after every step, so the warehouse sees each scenario arrive. They need the
database (`make up`) and overwrite its data: run them on a development database only.
"""
from datetime import date

import psycopg
import pytest
import yaml
from psycopg.rows import dict_row

from dq import run_tests
from etl import STEPS, parse_as_of, reset_warehouse, run_etl
from generate_reference import ROOT, build_reference, dsn_from_env, load
from scenarios import apply_day, initial_state, load_scenarios
from simulate import load_calendar, sync_state

CFG = yaml.safe_load((ROOT / "config.yml").read_text())
CAL = load_calendar(ROOT / "data" / "calendar_ma.csv")
SC = {s["id"]: s for s in load_scenarios(ROOT / "scenarios.yml")}
SCENARIOS = list(SC.values())

# the dates after which we load: just before and just after each source-table scenario
STAGES = [date(2025, 10, 13), date(2025, 10, 20), date(2025, 10, 28), date(2025, 11, 3),
          date(2025, 11, 17), date(2025, 12, 18), date(2026, 1, 31)]

BUSINESS_COLUMNS = {  # what the idempotence checksum covers (audit columns excluded)
    "dim_student": ("student_key", (
        "student_key, student_id, student_name, grade_level, student_status, "
        "home_neighborhood, home_city, effective_date, expiration_date, is_current, scd2_hash")),
    "dim_stop": ("stop_key", (
        "stop_key, stop_id, stop_name, stop_sequence, is_active, route_id, latitude, "
        "longitude, effective_date, expiration_date, is_current, scd2_hash")),
    "dim_bus": ("bus_key", (
        "bus_key, bus_id, plate_number, model_year, bus_status, seat_capacity, "
        "effective_date, expiration_date, is_current, scd2_hash")),
    "dim_route": ("route_key", (
        "route_key, route_id, route_name, planned_distance_km, is_active")),
    "dim_driver": ("driver_key", (
        "driver_key, driver_id, driver_name, hire_date, driver_status")),
}


@pytest.fixture(scope="module")
def db():
    try:
        conn = psycopg.connect(dsn_from_env(), autocommit=True)
    except (KeyError, psycopg.OperationalError):
        pytest.skip("PostgreSQL is not available (start it with `make up`)")
    with conn:
        if conn.execute("SELECT to_regclass('ctl.etl_run')").fetchone()[0] is None:
            pytest.skip("warehouse schema missing: run `docker compose down -v` then `make up`")
        yield conn


@pytest.fixture(scope="module")
def ref():
    return build_reference(CFG)


def rows(conn, sql, params=()):
    with conn.cursor(row_factory=dict_row) as cur:
        cur.execute(sql, params)
        return cur.fetchall()


def reset_database(conn, ref):
    load(ref, dsn_from_env())   # baseline source data (truncates the oltp tables)
    reset_warehouse(conn)


def move_source_to(conn, ref, day):
    """Bring the source tables to their state at the end of `day` (as `make simulate` does)."""
    state = initial_state(ref)
    for d in sorted(CAL):
        if d > day:
            break
        apply_day(state, d, SCENARIOS)
    with conn.transaction():
        sync_state(conn, state)
    return state


def checksums(conn):
    return {
        table: conn.execute(
            f"SELECT md5(string_agg(t::text, '|' ORDER BY {order})) "
            f"FROM (SELECT {cols} FROM dwh.{table}) t").fetchone()[0]
        for table, (order, cols) in BUSINESS_COLUMNS.items()}


def snapshot(conn, run_id):
    s02, s03, s04 = SC["S02"]["student_id"], SC["S03"]["student_id"], SC["S04"]["student_id"]
    return {
        "run_id": run_id,
        "students": rows(
            conn, "SELECT student_id, home_neighborhood, grade_level, effective_date, "
            "expiration_date, is_current FROM dwh.dim_student WHERE student_id IN (%s, %s, %s) "
            "ORDER BY student_id, effective_date", (s02, s03, s04)),
        "stops": rows(
            conn, "SELECT stop_id, stop_name, latitude, longitude, effective_date, "
            "expiration_date FROM dwh.dim_stop WHERE stop_id IN (%s, %s) "
            "ORDER BY stop_id, effective_date", (SC["S05a"]["stop_id"], SC["S05b"]["stop_id"])),
        "buses": rows(
            conn, "SELECT bus_id, seat_capacity, effective_date, expiration_date, is_current "
            "FROM dwh.dim_bus WHERE bus_id = %s ORDER BY effective_date", (SC["S12"]["bus_id"],)),
        "counts": {t: conn.execute(f"SELECT count(*) FROM dwh.{t} WHERE {k} > 0").fetchone()[0]
                   for t, k in (("dim_student", "student_key"), ("dim_stop", "stop_key"),
                                ("dim_bus", "bus_key"), ("dim_route", "route_key"),
                                ("dim_driver", "driver_key"))},
        "dq_failures": [f.rule_id for f in run_tests(conn)],
    }


@pytest.fixture(scope="module")
def history(db, ref):
    """Replay the scenarios in time: move the source, run the ETL, take a snapshot."""
    reset_database(db, ref)
    snapshots = {}
    for day in STAGES:
        state = move_source_to(db, ref, day)
        snapshots[day] = snapshot(db, run_etl(db, parse_as_of(day.isoformat())))
        snapshots[day]["state"] = state
    before = checksums(db)
    second_run = run_etl(db, parse_as_of(STAGES[-1].isoformat()))  # nothing new in the source
    return {
        "snapshots": snapshots, "checksums_before": before, "checksums_after": checksums(db),
        "second_run": second_run,
        "touched_by_second_run": sum(
            db.execute(f"SELECT count(*) FROM dwh.{t} WHERE updated_load_id = %s",
                       (second_run,)).fetchone()[0] for t in BUSINESS_COLUMNS),
        "runs": rows(db, "SELECT run_id, status, as_of_ts FROM ctl.etl_run WHERE run_id > 0 "
                         "ORDER BY run_id"),
        "steps": rows(db, "SELECT run_id, step_name, rows_inserted, rows_updated FROM "
                          "ctl.etl_step_log ORDER BY run_id, step_name"),
        "issues": rows(db, "SELECT rule_id FROM dwh.dq_issue"),
    }


@pytest.fixture
def fresh(db, ref):
    reset_database(db, ref)
    return db


def at(history, day):
    return history["snapshots"][day]


# ---------------------------------------------------------------- the scenario timeline
def test_first_load_creates_one_open_version_per_key(history):
    first = at(history, STAGES[0])
    assert first["counts"] == {"dim_student": 300, "dim_stop": 56, "dim_bus": 7,
                               "dim_route": 7, "dim_driver": 9}
    s02 = [r for r in first["students"] if r["student_id"] == SC["S02"]["student_id"]]
    assert len(s02) == 1
    assert (str(s02[0]["effective_date"]), str(s02[0]["expiration_date"])) == (
        "1900-01-01", "9999-12-31")


def test_s02_a_move_creates_a_second_version_on_the_change_date(history):
    versions = [r for r in at(history, STAGES[1])["students"]
                if r["student_id"] == SC["S02"]["student_id"]]
    assert [(r["home_neighborhood"], str(r["effective_date"]), str(r["expiration_date"]),
             r["is_current"]) for r in versions] == [
        ("Toulal", "1900-01-01", "2025-10-14", False),
        ("Wislane", "2025-10-14", "9999-12-31", True)]


def test_s03_a_back_dated_change_starts_before_the_load_date(history):
    stage = at(history, STAGES[1])  # loaded on 2025-10-20, effective 2025-10-01
    versions = [r for r in stage["students"] if r["student_id"] == SC["S03"]["student_id"]]
    assert [(r["home_neighborhood"], str(r["effective_date"]), str(r["expiration_date"]))
            for r in versions] == [("Toulal", "1900-01-01", "2025-10-01"),
                                   ("Ismailia", "2025-10-01", "9999-12-31")]
    assert stage["run_id"] > at(history, STAGES[0])["run_id"]


def test_s04_one_new_version_and_the_corrected_grade_on_every_version(history):
    before = [r for r in at(history, STAGES[1])["students"]
              if r["student_id"] == SC["S04"]["student_id"]]
    after = [r for r in at(history, STAGES[2])["students"]
             if r["student_id"] == SC["S04"]["student_id"]]
    assert [r["grade_level"] for r in before] == [9]
    assert len(after) == 2                                    # exactly one new version
    assert [r["grade_level"] for r in after] == [10, 10]      # grade corrected everywhere
    assert [r["home_neighborhood"] for r in after] == ["Sebbata", "Sidi Baba"]
    assert str(after[1]["effective_date"]) == "2025-10-28"
    assert at(history, STAGES[2])["counts"]["dim_student"] == 303


def test_s05_a_rename_is_scd1_and_a_relocation_is_scd2(history, ref):
    old = next(s for s in ref["stops"] if s["stop_id"] == SC["S05b"]["stop_id"])
    renamed = SC["S05a"]["stop_id"]

    def versions(day, stop_id):
        return [r for r in at(history, day)["stops"] if r["stop_id"] == stop_id]

    assert [r["stop_name"] for r in versions(STAGES[2], renamed)] == ["Hamria - Stop 4"]
    after_rename = versions(STAGES[3], renamed)
    assert [r["stop_name"] for r in after_rename] == ["Hamria - Marche Central"]  # one version
    assert at(history, STAGES[3])["counts"]["dim_stop"] == 56

    moved = versions(STAGES[4], SC["S05b"]["stop_id"])
    assert len(moved) == 2 and at(history, STAGES[4])["counts"]["dim_stop"] == 57
    assert (str(moved[0]["expiration_date"]), str(moved[1]["effective_date"])) == (
        "2025-11-17", "2025-11-17")
    assert float(moved[0]["latitude"]) == pytest.approx(old["latitude"])
    new = at(history, STAGES[4])["state"]["stops"][SC["S05b"]["stop_id"]]
    assert float(moved[1]["latitude"]) == pytest.approx(new["latitude"])
    assert float(moved[1]["longitude"]) == pytest.approx(new["longitude"])
    assert float(moved[1]["latitude"]) != float(moved[0]["latitude"])


def test_s12_the_capacity_change_creates_a_bus_version(history):
    versions = at(history, STAGES[5])["buses"]
    assert [(r["seat_capacity"], str(r["effective_date"]), str(r["expiration_date"]),
             r["is_current"]) for r in versions] == [
        (48, "1900-01-01", "2025-12-18", False), (45, "2025-12-18", "9999-12-31", True)]
    assert len(at(history, STAGES[4])["buses"]) == 1   # not yet before the change


def test_final_version_counts(history):
    assert at(history, STAGES[-1])["counts"] == {
        "dim_student": 303, "dim_stop": 57, "dim_bus": 8, "dim_route": 7, "dim_driver": 9}


# ---------------------------------------------------------------- run discipline
def test_data_quality_tests_pass_after_every_load(history):
    for day, snap in history["snapshots"].items():
        assert snap["dq_failures"] == [], day   # DQ-E01, DQ-E02 and DQ-E11


def test_every_run_succeeded_and_logged_every_step(history):
    assert [r["status"] for r in history["runs"]] == ["SUCCESS"] * (len(STAGES) + 1)
    as_of = [r["as_of_ts"] for r in history["runs"]]
    assert as_of == sorted(as_of)
    steps_per_run = {}
    for s in history["steps"]:
        steps_per_run.setdefault(s["run_id"], []).append(s["step_name"])
    assert all(len(v) == len(STEPS) for v in steps_per_run.values())
    assert len(steps_per_run) == len(STAGES) + 1


def test_clean_scenarios_raise_no_scd2_issues(history):
    assert history["issues"] == []   # no DQ-W03 and no DQ-E05


def test_a_second_run_with_no_new_data_changes_nothing(history):
    assert history["checksums_before"] == history["checksums_after"]
    assert history["touched_by_second_run"] == 0
    second = [s for s in history["steps"] if s["run_id"] == history["second_run"]]
    assert all(s["rows_inserted"] == 0 and s["rows_updated"] == 0
               for s in second if s["step_name"].startswith("dim_"))


# ---------------------------------------------------------------- other rules
def test_scd1_dimensions_overwrite_and_never_version(fresh):
    db = fresh
    run_etl(db, parse_as_of("2025-10-01"))
    db.execute("UPDATE oltp.routes SET route_name = 'Renamed route' WHERE route_id = 2")
    db.execute("UPDATE oltp.drivers SET status = 'ON_LEAVE' WHERE driver_id = 3")
    db.execute("INSERT INTO oltp.routes (route_id, route_name, planned_distance_km, is_active, "
               "updated_at) VALUES (8, 'Route 8 - Test', 6.5, TRUE, now())")
    db.execute("UPDATE oltp.students SET grade_level = 12, full_name = 'New Name' "
               "WHERE student_id = 5")
    second = run_etl(db, parse_as_of("2025-10-02"))
    assert db.execute("SELECT count(*) FROM dwh.dim_route WHERE route_key > 0").fetchone()[0] == 8
    assert db.execute("SELECT route_name FROM dwh.dim_route WHERE route_id = 2").fetchone()[0] \
        == "Renamed route"
    assert db.execute("SELECT driver_status FROM dwh.dim_driver WHERE driver_id = 3"
                      ).fetchone()[0] == "ON_LEAVE"
    student = rows(db, "SELECT student_name, grade_level, updated_load_id, created_load_id "
                       "FROM dwh.dim_student WHERE student_id = 5")
    assert len(student) == 1                                   # corrected, not versioned
    assert (student[0]["student_name"], student[0]["grade_level"]) == ("New Name", 12)
    assert student[0]["updated_load_id"] == second and student[0]["created_load_id"] < second
    untouched = db.execute("SELECT count(*) FROM dwh.dim_student WHERE student_id <> 5 "
                           "AND student_key > 0 AND updated_load_id = %s", (second,)).fetchone()[0]
    assert untouched == 0


def test_an_effective_date_that_does_not_advance_uses_updated_at_with_a_warning(fresh):
    db = fresh
    run_etl(db, parse_as_of("2025-10-01"))
    update = ("UPDATE oltp.students SET home_neighborhood = %s, home_effective_from = %s, "
              "updated_at = %s WHERE student_id = 17")
    db.execute(update, ("Wislane", "2025-10-14", "2025-10-14 08:00+01"))
    run_etl(db, parse_as_of("2025-10-14"))
    # the administrator changes the address again but forgets to advance the effective date
    db.execute(update, ("Hamria", "2025-10-14", "2025-11-05 10:00+01"))
    run_id = run_etl(db, parse_as_of("2025-11-05"))
    versions = rows(db, "SELECT home_neighborhood, effective_date, expiration_date FROM "
                        "dwh.dim_student WHERE student_id = 17 ORDER BY effective_date")
    assert [(v["home_neighborhood"], str(v["effective_date"])) for v in versions] == [
        ("Toulal", "1900-01-01"), ("Wislane", "2025-10-14"), ("Hamria", "2025-11-05")]
    issues = rows(db, "SELECT rule_id, severity, run_id, details FROM dwh.dq_issue")
    assert [(i["rule_id"], i["severity"], i["run_id"]) for i in issues] == [
        ("DQ-W03", "WARNING", run_id)]
    assert issues[0]["details"]["used_effective_date"] == "2025-11-05"
    assert run_tests(db) == []


def test_a_change_with_no_valid_effective_date_is_skipped_with_an_error(fresh):
    db = fresh
    run_etl(db, parse_as_of("2025-10-01"))
    update = ("UPDATE oltp.students SET home_neighborhood = %s, home_effective_from = %s, "
              "updated_at = %s WHERE student_id = 17")
    db.execute(update, ("Wislane", "2025-10-14", "2025-10-14 08:00+01"))
    run_etl(db, parse_as_of("2025-10-14"))
    # neither the source date nor the updated_at date is later than the current version
    db.execute(update, ("Zitoune", "2025-10-01", "2025-10-14 11:00+01"))
    run_id = run_etl(db, parse_as_of("2025-10-15"))
    versions = rows(db, "SELECT home_neighborhood FROM dwh.dim_student WHERE student_id = 17 "
                        "ORDER BY effective_date")
    assert [v["home_neighborhood"] for v in versions] == ["Toulal", "Wislane"]   # skipped
    issues = rows(db, "SELECT rule_id, severity, run_id FROM dwh.dq_issue")
    assert [(i["rule_id"], i["severity"], i["run_id"]) for i in issues] == [
        ("DQ-E05", "ERROR", run_id)]
    rejected = db.execute("SELECT rows_rejected FROM ctl.etl_step_log "
                          "WHERE run_id = %s AND step_name = 'dim_student'", (run_id,)).fetchone()[0]
    assert rejected == 1


def test_a_failed_step_marks_the_run_failed_and_the_next_run_recovers(fresh):
    db = fresh

    def boom(conn):
        raise RuntimeError("simulated failure")

    with pytest.raises(RuntimeError):
        run_etl(db, parse_as_of("2025-10-01"), steps=STEPS[:4] + [("boom", boom)])
    failed = rows(db, "SELECT status, notes FROM ctl.etl_run WHERE run_id > 0")
    assert failed == [{"status": "FAILED", "notes": "simulated failure"}]
    # the steps before the failure committed; the failing one left nothing behind
    assert db.execute("SELECT count(*) FROM dwh.dim_route WHERE route_key > 0").fetchone()[0] == 7
    assert db.execute("SELECT count(*) FROM dwh.dim_student WHERE student_key > 0"
                      ).fetchone()[0] == 0
    run_etl(db, parse_as_of("2025-10-01"))                        # the plain re-run recovers
    assert db.execute("SELECT count(*) FROM dwh.dim_student WHERE student_key > 0"
                      ).fetchone()[0] == 300
    assert run_tests(db) == []


def test_a_failure_inside_a_step_rolls_that_step_back(fresh):
    db = fresh
    run_etl(db, parse_as_of("2025-10-01"))
    before = checksums(db)

    def half_done_then_fail(conn):
        conn.execute("UPDATE dwh.dim_route SET route_name = 'half done' WHERE route_id = 1")
        raise RuntimeError("fails after a write")

    with pytest.raises(RuntimeError):
        run_etl(db, parse_as_of("2025-10-02"), steps=[("half", half_done_then_fail)])
    assert checksums(db) == before   # the partial write was rolled back