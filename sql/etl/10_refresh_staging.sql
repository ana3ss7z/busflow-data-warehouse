-- Step: refresh staging. The small source tables are copied in full on every run so that
-- attribute changes can be detected by comparison (spec 10.2).
TRUNCATE staging.students, staging.routes, staging.stops, staging.buses,
         staging.drivers, staging.student_route_enrollments;

INSERT INTO staging.students                  SELECT * FROM oltp.students;
INSERT INTO staging.routes                    SELECT * FROM oltp.routes;
INSERT INTO staging.stops                     SELECT * FROM oltp.stops;
INSERT INTO staging.buses                     SELECT * FROM oltp.buses;
INSERT INTO staging.drivers                   SELECT * FROM oltp.drivers;
INSERT INTO staging.student_route_enrollments SELECT * FROM oltp.student_route_enrollments;

-- counters: rows_read, rows_inserted, rows_updated, rows_rejected
SELECT n AS rows_read, n AS rows_inserted, 0 AS rows_updated, 0 AS rows_rejected
FROM (SELECT (SELECT count(*) FROM staging.students)
           + (SELECT count(*) FROM staging.routes)
           + (SELECT count(*) FROM staging.stops)
           + (SELECT count(*) FROM staging.buses)
           + (SELECT count(*) FROM staging.drivers)
           + (SELECT count(*) FROM staging.student_route_enrollments) AS n) t;