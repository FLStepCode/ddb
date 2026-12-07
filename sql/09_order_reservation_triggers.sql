-- Триггеры центральной базы. Остатки изменяют только регионы.

BEGIN;

CREATE OR REPLACE FUNCTION public.set_initial_order_status()
RETURNS trigger LANGUAGE plpgsql AS $function$
BEGIN
    SELECT status_id INTO STRICT NEW.status_id
    FROM public.order_statuses
    WHERE name = 'NEW';

    RETURN NEW;
END;
$function$;

CREATE OR REPLACE TRIGGER set_initial_order_status
    BEFORE INSERT ON public.orders
    FOR EACH ROW EXECUTE FUNCTION public.set_initial_order_status();

CREATE OR REPLACE FUNCTION public.set_initial_reservation_status()
RETURNS trigger LANGUAGE plpgsql AS $function$
BEGIN
    SELECT reservation_status_id INTO STRICT NEW.reservation_status_id
    FROM public.reservation_statuses
    WHERE name = 'REQUESTED';

    RETURN NEW;
END;
$function$;

CREATE OR REPLACE TRIGGER set_initial_reservation_status
    BEFORE INSERT ON public.reservations
    FOR EACH ROW EXECUTE FUNCTION public.set_initial_reservation_status();

CREATE OR REPLACE FUNCTION public.enqueue_stock_reservation(
    reservation public.reservations, stock_operation TEXT
)
RETURNS void LANGUAGE plpgsql AS $function$
BEGIN
    INSERT INTO public.stock_reservation_commands
        (reservation_id, line_no, region_address_id, location_id, product_id, quantity, operation)
    VALUES (reservation.reservation_id, reservation.line_no,
            public.stock_location_region(reservation.location_id),
            reservation.location_id, reservation.product_id, reservation.quantity, stock_operation);
    PERFORM public.refresh_order_stock_readiness(reservation.order_id);
END;
$function$;

CREATE OR REPLACE FUNCTION public.request_initial_reservation()
RETURNS trigger LANGUAGE plpgsql AS $function$
DECLARE
    order_status_id SMALLINT;
BEGIN
    -- Сериализуем добавление брони с переходами заказа.
    UPDATE public.orders SET status_id = status_id WHERE order_id = NEW.order_id
    RETURNING status_id INTO STRICT order_status_id;

    IF EXISTS (
        SELECT FROM public.order_statuses
        WHERE status_id = order_status_id AND name IN ('FULFILLED', 'CANCELLED')
    ) THEN
        RAISE EXCEPTION 'Нельзя создать бронь для закрытого заказа %', NEW.order_id
            USING ERRCODE = '23514';
    END IF;
    IF public.pending_order_cancellation(NEW.order_id) IS NOT NULL THEN
        RAISE EXCEPTION 'Заказ % ждёт решения региона по отмене', NEW.order_id
            USING ERRCODE = 'P2004';
    END IF;
    IF EXISTS (
        SELECT FROM public.deliveries WHERE order_id = NEW.order_id AND delivery_status IN ('PROGRESS', 'DONE')
        UNION ALL
        SELECT FROM public.pickups WHERE order_id = NEW.order_id AND pickup_at IS NOT NULL
    ) THEN
        RAISE EXCEPTION 'Исполнение заказа % уже началось', NEW.order_id USING ERRCODE = '23514';
    END IF;

    PERFORM public.enqueue_stock_reservation(NEW, 'RESERVE');
    RETURN NULL;
END;
$function$;

CREATE OR REPLACE TRIGGER request_initial_reservation
    AFTER INSERT ON public.reservations
    FOR EACH ROW EXECUTE FUNCTION public.request_initial_reservation();

CREATE OR REPLACE FUNCTION public.reservation_status_after_stock_result(stock_operation TEXT, succeeded BOOLEAN)
RETURNS TEXT LANGUAGE sql IMMUTABLE STRICT AS $function$
    SELECT CASE
        WHEN stock_operation = 'RESERVE' THEN CASE WHEN succeeded THEN 'RESERVED' ELSE 'REJECTED' END
        WHEN succeeded AND stock_operation = 'PICK' THEN 'PICKED'
        WHEN succeeded AND stock_operation IN ('RELEASE', 'RETURN') THEN 'RELEASED'
    END;
