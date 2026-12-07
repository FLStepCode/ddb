BEGIN;

CREATE OR REPLACE FUNCTION public.protect_regional_order_projection()
RETURNS trigger LANGUAGE plpgsql AS $function$
BEGIN
    IF TG_OP = 'UPDATE' AND NEW IS NOT DISTINCT FROM OLD THEN
        RETURN NEW;
    END IF;
    RAISE EXCEPTION 'Статус и регион заказа задаются на HQ' USING ERRCODE = '25006';
END;
$function$;

CREATE OR REPLACE TRIGGER protect_regional_order_projection
    BEFORE INSERT OR UPDATE ON public.order_execution_state
    FOR EACH ROW EXECUTE FUNCTION public.protect_regional_order_projection();

CREATE OR REPLACE FUNCTION public.check_regional_fulfillment_write()
RETURNS trigger LANGUAGE plpgsql AS $function$
DECLARE
    local_order public.order_execution_state%ROWTYPE;
    order_status TEXT;
BEGIN
    IF TG_OP = 'INSERT' THEN
        -- Сериализуем выбор способа получения с запросом отмены для того же заказа.
        UPDATE public.order_execution_state SET stock_pending = stock_pending
        WHERE order_id = NEW.order_id RETURNING * INTO local_order;
    ELSE
        IF (NEW.order_id, NEW.region_address_id) IS DISTINCT FROM (OLD.order_id, OLD.region_address_id) THEN
            RAISE EXCEPTION 'Заказ и регион способа получения изменить нельзя' USING ERRCODE = '23514';
        END IF;
        SELECT * INTO local_order FROM public.order_execution_state WHERE order_id = NEW.order_id;
    END IF;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'Заказ % отсутствует в реплицированной таблице этого региона', NEW.order_id
            USING ERRCODE = '23503';
    END IF;

    SELECT name INTO STRICT order_status FROM public.order_statuses WHERE status_id = local_order.status_id;
    IF order_status IN ('CANCELLED', 'FULFILLED') OR EXISTS (
        SELECT FROM public.order_cancellation_commands AS c
        JOIN public.order_cancellation_results AS r USING (event_id)
        WHERE c.order_id = NEW.order_id AND r.rejection_reason IS NULL
    ) THEN
        RAISE EXCEPTION 'Нельзя изменить способ получения закрытого заказа %', NEW.order_id
            USING ERRCODE = '23514';
    END IF;

    IF TG_OP = 'INSERT' THEN
        NEW.region_address_id := local_order.region_address_id;
        IF (TG_TABLE_NAME = 'deliveries' AND EXISTS (
            SELECT FROM public.pickups WHERE order_id = NEW.order_id
        )) OR (TG_TABLE_NAME = 'pickups' AND EXISTS (
            SELECT FROM public.deliveries WHERE order_id = NEW.order_id
        )) THEN
            RAISE EXCEPTION 'Для заказа % уже выбран другой способ получения', NEW.order_id
                USING ERRCODE = '23514';
        END IF;
        IF TG_TABLE_NAME = 'deliveries' THEN
            NEW.delivery_status := 'NEW';
        ELSE
            NEW.pickup_at := NULL;
        END IF;
    ELSIF TG_TABLE_NAME = 'deliveries' THEN
        IF NEW.delivery_status IS DISTINCT FROM OLD.delivery_status THEN
            IF NOT (
                (OLD.delivery_status = 'NEW' AND NEW.delivery_status IN ('PROGRESS', 'CANCELLED'))
                OR (OLD.delivery_status = 'PROGRESS' AND NEW.delivery_status = 'DONE')
            ) THEN
                RAISE EXCEPTION 'Недопустимый переход доставки из % в %',
                    OLD.delivery_status, NEW.delivery_status USING ERRCODE = '23514';
            END IF;
            IF NEW.delivery_status = 'PROGRESS' AND local_order.stock_pending THEN
                RAISE EXCEPTION 'Заказ % ждёт подтверждения складских операций', NEW.order_id
                    USING ERRCODE = 'P2004';
            END IF;
        END IF;
    ELSIF NEW.pickup_at IS DISTINCT FROM OLD.pickup_at THEN
        IF NEW.pickup_at IS NULL THEN
            RAISE EXCEPTION 'Нельзя убрать время состоявшегося самовывоза заказа %', NEW.order_id
                USING ERRCODE = '23514';
        END IF;
        IF OLD.pickup_at IS NULL AND local_order.stock_pending THEN
            RAISE EXCEPTION 'Заказ % ждёт подтверждения складских операций', NEW.order_id
                USING ERRCODE = 'P2004';
        END IF;
    END IF;
    RETURN NEW;
