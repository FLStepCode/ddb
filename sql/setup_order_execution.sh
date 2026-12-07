#!/bin/sh
set -eu

run_psql() {
    host=$1
    shift
    psql -X -v ON_ERROR_STOP=1 -h "$host" -U bd_admin -d bd_klt "$@"
}

ensure_subscription() {
    subscription=$1
    sql_file=$2
    exists=$(run_psql hq -Atc "
        SELECT EXISTS (
            SELECT FROM pg_catalog.pg_subscription
            WHERE subname = '$subscription'
              AND subdbid = (SELECT oid FROM pg_catalog.pg_database WHERE datname = current_database())
        );")
    if [ "$exists" = f ]; then
        # Каждая команда создаёт слот и выполняется отдельным вызовом psql.
        statement=$(sed -n "/^CREATE SUBSCRIPTION $subscription$/,/;$/p" \
            "/setup/$sql_file")
        if [ -z "$statement" ]; then
            printf 'CREATE SUBSCRIPTION %s отсутствует в SQL-файле\n' "$subscription" >&2
            exit 1
        fi
        run_psql hq -c "$statement"
    fi
}

if [ "$(run_psql hq -Atc "SELECT to_regclass('public.order_cancellation_commands') IS NOT NULL")" != t ]; then
    printf '%s\n' 'Для региональной доставки, самовывоза и отмены нужна новая схема. См. запуск и перенос данных в README.md.' >&2
    exit 1
fi

run_psql hq -f /setup/05_order_execution_outbox.sql
run_psql hq -f /setup/06_order_execution_hq.sql
run_psql hq -f /setup/12_protect_order_records.sql

for region in region-moscow region-novosibirsk; do
    run_psql "$region" -f /setup/05_order_execution_outbox.sql
    run_psql "$region" -f /setup/10_order_fulfillment_triggers.sql
    run_psql "$region" -f /setup/06_order_execution_region.sql
    run_psql "$region" -f /setup/12_protect_order_records.sql
    run_psql "$region" -f /setup/14_regional_fulfillment.sql
    run_psql "$region" -f /setup/13_regional_stock.sql
done

run_psql hq -f /setup/09_order_reservation_triggers.sql -f /setup/10_order_fulfillment_triggers.sql \
    -f /setup/11_order_hq_triggers.sql

ensure_subscription stock_from_moscow 08_subscribe_hq_stock.sql
ensure_subscription stock_from_novosibirsk 08_subscribe_hq_stock.sql

ensure_subscription order_execution_moscow 07_subscribe_order_execution.sql
ensure_subscription order_execution_novosibirsk 07_subscribe_order_execution.sql

# Каждый региональный поток содержит пять таблиц. Ждём окончания COPY на HQ.
run_psql hq <<'SQL'
DO $wait$
DECLARE
    deadline TIMESTAMPTZ := clock_timestamp() + interval '60 seconds';
BEGIN
    WHILE (
        SELECT count(*) FROM pg_subscription_rel AS r
        JOIN pg_subscription AS s ON s.oid = r.srsubid
        WHERE s.subname IN ('stock_from_moscow', 'stock_from_novosibirsk') AND r.srsubstate = 'r'
    ) <> 10 LOOP
        IF clock_timestamp() >= deadline THEN
            RAISE EXCEPTION 'Начальная консолидация региональных таблиц на HQ не завершилась за 60 секунд';
        END IF;
        PERFORM pg_sleep(0.25);
    END LOOP;
END;
$wait$;
SQL
