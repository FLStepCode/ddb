BEGIN;

CREATE OR REPLACE FUNCTION public.prevent_order_record_removal()
RETURNS trigger LANGUAGE plpgsql AS $function$
BEGIN
    RAISE EXCEPTION '% запрещён для таблицы %.%', TG_OP, TG_TABLE_SCHEMA, TG_TABLE_NAME
        USING ERRCODE = '23514';
END;
$function$;

DO $protect$
DECLARE
    table_name TEXT;
    protected_tables TEXT[] := ARRAY[
        'deliveries', 'pickups', 'payments', 'order_execution_state', 'order_execution_outbox',
        'stock_reservation_commands', 'stock_reservation_results',
        'order_cancellation_commands', 'order_cancellation_results'
    ];
BEGIN
    IF to_regclass('public.orders') IS NOT NULL THEN
        protected_tables := protected_tables || ARRAY[
            'orders', 'reservations', 'order_execution_inbox', 'order_status_history'
        ];
    ELSE
        protected_tables := protected_tables || ARRAY['order_execution'];
    END IF;

    -- Триггер оператора блокирует локальный DELETE, включая MERGE с DELETE.
    -- Построчное применение изменений регионального фильтра его не запускает.
    FOREACH table_name IN ARRAY protected_tables LOOP
        EXECUTE format(
            'CREATE OR REPLACE TRIGGER prevent_order_record_removal
             BEFORE DELETE OR TRUNCATE ON public.%I FOR EACH STATEMENT
             EXECUTE FUNCTION public.prevent_order_record_removal()', table_name
        );
        EXECUTE format(
            'ALTER TABLE public.%I ENABLE ALWAYS TRIGGER prevent_order_record_removal', table_name
        );
    END LOOP;
END;
$protect$;

COMMIT;
