-- Структура одинакова у региональных издателей и подписчика HQ.
CREATE TABLE IF NOT EXISTS public.order_execution_outbox (
    event_id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    order_id UUID NOT NULL,
    region_address_id UUID NOT NULL,
    revision BIGINT NOT NULL CHECK (revision > 0),
    previous_status_id SMALLINT NOT NULL,
    status_id SMALLINT NOT NULL,
    occurred_at TIMESTAMPTZ NOT NULL DEFAULT clock_timestamp(),
    UNIQUE (order_id, revision)
);
