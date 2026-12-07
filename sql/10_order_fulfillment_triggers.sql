BEGIN;

CREATE OR REPLACE FUNCTION public.check_order_fulfillment_completed(checked_order_id UUID)
RETURNS void LANGUAGE plpgsql AS $function$
DECLARE
    delivery_state TEXT;
    pickup_completed BOOLEAN;
BEGIN
    SELECT delivery_status INTO delivery_state
    FROM public.deliveries WHERE order_id = checked_order_id;

    SELECT pickup_at IS NOT NULL INTO pickup_completed
    FROM public.pickups WHERE order_id = checked_order_id;

    IF (delivery_state = 'DONE' AND pickup_completed IS NULL)
       OR (delivery_state IS NULL AND pickup_completed IS TRUE) THEN
        RETURN;
    END IF;

    RAISE EXCEPTION 'Для завершения заказа % нужна доставка DONE или самовывоз с указанным временем',
        checked_order_id USING ERRCODE = 'P2002';
END;
$function$;

CREATE OR REPLACE FUNCTION public.check_order_can_be_cancelled(checked_order_id UUID)
RETURNS void LANGUAGE plpgsql AS $function$
DECLARE
    delivery_state TEXT;
    pickup_time TIMESTAMPTZ;
BEGIN
    SELECT delivery_status INTO delivery_state
    FROM public.deliveries WHERE order_id = checked_order_id
    FOR UPDATE;

    IF delivery_state NOT IN ('NEW', 'CANCELLED') THEN
        RAISE EXCEPTION 'Заказ % нельзя отменить: доставка в статусе %',
            checked_order_id, delivery_state USING ERRCODE = 'P2001';
    END IF;

    SELECT pickup_at INTO pickup_time
    FROM public.pickups WHERE order_id = checked_order_id
    FOR UPDATE;

    IF pickup_time IS NOT NULL THEN
        RAISE EXCEPTION 'Заказ % нельзя отменить: самовывоз уже состоялся',
            checked_order_id USING ERRCODE = 'P2001';
    END IF;
END;
$function$;

COMMIT;
