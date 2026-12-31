"""Integration tests of the fact loads (WP5).

The simulator and the ETL take turns through time, exactly as in production: simulate a
chunk, load as of its last day, repeat. Chunk boundaries are chosen around the scenarios
(the in-progress trip S09 and the late event S11 need loads on both sides). They need the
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
from scenarios import load_scenarios
from simulate import load_calendar, pending_trip_date, run, simulate, sync_state, write

CFG = yaml.safe_load((ROOT / "config.yml").read_text())
CAL = load_calendar(ROOT / "data" / "calendar_ma.csv")
SC = {s["id"]: s for s in load_scenarios(ROOT / "scenarios.yml")}
SCENARIOS = list(SC.values())

CHUNKS = [
    (date(2025, 9, 1), date(2025, 10, 13)),   # first load
    (date(2025, 10, 14), date(2025, 10, 20)),  # S02 and the back-dated S03
    (date(2025, 10, 21), date(2025, 11, 3)),
    (date(2025, 11, 4), date(2025, 11, 17)),   # S07, S08, S05b
    (date(2025, 11, 18), date(2025, 12, 2)),   # S09: the trip is still running when this load runs
    (date(2025, 12, 3), date(2025, 12, 16)),   # ... and completed by this one
    (date(2025, 12, 17), date(2025, 12, 18)),  # S10 and S12; S11's event has not arrived yet
    (date(2025, 12, 19), date(2025, 12, 19)),  # S11's event arrives
    (date(2025, 12, 20), date(2026, 1, 31)),
]
END_OF = [end for _, end in CHUNKS]


def trip_id(sc):
    return (int(sc["date"].strftime("%Y%m%d")) * 100 + sc["route_id"] * 10
            + (1 if sc["direction"] == "TO_SCHOOL" else 2))


S07, S08, S09, S10, S11 = (trip_id(SC[k]) for k in ("S07", "S08", "S09", "S10", "S11"))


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


@pytest.fixture(scope="module")
def truth(ref):
    """What the simulator generated for the whole window: the independent reference."""
    events = simulate(ref, CAL, CFG, CFG["window"]["start"], CFG["window"]["end"], SCENARIOS)[
        "stop_events"]
    known = {s["student_id"] for s in ref["students"]}
    valid = [e for e in events if e["student_id"] in known]
    unique = {(e["trip_id"], e["student_id"], e["stop_id"], e["event_type"], e["scheduled_ts"],
               e["actual_ts"]) for e in valid}
    late = [e for e in events if e["trip_id"] == S11 and e["actual_ts"] is not None
            and (e["received_at"] - e["actual_ts"]).days >= SC["S11"]["delay_days"]]
    return {"events": len(events), "valid_events": len(valid), "injected_duplicates":
            len(valid) - len(unique), "unique_valid": len(unique),
            "late_student": late[0]["student_id"]}


def rows(conn, sql, params=()):
    with conn.cursor(row_factory=dict_row) as cur:
        cur.execute(sql, params)
        return cur.fetchall()


def reset_database(conn, ref):
    load(ref, dsn_from_env())
    reset_warehouse(conn)


def simulate_chunk(conn, ref, start, end):
    """What `make simulate` does for one range, including finishing trips left in progress."""
    pending = pending_trip_date(conn)
    if pending is not None and pending < start:
        start = pending
    data, state = run(ref, CAL, CFG, start, end, SCENARIOS)
    with conn.transaction():
        write(conn, data, start, end)
        sync_state(conn, state)
    return data


FACT_CHECKSUMS = {  # business columns only: surrogate keys of re-inserted rows and audit excluded
    "fact_stop_event": ("trip_id, student_key", (
        "trip_id, service_date_key, scheduled_time_key, actual_time_key, student_key, "
        "stop_key, route_key, bus_key, driver_key, event_type_key, delay_minutes, "
        "ridership_count, no_show_count, late_count")),
    "fact_trip_lifecycle": ("trip_id", (
        "trip_lifecycle_key, trip_id, service_date_key, route_key, bus_key, driver_key, "
        "trip_profile_key, scheduled_start_time_key, actual_start_time_key, "
        "first_stop_time_key, last_stop_time_key, scheduled_arrival_time_key, "
        "actual_arrival_time_key, start_delay_min, start_to_first_stop_min, "
        "first_to_last_stop_min, last_stop_to_arrival_min, total_duration_min, "
        "arrival_delay_min, students_expected, students_served, students_no_show, "
        "km_driven, is_complete")),
    "fact_bus_daily": ("service_date_key, bus_key", (
        "service_date_key, bus_key, trips_scheduled, trips_completed, trips_cancelled, "
        "km_driven, students_transported, seat_capacity, seat_trips_offered")),
    "reject_record": ("source_key", (
        "target_table, source_key, reason_code, payload::text")),
    "dq_issue": ("rule_id, details::text", (
        "rule_id, severity, details::text")),
}


def checksums(conn):
    return {
        table: conn.execute(
            f"SELECT md5(COALESCE(string_agg(t::text, '|' ORDER BY {order}), '')) "
            f"FROM (SELECT {cols} FROM dwh.{table}) t").fetchone()[0]
        for table, (order, cols) in FACT_CHECKSUMS.items()}


def snapshot(conn, run_id, truth):
    misaligned = sum(conn.execute(
        f"SELECT count(*) FROM dwh.fact_stop_event f JOIN dwh.dim_date d "
        f"ON d.date_key = f.service_date_key JOIN dwh.{dim} x ON x.{key} = f.{key} "
        f"WHERE d.full_date < x.effective_date OR d.full_date >= x.expiration_date"
    ).fetchone()[0] for dim, key in (("dim_student", "student_key"), ("dim_stop", "stop_key"),
                                      ("dim_bus", "bus_key")))
    s03 = SC["S03"]
    return {
        "run": rows(conn, "SELECT run_id, as_of_ts, window_start, window_end FROM ctl.etl_run "
                          "WHERE run_id = %s", (run_id,))[0],
        "student_s03": rows(
            conn, "SELECT s.home_neighborhood AS neighborhood, "
            "(d.full_date >= %s) AS on_or_after_effective, count(*) AS n "
            "FROM dwh.fact_stop_event f JOIN dwh.dim_student s USING (student_key) "
            "JOIN dwh.dim_date d ON d.date_key = f.service_date_key WHERE s.student_id = %s "
            "GROUP BY 1, 2 ORDER BY 1, 2", (s03["effective_from"], s03["student_id"])),
        "late_pair": conn.execute(
            "SELECT count(*) FROM dwh.fact_stop_event f JOIN dwh.dim_student s USING (student_key) "
            "WHERE f.trip_id = %s AND s.student_id = %s", (S11, truth["late_student"])
        ).fetchone()[0],
        "s09": (rows(conn, "SELECT * FROM dwh.fact_trip_lifecycle WHERE trip_id = %s", (S09,)) or [None])[0],
        "bus_daily_last_day": conn.execute(
            "SELECT max(d.full_date) FROM dwh.fact_bus_daily b JOIN dwh.dim_date d "
            "ON d.date_key = b.service_date_key").fetchone()[0],
        "misaligned": misaligned,
        "counts": {t: conn.execute(f"SELECT count(*) FROM dwh.{t}").fetchone()[0]
                   for t in ("fact_stop_event", "fact_trip_lifecycle", "fact_bus_daily",
                             "reject_record")},
        "dq_failures": [f.rule_id for f in run_tests(conn)],
    }


@pytest.fixture(scope="module")
def history(db, ref, truth):
    reset_database(db, ref)
    snaps = {}
    for start, end in CHUNKS:
        simulate_chunk(db, ref, start, end)
        run_id = run_etl(db, parse_as_of(end.isoformat()))
        snaps[end] = snapshot(db, run_id, truth)
    before = checksums(db)
    second = run_etl(db, parse_as_of(END_OF[-1].isoformat()))   # nothing new in the source
    return {
        "snaps": snaps, "before": before, "after": checksums(db), "second_run": second,
        "lifecycle_touched_by_second_run": db.execute(
            "SELECT count(*) FROM dwh.fact_trip_lifecycle WHERE load_id = %s", (second,)
        ).fetchone()[0],
        "runs": rows(db, "SELECT run_id, status FROM ctl.etl_run WHERE run_id > 0 ORDER BY run_id"),
        "final": {
            "driver_minus_one": rows(
                db, "SELECT trip_id FROM dwh.fact_trip_lifecycle WHERE driver_key = -1"),
            "s07_events": rows(
                db, "SELECT driver_key, count(*) AS n FROM dwh.fact_stop_event WHERE trip_id = %s "
                    "GROUP BY 1", (S07,)),
            "s08": rows(db, "SELECT l.*, p.profile_label FROM dwh.fact_trip_lifecycle l JOIN "
                            "dwh.dim_trip_profile p USING (trip_profile_key) WHERE trip_id = %s",
                        (S08,))[0],
            "s08_events": db.execute("SELECT count(*) FROM dwh.fact_stop_event WHERE trip_id = %s",
                                     (S08,)).fetchone()[0],
            "s08_bus_day": rows(
                db, "SELECT b.* FROM dwh.fact_bus_daily b JOIN dwh.dim_date d ON "
                    "d.date_key = b.service_date_key JOIN dwh.dim_bus x USING (bus_key) "
                    "WHERE d.full_date = %s AND x.bus_id = 5", (SC["S08"]["date"],))[0],
            "s08_afternoon_km": db.execute(
                "SELECT km_driven FROM dwh.fact_trip_lifecycle WHERE trip_id = %s",
                (S08 + 1,)).fetchone()[0],
            "s10_rejects": rows(db, "SELECT reason_code, source_key, payload FROM dwh.reject_record"),
            "s10_student_minus_one": db.execute(
                "SELECT count(*) FROM dwh.fact_stop_event WHERE student_key = -1").fetchone()[0],
            "s02": rows(
                db, "SELECT (d.full_date >= %s) AS on_or_after, s.home_neighborhood AS neighborhood "
                    "FROM dwh.fact_stop_event f JOIN dwh.dim_student s USING (student_key) "
                    "JOIN dwh.dim_date d ON d.date_key = f.service_date_key "
                    "WHERE s.student_id = %s GROUP BY 1, 2 ORDER BY 1",
                (SC["S02"]["date"], SC["S02"]["student_id"])),
            "s05_stop": rows(
                db, "SELECT (d.full_date >= %s) AS on_or_after, x.latitude FROM dwh.fact_stop_event f "
                    "JOIN dwh.dim_stop x USING (stop_key) JOIN dwh.dim_date d ON "
                    "d.date_key = f.service_date_key WHERE x.stop_id = %s GROUP BY 1, 2 ORDER BY 1",
                (SC["S05b"]["date"], SC["S05b"]["stop_id"])),
            "s12": rows(
                db, "SELECT (d.full_date >= %s) AS on_or_after, b.seat_capacity, "
                    "count(*) AS days FROM dwh.fact_bus_daily b JOIN dwh.dim_bus x USING (bus_key) "
                    "JOIN dwh.dim_date d ON d.date_key = b.service_date_key WHERE x.bus_id = %s "
                    "GROUP BY 1, 2 ORDER BY 1", (SC["S12"]["date"], SC["S12"]["bus_id"])),
            "late_threshold_errors": db.execute(
                "SELECT count(*) FROM dwh.fact_stop_event WHERE (late_count = 1) <> "
                "(COALESCE(delay_minutes, 0) > 5)").fetchone()[0],
            "time_keys": rows(
                db, "SELECT t.direction, min(f.scheduled_time_key) AS first, "
                    "max(f.scheduled_time_key) AS last FROM dwh.fact_stop_event f "
                    "JOIN dwh.dim_event_type t USING (event_type_key) "
                    "WHERE t.event_type_code <> 'NO_SHOW' GROUP BY 1 ORDER BY 1"),
            "unknown_keys": db.execute(
                "SELECT count(*) FROM dwh.fact_stop_event WHERE student_key = -1 OR stop_key = -1 "
                "OR route_key = -1 OR bus_key = -1 OR event_type_key = -1").fetchone()[0],
            "bus_daily_unique_days": db.execute(
                "SELECT count(DISTINCT service_date_key) FROM dwh.fact_bus_daily").fetchone()[0],
        },
    }


@pytest.fixture
def fresh(db, ref):
    reset_database(db, ref)
    return db


def snap(history, day):
    return history["snaps"][day]


# ---------------------------------------------------------------- the reload window
def test_the_first_load_covers_everything_that_is_visible(history):
    first = snap(history, END_OF[0])["run"]
    assert (str(first["window_start"]), str(first["window_end"])) == ("2025-09-08", "2025-10-13")


def test_a_back_dated_change_pulls_the_window_back_to_its_effective_date(history):
    second = snap(history, END_OF[1])["run"]       # loaded 20 Oct, S03 is effective 1 Oct
    assert str(second["window_start"]) == str(SC["S03"]["effective_from"])
    assert str(second["window_end"]) == "2025-10-20"


def test_an_in_progress_trip_keeps_its_day_in_the_window_until_it_completes(history):
    completing = snap(history, END_OF[5])["run"]   # the load after the one with the open trip
    assert str(completing["window_start"]) == str(SC["S09"]["date"])


def test_no_day_is_skipped_between_runs(history):
    previous_end = None
    for end in END_OF:
        run_row = snap(history, end)["run"]
        if previous_end is not None:
            assert run_row["window_start"] <= previous_end, end
        previous_end = run_row["window_end"]


# ---------------------------------------------------------------- S02, S03, S05, S12
def test_s02_facts_follow_the_student_to_the_new_neighborhood(history):
    assert [(r["on_or_after"], r["neighborhood"]) for r in history["final"]["s02"]] == [
        (False, "Toulal"), (True, "Wislane")]


def test_s03_a_back_dated_correction_repoints_the_facts_between_effective_and_load_date(history):
    def after_effective(stage):
        return {r["neighborhood"]: r["n"] for r in snap(history, stage)["student_s03"]
                if r["on_or_after_effective"]}

    before_load = after_effective(END_OF[0])        # loaded on 13 Oct, before the correction
    assert before_load.get("Toulal", 0) > 0 and "Ismailia" not in before_load
    corrected = after_effective(END_OF[1])          # the 20 Oct load re-points them
    assert corrected.get("Toulal", 0) == 0 and corrected.get("Ismailia", 0) > 0
    # the facts before the effective date keep the old version
    older = [r for r in snap(history, END_OF[1])["student_s03"] if not r["on_or_after_effective"]]
    assert [r["neighborhood"] for r in older] == ["Toulal"]


def test_s05_a_relocated_stop_is_split_by_the_change_date(history):
    flags = {r["on_or_after"] for r in history["final"]["s05_stop"]}
    assert flags == {False, True}
    latitudes = {r["on_or_after"]: r["latitude"] for r in history["final"]["s05_stop"]}
    assert latitudes[False] != latitudes[True]


def test_s12_bus_day_snapshots_use_the_capacity_of_their_day(history):
    old, new = history["final"]["s12"]
    assert (old["on_or_after"], old["seat_capacity"]) == (False, 48)
    assert (new["on_or_after"], new["seat_capacity"]) == (True, 45)
    assert old["days"] > 0 and new["days"] > 0


def test_every_fact_points_to_the_dimension_version_valid_on_its_day(history):
    for day, s in history["snaps"].items():
        assert s["misaligned"] == 0, day


# ---------------------------------------------------------------- S06 to S11
def test_s06_removed_duplicates_equal_injected_duplicates(db, history, truth):
    facts = history["snaps"][END_OF[-1]]["counts"]["fact_stop_event"]
    removed = truth["valid_events"] - facts
    assert truth["injected_duplicates"] > 0
    assert removed == truth["injected_duplicates"]
    assert facts == truth["unique_valid"]


def test_s07_the_trip_without_a_driver_maps_to_the_unknown_driver(history):
    final = history["final"]
    assert [r["trip_id"] for r in final["driver_minus_one"]] == [S07]
    assert [(r["driver_key"], r["n"] > 0) for r in final["s07_events"]] == [(-1, True)]


def test_s08_a_cancelled_trip_has_scheduled_times_only_and_no_events(history):
    s08 = history["final"]["s08"]
    assert s08["profile_label"] == "TO_SCHOOL / CANCELLED / BREAKDOWN"
    assert s08["is_complete"] is True
    assert (s08["actual_start_time_key"], s08["first_stop_time_key"], s08["last_stop_time_key"],
            s08["actual_arrival_time_key"]) == (-2, -2, -2, -2)
    assert s08["scheduled_start_time_key"] == 710 and s08["scheduled_arrival_time_key"] == 800
    assert s08["students_expected"] > 0 and s08["students_served"] == 0
    assert s08["km_driven"] is None and history["final"]["s08_events"] == 0


def test_s08_the_bus_day_counts_the_cancellation_and_only_the_km_driven(history):
    day = history["final"]["s08_bus_day"]
    assert (day["trips_scheduled"], day["trips_completed"], day["trips_cancelled"]) == (2, 1, 1)
    assert day["km_driven"] == history["final"]["s08_afternoon_km"]


def test_s09_the_open_trip_is_one_row_that_is_completed_by_the_next_load(history):
    open_row = snap(history, END_OF[4])["s09"]       # loaded while the trip was running
    done_row = snap(history, END_OF[5])["s09"]       # loaded after the next simulation
    assert open_row["is_complete"] is False and done_row["is_complete"] is True
    assert (open_row["last_stop_time_key"], open_row["actual_arrival_time_key"]) == (-2, -2)
    assert open_row["first_stop_time_key"] != -2
    assert done_row["last_stop_time_key"] != -2 and done_row["actual_arrival_time_key"] != -2
    assert open_row["trip_profile_key"] != done_row["trip_profile_key"]
    assert open_row["trip_lifecycle_key"] == done_row["trip_lifecycle_key"]   # updated in place
    assert open_row["students_served"] < done_row["students_served"]
    assert done_row["students_served"] + done_row["students_no_show"] == done_row["students_expected"]
    # the S09 trip is not duplicated: only the 5 school days of 3-16 Dec (7-14 Dec is a break)
    # added trips, 14 per day
    assert snap(history, END_OF[5])["counts"]["fact_trip_lifecycle"] \
        - snap(history, END_OF[4])["counts"]["fact_trip_lifecycle"] == 14 * 5


def test_s10_the_orphan_event_is_rejected_and_never_loaded(history):
    rejects = history["final"]["s10_rejects"]
    assert [(r["reason_code"], r["payload"]["student_id"]) for r in rejects] == [
        ("ORPHAN_STUDENT", SC["S10"]["student_id"])]
    assert history["final"]["s10_student_minus_one"] == 0


def test_s11_a_late_event_is_loaded_once_it_has_arrived(history):
    assert snap(history, END_OF[6])["late_pair"] == 0     # 18 Dec: not received yet
    assert snap(history, END_OF[7])["late_pair"] == 1     # 19 Dec: received, window reaches back


# ---------------------------------------------------------------- the other rules
def test_bus_days_are_only_written_for_closed_days(history):
    assert str(snap(history, END_OF[0])["bus_daily_last_day"]) == "2025-10-10"   # not 13 Oct
    assert str(snap(history, END_OF[1])["bus_daily_last_day"]) == "2025-10-17"   # 13-17 Oct closed
    assert history["final"]["bus_daily_unique_days"] == 86   # every school day, none twice


def test_data_quality_tests_pass_after_every_load(history):
    for day, s in history["snaps"].items():
        assert s["dq_failures"] == [], day


def test_final_fact_volumes(history):
    final = snap(history, END_OF[-1])["counts"]
    assert final["fact_trip_lifecycle"] == 1204
    assert final["fact_stop_event"] == 51557
    assert final["fact_bus_daily"] == 86 * 7
    assert final["reject_record"] == 1


def test_late_flag_and_time_keys_use_the_local_time_and_the_threshold(history):
    final = history["final"]
    assert final["late_threshold_errors"] == 0
    first, second = final["time_keys"]               # FROM_SCHOOL then TO_SCHOOL
    assert (first["direction"], second["direction"]) == ("FROM_SCHOOL", "TO_SCHOOL")
    assert 710 <= second["first"] and second["last"] <= 800          # morning, local time
    assert 1730 <= first["first"] and first["last"] <= 1830          # afternoon, local time
    assert final["unknown_keys"] == 0


def test_every_run_succeeded_and_a_second_run_changes_nothing(history):
    assert [r["status"] for r in history["runs"]] == ["SUCCESS"] * (len(CHUNKS) + 1)
    assert history["before"] == history["after"]
    assert history["lifecycle_touched_by_second_run"] == 0


# ---------------------------------------------------------------- failure and edge cases
def test_a_failure_after_deleting_the_window_rolls_the_facts_back(fresh, ref):
    db = fresh
    simulate_chunk(db, ref, date(2025, 9, 1), date(2025, 9, 12))
    run_etl(db, parse_as_of("2025-09-12"))
    before = checksums(db)

    def delete_then_fail(conn):
        conn.execute("DELETE FROM dwh.fact_stop_event")
        raise RuntimeError("fails after deleting")

    with pytest.raises(RuntimeError):
        run_etl(db, parse_as_of("2025-09-12"), steps=STEPS[:7] + [("boom", delete_then_fail)])
    assert checksums(db) == before


def test_a_milestone_that_was_set_is_never_reset_to_not_yet(fresh, ref):
    db = fresh
    simulate_chunk(db, ref, date(2025, 10, 14), date(2025, 10, 14))
    run_etl(db, parse_as_of("2025-10-14"))
    trip = 2025101411
    before = rows(db, "SELECT actual_start_time_key, last_stop_time_key, actual_arrival_time_key "
                      "FROM dwh.fact_trip_lifecycle WHERE trip_id = %s", (trip,))[0]
    assert -2 not in before.values()
    db.execute("UPDATE oltp.trips SET actual_start_ts = NULL, last_stop_ts = NULL, "
               "actual_arrival_ts = NULL, updated_at = '2025-10-14 20:00+01' WHERE trip_id = %s",
               (trip,))
    run_etl(db, parse_as_of("2025-10-15"))
    after = rows(db, "SELECT actual_start_time_key, last_stop_time_key, actual_arrival_time_key "
                     "FROM dwh.fact_trip_lifecycle WHERE trip_id = %s", (trip,))[0]
    assert after == before


def test_an_event_for_an_unknown_trip_or_stop_is_rejected_with_its_reason(fresh, ref):
    db = fresh
    simulate_chunk(db, ref, date(2025, 10, 14), date(2025, 10, 14))
    day = "2025-10-14 07:20+01"
    insert = ("INSERT INTO oltp.stop_events (trip_id, student_id, stop_id, event_type, "
              "scheduled_ts, actual_ts, received_at) VALUES (%s, %s, %s, 'PICKUP', %s, %s, %s)")
    db.execute(insert, (999, 1, 1, day, day, "2025-10-14 07:21+01"))        # unknown trip
    db.execute(insert, (2025101411, 1, 9999, day, day, "2025-10-14 07:21+01"))  # unknown stop
    run_etl(db, parse_as_of("2025-10-14"))
    reasons = sorted(r["reason_code"] for r in rows(db, "SELECT reason_code FROM dwh.reject_record"))
    assert reasons == ["ORPHAN_STOP", "ORPHAN_TRIP"]
    assert run_tests(db) == []   # the reconciliation counts them as rejected


def test_a_service_event_wins_over_a_no_show_and_is_reported(fresh, ref):
    db = fresh
    simulate_chunk(db, ref, date(2025, 10, 14), date(2025, 10, 14))
    victim = db.execute(
        "SELECT student_id, stop_id, scheduled_ts FROM oltp.stop_events WHERE trip_id = 2025101411 "
        "AND event_type = 'PICKUP' LIMIT 1").fetchone()
    db.execute("INSERT INTO oltp.stop_events (trip_id, student_id, stop_id, event_type, scheduled_ts, "
               "actual_ts, received_at) VALUES (2025101411, %s, %s, 'NO_SHOW', %s, NULL, %s)",
               (victim[0], victim[1], victim[2], "2025-10-14 07:30+01"))
    run_etl(db, parse_as_of("2025-10-14"))
    kept = rows(db, "SELECT ridership_count, no_show_count FROM dwh.fact_stop_event f JOIN "
                    "dwh.dim_student s USING (student_key) WHERE f.trip_id = 2025101411 AND "
                    "s.student_id = %s", (victim[0],))
    assert kept == [{"ridership_count": 1, "no_show_count": 0}]
    warnings = rows(db, "SELECT rule_id, details FROM dwh.dq_issue WHERE rule_id = 'DQ-W02'")
    assert len(warnings) == 1 and warnings[0]["details"]["student_id"] == victim[0]