$function$;

CREATE OR REPLACE FUNCTION public.allow_reservation_status_update()
RETURNS trigger LANGUAGE plpgsql AS $function$
DECLARE
    previous_status TEXT;
    requested_status TEXT;
    stock_operation TEXT;
BEGIN
    IF ROW(NEW.reservation_id, NEW.line_no, NEW.order_id, NEW.region_address_id,
           NEW.location_id, NEW.product_id, NEW.quantity)
       IS DISTINCT FROM
       ROW(OLD.reservation_id, OLD.line_no, OLD.order_id, OLD.region_address_id,
           OLD.location_id, OLD.product_id, OLD.quantity) THEN
        RAISE EXCEPTION 'В существующей брони можно изменить только статус'
            USING ERRCODE = '23514',
                  HINT = 'Для дополнительного количества создайте новую запись бронирования в HQ.';
    END IF;

    IF NEW.reservation_status_id = OLD.reservation_status_id THEN
        RETURN NEW;
    END IF;

    SELECT name INTO STRICT requested_status
    FROM public.reservation_statuses WHERE reservation_status_id = NEW.reservation_status_id;

    -- Результат уже записан локально, а applied_at выставляется после изменения брони.
    IF EXISTS (
        SELECT FROM public.stock_reservation_commands AS c
        JOIN public.stock_reservation_results AS r USING (event_id)
        WHERE (c.reservation_id, c.line_no) = (OLD.reservation_id, OLD.line_no)
          AND r.applied_at IS NULL
          AND r.region_address_id = c.region_address_id
          AND requested_status = public.reservation_status_after_stock_result(
            c.operation, r.rejection_reason IS NULL)
    ) THEN
        RETURN NEW;
    END IF;

    SELECT name INTO STRICT previous_status
    FROM public.reservation_statuses WHERE reservation_status_id = OLD.reservation_status_id;

    IF previous_status IN ('REJECTED', 'RELEASED', 'PICKED') THEN
        IF previous_status <> 'PICKED' OR requested_status <> 'RELEASED' OR NOT EXISTS (
            SELECT FROM public.orders AS o JOIN public.order_statuses AS s USING (status_id)
            WHERE o.order_id = OLD.order_id AND s.name = 'CANCELLED'
        ) THEN
            RAISE EXCEPTION 'Нельзя изменить конечный статус брони %', previous_status
                USING ERRCODE = '23514';
        END IF;
    ELSIF previous_status <> 'RESERVED' OR requested_status NOT IN ('PICKED', 'RELEASED') THEN
        RAISE EXCEPTION 'Недопустимый переход брони из % в %', previous_status, requested_status
            USING ERRCODE = '23514';
    END IF;

    -- Бронь уже заблокирована оператором UPDATE. Если HQ применяет результат
    -- или отмену под блокировкой заказа, прерываем конкурирующий ручной запрос.
    PERFORM FROM public.orders WHERE order_id = OLD.order_id FOR NO KEY UPDATE NOWAIT;
    UPDATE public.orders SET status_id = status_id WHERE order_id = OLD.order_id;

    IF EXISTS (
        SELECT FROM public.stock_reservation_commands AS c
        LEFT JOIN public.stock_reservation_results AS r USING (event_id)
        WHERE (c.reservation_id, c.line_no) = (OLD.reservation_id, OLD.line_no)
          AND r.applied_at IS NULL
    ) THEN
        RAISE EXCEPTION 'Бронь % уже ждёт ответа региона', OLD.reservation_id
            USING ERRCODE = '23514';
    END IF;

    stock_operation := CASE
        WHEN previous_status = 'PICKED' THEN 'RETURN'
        WHEN requested_status = 'PICKED' THEN 'PICK'
        ELSE 'RELEASE'
    END;
    PERFORM public.enqueue_stock_reservation(OLD, stock_operation);
    RETURN OLD;
END;
$function$;

CREATE OR REPLACE TRIGGER allow_reservation_status_update
    BEFORE UPDATE ON public.reservations
    FOR EACH ROW EXECUTE FUNCTION public.allow_reservation_status_update();

