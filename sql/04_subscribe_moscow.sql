-- PostgreSQL создаёт логический слот на HQ. Выполняется вне BEGIN.
CREATE SUBSCRIPTION sub_moscow
    CONNECTION 'host=hq port=5432 dbname=bd_klt user=bd_replicator password=bd_klt_repl_demo connect_timeout=5'
    PUBLICATION hq_common, hq_moscow
    WITH (copy_data = true, slot_name = 'bd_klt_moscow');

-- После SQL-инициализации образ PostgreSQL останавливает временный сервер.
-- Ждём готовности всех таблиц подписки и проверяем наличие справочника доставок.
DO $wait$
DECLARE
    deadline timestamptz := clock_timestamp() + interval '60 seconds';
BEGIN
    WHILE NOT (
        SELECT COALESCE(
            bool_and(r.srsubstate = 'r')
            AND bool_or(r.srrelid = 'public.delivery_statuses'::regclass),
            false
        )
        FROM pg_catalog.pg_subscription_rel AS r
        JOIN pg_catalog.pg_subscription AS s ON s.oid = r.srsubid
        WHERE s.subname = 'sub_moscow'
          AND s.subdbid = (SELECT oid FROM pg_catalog.pg_database WHERE datname = current_database())
    ) LOOP
        IF clock_timestamp() >= deadline THEN
            RAISE EXCEPTION 'Начальная синхронизация sub_moscow с HQ не завершилась за 60 секунд'
                USING HINT = 'Проверьте журнал репликации и наличие delivery_statuses в публикации hq_common.';
        END IF;
        PERFORM pg_sleep(0.25);
    END LOOP;
END;
$wait$;

BEGIN;

ALTER TABLE public.stock_balances
    ADD CONSTRAINT stock_balances_own_region CHECK (region_address_id = '00000005-0000-4000-8000-000000000004'::uuid);

INSERT INTO stock_balances (location_id, product_id, on_hand, reserved) VALUES
    ('00000006-0000-4000-8000-000000000001', '00000003-0000-4000-8000-000000000001', 21, 0),
    ('00000006-0000-4000-8000-000000000001', '00000003-0000-4000-8000-000000000002', 16, 0),
    ('00000006-0000-4000-8000-000000000001', '00000003-0000-4000-8000-000000000003', 34, 0),
    ('00000006-0000-4000-8000-000000000003', '00000003-0000-4000-8000-000000000002', 7, 0),
    ('00000006-0000-4000-8000-000000000003', '00000003-0000-4000-8000-000000000003', 12, 0),
    ('00000006-0000-4000-8000-000000000003', '00000003-0000-4000-8000-000000000004', 18, 0),
    ('00000006-0000-4000-8000-000000000005', '00000003-0000-4000-8000-000000000001', 14, 0),
    ('00000006-0000-4000-8000-000000000005', '00000003-0000-4000-8000-000000000004', 23, 0),
    ('00000006-0000-4000-8000-000000000005', '00000003-0000-4000-8000-000000000005', 30, 0),
    ('00000006-0000-4000-8000-000000000007', '00000003-0000-4000-8000-000000000002', 9, 0),
    ('00000006-0000-4000-8000-000000000007', '00000003-0000-4000-8000-000000000004', 11, 0),
    ('00000006-0000-4000-8000-000000000007', '00000003-0000-4000-8000-000000000005', 15, 0),
    ('00000006-0000-4000-8000-000000000009', '00000003-0000-4000-8000-000000000001', 10, 0),
    ('00000006-0000-4000-8000-000000000009', '00000003-0000-4000-8000-000000000003', 27, 0),
    ('00000006-0000-4000-8000-000000000009', '00000003-0000-4000-8000-000000000005', 22, 0);

COMMIT;
