-- Схема HQ и подготовка данных для региональной репликации.
BEGIN;

-- Родительская таблица для платежей, бронирований, доставок и самовывозов.
CREATE TABLE orders (
    order_id UUID PRIMARY KEY,
    region_address_id UUID NOT NULL REFERENCES addresses (address_id),
    customer_id UUID NOT NULL REFERENCES customers (customer_id),
    status_id SMALLINT NOT NULL REFERENCES order_statuses (status_id),
    cancellation_event_id UUID REFERENCES order_cancellation_commands (event_id),
    created_at TIMESTAMPTZ NOT NULL
);

CREATE TRIGGER check_region_address
    BEFORE INSERT OR UPDATE OF region_address_id ON public.orders
    FOR EACH ROW EXECUTE FUNCTION public.check_region_address();

CREATE TABLE reservations (
    reservation_id UUID,
    line_no SMALLINT CHECK (line_no > 0),
    order_id UUID NOT NULL REFERENCES orders (order_id),
    location_id UUID NOT NULL REFERENCES locations (location_id),
    product_id UUID NOT NULL REFERENCES products (product_id),
    reservation_status_id SMALLINT NOT NULL
        REFERENCES reservation_statuses (reservation_status_id),
    quantity INTEGER NOT NULL CHECK (quantity > 0),
    PRIMARY KEY (reservation_id, line_no),
    UNIQUE (order_id, line_no)
);

ALTER TABLE public.orders
    ADD CONSTRAINT orders_id_region_key UNIQUE (order_id, region_address_id);

-- Триггер проставляет регион из заказа даже при INSERT без нового столбца.
CREATE FUNCTION public.set_order_region() RETURNS trigger
LANGUAGE plpgsql
AS $function$
BEGIN
    SELECT region_address_id INTO STRICT NEW.region_address_id
    FROM public.orders
    WHERE order_id = NEW.order_id;

    RETURN NEW;
END;
$function$;

ALTER TABLE public.payments
    ADD CONSTRAINT payments_order_region_fk
        FOREIGN KEY (order_id, region_address_id)
        REFERENCES public.orders (order_id, region_address_id);
CREATE TRIGGER set_order_region
    BEFORE INSERT OR UPDATE OF order_id, region_address_id ON public.payments
    FOR EACH ROW EXECUTE FUNCTION public.set_order_region();

ALTER TABLE public.reservations
    ADD COLUMN region_address_id uuid NOT NULL,
    ADD CONSTRAINT reservations_order_region_fk
        FOREIGN KEY (order_id, region_address_id)
        REFERENCES public.orders (order_id, region_address_id);
CREATE TRIGGER set_order_region
    BEFORE INSERT OR UPDATE OF order_id, region_address_id ON public.reservations
    FOR EACH ROW EXECUTE FUNCTION public.set_order_region();

ALTER TABLE public.order_execution_state
    ADD CONSTRAINT order_execution_state_order_fk
        FOREIGN KEY (order_id) REFERENCES public.orders (order_id) ON DELETE CASCADE;

CREATE FUNCTION public.publish_order_execution_state() RETURNS trigger
LANGUAGE plpgsql
AS $function$
BEGIN
    INSERT INTO public.order_execution_state (order_id, region_address_id, status_id)
    VALUES (NEW.order_id, NEW.region_address_id, NEW.status_id)
    ON CONFLICT (order_id) DO UPDATE
    SET region_address_id = EXCLUDED.region_address_id, status_id = EXCLUDED.status_id
    WHERE (order_execution_state.region_address_id, order_execution_state.status_id)
          IS DISTINCT FROM (EXCLUDED.region_address_id, EXCLUDED.status_id);
    RETURN NULL;
END;
$function$;

CREATE TRIGGER publish_order_execution_state
    AFTER INSERT OR UPDATE OF region_address_id, status_id ON public.orders
    FOR EACH ROW EXECUTE FUNCTION public.publish_order_execution_state();

ALTER TABLE public.orders ENABLE ALWAYS TRIGGER publish_order_execution_state;

COMMIT;