END;
$function$;

CREATE OR REPLACE TRIGGER check_regional_fulfillment_write
    BEFORE INSERT OR UPDATE ON public.deliveries
    FOR EACH ROW EXECUTE FUNCTION public.check_regional_fulfillment_write();

CREATE OR REPLACE TRIGGER check_regional_fulfillment_write
    BEFORE INSERT OR UPDATE ON public.pickups
    FOR EACH ROW EXECUTE FUNCTION public.check_regional_fulfillment_write();

CREATE OR REPLACE FUNCTION public.apply_order_cancellation_command()
RETURNS trigger LANGUAGE plpgsql AS $function$
DECLARE
    reason TEXT;
BEGIN
    -- Сначала закрываем гонку с INSERT способа получения, затем блокируем уже созданную строку.
    UPDATE public.order_execution_state SET stock_pending = stock_pending
    WHERE order_id = NEW.order_id AND region_address_id = NEW.region_address_id;

    IF NOT FOUND THEN
        reason := 'Заказ отсутствует в регионе, получившем запрос отмены';
    ELSE
        BEGIN
            PERFORM public.check_order_can_be_cancelled(NEW.order_id);

            UPDATE public.deliveries SET delivery_status = 'CANCELLED'
            WHERE order_id = NEW.order_id AND delivery_status = 'NEW';

            -- Новая версия строки самовывоза защищает и при REPEATABLE READ.
            UPDATE public.pickups SET pickup_at = NULL
            WHERE order_id = NEW.order_id AND pickup_at IS NULL;
        EXCEPTION WHEN SQLSTATE 'P2001' THEN
            reason := SQLERRM;
        END;
    END IF;

    INSERT INTO public.order_cancellation_results (event_id, region_address_id, rejection_reason)
    VALUES (NEW.event_id, NEW.region_address_id, reason);
    RETURN NULL;
END;
$function$;

CREATE OR REPLACE TRIGGER apply_order_cancellation_command
    AFTER INSERT ON public.order_cancellation_commands
    FOR EACH ROW EXECUTE FUNCTION public.apply_order_cancellation_command();

ALTER TABLE public.order_cancellation_commands ENABLE REPLICA TRIGGER apply_order_cancellation_command;

CREATE OR REPLACE FUNCTION public.protect_regional_cancellation_log()
RETURNS trigger LANGUAGE plpgsql AS $function$
BEGIN
    RAISE EXCEPTION 'Записи в % создаются при применении запроса отмены', TG_TABLE_NAME
        USING ERRCODE = '25006';
END;
$function$;

CREATE OR REPLACE TRIGGER protect_regional_cancellation_log
    BEFORE INSERT OR UPDATE ON public.order_cancellation_commands
    FOR EACH STATEMENT EXECUTE FUNCTION public.protect_regional_cancellation_log();

CREATE OR REPLACE TRIGGER protect_regional_cancellation_log
    BEFORE INSERT OR UPDATE ON public.order_cancellation_results
    FOR EACH STATEMENT EXECUTE FUNCTION public.protect_regional_cancellation_log();

COMMIT;
