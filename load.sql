\set ON_ERROR_STOP on
\pset pager off

\echo 'Подключение'
SELECT current_user, current_database(), version();
SELECT current_user = :'team' AND current_database() = 'idp' AS login_ok \gset
\if :login_ok
\else
  DO $$ BEGIN RAISE EXCEPTION 'Ожидалось подключение к idp под ролью команды'; END; $$;
\endif

BEGIN;

\echo 'Внешняя таблица и сверка с CSV'
-- CSV сопоставляется со столбцами внешней таблицы по позиции.
CREATE EXTERNAL TABLE :"team".:"ext_table" (:csv_columns)
LOCATION (:'gpfdist_url')
FORMAT 'CSV' (HEADER)
ENCODING 'UTF8';

SELECT count(*) AS external_rows,
       count(*) = :'source_rows'::bigint AND count(*) > 0 AS external_ok
FROM :"team".:"ext_table" \gset
\echo 'CSV' :source_rows 'строк,' :source_bytes 'байт | внешняя таблица' :external_rows 'строк'
\if :external_ok
\else
  DO $$ BEGIN RAISE EXCEPTION 'Число строк во внешней таблице расходится с CSV или CSV пуст'; END; $$;
\endif

\echo 'Загрузка во внутреннюю таблицу'
CREATE TABLE :"team".:"taxi_table" (:csv_columns)
DISTRIBUTED BY (pickup_at, pickup_location_id);

INSERT INTO :"team".:"taxi_table" SELECT * FROM :"team".:"ext_table";

SELECT count(*) AS taxi_rows,
       count(*) = :'source_rows'::bigint AS taxi_ok,
       coalesce(sum(total_amount), 0) AS taxi_revenue
FROM :"team".:"taxi_table" \gset
\echo 'Внутренняя таблица' :taxi_rows 'строк'
\if :taxi_ok
\else
  DO $$ BEGIN RAISE EXCEPTION 'Число загруженных строк расходится с CSV'; END; $$;
\endif

\echo 'Распределение строк по сегментам'
WITH segments AS (
    SELECT gp_segment_id AS segment_id, count(*) AS trips
    FROM :"team".:"taxi_table"
    GROUP BY gp_segment_id
)
SELECT coalesce(max(trips) FILTER (WHERE segment_id = 0), 0) AS segment_0,
       coalesce(max(trips) FILTER (WHERE segment_id = 1), 0) AS segment_1,
       coalesce(round(max(trips)::numeric / nullif(min(trips), 0), 3), 0) AS skew_ratio,
       count(*) = 2 AND bool_and(segment_id IN (0, 1)) AND max(trips) <= 2 * min(trips) AS distribution_ok
FROM segments \gset
\echo 'Сегмент 0' :segment_0 '| сегмент 1' :segment_1 '| max/min' :skew_ratio
\if :distribution_ok
\else
  DO $$ BEGIN RAISE EXCEPTION 'Ожидались сегменты 0 и 1 с перекосом не более 2×'; END; $$;
\endif

\echo 'Запрос 1. Пять часов дня с наибольшим числом поездок'
SELECT extract(hour FROM pickup_at)::integer AS pickup_hour,
       count(*) AS trips,
       round(sum(total_amount), 2) AS revenue,
       round(avg(trip_distance), 2) AS avg_distance
FROM :"team".:"taxi_table"
WHERE pickup_at IS NOT NULL
GROUP BY 1
ORDER BY trips DESC, pickup_hour
LIMIT 5;