-- В том числе при отмене заказа по событию из региона.
ALTER TABLE public.reservations ENABLE ALWAYS TRIGGER allow_reservation_status_update;

CREATE OR REPLACE FUNCTION public.apply_stock_reservation_result()
RETURNS trigger LANGUAGE plpgsql AS $function$
DECLARE
    command public.stock_reservation_commands;
    target_status TEXT;
    order_status_id SMALLINT;
    order_status TEXT;
    current_reservation public.reservations;
    checked_order_id UUID;
BEGIN
    SELECT * INTO STRICT command FROM public.stock_reservation_commands
    WHERE event_id = NEW.event_id AND region_address_id = NEW.region_address_id;

    SELECT o.status_id, o.order_id INTO STRICT order_status_id, checked_order_id
    FROM public.reservations AS b
    JOIN public.orders AS o USING (order_id)
    WHERE (b.reservation_id, b.line_no) = (command.reservation_id, command.line_no)
    FOR NO KEY UPDATE OF o;

    SELECT name INTO STRICT order_status
    FROM public.order_statuses WHERE status_id = order_status_id;

    target_status := public.reservation_status_after_stock_result(
        command.operation, NEW.rejection_reason IS NULL);
    IF target_status IS NOT NULL THEN
        UPDATE public.reservations
        SET reservation_status_id = (
            SELECT reservation_status_id FROM public.reservation_statuses WHERE name = target_status
        )
        WHERE (reservation_id, line_no) = (command.reservation_id, command.line_no);
    END IF;

    UPDATE public.stock_reservation_results SET applied_at = clock_timestamp()
    WHERE event_id = NEW.event_id;

    -- Заказ можно отменить, пока регион обрабатывает запрос.
    -- Поздний успех резервирования или списания требует обратной операции.
    IF order_status = 'CANCELLED' AND command.operation IN ('RESERVE', 'PICK') THEN
        SELECT * INTO STRICT current_reservation
        FROM public.reservations
        WHERE (reservation_id, line_no) = (command.reservation_id, command.line_no);

        IF target_status = 'PICKED' THEN
            PERFORM public.enqueue_stock_reservation(current_reservation, 'RETURN');
        ELSIF target_status = 'RESERVED' OR command.operation = 'PICK' THEN
            PERFORM public.enqueue_stock_reservation(current_reservation, 'RELEASE');
        END IF;
    ELSIF (target_status = 'RESERVED' OR (command.operation = 'RELEASE' AND target_status IS NULL))
          AND EXISTS (
              SELECT FROM public.deliveries WHERE order_id = checked_order_id AND delivery_status IN ('PROGRESS', 'DONE')
              UNION ALL
              SELECT FROM public.pickups WHERE order_id = checked_order_id AND pickup_at IS NOT NULL
          ) THEN
        -- Регион мог начать выдачу до получения проекции с новой складской командой.
        PERFORM public.queue_ready_reservations_for_pick(checked_order_id);
    END IF;
    PERFORM public.refresh_order_stock_readiness(checked_order_id);
    RETURN NULL;
END;
$function$;

CREATE OR REPLACE TRIGGER apply_stock_reservation_result
    AFTER INSERT ON public.stock_reservation_results
    FOR EACH ROW EXECUTE FUNCTION public.apply_stock_reservation_result();

ALTER TABLE public.stock_reservation_results ENABLE REPLICA TRIGGER apply_stock_reservation_result;

CREATE OR REPLACE FUNCTION public.prevent_local_stock_write()
RETURNS trigger LANGUAGE plpgsql AS $function$
BEGIN
    RAISE EXCEPTION 'stock_balances на HQ доступна только для чтения. Измените остаток в регионе.'
        USING ERRCODE = '25006';
END;
$function$;

CREATE OR REPLACE TRIGGER prevent_local_stock_write
    BEFORE INSERT OR UPDATE OR DELETE OR TRUNCATE ON public.stock_balances
    FOR EACH STATEMENT EXECUTE FUNCTION public.prevent_local_stock_write();

COMMIT;
