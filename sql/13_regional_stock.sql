BEGIN;

CREATE OR REPLACE FUNCTION public.apply_stock_reservation_command()
RETURNS trigger LANGUAGE plpgsql AS $function$
DECLARE
    reserved_delta INTEGER;
    on_hand_delta INTEGER;
    reason TEXT;
BEGIN
    -- Команда и результат фиксируются с остатком одной региональной транзакцией.
    -- PK входящей команды защищает от дублирования её записи.
    reserved_delta := CASE NEW.operation
        WHEN 'RESERVE' THEN NEW.quantity
        WHEN 'RETURN' THEN 0
        ELSE -NEW.quantity
    END;
    on_hand_delta := CASE NEW.operation
        WHEN 'PICK' THEN -NEW.quantity
        WHEN 'RETURN' THEN NEW.quantity
        ELSE 0
    END;

    UPDATE public.stock_balances
       SET reserved = reserved + reserved_delta,
           on_hand = on_hand + on_hand_delta
     WHERE (location_id, product_id) = (NEW.location_id, NEW.product_id)
       AND region_address_id = NEW.region_address_id
       AND reserved::BIGINT + reserved_delta BETWEEN 0 AND on_hand::BIGINT + on_hand_delta
       AND on_hand::BIGINT + on_hand_delta <= 2147483647;

    IF NOT FOUND THEN
        reason := CASE NEW.operation
            WHEN 'RESERVE' THEN 'Недостаточно товара или отсутствует складской остаток'
            ELSE 'Складской остаток не позволяет выполнить операцию ' || NEW.operation
        END;
    END IF;

    INSERT INTO public.stock_reservation_results (event_id, region_address_id, rejection_reason)
    VALUES (NEW.event_id, NEW.region_address_id, reason);
    RETURN NULL;
END;
$function$;

CREATE OR REPLACE TRIGGER apply_stock_reservation_command
    AFTER INSERT ON public.stock_reservation_commands
    FOR EACH ROW EXECUTE FUNCTION public.apply_stock_reservation_command();

ALTER TABLE public.stock_reservation_commands ENABLE REPLICA TRIGGER apply_stock_reservation_command;

DO $setup$
BEGIN
    IF NOT EXISTS (SELECT FROM pg_roles WHERE rolname = 'bd_stock_replicator') THEN
        CREATE ROLE bd_stock_replicator WITH LOGIN REPLICATION PASSWORD 'bd_klt_stock_demo';
    END IF;
    IF NOT EXISTS (SELECT FROM pg_publication WHERE pubname = 'regional_stock') THEN
        CREATE PUBLICATION regional_stock FOR TABLE public.stock_balances, public.stock_reservation_results,
            public.deliveries, public.pickups, public.order_cancellation_results
            WITH (publish = 'insert, update, delete');
    END IF;
END;
$setup$;

GRANT CONNECT ON DATABASE bd_klt TO bd_stock_replicator;
GRANT USAGE ON SCHEMA public TO bd_stock_replicator;
GRANT SELECT ON public.stock_balances, public.stock_reservation_results,
    public.deliveries, public.pickups, public.order_cancellation_results TO bd_stock_replicator;

COMMIT;
