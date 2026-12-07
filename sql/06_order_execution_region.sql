BEGIN;

CREATE TABLE IF NOT EXISTS public.order_execution (
    order_id UUID PRIMARY KEY REFERENCES public.order_execution_state (order_id),
    status_id SMALLINT NOT NULL REFERENCES public.order_statuses (status_id)
);

CREATE OR REPLACE FUNCTION public.enqueue_order_execution()
RETURNS trigger LANGUAGE plpgsql AS $trigger$
DECLARE
    local_order public.order_execution_state%ROWTYPE;
    previous_status SMALLINT;
    previous_name TEXT;
    next_name TEXT;
BEGIN
    IF TG_OP = 'UPDATE' THEN
        IF NEW.order_id <> OLD.order_id THEN
            RAISE EXCEPTION 'Идентификатор исполняемого заказа изменить нельзя';
        END IF;
        IF NEW.status_id = OLD.status_id THEN
            RETURN NEW;
        END IF;
        previous_status := OLD.status_id;
    ELSE
        previous_status := NEW.status_id;
    END IF;

    SELECT * INTO STRICT local_order
    FROM public.order_execution_state WHERE order_id = NEW.order_id;
    SELECT name INTO STRICT next_name
    FROM public.order_statuses WHERE status_id = NEW.status_id;

    IF TG_OP = 'INSERT' THEN
        IF local_order.status_id <> NEW.status_id THEN
            RAISE EXCEPTION 'Начальное состояние исполнения должно совпадать со статусом заказа из HQ';
        END IF;
    ELSE
        SELECT name INTO STRICT previous_name
        FROM public.order_statuses WHERE status_id = previous_status;
        IF NOT (
            (previous_name = 'NEW' AND next_name IN ('PAID', 'CANCELLED'))
            OR (previous_name = 'PAID' AND next_name IN ('READY', 'CANCELLED'))
            OR (previous_name = 'READY' AND next_name IN ('FULFILLED', 'CANCELLED'))
        ) THEN
            RAISE EXCEPTION 'Недопустимый переход заказа из % в %', previous_name, next_name;
        END IF;
        IF next_name = 'PAID' AND local_order.status_id <> NEW.status_id THEN
            RAISE EXCEPTION 'Оплату сначала должен подтвердить HQ';
        END IF;
        IF next_name = 'FULFILLED' THEN
            PERFORM public.check_order_fulfillment_completed(NEW.order_id);
        END IF;
    END IF;

    -- Изменения одного заказа сериализованы блокировкой строки order_execution.
    INSERT INTO public.order_execution_outbox (
        order_id, region_address_id, revision, previous_status_id, status_id
    )
    SELECT NEW.order_id, local_order.region_address_id, COALESCE(max(revision), 0) + 1,
           previous_status, NEW.status_id
    FROM public.order_execution_outbox WHERE order_id = NEW.order_id;

    -- Регион отправляет запрос. Применённый статус приходит из HQ.
    IF TG_OP = 'UPDATE' THEN
        RETURN OLD;
    END IF;

    RETURN NEW;
END;
$trigger$;

CREATE OR REPLACE TRIGGER enqueue_order_execution
AFTER INSERT ON public.order_execution
FOR EACH ROW EXECUTE FUNCTION public.enqueue_order_execution();

CREATE OR REPLACE TRIGGER enqueue_order_execution_update
BEFORE UPDATE ON public.order_execution
FOR EACH ROW EXECUTE FUNCTION public.enqueue_order_execution();

CREATE OR REPLACE FUNCTION public.apply_confirmed_order_status()
RETURNS trigger LANGUAGE plpgsql AS $trigger$
BEGIN
    UPDATE public.order_execution SET status_id = NEW.status_id
    WHERE order_id = NEW.order_id AND status_id <> NEW.status_id;

    RETURN NULL;
END;
$trigger$;

CREATE OR REPLACE TRIGGER apply_confirmed_order_status
AFTER UPDATE ON public.order_execution_state FOR EACH ROW
WHEN (OLD.status_id IS DISTINCT FROM NEW.status_id)
EXECUTE FUNCTION public.apply_confirmed_order_status();

ALTER TABLE public.order_execution_state ENABLE REPLICA TRIGGER apply_confirmed_order_status;

DO $setup$
BEGIN
    IF NOT EXISTS (SELECT FROM pg_catalog.pg_roles WHERE rolname = 'bd_order_replicator') THEN
        CREATE ROLE bd_order_replicator WITH LOGIN REPLICATION
            PASSWORD 'bd_klt_order_repl_demo';
    END IF;
    IF NOT EXISTS (SELECT FROM pg_catalog.pg_publication WHERE pubname = 'order_execution_events') THEN
        CREATE PUBLICATION order_execution_events FOR TABLE public.order_execution_outbox
            WITH (publish = 'insert');
    END IF;
END;
$setup$;

GRANT CONNECT ON DATABASE bd_klt TO bd_order_replicator;
GRANT USAGE ON SCHEMA public TO bd_order_replicator;
GRANT SELECT ON public.order_execution_outbox TO bd_order_replicator;

COMMIT;
