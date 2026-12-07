BEGIN;

CREATE OR REPLACE FUNCTION public.order_has_pending_stock(checked_order_id UUID)
RETURNS boolean LANGUAGE sql AS $function$
    SELECT EXISTS (
        SELECT FROM public.reservations AS b
        JOIN public.reservation_statuses AS s USING (reservation_status_id)
        WHERE b.order_id = checked_order_id AND s.name = 'REQUESTED'
        UNION ALL
        SELECT FROM public.reservations AS b
        JOIN public.stock_reservation_commands AS c
            ON (c.reservation_id, c.line_no) = (b.reservation_id, b.line_no)
        LEFT JOIN public.stock_reservation_results AS r USING (event_id)
        WHERE b.order_id = checked_order_id AND r.applied_at IS NULL
    );
$function$;

CREATE OR REPLACE FUNCTION public.refresh_order_stock_readiness(checked_order_id UUID)
RETURNS void LANGUAGE plpgsql AS $function$
DECLARE
    pending BOOLEAN := public.order_has_pending_stock(checked_order_id);
BEGIN
    UPDATE public.order_execution_state SET stock_pending = pending
    WHERE order_id = checked_order_id AND stock_pending IS DISTINCT FROM pending;
END;
$function$;

CREATE OR REPLACE FUNCTION public.check_order_stock_operations(checked_order_id UUID)
RETURNS void LANGUAGE plpgsql AS $function$
BEGIN
    IF public.order_has_pending_stock(checked_order_id) THEN
        RAISE EXCEPTION 'Заказ % ждёт подтверждения складских операций', checked_order_id
            USING ERRCODE = 'P2004';
    END IF;
END;
$function$;

CREATE OR REPLACE FUNCTION public.check_order_can_be_fulfilled(checked_order_id UUID)
RETURNS void LANGUAGE plpgsql AS $function$
BEGIN
    PERFORM public.check_order_stock_operations(checked_order_id);

    IF EXISTS (
        SELECT
        FROM public.reservations AS r
        JOIN public.reservation_statuses AS s USING (reservation_status_id)
        WHERE r.order_id = checked_order_id AND s.name NOT IN ('RELEASED', 'PICKED', 'REJECTED')
    ) THEN
        RAISE EXCEPTION 'У заказа % остались незакрытые брони', checked_order_id
            USING ERRCODE = 'P2002';
    END IF;

    PERFORM public.check_order_fulfillment_completed(checked_order_id);
END;
$function$;

CREATE OR REPLACE FUNCTION public.check_order_payment(checked_order_id UUID, order_region UUID)
RETURNS void LANGUAGE plpgsql AS $function$
DECLARE
    order_cost NUMERIC;
    paid_amount NUMERIC;
    missing_prices BIGINT;
BEGIN
    PERFORM public.check_order_stock_operations(checked_order_id);

    SELECT COALESCE(sum(r.quantity * offer.current_price), 0),
           count(*) FILTER (WHERE offer.offer_id IS NULL),
           (SELECT COALESCE(sum(amount), 0) FROM public.payments
            WHERE order_id = checked_order_id AND paid_at IS NOT NULL)
    INTO order_cost, missing_prices, paid_amount
    FROM public.reservations AS r
    JOIN public.reservation_statuses AS s USING (reservation_status_id)
    LEFT JOIN public.regional_offers AS offer
        ON offer.region_address_id = order_region AND offer.product_id = r.product_id
    WHERE r.order_id = checked_order_id AND s.name IN ('RESERVED', 'PICKED');

    IF missing_prices > 0 THEN
        RAISE EXCEPTION 'Для заказа % отсутствует региональная цена товара', checked_order_id
            USING ERRCODE = 'P2003';
    END IF;

    IF paid_amount < order_cost THEN
        RAISE EXCEPTION 'Заказ % оплачен на %, требуется %', checked_order_id, paid_amount, order_cost
            USING ERRCODE = 'P2003';
    END IF;
END;
$function$;

CREATE OR REPLACE FUNCTION public.apply_order_terminal_status()
RETURNS trigger LANGUAGE plpgsql AS $function$
DECLARE
    next_status TEXT;
    released_status_id SMALLINT;
