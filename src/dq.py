"""Data-quality runner: executes sql/05_tests.sql and writes failures to dwh.dq_issue.

A test is a query that returns zero rows when it passes. The command-line entry point
exits with status 1 if any ERROR test fails, which is what fails the CI job.
"""
import json
import re
import sys
from dataclasses import dataclass

import psycopg
from psycopg.rows import dict_row
from psycopg.types.json import Jsonb

from generate_reference import ROOT, dsn_from_env

TESTS_SQL = ROOT / "sql" / "05_tests.sql"


@dataclass
class Failure:
    rule_id: str
    severity: str
    failing_rows: int
    sample: list


def parse_tests(text):
    """[(rule_id, severity, query)] from the '-- @test <ID> <SEVERITY>' sections."""
    tests = []
    for block in re.split(r"^-- @test ", text, flags=re.MULTILINE)[1:]:
        header, _, query = block.partition("\n")
        rule_id, severity = header.split()[:2]
        tests.append((rule_id, severity, query.strip().rstrip(";")))
    return tests


def run_tests(conn, run_id=None, path=TESTS_SQL):
    """Run every test; record failures in dwh.dq_issue when a run_id is given."""
    failures = []
    for rule_id, severity, query in parse_tests(path.read_text(encoding="utf-8")):
        with conn.cursor(row_factory=dict_row) as cur:
            cur.execute(query)
            rows = cur.fetchall()
        if not rows:
            continue
        failure = Failure(rule_id, severity, len(rows), rows[:20])
        failures.append(failure)
        if run_id is not None:
            details = Jsonb({"failing_rows": failure.failing_rows, "sample": failure.sample},
                            dumps=lambda o: json.dumps(o, default=str))
            conn.execute("INSERT INTO dwh.dq_issue (run_id, rule_id, severity, details) "
                         "VALUES (%s, %s, %s, %s)", (run_id, rule_id, severity, details))
    return failures


def main():
    with psycopg.connect(dsn_from_env(), autocommit=True) as conn:
        run_id = conn.execute("SELECT max(run_id) FROM ctl.etl_run").fetchone()[0]
        failures = run_tests(conn, run_id)
        total = len(parse_tests(TESTS_SQL.read_text(encoding="utf-8")))
    for f in failures:
        print(f"{f.severity:<8} {f.rule_id}: {f.failing_rows} failing rows, e.g. {f.sample[:2]}")
    print(f"{total - len(failures)}/{total} data-quality tests passed")
    if any(f.severity == "ERROR" for f in failures):
        sys.exit(1)


if __name__ == "__main__":
    main()