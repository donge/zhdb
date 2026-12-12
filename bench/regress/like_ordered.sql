CREATE TABLE t2(s text, n int);
INSERT INTO t2 VALUES ('google ads',1),('mygoogle',2),('bing',3),('google',4);
SELECT s FROM t2 WHERE s LIKE '%google%' ORDER BY n;
SELECT s FROM t2 WHERE s NOT LIKE '%google%' ORDER BY n;
SELECT n FROM t2 ORDER BY n DESC LIMIT 2;