BEGIN
    SELECT name INTO STRICT next_status
    FROM public.order_statuses WHERE status_id = NEW.status_id;

    IF next_status = 'PAID' THEN
        PERFORM public.check_order_payment(NEW.order_id, NEW.region_address_id);
    ELSIF next_status = 'FULFILLED' THEN
        PERFORM public.check_order_can_be_fulfilled(NEW.order_id);
    ELSIF next_status = 'CANCELLED' THEN
        SELECT reservation_status_id INTO STRICT released_status_id
        FROM public.reservation_statuses WHERE name = 'RELEASED';

        UPDATE public.reservations AS r
        SET reservation_status_id = released_status_id
        FROM public.reservation_statuses AS s
        WHERE r.order_id = NEW.order_id AND r.reservation_status_id = s.reservation_status_id
          AND s.name IN ('RESERVED', 'PICKED')
          AND NOT EXISTS (
              SELECT FROM public.stock_reservation_commands AS c
              LEFT JOIN public.stock_reservation_results AS result USING (event_id)
              WHERE (c.reservation_id, c.line_no) = (r.reservation_id, r.line_no)
                AND result.applied_at IS NULL
          );

    END IF;

    RETURN NULL;
END;
$function$;

CREATE OR REPLACE TRIGGER apply_order_terminal_status
    AFTER UPDATE OF status_id ON public.orders
    FOR EACH ROW
    WHEN (OLD.status_id IS DISTINCT FROM NEW.status_id)
    EXECUTE FUNCTION public.apply_order_terminal_status();

ALTER TABLE public.orders ENABLE ALWAYS TRIGGER apply_order_terminal_status;

CREATE OR REPLACE FUNCTION public.queue_ready_reservations_for_pick(checked_order_id UUID)
RETURNS void LANGUAGE plpgsql AS $function$
BEGIN
    -- Сериализуем с переходами заказа и результатами складских команд.
    PERFORM FROM public.orders WHERE order_id = checked_order_id FOR NO KEY UPDATE;

    UPDATE public.reservations AS b
    SET reservation_status_id = (
        SELECT reservation_status_id FROM public.reservation_statuses WHERE name = 'PICKED'
    )
    FROM public.reservation_statuses AS s, public.orders AS o, public.order_statuses AS os
    WHERE (b.order_id, b.reservation_status_id) = (checked_order_id, s.reservation_status_id)
      AND s.name = 'RESERVED' AND o.order_id = b.order_id
      AND os.status_id = o.status_id AND os.name NOT IN ('CANCELLED', 'FULFILLED')
      AND NOT EXISTS (
          SELECT FROM public.stock_reservation_commands AS c
          LEFT JOIN public.stock_reservation_results AS r USING (event_id)
          WHERE (c.reservation_id, c.line_no) = (b.reservation_id, b.line_no)
            AND r.applied_at IS NULL
      );
END;
$function$;

CREATE OR REPLACE FUNCTION public.pick_order_reservations()
RETURNS trigger LANGUAGE plpgsql AS $function$
BEGIN
    PERFORM public.queue_ready_reservations_for_pick(NEW.order_id);
    RETURN NULL;
END;
$function$;

CREATE OR REPLACE TRIGGER pick_reservations_on_delivery_start
    AFTER UPDATE OF delivery_status ON public.deliveries
    FOR EACH ROW
    WHEN (OLD.delivery_status IS DISTINCT FROM NEW.delivery_status AND NEW.delivery_status = 'PROGRESS')
    EXECUTE FUNCTION public.pick_order_reservations();

ALTER TABLE public.deliveries ENABLE REPLICA TRIGGER pick_reservations_on_delivery_start;

CREATE OR REPLACE TRIGGER pick_reservations_on_pickup
    AFTER UPDATE OF pickup_at ON public.pickups
    FOR EACH ROW
    WHEN (OLD.pickup_at IS NULL AND NEW.pickup_at IS NOT NULL)
    EXECUTE FUNCTION public.pick_order_reservations();

ALTER TABLE public.pickups ENABLE REPLICA TRIGGER pick_reservations_on_pickup;

CREATE OR REPLACE FUNCTION public.prevent_local_consolidated_write()
RETURNS trigger LANGUAGE plpgsql AS $function$
BEGIN
    RAISE EXCEPTION 'Таблица % на HQ доступна только для чтения. Измените запись в регионе.', TG_TABLE_NAME
        USING ERRCODE = '25006';
END;
$function$;

CREATE OR REPLACE TRIGGER prevent_local_consolidated_write
    BEFORE INSERT OR UPDATE ON public.deliveries
    FOR EACH STATEMENT EXECUTE FUNCTION public.prevent_local_consolidated_write();

CREATE OR REPLACE TRIGGER prevent_local_consolidated_write
    BEFORE INSERT OR UPDATE ON public.pickups
    FOR EACH STATEMENT EXECUTE FUNCTION public.prevent_local_consolidated_write();

CREATE OR REPLACE TRIGGER prevent_local_consolidated_write
    BEFORE INSERT OR UPDATE ON public.order_cancellation_results
    FOR EACH STATEMENT EXECUTE FUNCTION public.prevent_local_consolidated_write();

