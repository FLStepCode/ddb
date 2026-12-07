-- PostgreSQL создаёт логический слот на HQ. Выполняется вне BEGIN.
CREATE SUBSCRIPTION sub_novosibirsk
    CONNECTION 'host=hq port=5432 dbname=bd_klt user=bd_replicator password=bd_klt_repl_demo connect_timeout=5'
    PUBLICATION hq_common, hq_novosibirsk
    WITH (copy_data = true, slot_name = 'bd_klt_novosibirsk');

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
        WHERE s.subname = 'sub_novosibirsk'
          AND s.subdbid = (SELECT oid FROM pg_catalog.pg_database WHERE datname = current_database())
    ) LOOP
        IF clock_timestamp() >= deadline THEN
            RAISE EXCEPTION 'Начальная синхронизация sub_novosibirsk с HQ не завершилась за 60 секунд'
                USING HINT = 'Проверьте журнал репликации и наличие delivery_statuses в публикации hq_common.';
        END IF;
        PERFORM pg_sleep(0.25);
    END LOOP;
END;
$wait$;

BEGIN;

ALTER TABLE public.stock_balances
    ADD CONSTRAINT stock_balances_own_region CHECK (region_address_id = '00000005-0000-4000-8000-000000000005'::uuid);

INSERT INTO stock_balances (location_id, product_id, on_hand, reserved) VALUES
    ('00000006-0000-4000-8000-000000000002', '00000003-0000-4000-8000-000000000006', 24, 0),
    ('00000006-0000-4000-8000-000000000002', '00000003-0000-4000-8000-000000000007', 17, 0),
    ('00000006-0000-4000-8000-000000000002', '00000003-0000-4000-8000-000000000008', 32, 0),
    ('00000006-0000-4000-8000-000000000004', '00000003-0000-4000-8000-000000000007', 8, 0),
    ('00000006-0000-4000-8000-000000000004', '00000003-0000-4000-8000-000000000008', 14, 0),
    ('00000006-0000-4000-8000-000000000004', '00000003-0000-4000-8000-000000000009', 10, 0),
    ('00000006-0000-4000-8000-000000000006', '00000003-0000-4000-8000-000000000006', 20, 0),
    ('00000006-0000-4000-8000-000000000006', '00000003-0000-4000-8000-000000000009', 13, 0),
    ('00000006-0000-4000-8000-000000000006', '00000003-0000-4000-8000-000000000010', 16, 0),
    ('00000006-0000-4000-8000-000000000008', '00000003-0000-4000-8000-000000000007', 6, 0),
    ('00000006-0000-4000-8000-000000000008', '00000003-0000-4000-8000-000000000009', 11, 0),
    ('00000006-0000-4000-8000-000000000008', '00000003-0000-4000-8000-000000000010', 9, 0),
    ('00000006-0000-4000-8000-000000000010', '00000003-0000-4000-8000-000000000006', 18, 0),
    ('00000006-0000-4000-8000-000000000010', '00000003-0000-4000-8000-000000000008', 28, 0),
    ('00000006-0000-4000-8000-000000000010', '00000003-0000-4000-8000-000000000010', 12, 0);

COMMIT;
