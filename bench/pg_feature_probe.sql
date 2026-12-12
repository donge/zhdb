\set ON_ERROR_STOP off
\echo M01_create_pk
CREATE TABLE p1(id int PRIMARY KEY, v text NOT NULL DEFAULT 'x', c int CHECK (c > 0));
\echo M02_dup_pk
INSERT INTO p1(id) VALUES (1); INSERT INTO p1(id) VALUES (1);
\echo M03_check_viol
INSERT INTO p1(id,c) VALUES (2,-5);
\echo M04_notnull_viol
INSERT INTO p1(id,v) VALUES (3,NULL);
\echo M05_alter_add_drop
ALTER TABLE p1 ADD COLUMN z int; ALTER TABLE p1 DROP COLUMN z;
\echo M06_alter_type
ALTER TABLE p1 ALTER COLUMN c TYPE bigint;
\echo M07_alter_rename
ALTER TABLE p1 RENAME COLUMN v TO vv;
\echo M08_create_index
CREATE INDEX p1_c_idx ON p1(c);
\echo M09_create_view
CREATE VIEW pv AS SELECT id, vv FROM p1;
\echo M10_create_seq
CREATE SEQUENCE sq; SELECT nextval('sq');
\echo M11_create_schema
CREATE SCHEMA s1;
\echo M12_types
CREATE TABLE ty(a int2, b int4, c int8, d numeric(10,2), e real, f double precision, g text, h varchar(20), i char(3), j boolean, k date, l time, m timestamp, n interval);
\echo M13_bytea_uuid_json
CREATE TABLE misc(a bytea, b uuid, c json, d jsonb);
\echo M14_array
CREATE TABLE arr(a int[]);
\echo M15_insert_returning
INSERT INTO p1(id) VALUES (4) RETURNING id, vv;
\echo M16_update_returning
UPDATE p1 SET vv='y' WHERE id=4 RETURNING id;
\echo M17_delete_returning
DELETE FROM p1 WHERE id=4 RETURNING id;
\echo M18_on_conflict
INSERT INTO p1(id) VALUES (1) ON CONFLICT (id) DO NOTHING;
\echo M19_truncate
CREATE TABLE tt(a int); INSERT INTO tt VALUES (1),(2); TRUNCATE tt; SELECT COUNT(*) FROM tt;
\echo M20_join
SELECT COUNT(*) FROM p1 a JOIN p1 b ON a.id=b.id LEFT JOIN p1 c ON c.id=a.id;
\echo M21_lateral
SELECT * FROM p1 a, LATERAL (SELECT a.id) x LIMIT 1;
\echo M22_window
SELECT id, row_number() OVER (ORDER BY id) FROM p1;
\echo M23_grouping_sets
SELECT id, COUNT(*) FROM p1 GROUP BY GROUPING SETS ((id), ());
\echo M24_rollup_cube
SELECT id, COUNT(*) FROM p1 GROUP BY ROLLUP (id);
\echo M25_cte_recursive
WITH RECURSIVE r(n) AS (SELECT 1 UNION ALL SELECT n+1 FROM r WHERE n<3) SELECT * FROM r;
\echo M26_setops
SELECT 1 UNION SELECT 2 INTERSECT SELECT 2 EXCEPT SELECT 3;
\echo M27_subselect
SELECT (SELECT COUNT(*) FROM p1) WHERE EXISTS (SELECT 1 FROM p1) AND 1 = ANY(ARRAY[1,2]);
\echo M28_distinct_on
SELECT DISTINCT ON (id) id FROM p1 ORDER BY id, id;
\echo M29_nulls_order
SELECT id FROM p1 ORDER BY id DESC NULLS LAST LIMIT 1;
\echo M30_agg_filter
SELECT COUNT(*) FILTER (WHERE id > 0) FROM p1;
\echo M31_savepoint
BEGIN; SAVEPOINT s; ROLLBACK TO s; COMMIT;
\echo M32_show_set
SHOW transaction_isolation; SET statement_timeout = 1000; SHOW statement_timeout;
\echo M33_pgcatalog
SELECT count(*) > 0 FROM pg_catalog.pg_type;
\echo M34_infoschema
SELECT count(*) >= 0 FROM information_schema.tables;
\echo M35_copy
COPY tt FROM STDIN;
\echo M36_explain
EXPLAIN SELECT COUNT(*) FROM p1;
\echo M37_cursor
BEGIN; DECLARE cu CURSOR FOR SELECT 1; FETCH 1 FROM cu; CLOSE cu; COMMIT;
\echo M38_prepare
PREPARE st(int) AS SELECT $1; EXECUTE st(5); DEALLOCATE st;
\echo M39_vacuum_analyze
VACUUM p1; ANALYZE p1;
\echo M40_date_arith
SELECT DATE '2020-01-01' + INTERVAL '1 day', EXTRACT(year FROM DATE '2020-05-05');
\echo M41_string_funcs
SELECT upper('a'), substring('abcdef' from 2 for 3), replace('aa','a','b'), length('abc');
\echo M42_serial
CREATE TABLE se(id serial PRIMARY KEY, v int); INSERT INTO se(v) VALUES (1); SELECT id FROM se;
\echo M43_alter_drop_col
ALTER TABLE p1 DROP COLUMN c;
\echo M44_drop_view_seq_schema
DROP VIEW pv; DROP SEQUENCE sq; DROP SCHEMA s1;
\echo M45_temp_table
CREATE TEMP TABLE tmp1(a int); INSERT INTO tmp1 VALUES (1); SELECT COUNT(*) FROM tmp1;