CREATE OR REPLACE FUNCTION public.pending_order_cancellation(checked_order_id UUID)
RETURNS UUID LANGUAGE sql AS $function$
    SELECT cancellation_event_id FROM public.orders WHERE order_id = checked_order_id;
$function$;

CREATE OR REPLACE FUNCTION public.request_order_cancellation()
RETURNS trigger LANGUAGE plpgsql AS $function$
DECLARE
    previous_status TEXT;
    next_status TEXT;
BEGIN
    SELECT name INTO STRICT previous_status FROM public.order_statuses WHERE status_id = OLD.status_id;
    SELECT name INTO STRICT next_status FROM public.order_statuses WHERE status_id = NEW.status_id;

    IF previous_status IN ('FULFILLED', 'CANCELLED') THEN
        RAISE EXCEPTION 'Нельзя изменить конечный статус заказа %', previous_status USING ERRCODE = '23514';
    END IF;

    IF next_status <> 'CANCELLED' THEN
        IF OLD.cancellation_event_id IS NOT NULL THEN
            RAISE EXCEPTION 'Заказ % ждёт решения региона по отмене', NEW.order_id USING ERRCODE = 'P2004';
        END IF;
        RETURN NEW;
    END IF;

    IF EXISTS (
        SELECT FROM public.order_cancellation_results AS r
        WHERE r.event_id = OLD.cancellation_event_id AND r.rejection_reason IS NULL
    ) THEN
        RETURN NEW;
    END IF;

    IF OLD.cancellation_event_id IS NOT NULL THEN
        RETURN NULL;
    END IF;
    INSERT INTO public.order_cancellation_commands (order_id, region_address_id)
    VALUES (NEW.order_id, NEW.region_address_id)
    RETURNING event_id INTO NEW.cancellation_event_id;

    NEW.status_id := OLD.status_id;
    RETURN NEW;
END;
$function$;

CREATE OR REPLACE TRIGGER request_order_cancellation
    BEFORE UPDATE OF status_id ON public.orders
    FOR EACH ROW
    WHEN (OLD.status_id IS DISTINCT FROM NEW.status_id)
    EXECUTE FUNCTION public.request_order_cancellation();

ALTER TABLE public.orders ENABLE ALWAYS TRIGGER request_order_cancellation;

CREATE OR REPLACE FUNCTION public.apply_order_cancellation_result()
RETURNS trigger LANGUAGE plpgsql AS $function$
DECLARE
    target_order_id UUID;
    previous_status SMALLINT;
    cancelled_status SMALLINT;
BEGIN
    SELECT order_id INTO STRICT target_order_id FROM public.order_cancellation_commands
    WHERE event_id = NEW.event_id AND region_address_id = NEW.region_address_id;

    SELECT status_id INTO STRICT previous_status FROM public.orders
    WHERE order_id = target_order_id AND cancellation_event_id = NEW.event_id FOR NO KEY UPDATE;

    IF NEW.rejection_reason IS NOT NULL THEN
        UPDATE public.orders SET cancellation_event_id = NULL WHERE order_id = target_order_id;

        UPDATE public.order_execution_inbox SET rejection_reason = NEW.rejection_reason
        WHERE cancellation_event_id = NEW.event_id;
        RETURN NULL;
    END IF;

    SELECT status_id INTO STRICT cancelled_status FROM public.order_statuses WHERE name = 'CANCELLED';
    UPDATE public.orders SET status_id = cancelled_status, cancellation_event_id = NULL
    WHERE order_id = target_order_id;

    INSERT INTO public.order_status_history (event_id, order_id, previous_status_id, status_id, changed_at)
    SELECT event_id, target_order_id, previous_status, cancelled_status, NEW.decided_at
    FROM public.order_execution_inbox
    WHERE cancellation_event_id = NEW.event_id
    ORDER BY revision LIMIT 1;

    RETURN NULL;
END;
$function$;

CREATE OR REPLACE TRIGGER apply_order_cancellation_result
    AFTER INSERT ON public.order_cancellation_results
    FOR EACH ROW EXECUTE FUNCTION public.apply_order_cancellation_result();

ALTER TABLE public.order_cancellation_results ENABLE REPLICA TRIGGER apply_order_cancellation_result;

CREATE OR REPLACE FUNCTION public.prevent_order_region_change()
RETURNS trigger LANGUAGE plpgsql AS $function$
BEGIN
    RAISE EXCEPTION 'Регион существующего заказа изменить нельзя' USING ERRCODE = '23514';
END;
$function$;

CREATE OR REPLACE TRIGGER prevent_order_region_change
    BEFORE UPDATE OF region_address_id ON public.orders
    FOR EACH ROW WHEN (OLD.region_address_id IS DISTINCT FROM NEW.region_address_id)
    EXECUTE FUNCTION public.prevent_order_region_change();

COMMIT;