\echo 'Запрос 2. Пять зон посадки с наибольшим числом поездок'
-- Имена полей справочника могут различаться регистром и подчёркиваниями.
WITH columns AS (
    SELECT attname, attnum, replace(lower(attname), '_', '') AS normalized
    FROM pg_catalog.pg_attribute
    WHERE attrelid = to_regclass('public.taxi_zones') AND attnum > 0 AND NOT attisdropped
)
SELECT (SELECT attname FROM columns WHERE normalized IN ('locationid', 'zoneid', 'id')
        ORDER BY array_position(ARRAY['locationid', 'zoneid', 'id'], normalized), attnum LIMIT 1) AS zone_id_col,
       (SELECT attname FROM columns WHERE normalized IN ('zone', 'zonename', 'taxizone')
        ORDER BY array_position(ARRAY['zone', 'zonename', 'taxizone'], normalized), attnum LIMIT 1) AS zone_name_col
\gset
SELECT :{?zone_id_col} AND :{?zone_name_col} AS zones_ok \gset
\if :zones_ok
\else
  DO $$ BEGIN RAISE EXCEPTION 'В public.taxi_zones не найдены ID и название зоны'; END; $$;
\endif

SELECT z.:"zone_id_col"::integer AS zone_id,
       z.:"zone_name_col" AS pickup_zone,
       count(*) AS trips,
       round(sum(t.total_amount), 2) AS revenue
FROM :"team".:"taxi_table" AS t
JOIN public.taxi_zones AS z ON z.:"zone_id_col"::integer = t.pickup_location_id
GROUP BY 1, 2
ORDER BY trips DESC, zone_id
LIMIT 5;
SELECT :ROW_COUNT > 0 AS join_ok \gset
\if :join_ok
\else
  DO $$ BEGIN RAISE EXCEPTION 'JOIN не нашёл ни одной зоны посадки'; END; $$;
\endif

\echo 'Дневная витрина'
CREATE TABLE :"team".:"daily_table" AS
SELECT pickup_at::date AS trip_day,
       count(*) AS trips,
       sum(total_amount) AS revenue,
       avg(trip_distance) AS avg_distance
FROM :"team".:"taxi_table"
GROUP BY 1
DISTRIBUTED BY (trip_day);

SELECT count(*) AS daily_rows,
       coalesce(sum(trips), 0) AS daily_trips,
       coalesce(sum(revenue), 0) AS daily_revenue,
       coalesce(sum(trips), 0) = :'taxi_rows'::bigint
         AND coalesce(sum(revenue), 0) = :'taxi_revenue'::numeric AS daily_ok
FROM :"team".:"daily_table" \gset
\echo 'Витрина' :daily_rows 'строк,' :daily_trips 'поездок, выручка' :daily_revenue
\if :daily_ok
\else
  DO $$ BEGIN RAISE EXCEPTION 'Число поездок или выручка витрины расходятся с исходной таблицей'; END; $$;
\endif

SELECT trip_day, trips, round(revenue, 2) AS revenue, round(avg_distance, 2) AS avg_distance
FROM :"team".:"daily_table"
ORDER BY trip_day
LIMIT 5;

\echo 'Статистика и размер таблиц в байтах'
ANALYZE :"team".:"taxi_table";
ANALYZE :"team".:"daily_table";

SELECT pg_total_relation_size(format('%I.%I', :'team', :'taxi_table')::regclass) AS taxi_bytes,
       pg_total_relation_size(format('%I.%I', :'team', :'daily_table')::regclass) AS daily_bytes
\gset
SELECT :'taxi_bytes'::bigint + :'daily_bytes'::bigint AS total_bytes,
       :'taxi_bytes'::bigint + :'daily_bytes'::bigint <= 1073741824 AS size_ok \gset
\echo 'Поездки' :taxi_bytes '| витрина' :daily_bytes '| всего' :total_bytes
\if :size_ok
\else
  DO $$ BEGIN RAISE EXCEPTION 'Размер загруженных данных превышает 1 ГиБ'; END; $$;
\endif

\echo 'Удаление внешней таблицы'
DROP EXTERNAL TABLE :"team".:"ext_table";
SELECT to_regclass(format('%I.%I', :'team', :'ext_table')) IS NULL AS external_removed;

COMMIT;
