BEGIN;

CREATE TABLE IF NOT EXISTS public.order_execution_inbox (
    LIKE public.order_execution_outbox INCLUDING ALL,
    processed_at TIMESTAMPTZ
);

ALTER TABLE public.order_execution_inbox
    ADD COLUMN IF NOT EXISTS rejection_reason TEXT,
    ADD COLUMN IF NOT EXISTS cancellation_event_id UUID REFERENCES public.order_cancellation_commands (event_id);

CREATE TABLE IF NOT EXISTS public.order_status_history (
    event_id UUID PRIMARY KEY REFERENCES public.order_execution_inbox (event_id),
    order_id UUID NOT NULL REFERENCES public.orders (order_id),
    previous_status_id SMALLINT NOT NULL REFERENCES public.order_statuses (status_id),
    status_id SMALLINT NOT NULL REFERENCES public.order_statuses (status_id),
    changed_at TIMESTAMPTZ NOT NULL
);

CREATE OR REPLACE FUNCTION public.apply_order_execution()
RETURNS trigger LANGUAGE plpgsql AS $trigger$
DECLARE
    local_order public.orders%ROWTYPE;
    next_event public.order_execution_inbox%ROWTYPE;
    next_revision BIGINT;
    current_name TEXT;
    next_name TEXT;
    applied_status SMALLINT;
BEGIN
    SELECT * INTO STRICT local_order
    FROM public.orders WHERE order_id = NEW.order_id FOR NO KEY UPDATE;

    IF local_order.region_address_id <> NEW.region_address_id THEN
        RAISE EXCEPTION 'Регион события % не совпадает с регионом заказа', NEW.event_id;
    END IF;

    INSERT INTO public.order_execution_inbox (
        event_id, order_id, region_address_id, revision, previous_status_id, status_id, occurred_at
    )
    VALUES (
        NEW.event_id, NEW.order_id, NEW.region_address_id, NEW.revision,
        NEW.previous_status_id, NEW.status_id, NEW.occurred_at
    )
    ON CONFLICT DO NOTHING;

    IF NOT FOUND THEN
        RETURN NULL;
    END IF;

    SELECT COALESCE(max(revision), 0) + 1 INTO next_revision
    FROM public.order_execution_inbox
    WHERE order_id = NEW.order_id AND processed_at IS NOT NULL;

    -- При начальном COPY более новая строка может прийти раньше предыдущей.
    LOOP
        SELECT * INTO next_event
        FROM public.order_execution_inbox
        WHERE order_id = NEW.order_id AND revision = next_revision;
        EXIT WHEN NOT FOUND;

        IF next_event.previous_status_id <> next_event.status_id
           AND local_order.status_id <> next_event.status_id THEN
            SELECT name INTO STRICT current_name
            FROM public.order_statuses WHERE status_id = local_order.status_id;
            SELECT name INTO STRICT next_name
            FROM public.order_statuses WHERE status_id = next_event.status_id;

            IF current_name NOT IN ('FULFILLED', 'CANCELLED')
               AND (
                   local_order.status_id = next_event.previous_status_id
                   OR (current_name = 'PAID' AND next_name = 'CANCELLED')
               ) THEN
                BEGIN
                    UPDATE public.orders SET status_id = next_event.status_id
                    WHERE order_id = NEW.order_id
                    RETURNING status_id INTO applied_status;

                    IF applied_status IS DISTINCT FROM next_event.status_id THEN
                        -- Запрос отмены ждёт ответа региона. История появится после подтверждения.
                        UPDATE public.order_execution_inbox
                        SET cancellation_event_id = public.pending_order_cancellation(NEW.order_id)
                        WHERE event_id = next_event.event_id;
                    ELSE
                        INSERT INTO public.order_status_history (
                            event_id, order_id, previous_status_id, status_id, changed_at
                        )
                        VALUES (
                            next_event.event_id, NEW.order_id, local_order.status_id,
                            applied_status, next_event.occurred_at
                        );

                        local_order.status_id := applied_status;
                    END IF;
                EXCEPTION WHEN SQLSTATE 'P2001' OR SQLSTATE 'P2002' OR SQLSTATE 'P2003'
                    OR SQLSTATE 'P2004' THEN
                    -- Правила HQ отклонили переход. Остальные события продолжат применяться.
                    UPDATE public.order_execution_inbox SET rejection_reason = SQLERRM
                    WHERE event_id = next_event.event_id;
                END;
            END IF;
        END IF;

        UPDATE public.order_execution_inbox SET processed_at = clock_timestamp()
        WHERE event_id = next_event.event_id;

        next_revision := next_revision + 1;
    END LOOP;

    -- Входящая строка уже сохранена в inbox.
    RETURN NULL;
END;
$trigger$;

CREATE OR REPLACE TRIGGER apply_order_execution
BEFORE INSERT ON public.order_execution_outbox
FOR EACH ROW EXECUTE FUNCTION public.apply_order_execution();

ALTER TABLE public.order_execution_outbox ENABLE REPLICA TRIGGER apply_order_execution;

COMMIT;
